//! From a `Theme=` setting to the list of files it could mean.
//!
//! Pure, and returning the whole list rather than the first hit: "no theme" is
//! the commonest way for a splash to do nothing, and the list of what was
//! looked for is the answer to why.

use super::values::Theme;
use std::path::{Path, PathBuf};

/// The distribution's own names, most specific first, from `os-release`(5).
///
/// `ID` then every word of `ID_LIKE`. The point of `ID_LIKE` is exactly this
/// case: a derivative with no art of its own gets its parent's.
#[must_use]
pub fn identity(text: &str) -> Vec<String> {
    let mut names = Vec::new();
    let mut like = Vec::new();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let value = value.trim().trim_matches('"').trim_matches('\'');
        match key.trim() {
            "ID" => names.push(value.to_owned()),
            "ID_LIKE" => {
                like.extend(value.split_ascii_whitespace().map(ToOwned::to_owned));
            }
            _ => {}
        }
    }
    names.extend(like);
    names.retain(|name| Theme::parse(name).is_ok() && name != "auto");
    names
}

/// Every file a theme setting could mean, in the order to try them.
///
/// Pure, and returning the whole list rather than the first hit, so that a
/// theme that resolves to nothing can say what it looked for. "No theme" is the
/// commonest way for a splash to do nothing, and the list is the answer to why.
#[must_use]
pub fn candidates(theme: &Theme, themes: &Path, identity: &[String]) -> Vec<PathBuf> {
    match theme {
        Theme::Path(path) => vec![path.clone()],
        Theme::Named(name) => vec![themes.join(format!("{name}.raba"))],
        Theme::Auto => identity
            .iter()
            .map(String::as_str)
            .chain(std::iter::once("generic"))
            .map(|name| themes.join(format!("{name}.raba")))
            .collect(),
    }
}

/// The same, for `Outro.Theme`.
///
/// `auto` means the boot theme's name with `-outro` appended — next to the boot
/// theme, wherever that turned out to be, so that a theme given as a path has
/// its outro looked for beside it rather than in the system directory.
#[must_use]
pub fn outro_candidates(theme: &Theme, themes: &Path, boot: Option<&Path>) -> Vec<PathBuf> {
    match theme {
        Theme::Auto => {
            let Some(boot) = boot else {
                return Vec::new();
            };
            let Some(stem) = boot.file_stem().and_then(|stem| stem.to_str()) else {
                return Vec::new();
            };
            let beside = boot.parent().unwrap_or(themes);
            vec![beside.join(format!("{stem}-outro.raba"))]
        }
        other => candidates(other, themes, &[]),
    }
}

/// The first candidate that is a file.
#[must_use]
pub fn first_existing(candidates: &[PathBuf]) -> Option<PathBuf> {
    candidates.iter().find(|path| path.is_file()).cloned()
}
