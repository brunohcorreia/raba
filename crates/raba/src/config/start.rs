//! Reading the lot: both files, the kernel command line, and the theme they name.
//!
//! The only part of `config` that touches a filesystem. Everything it decides
//! with is a pure function in one of the sibling modules, which is what makes a
//! configuration parser testable without an `/etc`.

use super::parse::apply;
use super::resolve::{candidates, first_existing, identity, outro_candidates};
use super::values::Tty;
use super::{
    cmdline, Cmdline, Config, Problem, CMDLINE, CONFIG, DEFAULTS, LIMIT, OS_RELEASE, THEMES,
};
use crate::boot::Settings;
use std::path::{Path, PathBuf};

/// Where the configuration lives. Every one of these is a flag, because every
/// one of them has to be pointed somewhere else by a test.
#[derive(Debug, Clone)]
pub struct Places {
    pub defaults: PathBuf,
    pub config: PathBuf,
    pub themes: PathBuf,
    pub cmdline: PathBuf,
    pub os_release: PathBuf,
}

impl Default for Places {
    fn default() -> Self {
        Places {
            defaults: PathBuf::from(DEFAULTS),
            config: PathBuf::from(CONFIG),
            themes: PathBuf::from(THEMES),
            cmdline: PathBuf::from(CMDLINE),
            os_release: PathBuf::from(OS_RELEASE),
        }
    }
}

/// Everything reading the configuration produced: what it says, what it means
/// for the daemon, and everything that was wrong on the way.
#[derive(Debug)]
pub struct Startup {
    pub config: Config,
    pub settings: Settings,
    /// `raba.enable=0` says no.
    pub enabled: bool,
    /// `raba.debug=1`: report and draw nothing.
    pub debug: bool,
    /// Which files were actually read.
    pub files: Vec<PathBuf>,
    /// What was looked for, whether or not it was found. The answer to "why is
    /// there no splash".
    pub tried: Vec<PathBuf>,
    pub outro_tried: Vec<PathBuf>,
    pub problems: Vec<Problem>,
}

/// Read the lot: both files, the kernel command line, and the theme they name.
///
/// The only function here that touches a filesystem. Everything it decides with
/// is a pure function above, which is what makes a configuration parser testable
/// without a `/etc`.
#[must_use]
pub fn start(places: &Places) -> Startup {
    let mut config = Config::default();
    let mut problems = Vec::new();
    let mut files = Vec::new();

    for path in [&places.defaults, &places.config] {
        match read_bounded(path) {
            // Absent is the normal case for both of them: a source build has no
            // `raba.defaults`, and a user who has not overridden anything has no
            // `raba.conf`. Neither is worth a word.
            Ok(None) => {}
            Ok(Some(text)) => {
                files.push(path.clone());
                problems.extend(apply(&text, path, &mut config));
            }
            Err(why) => problems.push(Problem { file: path.clone(), line: 0, text: why }),
        }
    }

    let kernel = match read_bounded(&places.cmdline) {
        Ok(Some(text)) => cmdline(&text),
        _ => Cmdline::default(),
    };
    for text in &kernel.problems {
        problems.push(Problem { file: places.cmdline.clone(), line: 0, text: text.clone() });
    }
    if let Some(number) = kernel.tty {
        config.boot.tty = Tty::Fixed(number);
    }

    // `auto` is normally resolved when the initramfs is built, where `/etc` is
    // mounted and the answer can be frozen into the image. This is the other
    // case: a live system, `--check`, or an initramfs built without the hook.
    let names = match read_bounded(&places.os_release) {
        Ok(Some(text)) => identity(&text),
        _ => Vec::new(),
    };

    let tried = candidates(&config.boot.theme, &places.themes, &names);
    let theme = first_existing(&tried);
    let outro_tried = if config.outro.enable {
        outro_candidates(&config.outro.theme, &places.themes, theme.as_deref())
    } else {
        Vec::new()
    };

    let settings = Settings {
        theme: theme.clone().unwrap_or_default(),
        outro: first_existing(&outro_tried),
        show_delay: config.boot.show_delay,
        timeout: config.boot.timeout,
        max_duration: config.outro.max_duration,
        tty: match config.boot.tty {
            Tty::Auto => None,
            Tty::Fixed(number) => Some(number),
        },
        ..Settings::default()
    };

    Startup {
        config,
        settings,
        enabled: kernel.enable.unwrap_or(true),
        debug: kernel.debug.unwrap_or(false),
        files,
        tried,
        outro_tried,
        problems,
    }
}

/// Read a file that should be small, or report why not.
///
/// `Ok(None)` is "it is not there", which is not a problem anywhere this is
/// called from.
fn read_bounded(path: &Path) -> Result<Option<String>, String> {
    let metadata = match std::fs::metadata(path) {
        Ok(metadata) => metadata,
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(why) => return Err(format!("{why}")),
    };
    if metadata.len() > LIMIT {
        return Err(format!(
            "{} bytes, past the {LIMIT} a configuration file may be",
            metadata.len()
        ));
    }
    let bytes = std::fs::read(path).map_err(|why| format!("{why}"))?;
    String::from_utf8(bytes).map(Some).map_err(|_| "not UTF-8".to_owned())
}
