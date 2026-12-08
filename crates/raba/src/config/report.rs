//! What `raba --check` prints, and what `raba.debug=1` writes into the log.
//!
//! One program among the several that share [`Config`](super::Config): this one
//! exists for a person at a keyboard. One function behind both callers, so that
//! the thing printed on a screen and the thing written into a log at boot
//! cannot drift apart.

use super::values::{decimal, thousandths};
use super::{Startup, Tty};
use std::time::Duration;

impl Startup {
    /// Is there anything to tell the user about?
    ///
    /// The question `--check` exits on. A theme that resolved to nothing counts:
    /// it is the one failure that leaves a working boot and no splash at all,
    /// which is precisely what somebody running `--check` is asking about.
    #[must_use]
    pub fn ok(&self) -> bool {
        self.problems.is_empty() && !self.settings.theme.as_os_str().is_empty()
    }

    /// What was read, what it resolved to, and what was wrong with it.
    ///
    /// One function behind both `--check` and `raba.debug=1`, so that the thing
    /// printed on a screen and the thing written into a log at boot cannot drift
    /// apart.
    #[must_use]
    pub fn report(&self) -> String {
        let mut out = String::new();
        let push = |out: &mut String, line: &str| {
            out.push_str(line);
            out.push('\n');
        };

        push(&mut out, &format!("raba {} configuration", env!("CARGO_PKG_VERSION")));
        push(&mut out, "");

        push(&mut out, "files:");
        if self.files.is_empty() {
            push(&mut out, "  none; every setting is a compiled-in default");
        }
        for file in &self.files {
            push(&mut out, &format!("  {}", file.display()));
        }

        push(&mut out, "boot:");
        push(&mut out, &format!("  Theme         {}", self.config.boot.theme));
        // No arm for "nothing was looked for": `candidates` cannot return an
        // empty list. `Path` and `Named` are one entry each and `Auto` always
        // ends with `generic`, so a theme that resolved to nothing always has a
        // list to show. There used to be an arm for it, and it was a line of
        // output no run could produce.
        if self.settings.theme.as_os_str().is_empty() {
            push(&mut out, "  resolved      nothing; looked for");
            for path in &self.tried {
                push(&mut out, &format!("                {}", path.display()));
            }
        } else {
            push(&mut out, &format!("  resolved      {}", self.settings.theme.display()));
        }
        // From `settings`, not from `config`: `--check` is documented as
        // reporting *what would happen*, and the command line has the last word
        // over every file. Reading the configuration layer here meant
        // `raba --check --tty 7` printed "auto" and the daemon then took tty7.
        // With no override on the command line the two are the same value, so
        // the ordinary report is unchanged.
        push(
            &mut out,
            &format!(
                "  Tty           {}",
                terminal(self.settings.tty.map_or(Tty::Auto, Tty::Fixed))
            ),
        );
        push(&mut out, &format!("  ShowDelay     {}", length(self.settings.show_delay)));
        push(
            &mut out,
            &format!(
                "  Timeout       {}",
                self.settings.timeout.map_or("0 (disabled, not recommended)".to_owned(), length)
            ),
        );

        push(&mut out, "outro:");
        if !self.config.outro.enable {
            push(&mut out, "  Enable        false");
        } else {
            push(&mut out, &format!("  Theme         {}", self.config.outro.theme));
            match &self.settings.outro {
                Some(path) => push(&mut out, &format!("  resolved      {}", path.display())),
                None => push(&mut out, "  resolved      nothing; no outro will play"),
            }
            // From `settings`, like the three above and for the same reason:
            // this read `config` until a test asked what
            // `raba --check --max-duration 2.5` printed. The answer was the
            // file's 1.5s, over a daemon that would have used 2.5s.
            push(&mut out, &format!("  MaxDuration   {}", length(self.settings.max_duration)));
        }

        let unhonoured = self.config.unhonoured();
        if !unhonoured.is_empty() {
            push(&mut out, "set, and not honoured by this version:");
            for key in unhonoured {
                push(&mut out, &format!("  {key}"));
            }
        }

        if !self.enabled {
            push(&mut out, "raba.enable=0 on the kernel command line: nothing will be drawn");
        }

        if self.problems.is_empty() {
            push(&mut out, "problems: none");
        } else {
            push(&mut out, "problems:");
            for problem in &self.problems {
                push(&mut out, &format!("  {problem}"));
            }
        }
        out
    }
}

fn terminal(tty: Tty) -> String {
    match tty {
        Tty::Auto => "auto (the highest free terminal)".to_owned(),
        Tty::Fixed(number) => format!("/dev/tty{number}"),
    }
}

/// A duration, spelled for a person, without pulling the float formatter into a
/// boot binary.
///
/// `{}` on an `f64` links Grisu *and* Dragon4 and their power-of-ten tables:
/// fifteen kilobytes, measured, which is more than this entire module and three
/// percent of the binary size gate. All it would buy is the way a number is
/// printed in a report nobody sees on most boots. Integers and a decimal point.
fn length(duration: Duration) -> String {
    format!("{}s", decimal(thousandths(duration)))
}
