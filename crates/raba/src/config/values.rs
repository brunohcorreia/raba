//! How every value in `raba.conf`(5) is spelled, in both directions.
//!
//! The types a setting can hold, the parser for each one, and — for the two
//! that are written back out — the printer. Parsing and printing live together
//! on purpose: [`Startup::freeze`](super::Startup::freeze) writes a file that
//! this module's parsers have to read back at boot, and a printer that drifted
//! from its parser would produce an image whose configuration does not load.
//!
//! Nothing here touches a filesystem and nothing here knows what a section is.

use std::path::PathBuf;
use std::time::Duration;

/// `Theme=`, in both sections.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Theme {
    /// Resolved from `os-release`(5) — normally at initramfs build time, and
    /// here only when the root filesystem happens to be available.
    Auto,
    /// A bare name, looked up under [`THEMES`](super::THEMES).
    Named(String),
    /// An absolute path, used as given.
    Path(PathBuf),
}

impl Theme {
    /// # Errors
    ///
    /// A name that could escape the theme directory, or an empty value. A name
    /// is pasted onto a directory and opened as root, so it gets the same
    /// treatment as any other untrusted path component even though the file it
    /// comes from is root-owned: `Theme=../../etc/shadow` should be a complaint
    /// and not a read.
    pub fn parse(value: &str) -> Result<Theme, String> {
        if value == "auto" {
            return Ok(Theme::Auto);
        }
        if value.starts_with('/') {
            return Ok(Theme::Path(PathBuf::from(value)));
        }
        let shaped = !value.is_empty()
            && value.len() <= 64
            && !value.starts_with('.')
            && value.chars().all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.'));
        if shaped {
            Ok(Theme::Named(value.to_owned()))
        } else {
            Err(format!("{value:?} is not a theme name, a path, or auto"))
        }
    }
}

impl std::fmt::Display for Theme {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Auto => write!(f, "auto"),
            Self::Named(name) => write!(f, "{name}"),
            Self::Path(path) => write!(f, "{}", path.display()),
        }
    }
}

/// `Boot.Tty`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tty {
    /// The highest terminal the kernel reports as unallocated. The default.
    ///
    /// Highest rather than lowest because nothing reserves a terminal: the
    /// choice avoids the range `getty` tables and greeters name, instead of
    /// claiming one against them. See `docs/alpine.md`.
    Auto,
    /// `/dev/tty<n>`, whatever is on it.
    Fixed(u16),
}

/// A word with a fixed set of spellings: `Progress.Style` and its neighbours.
macro_rules! word {
    ($name:ident, $want:literal, $($variant:ident => $spelling:literal),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum $name { $($variant),+ }

        impl $name {
            pub(super) fn parse(value: &str) -> Result<$name, String> {
                match value {
                    $($spelling => Ok($name::$variant),)+
                    other => Err(format!("{other:?} is not {}", $want)),
                }
            }

            /// As it is spelled in the file.
            #[must_use]
            pub const fn name(self) -> &'static str {
                match self { $($name::$variant => $spelling),+ }
            }
        }

        impl std::fmt::Display for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "{}", self.name())
            }
        }
    };
}

word!(Style, "pulse, bar or percent", Pulse => "pulse", Bar => "bar", Percent => "percent");
word!(Source, "ctl, time or none", Ctl => "ctl", Time => "time", None => "none");
word!(Position, "above or below", Above => "above", Below => "below");
word!(Mode, "retain or clear", Retain => "retain", Clear => "clear");
word!(
    Level,
    "error, warn, info or debug",
    Error => "error",
    Warn => "warn",
    Info => "info",
    Debug => "debug",
);

/// `true`, and every other way people write it.
///
/// Generous on input because a configuration file is written by a person and
/// `Enable=yes` meaning nothing would be a worse outcome than accepting it.
pub(super) fn boolean(value: &str) -> Result<bool, String> {
    match value.to_ascii_lowercase().as_str() {
        "true" | "yes" | "on" | "1" => Ok(true),
        "false" | "no" | "off" | "0" => Ok(false),
        other => Err(format!("{other:?} is not true or false")),
    }
}

/// Seconds, as `raba.conf`(5) spells them: a number, possibly fractional.
///
/// `Duration::from_secs_f64` panics on a negative or a NaN, and this is a number
/// out of a file. The fallible spelling, and the complaint goes to the user.
///
/// # Errors
///
/// Anything that is not a non-negative, finite count of seconds.
pub fn seconds(value: &str) -> Result<Duration, String> {
    let parsed: f64 = value.parse().map_err(|_| format!("{value:?} is not a number"))?;
    Duration::try_from_secs_f64(parsed).map_err(|_| format!("{value:?} is not a length of time"))
}

pub(super) fn whole<T: std::str::FromStr>(value: &str, want: &str) -> Result<T, String> {
    value.parse().map_err(|_| format!("{value:?} is not {want}"))
}

/// `Boot.Tty`, and `--tty`, and `raba.tty=`. One spelling for all three.
///
/// # Errors
///
/// A number the kernel cannot have a terminal for, or a word that is not `auto`.
pub fn parse_tty(value: &str) -> Result<Tty, String> {
    if value == "auto" {
        return Ok(Tty::Auto);
    }
    let number: u16 = whole(value, "a terminal number")?;
    if number == 0 || number > crate::state::MAX_TERMINAL {
        return Err(format!("tty{number} is outside 1..={}", crate::state::MAX_TERMINAL));
    }
    Ok(Tty::Fixed(number))
}

/// Milliseconds, saturating. A duration longer than half a billion years is not
/// a `Timeout`, and the alternative is a cast that lies.
pub(super) fn thousandths(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

/// Thousandths as a decimal, without a trailing `.000` and without a float.
///
/// `1500` is `1.5`, `30000` is `30`. Shared by the report, where it is read by a
/// person, and by [`Startup::freeze`], where it has to be read back by
/// [`seconds`] — which is why the only spelling it produces is one that parses.
pub(super) fn decimal(thousandths: u64) -> String {
    let whole = thousandths / 1000;
    let fraction = thousandths % 1000;
    if fraction == 0 {
        return format!("{whole}");
    }
    let digits = format!("{fraction:03}");
    format!("{whole}.{}", digits.trim_end_matches('0'))
}
