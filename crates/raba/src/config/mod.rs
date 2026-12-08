//! `raba.conf`(5): the file that says what the boot path should do.
//!
//! # Nothing in here is allowed to stop a boot
//!
//! A configuration file is written by hand, lives in `/etc`, and is read by a
//! program that runs before the root filesystem is mounted. Every way of getting
//! it wrong therefore has to end in a working boot: an unknown key, a value that
//! is not a number, a whole section from a newer version, a file that is not
//! UTF-8, a file that is four megabytes. All of them are **recorded and
//! stepped over**, and the setting keeps the value it already had.
//!
//! That is deliberately a lie-friendly rule — a typo in `Theme=` means the
//! splash silently does something other than what the file says — so it is paid
//! for in two places. `raba --check` reads the same files with the same parser
//! and is **strict**: it prints every complaint and exits non-zero, at a moment
//! when the user is at their keyboard. And `raba.debug=1` prints the same report
//! into the log. The parser is lenient; the tool that reports on the parser is
//! not. See `docs/maintenance.md` on exit code 0.
//!
//! # Layers
//!
//! ```text
//! compiled-in defaults      this file, matching raba.conf(5)
//!   /usr/share/raba/raba.defaults   the distribution's, replaced on upgrade
//!     /etc/raba/raba.conf           the user's, never touched by a package
//!       /proc/cmdline               raba.enable, raba.debug, raba.tty
//!         command-line flags        --theme and friends; testing and preview
//! ```
//!
//! Later layers override earlier ones key by key, which is why every layer is
//! applied onto one [`Config`] rather than merged at the end: a key absent from
//! your file keeps the distribution's value, and a key absent from both keeps
//! the one in this file.
//!
//! The kernel command line sits above both files on purpose. It is the layer you
//! can reach from a bootloader on a machine that will not boot, and a kill
//! switch that a file could override would not be one.
//!
//! # What is parsed and what is honoured
//!
//! Everything `raba.conf`(5) documents is parsed and validated. Not all of it is
//! *honoured* — there is no progress indicator yet, and no `Handoff.Mode=clear`.
//! Those keys are in [`NOT_HONOURED`], and a key from that list that appears in
//! your file is reported by `--check`. Accepting a key and quietly ignoring it is
//! how a configuration file stops meaning anything.

//! # Where things are
//!
//! The file this used to be was eight sections long and three of them were
//! different programs. They are three modules now, and the split is the one the
//! section banners already described.
//!
//! | | |
//! |---|---|
//! | `values` | what a setting can hold, parsed and printed |
//! | `parse` | a file's text onto a [`Config`], and where a key is set |
//! | `cmdline` | `raba.*` from the bootloader |
//! | `resolve` | a `Theme=` setting to the files it could mean |
//! | `start` | the one part that opens a file |
//! | `report` | what `raba --check` prints |
//! | `freeze` | what an initramfs hook writes into an image |
//!
//! Every one of them is private, and everything they export is re-exported
//! here: `config::Theme` and `config::start` are the paths they have always
//! been, and which module a name lives in is this module's business rather than
//! its callers'.
//!
//! This module holds what all of them share: the paths, the limits, the section
//! structs and [`Config`] itself.

mod cmdline;
mod freeze;
mod parse;
mod report;
mod resolve;
mod start;
mod values;

pub use self::cmdline::{cmdline, Cmdline};
pub use self::parse::{apply, placement, Placement, Problem};
pub use self::resolve::{candidates, first_existing, identity, outro_candidates};
pub use self::start::{start, Places, Startup};
pub use self::values::{parse_tty, seconds, Level, Mode, Position, Source, Style, Theme, Tty};

use std::path::PathBuf;
use std::time::Duration;

/// The distribution's defaults. Belongs to the package; replaced on upgrade.
pub const DEFAULTS: &str = "/usr/share/raba/raba.defaults";
/// The user's overrides. Never touched by a package manager.
pub const CONFIG: &str = "/etc/raba/raba.conf";
/// Where a bare `Theme=name` is looked up.
pub const THEMES: &str = "/usr/share/raba/themes";
/// Read only to resolve `Theme=auto`. See [`identity`].
pub const OS_RELEASE: &str = "/etc/os-release";
/// The kernel command line.
pub const CMDLINE: &str = "/proc/cmdline";

/// Past this, it is not a configuration file. Checked before reading, so a
/// planted four-gigabyte `raba.conf` costs a `stat` rather than four gigabytes.
pub const LIMIT: u64 = 64 * 1024;

/// The sections `raba.conf`(5) defines. A header that is not one of these is
/// skipped whole, so a file written for a later version loses the section it
/// added and keeps everything else.
const SECTIONS: [&str; 5] = ["Boot", "Outro", "Progress", "Handoff", "Log"];

/// Keys this version parses, validates, and then does nothing with, because the
/// feature behind them does not exist yet.
///
/// Listed here rather than left implicit so that `--check` can tell you, and so
/// that whoever implements one of these features has a list to delete from.
pub const NOT_HONOURED: [&str; 12] = [
    "Boot.FrameRateOverride",
    "Outro.FinishFrame",
    "Progress.Enable",
    "Progress.Style",
    "Progress.Source",
    "Progress.Position",
    "Progress.Width",
    "Progress.Color",
    "Progress.BackgroundColor",
    "Handoff.Mode",
    "Handoff.RestoreTty",
    "Log.Level",
];

/// `[Boot]`.
#[derive(Debug, Clone, PartialEq)]
pub struct Boot {
    pub theme: Theme,
    pub tty: Tty,
    pub show_delay: Duration,
    /// `None` is `Timeout=0`: disabled, and not recommended.
    pub timeout: Option<Duration>,
    /// `None` is `FrameRateOverride=0`: use the theme's own rate.
    pub frame_rate: Option<f64>,
}

/// `[Outro]`.
#[derive(Debug, Clone, PartialEq)]
pub struct Outro {
    pub enable: bool,
    pub theme: Theme,
    pub max_duration: Duration,
    pub finish_frame: bool,
}

/// `[Progress]`.
#[derive(Debug, Clone, PartialEq)]
pub struct Progress {
    pub enable: bool,
    pub style: Style,
    pub source: Source,
    pub position: Position,
    /// `0` matches the animation.
    pub width: u16,
    pub color: u8,
    pub background: u8,
}

/// `[Handoff]`.
#[derive(Debug, Clone, PartialEq)]
pub struct Handoff {
    pub mode: Mode,
    pub restore_tty: bool,
}

/// `[Log]`.
#[derive(Debug, Clone, PartialEq)]
pub struct Log {
    pub level: Level,
    pub file: PathBuf,
}

/// Everything `raba.conf`(5) defines, with the defaults it documents.
#[derive(Debug, Clone)]
pub struct Config {
    pub boot: Boot,
    pub outro: Outro,
    pub progress: Progress,
    pub handoff: Handoff,
    pub log: Log,
    /// Canonical `Section.Key` names that a file actually set, in the order they
    /// were first seen. What makes it possible to say "you set this and it does
    /// nothing" rather than "this does nothing", which nobody needs to be told.
    seen: Vec<&'static str>,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            boot: Boot {
                theme: Theme::Auto,
                tty: Tty::Auto,
                show_delay: Duration::ZERO,
                timeout: Some(Duration::from_secs(30)),
                frame_rate: None,
            },
            outro: Outro {
                enable: true,
                theme: Theme::Auto,
                max_duration: Duration::from_millis(1500),
                finish_frame: true,
            },
            progress: Progress {
                enable: false,
                style: Style::Pulse,
                source: Source::Ctl,
                position: Position::Below,
                width: 40,
                color: 7,
                background: 8,
            },
            handoff: Handoff { mode: Mode::Retain, restore_tty: true },
            log: Log { level: Level::Warn, file: PathBuf::from("/run/raba.log") },
            seen: Vec::new(),
        }
    }
}

impl Config {
    /// Keys this file set that this version does not act on.
    #[must_use]
    pub fn unhonoured(&self) -> Vec<&'static str> {
        self.seen.iter().copied().filter(|key| NOT_HONOURED.contains(key)).collect()
    }

    /// Was this key set by a file, as opposed to defaulted?
    #[must_use]
    pub fn was_set(&self, key: &str) -> bool {
        self.seen.contains(&key)
    }
}
