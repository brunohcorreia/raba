//! `raba.*` on the kernel command line: the layer above both files.
//!
//! It sits above them because it is the layer reachable from a bootloader on a
//! machine that will not boot, and a kill switch a file could override would
//! not be one. See the module documentation in [`super`].

use super::values::{boolean, parse_tty, Tty};

/// What the bootloader had to say. Every field is `None` when it said nothing.
#[derive(Debug, Default, Clone)]
pub struct Cmdline {
    /// `raba.enable=0` — the kill switch, and the reason this layer sits above
    /// both files.
    pub enable: Option<bool>,
    /// `raba.debug=1` — report and draw nothing.
    pub debug: Option<bool>,
    /// `raba.tty=n`.
    pub tty: Option<u16>,
    pub problems: Vec<String>,
}

/// Read `raba.*` out of a kernel command line.
///
/// Everything that is not ours is ignored, and a `raba.` parameter that is *not*
/// one of ours is a complaint: somebody who typed `raba.enabled=0` at a
/// bootloader prompt on a machine that will not boot is owed the news that it
/// did nothing.
#[must_use]
pub fn cmdline(text: &str) -> Cmdline {
    let mut found = Cmdline::default();
    for word in text.split_ascii_whitespace() {
        let Some(parameter) = word.strip_prefix("raba.") else {
            continue;
        };
        let Some((key, value)) = parameter.split_once('=') else {
            found.problems.push(format!("raba.{parameter} needs a value"));
            continue;
        };
        // The kernel lets a value be quoted; what reaches us is the quotes.
        let value = value.trim_matches('"');
        match key {
            "enable" => match boolean(value) {
                Ok(yes) => found.enable = Some(yes),
                Err(why) => found.problems.push(format!("raba.enable: {why}")),
            },
            "debug" => match boolean(value) {
                Ok(yes) => found.debug = Some(yes),
                Err(why) => found.problems.push(format!("raba.debug: {why}")),
            },
            "tty" => match parse_tty(value) {
                Ok(Tty::Fixed(number)) => found.tty = Some(number),
                Ok(Tty::Auto) => found.tty = None,
                Err(why) => found.problems.push(format!("raba.tty: {why}")),
            },
            other => found.problems.push(format!("raba.{other} is not a parameter raba knows")),
        }
    }
    found
}
