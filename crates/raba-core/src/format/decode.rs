//! Decoding, and the validation that makes it safe to run as root in early boot.
//!
//! The order of checks here is the point of the module, not an implementation
//! detail. Nothing is allocated until the header's claims have been checked against
//! the actual file length and the layout arithmetic has been shown to add up. A
//! malformed file is rejected on the strength of 32 bytes.
//!
//! After [`decode`] returns, every op's `cell` is within the canvas and every
//! frame's op range is within [`Movie::ops`]. The renderer relies on this and does
//! not check again.

use core::fmt;

use super::crc::crc32;
use super::{
    limits, Frame, Movie, Op, Palette, Scaling, DENSE_SIZE, FLAG_LOOP, FLAG_PALETTE, FRAME_SIZE,
    GLYPH_SIZE, HEADER_SIZE, KNOWN_FLAGS, MAGIC, PAIR_SIZE, PALETTE_SIZE, RUN_SIZE, VERSION,
};

/// Why a byte slice is not a valid `.raba`.
///
/// Every variant carries enough to tell a user what is wrong with their file.
/// `raba --check` prints these; the boot path logs them and exits 0.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    /// Shorter than the fixed header.
    TooShort { got: usize },
    /// First four bytes are not `RABA`.
    BadMagic { got: [u8; 4] },
    /// Format version this build does not know.
    UnsupportedVersion { got: u16 },
    /// The header's `total_bytes` disagrees with the actual length. This is the
    /// check that makes a truncated or padded file impossible to misread.
    SizeMismatch { declared: u32, actual: usize },
    /// Larger than [`limits::MAX_FILE_SIZE`].
    FileTooLarge { declared: u32 },
    /// Canvas is zero-sized or beyond [`limits`].
    BadCanvas { columns: u16, lines: u16 },
    /// No frames. An animation with nothing to show is malformed, not empty.
    NoFrames,
    /// More frames than [`limits::MAX_FRAMES`].
    TooManyFrames { got: u32 },
    /// Palette byte is not a known value.
    BadPalette { got: u8 },
    /// A reserved field is non-zero. Strict now so it can be relaxed later.
    ReservedNotZero { offset: usize },
    /// Header sizes do not add up to `total_bytes`. Catches the case where the
    /// counts are individually plausible but jointly impossible.
    LayoutMismatch { declared: u32, computed: u64 },
    /// Payload does not match the recorded checksum.
    CrcMismatch { declared: u32, computed: u32 },
    /// A glyph or colour pair table is empty, or has more entries than one byte
    /// can index.
    BadTable { what: &'static str, got: u16 },
    /// The glyph table is not strictly ascending. Required so that a file has one
    /// encoding rather than many, and so that duplicate entries cannot hide a
    /// character the glyph audit would have reported.
    GlyphTableUnordered { index: u16 },
    /// A frame's `kind` byte is not one this build knows.
    BadFrameKind { frame: u32, got: u8 },
    /// A dense frame's count is not the canvas cell count. A dense body has no cell
    /// indices, so it must be exactly the canvas and nothing else.
    DenseNotCanvas { frame: u32, got: u32, cells: u32 },
    /// A frame's body runs past the end of the file.
    FrameBodyOutOfRange { frame: u32 },
    /// A run addresses cells outside the canvas, or has zero length.
    RunOutOfRange { frame: u32, run: u32, cell: u32, length: u16, cells: u32 },
    /// Runs within a frame are not ascending and disjoint. This is what bounds a
    /// frame to the canvas's worth of ops without reading the whole body first.
    RunsUnordered { frame: u32, run: u32 },
    /// An index into the glyph or colour pair table that the table does not have.
    IndexOutOfTable { what: &'static str, frame: u32, got: u8, len: u16 },
    /// Decoding would produce more ops than [`limits::MAX_OPS`].
    TooManyOps { frame: u32 },
    /// A codepoint in the glyph table is not a character — a surrogate, or beyond
    /// U+10FFFF.
    BadCodepoint { index: u16, value: u32 },
    /// A colour index in the pair table does not exist in the declared palette: an
    /// index above 15 in a 16-colour movie.
    ///
    /// Rejected rather than clamped. A renderer handed index 200 in a 16-colour
    /// palette has no correct move — masking and clamping are both inventions — so
    /// the choice is made here, once, where it can be reported.
    ColourOutOfPalette { index: u16, value: u8, max: u8 },
    /// A flag bit this build does not know. Rejected for the same reason an unknown
    /// scaling mode is: the bit means something, and guessing draws the art in a
    /// way its author did not ask for.
    UnknownFlags { got: u16 },
    /// The scaling byte is not one this build knows. Rejected rather than treated
    /// as `Auto`: a later version could add a mode, and silently guessing would
    /// draw the art in a way its author did not ask for.
    BadScaling { got: u8 },
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooShort { got } => {
                write!(f, "too short: {got} bytes, need at least {HEADER_SIZE}")
            }
            Self::BadMagic { got } => write!(f, "not a .raba file: magic is {got:02x?}"),
            Self::UnsupportedVersion { got } => {
                write!(f, "format version {got} is not supported (this build reads {VERSION})")
            }
            Self::SizeMismatch { declared, actual } => {
                write!(f, "header declares {declared} bytes but the file is {actual}")
            }
            Self::FileTooLarge { declared } => {
                write!(f, "declares {declared} bytes, over the {} limit", limits::MAX_FILE_SIZE)
            }
            Self::BadCanvas { columns, lines } => write!(f, "invalid canvas {columns}x{lines}"),
            Self::NoFrames => write!(f, "no frames"),
            Self::TooManyFrames { got } => {
                write!(f, "{got} frames, over the {} limit", limits::MAX_FRAMES)
            }
            Self::BadPalette { got } => write!(f, "unknown palette {got}"),
            Self::BadScaling { got } => write!(f, "unknown scaling mode {got}"),
            Self::ColourOutOfPalette { index, value, max } => {
                write!(f, "colour pair {index}: index {value} is above the palette maximum {max}")
            }
            Self::BadTable { what, got } => {
                write!(f, "{what} table has {got} entries, must be 1 to {}", limits::MAX_TABLE)
            }
            Self::GlyphTableUnordered { index } => {
                write!(f, "glyph table entry {index} is not above the one before it")
            }
            Self::BadFrameKind { frame, got } => {
                write!(f, "frame {frame} has unknown kind {got}")
            }
            Self::DenseNotCanvas { frame, got, cells } => {
                write!(f, "frame {frame} is dense with {got} cells, canvas has {cells}")
            }
            Self::FrameBodyOutOfRange { frame } => {
                write!(f, "frame {frame} body runs past the end of the file")
            }
            Self::RunOutOfRange { frame, run, cell, length, cells } => write!(
                f,
                "frame {frame} run {run} covers {length} cells from {cell}, canvas has {cells}"
            ),
            Self::RunsUnordered { frame, run } => {
                write!(f, "frame {frame} run {run} does not start after the one before it")
            }
            Self::IndexOutOfTable { what, frame, got, len } => {
                write!(f, "frame {frame} uses {what} {got}, table has {len}")
            }
            Self::TooManyOps { frame } => {
                write!(f, "frame {frame} takes the movie past {} cells", limits::MAX_OPS)
            }
            Self::UnknownFlags { got } => {
                write!(f, "flags {got:#06x} contain a bit this build does not know")
            }
            Self::ReservedNotZero { offset } => {
                write!(f, "reserved field at offset {offset} is not zero")
            }
            Self::LayoutMismatch { declared, computed } => {
                write!(f, "sizes add up to {computed} but the header declares {declared}")
            }
            Self::CrcMismatch { declared, computed } => {
                write!(f, "checksum mismatch: declared {declared:#010x}, computed {computed:#010x}")
            }
            Self::BadCodepoint { index, value } => {
                write!(f, "glyph {index} is codepoint {value:#x}, which is not a character")
            }
        }
    }
}

impl std::error::Error for DecodeError {}

/// Read a little-endian `u16` at `offset`. `None` if it does not fit.
fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    let end = offset.checked_add(2)?;
    let slice = bytes.get(offset..end)?;
    Some(u16::from_le_bytes([*slice.first()?, *slice.get(1)?]))
}

/// Read a little-endian `u32` at `offset`. `None` if it does not fit.
fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    let end = offset.checked_add(4)?;
    let slice = bytes.get(offset..end)?;
    Some(u32::from_le_bytes([*slice.first()?, *slice.get(1)?, *slice.get(2)?, *slice.get(3)?]))
}

/// Read a little-endian `u16` from the start of `chunk`. Chunks come from
/// `chunks_exact`, so the length is guaranteed; `0` is a defensive default that
/// cannot be reached.
fn u16_of(chunk: &[u8], offset: usize) -> u16 {
    u16_at(chunk, offset).unwrap_or(0)
}

/// As [`u16_of`], for `u32`.
fn u32_of(chunk: &[u8], offset: usize) -> u32 {
    u32_at(chunk, offset).unwrap_or(0)
}

/// Decode a `.raba` file.
///
/// # Errors
///
/// Returns [`DecodeError`] for any malformed input. It never panics and never
/// allocates on a file it is going to reject.
///
/// # The order
///
/// Version 2 moved the bound on memory from the file's size to the decoded op
/// count, because a dense frame body is two bytes a cell and becomes twelve bytes
/// of [`Op`]. The order below is what keeps the old guarantee under the new
/// encoding: the header is checked against the file, the tables are checked
/// against the header, the frame table is checked against the tables, and only
/// then is a frame expanded — one frame at a time, against a running total.
#[allow(clippy::too_many_lines)]
pub fn decode(bytes: &[u8]) -> Result<Movie, DecodeError> {
    // --- 1. Enough bytes to hold a header at all. -------------------------------
    if bytes.len() < HEADER_SIZE {
        return Err(DecodeError::TooShort { got: bytes.len() });
    }

    // --- 2. Is this ours, and do we know this version? --------------------------
    let magic = [
        *bytes.first().unwrap_or(&0),
        *bytes.get(1).unwrap_or(&0),
        *bytes.get(2).unwrap_or(&0),
        *bytes.get(3).unwrap_or(&0),
    ];
    if magic != MAGIC {
        return Err(DecodeError::BadMagic { got: magic });
    }

    let version = u16_at(bytes, 4).unwrap_or(0);
    if version != VERSION {
        return Err(DecodeError::UnsupportedVersion { got: version });
    }

    // --- 3. The size claim, checked against reality. ----------------------------
    //
    // This is the check that bounds everything downstream. Once the file's declared
    // length is known to equal its actual length and to be under the ceiling, every
    // other count can be validated arithmetically rather than trusted.
    let total_bytes = u32_at(bytes, 16).unwrap_or(0);
    if total_bytes > limits::MAX_FILE_SIZE {
        return Err(DecodeError::FileTooLarge { declared: total_bytes });
    }
    if total_bytes as usize != bytes.len() {
        return Err(DecodeError::SizeMismatch { declared: total_bytes, actual: bytes.len() });
    }

    // --- 4. The rest of the header. ---------------------------------------------
    let flags = u16_at(bytes, 6).unwrap_or(0);
    let columns = u16_at(bytes, 8).unwrap_or(0);
    let lines = u16_at(bytes, 10).unwrap_or(0);
    let frame_count = u32_at(bytes, 12).unwrap_or(0);
    let palette_byte = *bytes.get(20).unwrap_or(&0xFF);
    let glyph_count = u16_at(bytes, 22).unwrap_or(0);
    let pair_count = u16_at(bytes, 24).unwrap_or(0);
    let declared_crc = u32_at(bytes, 28).unwrap_or(0);

    if flags & !KNOWN_FLAGS != 0 {
        return Err(DecodeError::UnknownFlags { got: flags });
    }
    if columns == 0 || lines == 0 || columns > limits::MAX_COLUMNS || lines > limits::MAX_LINES {
        return Err(DecodeError::BadCanvas { columns, lines });
    }
    if frame_count == 0 {
        return Err(DecodeError::NoFrames);
    }
    if frame_count > limits::MAX_FRAMES {
        return Err(DecodeError::TooManyFrames { got: frame_count });
    }
    if glyph_count == 0 || glyph_count > limits::MAX_TABLE {
        return Err(DecodeError::BadTable { what: "glyph", got: glyph_count });
    }
    if pair_count == 0 || pair_count > limits::MAX_TABLE {
        return Err(DecodeError::BadTable { what: "colour pair", got: pair_count });
    }
    let palette =
        Palette::from_byte(palette_byte).ok_or(DecodeError::BadPalette { got: palette_byte })?;
    let scaling_byte = *bytes.get(21).unwrap_or(&0xFF);
    let scaling =
        Scaling::from_byte(scaling_byte).ok_or(DecodeError::BadScaling { got: scaling_byte })?;

    for offset in 26..28 {
        if *bytes.get(offset).unwrap_or(&0) != 0 {
            return Err(DecodeError::ReservedNotZero { offset });
        }
    }

    // --- 5a. Do the fixed-size sections fit? ------------------------------------
    //
    // In u64 so the arithmetic itself cannot overflow. This proves the tables and
    // the frame table are inside the file, which is what makes it safe to read them
    // in order to do the second half of the layout check.
    let palette_len = if flags & FLAG_PALETTE != 0 { PALETTE_SIZE } else { 0 };
    let glyph_len = usize::from(glyph_count).saturating_mul(GLYPH_SIZE);
    let pair_len = usize::from(pair_count).saturating_mul(PAIR_SIZE);
    let frame_table_len = (frame_count as usize).saturating_mul(FRAME_SIZE);
    let fixed = (HEADER_SIZE as u64)
        .saturating_add(glyph_len as u64)
        .saturating_add(pair_len as u64)
        .saturating_add(palette_len as u64)
        .saturating_add(frame_table_len as u64);
    if fixed > u64::from(total_bytes) {
        return Err(DecodeError::LayoutMismatch { declared: total_bytes, computed: fixed });
    }

    // --- 6. Integrity, before anything is read for meaning. ---------------------
    let payload = bytes.get(HEADER_SIZE..).unwrap_or(&[]);
    let computed_crc = crc32(payload);
    if computed_crc != declared_crc {
        return Err(DecodeError::CrcMismatch { declared: declared_crc, computed: computed_crc });
    }

    // Offsets of each section. Step 5a proved every one of these is inside the
    // slice, so the `unwrap_or(&[])` defaults below are unreachable.
    let glyph_start = HEADER_SIZE;
    let pair_start = glyph_start.saturating_add(glyph_len);
    let palette_start = pair_start.saturating_add(pair_len);
    let frame_start = palette_start.saturating_add(palette_len);
    let body_start = frame_start.saturating_add(frame_table_len);

    // --- 7a. The glyph table. ---------------------------------------------------
    //
    // Strictly ascending, so a file has one encoding and a duplicate entry cannot
    // hide a character from the glyph audit.
    let mut glyphs: Vec<char> = Vec::with_capacity(usize::from(glyph_count));
    let glyph_table = bytes.get(glyph_start..pair_start).unwrap_or(&[]);
    let mut previous: Option<u32> = None;
    for (index, chunk) in glyph_table.chunks_exact(GLYPH_SIZE).enumerate() {
        let at = u16::try_from(index).unwrap_or(u16::MAX);
        let value = u32_of(chunk, 0);
        if previous.is_some_and(|last| value <= last) {
            return Err(DecodeError::GlyphTableUnordered { index: at });
        }
        previous = Some(value);
        glyphs.push(char::from_u32(value).ok_or(DecodeError::BadCodepoint { index: at, value })?);
    }

    // --- 7b. The colour pair table. ---------------------------------------------
    let max_colour = palette.max_index();
    let mut pairs: Vec<(u8, u8)> = Vec::with_capacity(usize::from(pair_count));
    let pair_table = bytes.get(pair_start..palette_start).unwrap_or(&[]);
    for (index, chunk) in pair_table.chunks_exact(PAIR_SIZE).enumerate() {
        let fg = *chunk.first().unwrap_or(&0);
        let bg = *chunk.get(1).unwrap_or(&0);
        if fg > max_colour || bg > max_colour {
            return Err(DecodeError::ColourOutOfPalette {
                index: u16::try_from(index).unwrap_or(u16::MAX),
                value: if fg > max_colour { fg } else { bg },
                max: max_colour,
            });
        }
        pairs.push((fg, bg));
    }

    // --- 7c. The palette, if there is one. --------------------------------------
    //
    // No validation to do: every triple of bytes is a colour. A theme asking for
    // black on black is a theme nobody can see, which is its author's business.
    let palette_rgb = (flags & FLAG_PALETTE != 0).then(|| {
        let mut rgb = [[0u8; 3]; 16];
        let table = bytes.get(palette_start..frame_start).unwrap_or(&[]);
        for (entry, chunk) in rgb.iter_mut().zip(table.chunks_exact(3)) {
            *entry = [
                *chunk.first().unwrap_or(&0),
                *chunk.get(1).unwrap_or(&0),
                *chunk.get(2).unwrap_or(&0),
            ];
        }
        rgb
    });

    // --- 5b. The rest of the layout check, now that body sizes are knowable. ----
    let cells = u32::from(columns).saturating_mul(u32::from(lines));
    let frame_table = bytes.get(frame_start..body_start).unwrap_or(&[]);
    let mut bodies: Vec<(u16, u8, u32, usize)> = Vec::with_capacity(frame_count as usize);
    let mut offset = body_start as u64;
    for (index, chunk) in frame_table.chunks_exact(FRAME_SIZE).enumerate() {
        let frame = u32::try_from(index).unwrap_or(u32::MAX);
        let delay_ms = u16_of(chunk, 0);
        let kind = *chunk.get(2).unwrap_or(&0xFF);
        if *chunk.get(3).unwrap_or(&0) != 0 {
            let at = frame_start.saturating_add(index.saturating_mul(FRAME_SIZE)).saturating_add(3);
            return Err(DecodeError::ReservedNotZero { offset: at });
        }
        let count = u32_of(chunk, 4);
        let size = match kind {
            0 => {
                if count != cells {
                    return Err(DecodeError::DenseNotCanvas { frame, got: count, cells });
                }
                u64::from(count).saturating_mul(DENSE_SIZE as u64)
            }
            1 => u64::from(count).saturating_mul(RUN_SIZE as u64),
            other => return Err(DecodeError::BadFrameKind { frame, got: other }),
        };
        let end = offset.saturating_add(size);
        if end > u64::from(total_bytes) {
            return Err(DecodeError::FrameBodyOutOfRange { frame });
        }
        // `offset` is at most `total_bytes`, which the check above proved equals
        // the slice length, so this cannot truncate on any target that could hold
        // the slice in the first place.
        let at = usize::try_from(offset).unwrap_or(usize::MAX);
        bodies.push((delay_ms, kind, count, at));
        offset = end;
    }
    if offset != u64::from(total_bytes) {
        return Err(DecodeError::LayoutMismatch { declared: total_bytes, computed: offset });
    }

    // --- 8. Expand the frames, one at a time, against a running total. ----------
    //
    // This is the allocation bound. A single frame is at most a canvas, and the
    // movie as a whole stops at MAX_OPS — the same quantity of memory a version 1
    // file of the maximum size could have asked for.
    let mut frames: Vec<Frame> = Vec::with_capacity(frame_count as usize);
    let mut ops: Vec<Op> = Vec::new();
    for (index, (delay_ms, kind, count, at)) in bodies.into_iter().enumerate() {
        let frame = u32::try_from(index).unwrap_or(u32::MAX);
        let op_start = u32::try_from(ops.len()).unwrap_or(u32::MAX);
        let before = ops.len();

        if kind == 0 {
            if (ops.len() as u64).saturating_add(u64::from(cells)) > u64::from(limits::MAX_OPS) {
                return Err(DecodeError::TooManyOps { frame });
            }
            let end = at.saturating_add((count as usize).saturating_mul(DENSE_SIZE));
            let body = bytes.get(at..end).unwrap_or(&[]);
            ops.reserve(usize::try_from(cells).unwrap_or(0));
            for (cell, chunk) in body.chunks_exact(DENSE_SIZE).enumerate() {
                let glyph = *chunk.first().unwrap_or(&0);
                let pair = *chunk.get(1).unwrap_or(&0);
                let ch = *glyphs.get(usize::from(glyph)).ok_or(DecodeError::IndexOutOfTable {
                    what: "glyph",
                    frame,
                    got: glyph,
                    len: glyph_count,
                })?;
                let (fg, bg) =
                    *pairs.get(usize::from(pair)).ok_or(DecodeError::IndexOutOfTable {
                        what: "colour pair",
                        frame,
                        got: pair,
                        len: pair_count,
                    })?;
                ops.push(Op { cell: u32::try_from(cell).unwrap_or(0), ch, fg, bg });
            }
        } else {
            let end = at.saturating_add((count as usize).saturating_mul(RUN_SIZE));
            let body = bytes.get(at..end).unwrap_or(&[]);
            let mut next_cell: u64 = 0;
            for (run_index, chunk) in body.chunks_exact(RUN_SIZE).enumerate() {
                let run = u32::try_from(run_index).unwrap_or(u32::MAX);
                let cell = u32_of(chunk, 0);
                let length = u16_of(chunk, 4);
                let glyph = *chunk.get(6).unwrap_or(&0);
                let pair = *chunk.get(7).unwrap_or(&0);

                // Ascending and disjoint. This is what bounds a frame to one
                // canvas's worth of ops without reading the whole body first.
                if u64::from(cell) < next_cell {
                    return Err(DecodeError::RunsUnordered { frame, run });
                }
                let run_end = u64::from(cell).saturating_add(u64::from(length));
                if length == 0 || run_end > u64::from(cells) {
                    return Err(DecodeError::RunOutOfRange { frame, run, cell, length, cells });
                }
                next_cell = run_end;

                let ch = *glyphs.get(usize::from(glyph)).ok_or(DecodeError::IndexOutOfTable {
                    what: "glyph",
                    frame,
                    got: glyph,
                    len: glyph_count,
                })?;
                let (fg, bg) =
                    *pairs.get(usize::from(pair)).ok_or(DecodeError::IndexOutOfTable {
                        what: "colour pair",
                        frame,
                        got: pair,
                        len: pair_count,
                    })?;
                if (ops.len() as u64).saturating_add(u64::from(length)) > u64::from(limits::MAX_OPS)
                {
                    return Err(DecodeError::TooManyOps { frame });
                }
                for step in 0..u32::from(length) {
                    ops.push(Op { cell: cell.saturating_add(step), ch, fg, bg });
                }
            }
        }

        let produced = ops.len().saturating_sub(before);
        frames.push(Frame {
            delay_ms,
            op_start,
            // Cannot saturate: `produced` was checked against `MAX_OPS` above,
            // and `MAX_OPS` is a `u32`.
            op_count: u32::try_from(produced).unwrap_or(u32::MAX),
        });
    }

    Ok(Movie {
        columns,
        lines,
        palette,
        scaling,
        looping: flags & FLAG_LOOP != 0,
        palette_rgb,
        frames,
        ops,
    })
}
