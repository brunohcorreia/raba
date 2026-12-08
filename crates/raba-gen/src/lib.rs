//! Theme generation: art in, `.raba` out.
//!
//! Build-time only. This never enters an initramfs, so it may depend on whatever is
//! convenient and may be as strict and as talkative as it likes — every error here is
//! one the boot path will never have to survive. See `docs/maintenance.md`.

// This crate never needs unsafe: it is pure data transformation (raba-core),
// a thin wrapper over std (raba-term), or a build-time tool (raba-gen). Stated
// here rather than inherited, because a promise is worth more where it is kept.
#![forbid(unsafe_code)]

pub mod ansi;
pub mod art;
pub mod build;
pub mod compose;
pub mod cp437;
pub mod dur;
pub mod durwrite;
pub mod generate;
pub mod import;
pub mod layout;
pub mod logos;
pub mod palette;
pub mod quantise;
pub mod recipe;
pub mod text;
