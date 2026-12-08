//! The failure table.
//!
//! This is the project's central promise expressed as code: **no input makes the
//! decoder panic, hang, or allocate without bound.** `raba` runs as root, early in
//! boot, parsing a file nobody has supervised, and the worst thing it could do is
//! prevent a machine from starting.
//!
//! Every case here is a shape of malformed input and the specific error it must
//! produce. A new error variant without a row here is an untested claim.
//!
//! Reviewed more carefully than anything else in the project. See
//! `docs/development.md`.

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation
)]

use raba_core::format::{
    crc32, limits, DENSE_SIZE, FLAG_PALETTE, FRAME_SIZE, GLYPH_SIZE, HEADER_SIZE, PAIR_SIZE,
    PALETTE_SIZE, RUN_SIZE,
};
use raba_core::{decode, encode, DecodeError, Frame, Movie, Op, Palette, Scaling};

/// A small, valid movie: 4x2 canvas, two frames, three ops.
fn valid_movie() -> Movie {
    Movie {
        columns: 4,
        lines: 2,
        palette: Palette::Ansi16,
        scaling: Scaling::Auto,
        looping: true,
        palette_rgb: None,
        frames: vec![
            Frame { delay_ms: 100, op_start: 0, op_count: 2 },
            Frame { delay_ms: 0, op_start: 2, op_count: 1 },
        ],
        ops: vec![
            Op { cell: 0, ch: 'o', fg: 7, bg: 0 },
            Op { cell: 5, ch: '+', fg: 2, bg: 0 },
            Op { cell: 7, ch: '*', fg: 4, bg: 0 },
        ],
    }
}

fn valid_bytes() -> Vec<u8> {
    encode(&valid_movie())
}

/// Rewrite the CRC so a mutation is judged on its own merits rather than tripping
/// the checksum first. Without this, every corruption test would just assert
/// `CrcMismatch` and prove nothing about the validation below it.
fn refresh_crc(bytes: &mut [u8]) {
    let crc = crc32(&bytes[HEADER_SIZE..]);
    bytes[28..32].copy_from_slice(&crc.to_le_bytes());
}

fn put_u16(bytes: &mut [u8], offset: usize, value: u16) {
    bytes[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn put_u32(bytes: &mut [u8], offset: usize, value: u32) {
    bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

/// Where each section of a version 2 file begins, read out of its own header.
///
/// Computed rather than hardcoded because the sections are variable-length, and a
/// test that hardcoded them would start asserting about the wrong bytes the first
/// time `valid_movie` gained a character.
struct Layout {
    glyphs: usize,
    pairs: usize,
    frames: usize,
    bodies: usize,
}

fn layout(bytes: &[u8]) -> Layout {
    let flags = u16::from_le_bytes([bytes[6], bytes[7]]);
    let frame_count = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
    let glyph_count = u16::from_le_bytes([bytes[22], bytes[23]]) as usize;
    let pair_count = u16::from_le_bytes([bytes[24], bytes[25]]) as usize;
    let glyphs = HEADER_SIZE;
    let pairs = glyphs + glyph_count * GLYPH_SIZE;
    let palette = pairs + pair_count * PAIR_SIZE;
    let frames = palette + if flags & FLAG_PALETTE != 0 { PALETTE_SIZE } else { 0 };
    Layout { glyphs, pairs, frames, bodies: frames + frame_count * FRAME_SIZE }
}

// ---------------------------------------------------------------------------
// The baseline: the valid case must actually be valid, or every test below is
// vacuous.
// ---------------------------------------------------------------------------

#[test]
fn the_valid_case_decodes() {
    let movie = decode(&valid_bytes()).expect("the fixture must be valid");
    assert_eq!(movie, valid_movie());
}

// ---------------------------------------------------------------------------
// Truncation and size claims
// ---------------------------------------------------------------------------

#[test]
fn empty_input() {
    assert_eq!(decode(&[]), Err(DecodeError::TooShort { got: 0 }));
}

#[test]
fn shorter_than_the_header() {
    for len in 0..HEADER_SIZE {
        let bytes = valid_bytes();
        assert_eq!(
            decode(&bytes[..len]),
            Err(DecodeError::TooShort { got: len }),
            "length {len} must be rejected as too short"
        );
    }
}

#[test]
fn truncated_at_every_length() {
    // The decoder must reject every truncation, not merely survive it. This is the
    // case a fuzzer finds first and the one a half-written file produces in real
    // life — an interrupted package install, a full disk.
    let bytes = valid_bytes();
    for len in HEADER_SIZE..bytes.len() {
        let result = decode(&bytes[..len]);
        assert!(result.is_err(), "truncation to {len} bytes must be rejected");
    }
}

#[test]
fn declared_size_disagrees_with_reality() {
    let mut bytes = valid_bytes();
    let actual = bytes.len();
    put_u32(&mut bytes, 16, actual as u32 + 1);
    assert_eq!(
        decode(&bytes),
        Err(DecodeError::SizeMismatch { declared: actual as u32 + 1, actual })
    );
}

#[test]
fn trailing_bytes_are_rejected() {
    // Appending data without updating the header is a size mismatch, not something
    // to ignore. Silently accepting a suffix is how parsers grow smuggling bugs.
    let mut bytes = valid_bytes();
    let declared = bytes.len() as u32;
    bytes.extend_from_slice(b"extra");
    assert_eq!(
        decode(&bytes),
        Err(DecodeError::SizeMismatch { declared, actual: declared as usize + 5 })
    );
}

#[test]
fn absurd_declared_size_is_rejected_before_anything_else() {
    // The gzip-bomb case, in the shape this format allows it to take. The header
    // claims an enormous file; the check must fire on the claim itself, with no
    // allocation, rather than after reading or reserving anything.
    let mut bytes = valid_bytes();
    put_u32(&mut bytes, 16, u32::MAX);
    assert_eq!(decode(&bytes), Err(DecodeError::FileTooLarge { declared: u32::MAX }));

    put_u32(&mut bytes, 16, limits::MAX_FILE_SIZE + 1);
    assert_eq!(
        decode(&bytes),
        Err(DecodeError::FileTooLarge { declared: limits::MAX_FILE_SIZE + 1 })
    );
}

// ---------------------------------------------------------------------------
// Identity
// ---------------------------------------------------------------------------

#[test]
fn wrong_magic() {
    let mut bytes = valid_bytes();
    bytes[0..4].copy_from_slice(b"RAB\0");
    assert_eq!(decode(&bytes), Err(DecodeError::BadMagic { got: *b"RAB\0" }));
}

#[test]
fn a_gzip_file_is_not_mistaken_for_ours() {
    // `.dur` is gzipped JSON. Someone will point RABA at one.
    let gzip = [
        0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0,
    ];
    assert_eq!(decode(&gzip), Err(DecodeError::BadMagic { got: [0x1f, 0x8b, 0x08, 0x00] }));
}

#[test]
fn unsupported_version() {
    // 1 included deliberately: version 1 files exist on the author's machine and
    // must be refused by name rather than misread, even though no release ever
    // carried them. See docs/compatibility.md.
    for version in [0u16, 1, 3, 99, u16::MAX] {
        let mut bytes = valid_bytes();
        put_u16(&mut bytes, 4, version);
        assert_eq!(
            decode(&bytes),
            Err(DecodeError::UnsupportedVersion { got: version }),
            "version {version} must be refused, not guessed at"
        );
    }
}

// ---------------------------------------------------------------------------
// Canvas and counts
// ---------------------------------------------------------------------------

#[test]
fn zero_sized_canvas() {
    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 8, 0);
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::BadCanvas { columns: 0, lines: 2 }));

    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 10, 0);
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::BadCanvas { columns: 4, lines: 0 }));
}

#[test]
fn enormous_canvas() {
    // The "canvas of 10^9 x 10^9" row. Expressed here as the largest the fields can
    // hold, which is the most an attacker can ask for.
    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 8, u16::MAX);
    put_u16(&mut bytes, 10, u16::MAX);
    assert_eq!(decode(&bytes), Err(DecodeError::BadCanvas { columns: u16::MAX, lines: u16::MAX }));

    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 8, limits::MAX_COLUMNS + 1);
    assert!(matches!(decode(&bytes), Err(DecodeError::BadCanvas { .. })));
}

#[test]
fn zero_frames() {
    let mut bytes = valid_bytes();
    put_u32(&mut bytes, 12, 0);
    assert_eq!(decode(&bytes), Err(DecodeError::NoFrames));
}

#[test]
fn too_many_frames() {
    let mut bytes = valid_bytes();
    put_u32(&mut bytes, 12, limits::MAX_FRAMES + 1);
    assert_eq!(decode(&bytes), Err(DecodeError::TooManyFrames { got: limits::MAX_FRAMES + 1 }));
}

#[test]
fn counts_that_do_not_add_up() {
    // Each count is individually plausible; together they cannot describe a file of
    // this length. Catching this before allocating is the whole point of deriving
    // sizes rather than trusting them.
    let mut bytes = valid_bytes();
    put_u32(&mut bytes, 12, 3); // claim three frames in a two-frame file
    refresh_crc(&mut bytes);
    let result = decode(&bytes);
    assert!(
        matches!(
            result,
            Err(DecodeError::LayoutMismatch { .. } | DecodeError::FrameBodyOutOfRange { .. })
        ),
        "a frame count the file cannot hold must be rejected, got {result:?}"
    );
}

#[test]
fn a_file_that_is_all_header_and_no_sections() {
    // The other half of the layout check: counts that are individually plausible
    // and jointly larger than the file. Caught before a byte is read for meaning.
    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 22, limits::MAX_TABLE); // 256 glyphs in a 3-glyph file
    refresh_crc(&mut bytes);
    let result = decode(&bytes);
    assert!(
        matches!(result, Err(DecodeError::LayoutMismatch { .. })),
        "expected LayoutMismatch, got {result:?}"
    );
}

#[test]
fn a_run_count_that_overflows_is_caught_arithmetically() {
    // u32::MAX runs times 8 bytes overflows a 32-bit size. Every length is computed
    // in u64 precisely so this is a clean rejection rather than a wrap.
    let mut bytes = valid_bytes();
    let at = layout(&bytes).frames;
    put_u32(&mut bytes, at + 4, u32::MAX);
    refresh_crc(&mut bytes);
    let result = decode(&bytes);
    assert!(
        matches!(result, Err(DecodeError::FrameBodyOutOfRange { frame: 0 })),
        "expected FrameBodyOutOfRange, got {result:?}"
    );
}

#[test]
fn a_table_size_outside_what_one_byte_can_index() {
    // The glyph and colour pair tables are indexed by a single byte, so 0 entries
    // is a movie that cannot be drawn and 257 is one that cannot be addressed.
    for (offset, what) in [(22usize, "glyph"), (24, "colour pair")] {
        for got in [0u16, limits::MAX_TABLE + 1, u16::MAX] {
            let mut bytes = valid_bytes();
            put_u16(&mut bytes, offset, got);
            refresh_crc(&mut bytes);
            assert_eq!(
                decode(&bytes),
                Err(DecodeError::BadTable { what, got }),
                "{what} table of {got} must be rejected"
            );
        }
    }
}

#[test]
fn a_glyph_table_that_is_not_ascending() {
    // Required so a file has one encoding rather than many, and so a duplicate
    // entry cannot hide a character from the glyph audit by pointing two indices
    // at it.
    let mut bytes = valid_bytes();
    let at = layout(&bytes).glyphs;
    let first = u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
    put_u32(&mut bytes, at + GLYPH_SIZE, first); // a duplicate of entry 0
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::GlyphTableUnordered { index: 1 }));
}

#[test]
fn a_frame_kind_this_build_does_not_know() {
    let mut bytes = valid_bytes();
    let at = layout(&bytes).frames;
    bytes[at + 2] = 7;
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::BadFrameKind { frame: 0, got: 7 }));
}

#[test]
fn a_dense_frame_that_is_not_the_whole_canvas() {
    // A dense body carries no cell indices: the cells are its order. A count that
    // is not the canvas has no reading at all, so it is refused rather than
    // treated as a prefix.
    let mut bytes = valid_bytes();
    let at = layout(&bytes).frames;
    bytes[at + 2] = 0; // kind: dense
    refresh_crc(&mut bytes);
    let result = decode(&bytes);
    assert!(
        matches!(result, Err(DecodeError::DenseNotCanvas { frame: 0, cells: 8, .. })),
        "expected DenseNotCanvas, got {result:?}"
    );
}

#[test]
fn an_index_the_table_does_not_have() {
    for (offset, what) in [(6usize, "glyph"), (7, "colour pair")] {
        let mut bytes = valid_bytes();
        let at = layout(&bytes).bodies;
        bytes[at + offset] = 200;
        refresh_crc(&mut bytes);
        let result = decode(&bytes);
        assert!(
            matches!(result, Err(DecodeError::IndexOutOfTable { what: w, got: 200, .. }) if w == what),
            "expected IndexOutOfTable for {what}, got {result:?}"
        );
    }
}

#[test]
fn runs_that_do_not_ascend() {
    // This is not tidiness. Ascending, disjoint runs are what bound a frame to one
    // canvas's worth of ops without reading the whole body first, which is what
    // keeps the allocation bound derivable before allocating.
    let movie = Movie {
        columns: 4,
        lines: 2,
        palette: Palette::Ansi16,
        scaling: Scaling::Auto,
        looping: false,
        palette_rgb: None,
        frames: vec![Frame { delay_ms: 0, op_start: 0, op_count: 2 }],
        ops: vec![Op { cell: 4, ch: 'a', fg: 7, bg: 0 }, Op { cell: 0, ch: 'b', fg: 7, bg: 0 }],
    };
    // The encoder does not reorder its input, so a movie whose ops descend produces
    // a file the decoder refuses. That is the contract: an encoder that silently
    // repaired this would hide the bug in whatever built the movie.
    assert_eq!(decode(&encode(&movie)), Err(DecodeError::RunsUnordered { frame: 0, run: 1 }));
}

#[test]
fn a_flag_bit_this_build_does_not_know() {
    // Rejected rather than ignored, for the reason an unknown scaling mode is: the
    // bit means something to whoever set it, and guessing draws somebody's art in
    // a way they did not ask for.
    let mut bytes = valid_bytes();
    put_u16(&mut bytes, 6, 0xFFFF);
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::UnknownFlags { got: 0xFFFF }));
}

#[test]
fn unknown_palette() {
    let mut bytes = valid_bytes();
    bytes[20] = 9;
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::BadPalette { got: 9 }));
}

#[test]
fn reserved_header_bytes_must_be_zero() {
    // Byte 21 was one of these and is now `scaling`; 22 to 25 were and are now the
    // two table counts. That is the relaxation this strictness was for, twice.
    // 26 and 27 are what is left.
    for offset in 26..28 {
        let mut bytes = valid_bytes();
        bytes[offset] = 1;
        refresh_crc(&mut bytes);
        assert_eq!(
            decode(&bytes),
            Err(DecodeError::ReservedNotZero { offset }),
            "reserved byte {offset} must be rejected so it can be used later"
        );
    }
}

#[test]
fn every_scaling_mode_survives_the_round_trip() {
    for mode in [Scaling::Auto, Scaling::Resample, Scaling::Crop] {
        let mut bytes = valid_bytes();
        bytes[21] = mode.to_byte();
        refresh_crc(&mut bytes);
        assert_eq!(decode(&bytes).map(|movie| movie.scaling), Ok(mode));
    }
}

#[test]
fn an_unknown_scaling_mode_is_rejected_rather_than_assumed() {
    // A later version could add a mode. Treating one we do not know as `Auto`
    // would draw somebody's art in a way they did not ask for, silently.
    for byte in [3u8, 4, 255] {
        let mut bytes = valid_bytes();
        bytes[21] = byte;
        refresh_crc(&mut bytes);
        assert_eq!(decode(&bytes), Err(DecodeError::BadScaling { got: byte }));
    }
}

// ---------------------------------------------------------------------------
// Integrity
// ---------------------------------------------------------------------------

#[test]
fn corrupt_payload_is_caught_by_the_checksum() {
    let bytes = valid_bytes();
    for index in HEADER_SIZE..bytes.len() {
        let mut corrupted = bytes.clone();
        corrupted[index] ^= 0xFF;
        assert!(
            decode(&corrupted).is_err(),
            "a flipped byte at {index} must not decode successfully"
        );
    }
}

#[test]
fn crc_mismatch_is_reported_as_such() {
    let mut bytes = valid_bytes();
    put_u32(&mut bytes, 28, 0xDEAD_BEEF);
    assert!(matches!(decode(&bytes), Err(DecodeError::CrcMismatch { declared: 0xDEAD_BEEF, .. })));
}

// ---------------------------------------------------------------------------
// Internal references
//
// These are what let the renderer index without checking. If any of them can slip
// through, the guarantee the renderer relies on is false.
// ---------------------------------------------------------------------------

#[test]
fn a_frame_body_past_the_end() {
    let mut bytes = valid_bytes();
    let at = layout(&bytes).frames;
    put_u32(&mut bytes, at + 4, 99); // first frame claims 99 runs
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::FrameBodyOutOfRange { frame: 0 }));
}

#[test]
fn a_run_addressing_cells_outside_the_canvas() {
    let movie = valid_movie();
    let cells = u32::from(movie.columns) * u32::from(movie.lines);

    for (bad_cell, label) in [(cells, "one past the end"), (u32::MAX, "absurd")] {
        let mut bytes = valid_bytes();
        let at = layout(&bytes).bodies;
        put_u32(&mut bytes, at, bad_cell);
        refresh_crc(&mut bytes);
        let result = decode(&bytes);
        assert!(
            matches!(
                result,
                Err(DecodeError::RunOutOfRange { frame: 0, run: 0, cell, cells: c, .. })
                    if cell == bad_cell && c == cells
            ),
            "a cell index {label} must be rejected at load, got {result:?}"
        );
    }
}

#[test]
fn a_run_of_no_cells() {
    // Length zero is not an empty run, it is a run that says nothing. Allowing it
    // would give a frame two encodings and give a hostile file a way to pad.
    let mut bytes = valid_bytes();
    let at = layout(&bytes).bodies;
    put_u16(&mut bytes, at + 4, 0);
    refresh_crc(&mut bytes);
    let result = decode(&bytes);
    assert!(
        matches!(result, Err(DecodeError::RunOutOfRange { frame: 0, run: 0, length: 0, .. })),
        "expected RunOutOfRange, got {result:?}"
    );
}

#[test]
fn a_glyph_with_an_invalid_codepoint() {
    // A UTF-16 surrogate and a value beyond the Unicode range. Neither is a char,
    // and converting without checking would be undefined behaviour.
    for bad in [0xD800u32, 0x11_0000, u32::MAX] {
        let mut bytes = valid_bytes();
        let at = layout(&bytes).glyphs;
        put_u32(&mut bytes, at, bad);
        refresh_crc(&mut bytes);
        let result = decode(&bytes);
        assert!(
            matches!(result, Err(DecodeError::BadCodepoint { value, .. }) if value == bad),
            "codepoint {bad:#x} must be rejected, got {result:?}"
        );
    }
}

#[test]
fn a_colour_pair_the_palette_does_not_have() {
    // `valid_movie` is Ansi16, so anything above 15 is not a colour. Clamping would
    // show the wrong pixel and say nothing; masking would show a different wrong
    // pixel. The file is simply not well-formed.
    for (offset, field) in [(0usize, "foreground"), (1, "background")] {
        let mut bytes = valid_bytes();
        let at = layout(&bytes).pairs;
        bytes[at + offset] = 200;
        refresh_crc(&mut bytes);
        assert_eq!(
            decode(&bytes),
            Err(DecodeError::ColourOutOfPalette { index: 0, value: 200, max: 15 }),
            "{field} 200 must be rejected in a 16-colour movie"
        );
    }
}

#[test]
fn the_same_colour_is_fine_in_a_256_colour_movie() {
    // The check is against the declared palette, not against a constant. Index 200
    // is meaningless in one movie and ordinary in the next.
    let mut movie = valid_movie();
    movie.palette = Palette::Xterm256;
    movie.ops[0].fg = 200;
    let bytes = encode(&movie);
    assert_eq!(decode(&bytes), Ok(movie));
}

#[test]
fn the_reserved_frame_table_byte_must_be_zero() {
    let mut bytes = valid_bytes();
    let at = layout(&bytes).frames;
    bytes[at + 3] = 1;
    refresh_crc(&mut bytes);
    assert_eq!(decode(&bytes), Err(DecodeError::ReservedNotZero { offset: at + 3 }));
}

#[test]
fn a_movie_that_would_decode_to_more_ops_than_memory_is_bounded_at() {
    // The check that replaces "the file is at most 16 MiB". A dense body is two
    // bytes a cell and becomes twelve bytes of Op, so file size alone no longer
    // bounds what a decoder can be made to allocate — this does, and it is the
    // most important new check in version 2.
    //
    // Built by hand rather than through `encode`, because the point is a file that
    // claims more than it should be allowed to and `encode` would not write one.
    let (columns, lines) = (limits::MAX_COLUMNS, limits::MAX_LINES);
    let cells = u32::from(columns) * u32::from(lines);
    let frames = 2u32; // two full canvases is just over MAX_OPS
    assert!(u64::from(frames) * u64::from(cells) > u64::from(limits::MAX_OPS));

    let mut payload = Vec::new();
    payload.extend_from_slice(&u32::from(' ').to_le_bytes()); // one glyph
    payload.extend_from_slice(&[7, 0]); // one colour pair
    for _ in 0..frames {
        payload.extend_from_slice(&0u16.to_le_bytes()); // delay
        payload.push(0); // kind: dense
        payload.push(0); // reserved
        payload.extend_from_slice(&cells.to_le_bytes());
    }
    payload.resize(payload.len() + (cells as usize) * DENSE_SIZE * (frames as usize), 0);

    let total = (HEADER_SIZE + payload.len()) as u32;
    let mut bytes = Vec::with_capacity(total as usize);
    bytes.extend_from_slice(b"RABA");
    bytes.extend_from_slice(&2u16.to_le_bytes());
    bytes.extend_from_slice(&0u16.to_le_bytes()); // flags
    bytes.extend_from_slice(&columns.to_le_bytes());
    bytes.extend_from_slice(&lines.to_le_bytes());
    bytes.extend_from_slice(&frames.to_le_bytes());
    bytes.extend_from_slice(&total.to_le_bytes());
    bytes.push(0); // palette: Ansi16
    bytes.push(0); // scaling: auto
    bytes.extend_from_slice(&1u16.to_le_bytes()); // glyph_count
    bytes.extend_from_slice(&1u16.to_le_bytes()); // pair_count
    bytes.extend_from_slice(&0u16.to_le_bytes()); // reserved
    bytes.extend_from_slice(&crc32(&payload).to_le_bytes());
    bytes.extend_from_slice(&payload);

    assert!(total <= limits::MAX_FILE_SIZE, "the file itself is within the size limit");
    assert_eq!(decode(&bytes), Err(DecodeError::TooManyOps { frame: 1 }));
}

// ---------------------------------------------------------------------------
// The blanket guarantee
// ---------------------------------------------------------------------------

#[test]
fn no_input_panics() {
    // Structured corruption above; indiscriminate corruption here. Deterministic,
    // so a failure is reproducible — fuzzing covers the unbounded case in CI.
    let base = valid_bytes();
    let mut seed = 0x12345678u32;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed
    };

    for _ in 0..20_000 {
        let mut bytes = base.clone();
        let mutations = (next() % 8) + 1;
        for _ in 0..mutations {
            let index = (next() as usize) % bytes.len();
            bytes[index] = (next() % 256) as u8;
        }
        // Must not panic. Decoding successfully is fine — random mutation can
        // produce a valid file — but the result must be sound either way.
        if let Ok(movie) = decode(&bytes) {
            let cells = movie.cell_count();
            for op in &movie.ops {
                assert!(op.cell < cells, "a decoded movie must never address outside its canvas");
            }
            let mut covered = 0usize;
            for frame in &movie.frames {
                let ops = movie.frame_ops(frame);
                assert_eq!(ops.len(), frame.op_count as usize);
                covered = covered.saturating_add(ops.len());
            }
            // Every decoded op belongs to a frame. Asserting only the line above
            // is what let a truncating `op_count` through: a frame that claims
            // fewer ops than it produced still agrees with the slice it names,
            // and the ops past the claim are simply never drawn.
            assert_eq!(
                covered,
                movie.ops.len(),
                "the frames must account for every op the decoder produced"
            );
        }
    }
}

#[test]
fn arbitrary_short_inputs_do_not_panic() {
    for len in 0..64usize {
        for pattern in [0x00u8, 0xFF, 0x41] {
            let bytes = vec![pattern; len];
            let _ = decode(&bytes);
        }
    }
}

#[test]
fn a_header_claiming_a_huge_file_allocates_nothing() {
    // Belt and braces for the allocation guarantee: a 32-byte input whose header
    // describes a 16 MiB file must be rejected on the size claim alone.
    let mut bytes = vec![0u8; HEADER_SIZE];
    bytes[0..4].copy_from_slice(b"RABA");
    put_u16(&mut bytes, 4, 2);
    put_u16(&mut bytes, 8, 100);
    put_u16(&mut bytes, 10, 50);
    put_u32(&mut bytes, 12, 60_000);
    put_u32(&mut bytes, 16, limits::MAX_FILE_SIZE);
    put_u16(&mut bytes, 22, 200);
    put_u16(&mut bytes, 24, 200);
    assert_eq!(
        decode(&bytes),
        Err(DecodeError::SizeMismatch { declared: limits::MAX_FILE_SIZE, actual: HEADER_SIZE })
    );
}

// ---------------------------------------------------------------------------
// Round trip
// ---------------------------------------------------------------------------

#[test]
fn round_trip() {
    let movie = valid_movie();
    assert_eq!(decode(&encode(&movie)).unwrap(), movie);
}

#[test]
fn round_trip_single_frame_non_looping() {
    let movie = Movie {
        columns: 1,
        lines: 1,
        palette: Palette::Xterm256,
        scaling: Scaling::Auto,
        looping: false,
        palette_rgb: None,
        frames: vec![Frame { delay_ms: u16::MAX, op_start: 0, op_count: 1 }],
        ops: vec![Op { cell: 0, ch: '█', fg: 255, bg: 0 }],
    };
    assert_eq!(decode(&encode(&movie)).unwrap(), movie);
}

#[test]
fn round_trip_frame_with_no_ops() {
    // A frame identical to its predecessor has no ops. This is the normal case for
    // a held frame, not an edge case.
    let movie = Movie {
        columns: 2,
        lines: 1,
        palette: Palette::Ansi16,
        scaling: Scaling::Auto,
        looping: true,
        palette_rgb: None,
        frames: vec![
            Frame { delay_ms: 50, op_start: 0, op_count: 1 },
            Frame { delay_ms: 50, op_start: 1, op_count: 0 },
        ],
        ops: vec![Op { cell: 0, ch: 'x', fg: 1, bg: 0 }],
    };
    let decoded = decode(&encode(&movie)).unwrap();
    assert_eq!(decoded, movie);
    assert!(decoded.frame_ops(&decoded.frames[1]).is_empty());
}

#[test]
fn encodes_sizes_the_decoder_agrees_with() {
    let movie = valid_movie();
    let bytes = encode(&movie);
    // Three ops of three distinct characters and three distinct colour pairs, none
    // of them adjacent, so every frame takes the run form and nothing merges.
    let expected = HEADER_SIZE
        + 3 * GLYPH_SIZE
        + 3 * PAIR_SIZE
        + movie.frames.len() * FRAME_SIZE
        + movie.ops.len() * RUN_SIZE;
    assert_eq!(bytes.len(), expected);
    assert_eq!(u32::from_le_bytes(bytes[16..20].try_into().unwrap()) as usize, expected);
}

/// Every reason a `.raba` can be refused, as the sentence a person reads.
///
/// The variants are produced by the table above; the *messages* were not —
/// `Display` was 0% covered, seventeen arms of it. A reason that reaches a
/// kernel log with the wrong numbers in it, or with none, is worse than no
/// reason: it sends whoever is reading `dmesg` after a boot with no splash to
/// look at the wrong thing.
///
/// Constructed directly rather than decoded, because several of these need a
/// file that is hard to build and the point here is the sentence, not the
/// path to it. The compiler keeps the list complete: adding a variant without
/// adding a line below is a non-exhaustive match.
#[test]
fn every_reason_a_file_is_refused_says_what_was_wrong_and_what_was_expected() {
    use raba_core::DecodeError as E;

    let cases: Vec<(E, Vec<String>)> = vec![
        (E::TooShort { got: 7 }, vec!["7".to_owned(), "too short".to_owned()]),
        (E::BadMagic { got: *b"NOPE" }, vec!["not a .raba".to_owned(), "4e".to_owned()]),
        (E::UnsupportedVersion { got: 99 }, vec!["99".to_owned()]),
        (E::SizeMismatch { declared: 100, actual: 90 }, vec!["100".to_owned(), "90".to_owned()]),
        (E::FileTooLarge { declared: 99_999_999 }, vec!["99999999".to_owned()]),
        (E::BadCanvas { columns: 0, lines: 5 }, vec!["0x5".to_owned()]),
        (E::NoFrames, vec!["no frames".to_owned()]),
        (E::TooManyFrames { got: 70_000 }, vec!["70000".to_owned()]),
        (E::BadPalette { got: 9 }, vec!["9".to_owned(), "palette".to_owned()]),
        (E::BadScaling { got: 9 }, vec!["9".to_owned(), "scaling".to_owned()]),
        (
            E::ColourOutOfPalette { index: 3, value: 200, max: 15 },
            vec!["3".to_owned(), "200".to_owned(), "15".to_owned()],
        ),
        (E::ReservedNotZero { offset: 26 }, vec!["26".to_owned(), "reserved".to_owned()]),
        (E::LayoutMismatch { declared: 80, computed: 96 }, vec!["80".to_owned(), "96".to_owned()]),
        (
            E::CrcMismatch { declared: 0xdead_beef, computed: 0x0bad_f00d },
            vec!["0xdeadbeef".to_owned(), "0x0badf00d".to_owned()],
        ),
        (
            E::BadTable { what: "glyph", got: 0 },
            vec!["glyph".to_owned(), "0".to_owned(), "256".to_owned()],
        ),
        (E::GlyphTableUnordered { index: 4 }, vec!["4".to_owned(), "glyph table".to_owned()]),
        (E::BadFrameKind { frame: 2, got: 7 }, vec!["2".to_owned(), "7".to_owned()]),
        (
            E::DenseNotCanvas { frame: 1, got: 10, cells: 200 },
            vec!["1".to_owned(), "10".to_owned(), "200".to_owned()],
        ),
        (E::FrameBodyOutOfRange { frame: 2 }, vec!["2".to_owned(), "past the end".to_owned()]),
        (
            E::RunOutOfRange { frame: 1, run: 4, cell: 900, length: 3, cells: 200 },
            vec!["1".to_owned(), "4".to_owned(), "900".to_owned(), "200".to_owned()],
        ),
        (E::RunsUnordered { frame: 1, run: 4 }, vec!["1".to_owned(), "4".to_owned()]),
        (
            E::IndexOutOfTable { what: "glyph", frame: 1, got: 200, len: 12 },
            vec!["glyph".to_owned(), "1".to_owned(), "200".to_owned(), "12".to_owned()],
        ),
        (E::TooManyOps { frame: 3 }, vec!["3".to_owned()]),
        (E::BadCodepoint { index: 1, value: 0xd800 }, vec!["1".to_owned(), "0xd800".to_owned()]),
        (E::UnknownFlags { got: 0x0040 }, vec!["0x0040".to_owned(), "flags".to_owned()]),
    ];

    for (error, wanted) in cases {
        let said = error.to_string();
        assert!(!said.is_empty(), "{error:?} has no message");
        for fragment in &wanted {
            assert!(
                said.contains(fragment.as_str()),
                "{error:?} says {said:?}, which does not contain {fragment:?}"
            );
        }
        // A message that is only numbers is a message nobody can act on.
        assert!(
            said.chars().filter(char::is_ascii_alphabetic).count() > 5,
            "{error:?} says {said:?}, which is not a sentence"
        );
    }
}

/// A canvas with more cells than a `u16` can count survives the round trip whole.
///
/// `Frame::op_count` was a `u16` while the on-disk field it mirrors was widened to
/// a `u32` for version 2. Nothing refused the mismatch: every op past 65,535 in a
/// frame was dropped on the way in and on the way out, so a 300x300 picture lost
/// its bottom 28% and both `raba-gen` and `raba --check` called the file fine.
///
/// 300x300 because it is the smallest round canvas that exceeds the old ceiling,
/// and because a dense frame of it is 54 bytes once the glyph and pair tables have
/// done their work — the bug was reachable from a file small enough to paste.
#[test]
fn a_canvas_larger_than_a_u16_keeps_every_cell() {
    let columns: u16 = 300;
    let lines: u16 = 300;
    let cells = u32::from(columns) * u32::from(lines);
    assert!(cells > u32::from(u16::MAX), "the canvas has to exceed the old ceiling");

    let ops: Vec<Op> = (0..cells).map(|cell| Op { cell, ch: '#', fg: 7, bg: 0 }).collect();
    let movie = Movie {
        columns,
        lines,
        palette: Palette::Ansi16,
        scaling: Scaling::Crop,
        looping: false,
        palette_rgb: None,
        frames: vec![Frame { delay_ms: 0, op_start: 0, op_count: cells }],
        ops,
    };

    let bytes = encode(&movie);
    let back = decode(&bytes).expect("a full canvas is a valid movie");
    assert_eq!(back.ops.len(), cells as usize, "every cell survives the round trip");
    assert_eq!(back.frames[0].op_count, cells, "the frame claims every cell it holds");
    assert_eq!(
        back.frame_ops(&back.frames[0]).len(),
        cells as usize,
        "and the renderer is handed every cell"
    );
}
