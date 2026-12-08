//! Property tests for the format.
//!
//! The failure table covers specific shapes of malformed input. This covers the
//! universal claims — the ones that should hold for *every* input, which is exactly
//! the kind of statement examples are bad at testing.
//!
//! `proptest` is a dev-dependency and does not ship. See `DEPENDENCIES.md`.

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation
)]

use proptest::prelude::*;
use raba_core::format::{limits, HEADER_SIZE};
use raba_core::{decode, encode, Frame, Movie, Op, Palette, Scaling};

/// Generate a well-formed movie: ops inside the canvas, frame ranges inside `ops`,
/// and — new in version 2 — ascending and non-overlapping within each frame.
///
/// That last constraint is the format's, not the generator's convenience. A frame
/// body is a list of runs, and the decoder requires them to ascend so that a
/// frame's op count is bounded by the canvas without reading the whole body first.
/// `raba-gen` has always produced ops in cell order, because it diffs two canvases;
/// version 2 made that a rule instead of a habit.
fn arb_movie() -> impl Strategy<Value = Movie> {
    (1u16..40, 1u16..20, any::<bool>(), prop::bool::ANY, 0u8..=2).prop_flat_map(
        |(columns, lines, looping, wide_palette, scaling)| {
            let cells = u32::from(columns) * u32::from(lines);
            let palette = if wide_palette { Palette::Xterm256 } else { Palette::Ansi16 };
            let scaling = Scaling::from_byte(scaling).unwrap_or_default();
            // Colours stay inside the declared palette: a 16-colour movie with
            // index 200 is not a well-formed movie, and the decoder says so.
            let top = palette.max_index();
            let ops = prop::collection::vec(
                (0..cells, any::<char>(), 0..=top, 0..=top).prop_map(|(cell, ch, fg, bg)| Op {
                    cell,
                    ch,
                    fg,
                    bg,
                }),
                0..60,
            )
            .prop_map(|mut ops| {
                // One op per cell, in order. Sorting is what makes the runs
                // ascending; the dedup is what makes them disjoint.
                ops.sort_by_key(|op| op.cell);
                ops.dedup_by_key(|op| op.cell);
                ops
            });
            ops.prop_flat_map(move |ops| {
                let op_count = ops.len() as u32;
                // Partition the ops into consecutive frames, which is the shape the
                // encoder produces and the only shape the decoder accepts.
                prop::collection::vec((any::<u16>(), 0u32..=op_count), 1..8).prop_map(move |cuts| {
                    let mut boundaries: Vec<u32> = cuts.iter().map(|&(_, c)| c).collect();
                    boundaries.sort_unstable();
                    let mut frames = Vec::new();
                    let mut start = 0u32;
                    for (index, &end) in boundaries.iter().enumerate() {
                        let end = end.max(start);
                        frames.push(Frame {
                            delay_ms: cuts[index].0,
                            op_start: start,
                            op_count: (end - start) as u16,
                        });
                        start = end;
                    }
                    if start < op_count {
                        frames.push(Frame {
                            delay_ms: 0,
                            op_start: start,
                            op_count: (op_count - start) as u16,
                        });
                    }
                    Movie {
                        columns,
                        lines,
                        palette,
                        scaling,
                        looping,
                        palette_rgb: None,
                        frames,
                        ops: ops.clone(),
                    }
                })
            })
        },
    )
}

/// Generate a movie whose first frame covers the whole canvas, which is the shape
/// that reaches the dense frame body.
///
/// The ordinary generator above never does: it makes at most sixty ops on a canvas
/// of up to eight hundred cells, so every frame it produces takes the run form.
/// Dense bodies are what the fifty-one shipped themes are mostly made of, so a
/// round-trip property that never built one would be testing half the format.
fn arb_dense_movie() -> impl Strategy<Value = Movie> {
    (1u16..12, 1u16..8, any::<bool>(), 0u8..=2).prop_flat_map(
        |(columns, lines, looping, scaling)| {
            let cells = (u32::from(columns) * u32::from(lines)) as usize;
            let scaling = Scaling::from_byte(scaling).unwrap_or_default();
            prop::collection::vec((any::<char>(), 0u8..=15, 0u8..=15), cells..=cells).prop_map(
                move |cells_vec| {
                    let ops: Vec<Op> = cells_vec
                        .iter()
                        .enumerate()
                        .map(|(index, &(ch, fg, bg))| Op { cell: index as u32, ch, fg, bg })
                        .collect();
                    let frames =
                        vec![Frame { delay_ms: 100, op_start: 0, op_count: ops.len() as u16 }];
                    Movie {
                        columns,
                        lines,
                        palette: Palette::Ansi16,
                        scaling,
                        looping,
                        palette_rgb: None,
                        frames,
                        ops,
                    }
                },
            )
        },
    )
}

proptest! {
    /// The central property of the format: encoding and decoding are inverses.
    #[test]
    fn encode_decode_round_trip(movie in arb_movie()) {
        let bytes = encode(&movie);
        let decoded = decode(&bytes).expect("an encoded movie must decode");
        prop_assert_eq!(decoded, movie);
    }

    /// The same property for the frame form the other generator never reaches.
    #[test]
    fn encode_decode_round_trip_dense(movie in arb_dense_movie()) {
        let bytes = encode(&movie);
        let decoded = decode(&bytes).expect("an encoded movie must decode");
        prop_assert_eq!(decoded, movie);
    }

    /// A movie that declares its own sixteen colours carries them through
    /// unchanged. The palette is 48 bytes with nothing to validate, so the only
    /// thing that can go wrong is the offset arithmetic around it — which is
    /// exactly what shifts when a section is added to a file format.
    #[test]
    fn encode_decode_round_trip_with_palette(
        movie in arb_movie(),
        rgb in prop::array::uniform16(prop::array::uniform3(any::<u8>())),
    ) {
        let mut movie = movie;
        movie.palette_rgb = Some(rgb);
        let bytes = encode(&movie);
        let decoded = decode(&bytes).expect("an encoded movie must decode");
        prop_assert_eq!(decoded.palette_rgb, Some(rgb));
        prop_assert_eq!(decoded, movie);
    }

    /// Encoding is deterministic. Without this, golden tests and reproducible
    /// builds are both unreliable.
    #[test]
    fn encoding_is_deterministic(movie in arb_movie()) {
        prop_assert_eq!(encode(&movie), encode(&movie));
    }

    /// The size in the header is the real size. This is the claim every downstream
    /// bound is derived from, so it had better hold for everything we produce.
    #[test]
    fn declared_size_is_always_the_real_size(movie in arb_movie()) {
        let bytes = encode(&movie);
        let declared = u32::from_le_bytes(bytes[16..20].try_into().unwrap());
        prop_assert_eq!(declared as usize, bytes.len());
        prop_assert!(declared <= limits::MAX_FILE_SIZE);
    }

    /// What the renderer relies on: a movie that decoded successfully can be
    /// indexed without further checking. Every op is inside the canvas and every
    /// frame's op range is inside the op array.
    #[test]
    fn decoded_movies_are_internally_consistent(movie in arb_movie()) {
        let decoded = decode(&encode(&movie)).expect("must decode");
        let cells = decoded.cell_count();
        for op in &decoded.ops {
            prop_assert!(op.cell < cells);
        }
        for frame in &decoded.frames {
            prop_assert_eq!(decoded.frame_ops(frame).len(), frame.op_count as usize);
        }
    }

    /// Truncation is always rejected, never partially accepted. A half-written file
    /// must not produce half an animation.
    #[test]
    fn any_truncation_is_rejected(movie in arb_movie(), cut in 0.0f64..1.0) {
        let bytes = encode(&movie);
        let len = ((bytes.len() as f64) * cut) as usize;
        prop_assume!(len < bytes.len());
        prop_assert!(decode(&bytes[..len]).is_err());
    }

    /// Arbitrary bytes never panic. The failure table proves this for mutations of
    /// a valid file; this proves it for input with no relationship to one.
    #[test]
    fn arbitrary_bytes_never_panic(bytes in prop::collection::vec(any::<u8>(), 0..512)) {
        let _ = decode(&bytes);
    }

    /// The same, for input that gets past the magic and version checks — where the
    /// interesting validation lives and where a fuzzer would spend its time.
    #[test]
    fn plausible_headers_never_panic(tail in prop::collection::vec(any::<u8>(), 0..512)) {
        let mut bytes = Vec::with_capacity(HEADER_SIZE + tail.len());
        bytes.extend_from_slice(b"RABA");
        bytes.extend_from_slice(&1u16.to_le_bytes());
        bytes.extend_from_slice(&tail);
        bytes.resize(bytes.len().max(HEADER_SIZE), 0);
        let _ = decode(&bytes);
    }
}
