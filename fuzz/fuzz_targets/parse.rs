//! Fuzz the `.raba` decoder.
//!
//! The highest-value fuzz target in the project: this code parses a file as root,
//! early in boot, with no supervision, and the worst outcome is a machine that will
//! not start. See `docs/security.md`.
//!
//! The target asserts more than "does not panic". It checks the guarantee the
//! renderer depends on — that anything which decodes successfully is internally
//! consistent — because a parser that accepts a bad file quietly is worse than one
//! that crashes loudly.

#![no_main]

use libfuzzer_sys::fuzz_target;
use raba_core::{decode, encode};

fuzz_target!(|data: &[u8]| {
    let Ok(movie) = decode(data) else { return };

    // Every op addresses a cell inside the canvas. The renderer indexes with these
    // without checking again, so this must hold for every accepted input.
    let cells = movie.cell_count();
    let max_colour = movie.palette.max_index();
    for op in &movie.ops {
        assert!(op.cell < cells, "decoded movie addresses cell {} of {cells}", op.cell);
        // The renderer trusts this too: it maps an index straight to an SGR
        // parameter without asking whether the palette has that colour.
        assert!(
            op.fg <= max_colour && op.bg <= max_colour,
            "decoded movie uses colour outside its palette: fg {} bg {}, max {max_colour}",
            op.fg,
            op.bg
        );
    }

    // Every frame's op range is inside the op array.
    for frame in &movie.frames {
        assert_eq!(
            movie.frame_ops(frame).len(),
            frame.op_count as usize,
            "frame op range escaped the op array"
        );
    }

    // Version 2's own guarantee: a frame's ops ascend and do not overlap. This is
    // what bounds a frame to one canvas's worth of memory, so a decoder that let a
    // file break it would have let the file ask for more than the ceiling allows.
    for (index, frame) in movie.frames.iter().enumerate() {
        let mut previous: Option<u32> = None;
        for op in movie.frame_ops(frame) {
            if let Some(last) = previous {
                assert!(op.cell > last, "frame {index} ops are not ascending: {last} then {}", op.cell);
            }
            previous = Some(op.cell);
        }
        assert!(
            movie.frame_ops(frame).len() <= cells as usize,
            "frame {index} has more ops than the canvas has cells"
        );
    }

    // The total the decoder is allowed to produce. Everything above bounds one
    // frame; this bounds the movie, and it is the only thing that does now that a
    // dense body is two bytes a cell and becomes twelve bytes of Op.
    assert!(
        movie.ops.len() <= raba_core::format::limits::MAX_OPS as usize,
        "decoded {} ops, over the ceiling",
        movie.ops.len()
    );

    // Re-encoding a decoded movie must produce something that decodes to the same
    // movie. This catches a decoder that is permissive in a way the encoder is not.
    let reencoded = encode(&movie);
    match decode(&reencoded) {
        Ok(again) => assert_eq!(again, movie, "round trip changed the movie"),
        Err(e) => panic!("re-encoded movie failed to decode: {e}"),
    }
});
