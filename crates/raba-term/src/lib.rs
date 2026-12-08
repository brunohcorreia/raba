//! Terminal surfaces and playback: the impure half of the renderer.
//!
//! `raba-core` is pure by rule — no I/O, no syscalls — so the code that owns a
//! real terminal cannot live there. Both binaries need it: `raba` to play a
//! splash, `raba-gen` to show an author what they just built. Keeping one copy
//! here rather than one in each is what stops the two previews drifting apart,
//! and the frame-timing and cursor-parking logic is exactly the kind that drifts
//! silently.
//!
//! `raba` links this crate, so anything added here ends up in an initramfs. Its
//! one dependency is `rustix`, the same one the boot binary already spends, and
//! the budget for a second is zero. See `docs/maintenance.md`.

// This crate never needs unsafe: it is pure data transformation (raba-core),
// a thin wrapper over std (raba-term), or a build-time tool (raba-gen). Stated
// here rather than inherited, because a promise is worth more where it is kept.
#![forbid(unsafe_code)]

pub mod play;
pub mod surface;

pub use play::{clear, palette, play, reset_palette, Player, DEFAULT_DELAY_MS};
pub use surface::{detect_size, StdoutSurface};
