//! Turning the text of a configuration file into settings, and into complaints.
//!
//! One scanner, used twice. [`apply`] walks a file and sets what it finds;
//! [`placement`] walks the same file and reports *where* a key is set, for an
//! editor that has to change the line the boot path will actually obey. Both go
//! through [`scan`], because a second reader that disagreed with this one about
//! where `[Boot]` begins would edit a line nobody reads.
//!
//! Pure throughout: no path is opened here. See [`super::start`] for the half
//! that touches a filesystem.

use super::values::{
    boolean, parse_tty, seconds, whole, Level, Mode, Position, Source, Style, Theme,
};
use super::{Config, SECTIONS};
use std::path::{Path, PathBuf};

/// Something wrong with a line, and where.
///
/// A complaint rather than an error: the parser carries on, and these are what
/// `--check` prints. Line `0` means the file as a whole.
#[derive(Debug, Clone)]
pub struct Problem {
    pub file: PathBuf,
    pub line: usize,
    pub text: String,
}

impl std::fmt::Display for Problem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let file = self.file.display();
        if self.line == 0 {
            write!(f, "{file}: {}", self.text)
        } else {
            write!(f, "{file}:{}: {}", self.line, self.text)
        }
    }
}

/// Which section the parser is in.
enum Within {
    /// Before any header. A key here has nowhere to belong.
    Nowhere,
    /// A header this version does not know. Its keys are skipped without
    /// further complaint — one line about the section is the useful message,
    /// and twenty about its keys is noise.
    Unknown,
    In(&'static str),
}

/// What one line of a configuration file turned out to be.
///
/// The parser's view, and the only one: anything that wants to know what a file
/// says — reading it, or editing it — goes through [`scan`] rather than
/// splitting lines again. A second reader that disagrees with this one about
/// what counts as the `[Boot]` section is a tool that edits a line nobody
/// obeys, which is worse than a tool that refuses.
enum Step<'a> {
    /// `[Name]`, and whether the bracket was closed.
    Header { name: &'a str, closed: bool },
    /// `Key=Value`, both already trimmed.
    Pair { key: &'a str, value: &'a str },
    /// Something that is none of the above.
    Junk,
}

/// Every meaningful line, with its 1-based number and its trimmed text.
///
/// Blank lines and whole-line comments are not yielded at all — they are the
/// one thing every caller agrees to ignore. A `#` *inside* a value is part of
/// the value: paths and messages contain them, and a parser that ate the rest
/// of the line would turn `Theme=/opt/#1.raba` into a file that does not exist.
fn scan(text: &str) -> impl Iterator<Item = (usize, &str, Step<'_>)> {
    text.lines().enumerate().filter_map(|(index, raw)| {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            return None;
        }
        let number = index.saturating_add(1);
        if let Some(rest) = line.strip_prefix('[') {
            return Some(match rest.strip_suffix(']') {
                Some(name) => (number, line, Step::Header { name: name.trim(), closed: true }),
                None => (number, line, Step::Header { name: "", closed: false }),
            });
        }
        Some(match line.split_once('=') {
            Some((key, value)) => {
                (number, line, Step::Pair { key: key.trim(), value: value.trim() })
            }
            None => (number, line, Step::Junk),
        })
    })
}

/// Apply one file's text onto a configuration, returning what was wrong with it.
///
/// Pure: no file is read here and no path is touched. `file` is carried only so
/// that a [`Problem`] can say where it came from.
#[must_use]
pub fn apply(text: &str, file: &Path, config: &mut Config) -> Vec<Problem> {
    let mut problems = Vec::new();
    let mut within = Within::Nowhere;
    let mut complain = |line: usize, text: String| {
        problems.push(Problem { file: file.to_path_buf(), line, text });
    };

    for (number, line, step) in scan(text) {
        match step {
            Step::Header { closed: false, .. } => {
                complain(number, format!("{line:?} starts a section and does not finish it"));
                within = Within::Unknown;
            }
            Step::Header { name, closed: true } => {
                within = match SECTIONS.iter().find(|known| **known == name) {
                    Some(known) => Within::In(known),
                    None => {
                        complain(number, format!("[{name}] is not a section this version knows"));
                        Within::Unknown
                    }
                };
            }
            Step::Junk => {
                complain(number, format!("{line:?} is not a comment, a section, or Key=Value"));
            }
            Step::Pair { key, value } => {
                let section = match within {
                    Within::In(section) => section,
                    Within::Unknown => continue,
                    Within::Nowhere => {
                        complain(number, format!("{key} is before any [Section]"));
                        continue;
                    }
                };
                match set(config, section, key, value) {
                    Ok(name) => {
                        if !config.seen.contains(&name) {
                            config.seen.push(name);
                        }
                    }
                    Err(why) => complain(number, why),
                }
            }
        }
    }
    problems
}

/// Where a file sets one key, as [`apply`] sees it.
///
/// Exists so that an editor — `raba-setup --set-theme` — can change the line
/// that is actually obeyed instead of the first one that looks right. The three
/// ways those differ are all reachable by hand:
///
/// * **Two lines set the key.** `apply` runs through the whole file and the last
///   assignment wins. An editor that stops at the first one reports success and
///   changes nothing.
/// * **The section is spelled `[boot]`.** `SECTIONS` is matched exactly, so that
///   is an unknown section and every key in it is skipped. Editing a line there
///   edits something no boot will read.
/// * **The header is unterminated.** `[Boot` leaves the parser in
///   [`Within::Unknown`], and so everything under it is skipped too.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Placement {
    /// 1-based line numbers of every line that sets it, in file order. The last
    /// is the one that decides the value.
    pub lines: Vec<usize>,
    /// 1-based line number of the `[Section]` header, if the file has one that
    /// the parser accepts.
    pub header: Option<usize>,
}

impl Placement {
    /// The line that decides the value, if any does.
    #[must_use]
    pub fn effective(&self) -> Option<usize> {
        self.lines.last().copied()
    }
}

/// Find where `section.key` is set. Pure; the same rules as [`apply`].
#[must_use]
pub fn placement(text: &str, section: &str, key: &str) -> Placement {
    let mut found = Placement::default();
    let mut within = Within::Nowhere;
    for (number, _, step) in scan(text) {
        match step {
            Step::Header { closed: false, .. } => within = Within::Unknown,
            Step::Header { name, closed: true } => {
                within = match SECTIONS.iter().find(|known| **known == name) {
                    Some(known) => {
                        if *known == section && found.header.is_none() {
                            found.header = Some(number);
                        }
                        Within::In(known)
                    }
                    None => Within::Unknown,
                };
            }
            Step::Junk => {}
            Step::Pair { key: found_key, .. } => {
                if matches!(within, Within::In(name) if name == section) && found_key == key {
                    found.lines.push(number);
                }
            }
        }
    }
    found
}

/// One key. Returns its canonical name, so that the caller can record that a
/// file set it without building the name back out of two strings.
#[allow(clippy::too_many_lines)]
fn set(config: &mut Config, section: &str, key: &str, value: &str) -> Result<&'static str, String> {
    let fault = |why: String| format!("{section}.{key}: {why}");
    Ok(match (section, key) {
        ("Boot", "Theme") => {
            config.boot.theme = Theme::parse(value).map_err(fault)?;
            "Boot.Theme"
        }
        ("Boot", "Tty") => {
            config.boot.tty = parse_tty(value).map_err(fault)?;
            "Boot.Tty"
        }
        ("Boot", "ShowDelay") => {
            config.boot.show_delay = seconds(value).map_err(fault)?;
            "Boot.ShowDelay"
        }
        ("Boot", "Timeout") => {
            let length = seconds(value).map_err(fault)?;
            // Zero disables it, which `raba.conf`(5) documents and does not
            // recommend: a boot that stalls then shows nothing for ever.
            config.boot.timeout = (!length.is_zero()).then_some(length);
            "Boot.Timeout"
        }
        ("Boot", "FrameRateOverride") => {
            let rate: f64 = whole(value, "a frame rate").map_err(fault)?;
            if !rate.is_finite() || rate < 0.0 || rate > 1000.0 {
                return Err(fault(format!("{value:?} is not a frame rate")));
            }
            config.boot.frame_rate = (rate > 0.0).then_some(rate);
            "Boot.FrameRateOverride"
        }
        ("Outro", "Enable") => {
            config.outro.enable = boolean(value).map_err(fault)?;
            "Outro.Enable"
        }
        ("Outro", "Theme") => {
            config.outro.theme = Theme::parse(value).map_err(fault)?;
            "Outro.Theme"
        }
        ("Outro", "MaxDuration") => {
            config.outro.max_duration = seconds(value).map_err(fault)?;
            "Outro.MaxDuration"
        }
        ("Outro", "FinishFrame") => {
            config.outro.finish_frame = boolean(value).map_err(fault)?;
            "Outro.FinishFrame"
        }
        ("Progress", "Enable") => {
            config.progress.enable = boolean(value).map_err(fault)?;
            "Progress.Enable"
        }
        ("Progress", "Style") => {
            config.progress.style = Style::parse(value).map_err(fault)?;
            "Progress.Style"
        }
        ("Progress", "Source") => {
            config.progress.source = Source::parse(value).map_err(fault)?;
            "Progress.Source"
        }
        ("Progress", "Position") => {
            config.progress.position = Position::parse(value).map_err(fault)?;
            "Progress.Position"
        }
        ("Progress", "Width") => {
            config.progress.width = whole(value, "a width in cells").map_err(fault)?;
            "Progress.Width"
        }
        ("Progress", "Color") => {
            config.progress.color = whole(value, "a palette index").map_err(fault)?;
            "Progress.Color"
        }
        ("Progress", "BackgroundColor") => {
            config.progress.background = whole(value, "a palette index").map_err(fault)?;
            "Progress.BackgroundColor"
        }
        ("Handoff", "Mode") => {
            config.handoff.mode = Mode::parse(value).map_err(fault)?;
            "Handoff.Mode"
        }
        ("Handoff", "RestoreTty") => {
            config.handoff.restore_tty = boolean(value).map_err(fault)?;
            "Handoff.RestoreTty"
        }
        ("Log", "Level") => {
            config.log.level = Level::parse(value).map_err(fault)?;
            "Log.Level"
        }
        ("Log", "File") => {
            if !value.starts_with('/') {
                return Err(fault(format!("{value:?} is not an absolute path")));
            }
            config.log.file = PathBuf::from(value);
            "Log.File"
        }
        _ => return Err(format!("{key} is not a key in [{section}]")),
    })
}
