//! The promise that an upgrade cannot stop an existing file from playing.
//!
//! `tests/fixtures/valid/v2-generic.raba` was written by the generator on
//! 8 Dec 2026 and is committed as bytes. Everything about it is fixed: the
//! magic, the version, the dimensions, the frame count, the op count. A change
//! to the decoder that would stop a user's theme from playing fails here, which
//! is the only way a format promise is worth anything.
//!
//! # Why there is no version 1 fixture
//!
//! There was one, and it was deleted rather than kept, which is the opposite of
//! what `docs/compatibility.md` rule 1 says to do. The rule is right and it takes
//! effect at the first announced release. Version 2 replaced version 1 outright
//! before RABA was published anywhere, so no `.raba` written by version 1 exists
//! outside this repository's own history — and keeping a decoder for a format
//! nobody has would be carrying two parsers on the boot path forever to protect
//! files that do not exist.
//!
//! A version 1 file is still *refused by name* rather than misread; the failure
//! table checks that. The difference between "refused" and "misread" is the part
//! of the promise that has no release date.
//!
//! See `docs/compatibility.md` for the rules this checks one instance of.

#![allow(
    clippy::expect_used,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects
)]

use raba_core::decode;

/// The bytes, not a path: a test that reads a file somebody could regenerate is
/// a test that passes because the file moved with the code.
const FIXTURE: &[u8] = include_bytes!("../../../tests/fixtures/valid/v2-generic.raba");

#[test]
fn a_file_written_for_version_2_still_decodes() {
    let movie = decode(FIXTURE).expect("a committed fixture this build can no longer read");

    assert_eq!(
        &FIXTURE[0..4],
        b"RABA",
        "the magic is part of the format, not an implementation detail"
    );
    assert_eq!(FIXTURE[4], 2, "this fixture is version 2 and stays version 2");

    assert_eq!(movie.columns, 20);
    assert_eq!(movie.lines, 7);
    assert_eq!(movie.frames.len(), 4);
    assert_eq!(movie.ops.len(), 143);
    assert!(movie.looping);
}

#[test]
fn every_frame_of_it_still_plays() {
    let movie = decode(FIXTURE).expect("a committed fixture this build can no longer read");

    // Not just "it parsed": each frame's ops have to still be addressable, which
    // is what a player does with them and what a format change would break.
    let cells = usize::from(movie.columns) * usize::from(movie.lines);
    for frame in &movie.frames {
        let start = usize::try_from(frame.op_start).expect("op_start fits");
        let count = usize::from(frame.op_count);
        let ops = movie.ops.get(start..start + count).expect("a frame's ops are in range");
        for op in ops {
            assert!(
                usize::try_from(op.cell).expect("a cell index fits") < cells,
                "an op points outside the canvas"
            );
        }
        assert!(frame.delay_ms > 0, "a frame with no delay never ends");
    }
}

#[test]
fn a_version_this_build_does_not_know_is_refused_and_not_guessed_at() {
    // The other half of the promise: a file from a *newer* RABA must be turned
    // down cleanly rather than half-read. The boot that meets one carries on
    // without a splash, which is the whole exit-0 posture.
    let mut future = FIXTURE.to_vec();
    future[4] = 3;
    let error = decode(&future).expect_err("a version 3 file was accepted by a version 2 reader");
    assert!(format!("{error}").contains("version"), "{error}");
}
