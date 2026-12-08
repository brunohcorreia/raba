//! Encoding. The mirror of [`super::decode`], and deliberately dull.
//!
//! Used by `raba-gen` and by tests. The boot binary only ever decodes.
//!
//! # What it decides
//!
//! Two things, and both are decisions the file format leaves open rather than
//! cleverness. Which characters and colour pairs go in the movie's tables, which
//! is just "the distinct ones, in order". And, for each frame, whether to write it
//! dense or as runs — whichever is fewer bytes.
//!
//! A frame may only be written dense when its ops already cover every cell of the
//! canvas exactly once, in order, because a dense body has no cell indices to read
//! them back from. Frame 0 is like that by construction; a delta frame is not, and
//! takes the run form, which is also what it would have chosen on size.
//!
//! # What it does not do
//!
//! Correct its input. A movie whose ops fall outside the canvas, or whose runs are
//! not ascending, produces a file [`super::decode`] rejects. `raba-gen` is
//! responsible for building a well-formed movie, and an encoder that silently
//! repaired one would hide the bug that made it.

use super::crc::crc32;
use super::{
    limits, Movie, Op, DENSE_SIZE, FLAG_LOOP, FLAG_PALETTE, FRAME_SIZE, GLYPH_SIZE, HEADER_SIZE,
    MAGIC, PAIR_SIZE, PALETTE_SIZE, RUN_SIZE, VERSION,
};
use std::collections::BTreeMap;

/// One run of consecutive cells sharing a character and a colour pair.
struct Run {
    cell: u32,
    length: u16,
    glyph: u8,
    pair: u8,
}

/// Encode a movie to bytes.
#[must_use]
pub fn encode(movie: &Movie) -> Vec<u8> {
    // --- the two tables ---------------------------------------------------------
    //
    // BTreeMap and not a hash: the order has to be deterministic, because the same
    // movie encoded twice has to produce the same bytes. `themes/golden/*.txt`
    // depends on it and so does the round-trip property test.
    let mut glyphs: BTreeMap<char, u8> = BTreeMap::new();
    let mut pairs: BTreeMap<(u8, u8), u8> = BTreeMap::new();
    for op in &movie.ops {
        glyphs.entry(op.ch).or_insert(0);
        pairs.entry((op.fg, op.bg)).or_insert(0);
    }
    // A movie with no ops still needs a table with something in it, because the
    // decoder refuses an empty one — a file claiming zero characters cannot be
    // drawn and is more likely corrupt than deliberate.
    if glyphs.is_empty() {
        glyphs.insert(' ', 0);
    }
    if pairs.is_empty() {
        pairs.insert((7, 0), 0);
    }
    for (index, slot) in glyphs.values_mut().enumerate() {
        *slot = u8::try_from(index).unwrap_or(u8::MAX);
    }
    for (index, slot) in pairs.values_mut().enumerate() {
        *slot = u8::try_from(index).unwrap_or(u8::MAX);
    }
    let glyph_of = |ch: char| glyphs.get(&ch).copied().unwrap_or(0);
    let pair_of = |fg: u8, bg: u8| pairs.get(&(fg, bg)).copied().unwrap_or(0);

    // --- the frames -------------------------------------------------------------
    let cells = movie.cell_count() as usize;
    let mut frame_table = Vec::with_capacity(movie.frames.len().saturating_mul(FRAME_SIZE));
    let mut bodies: Vec<u8> = Vec::new();

    for frame in &movie.frames {
        let ops = movie.frame_ops(frame);
        let runs = runs_of(ops, &glyph_of, &pair_of);
        let run_cost = runs.len().saturating_mul(RUN_SIZE);
        let dense_cost = cells.saturating_mul(DENSE_SIZE);

        if covers_canvas(ops, cells) && dense_cost <= run_cost {
            frame_table.extend_from_slice(&frame.delay_ms.to_le_bytes());
            frame_table.push(0); // kind: dense
            frame_table.push(0); // reserved
            frame_table.extend_from_slice(&u32::try_from(cells).unwrap_or(u32::MAX).to_le_bytes());
            for op in ops {
                bodies.push(glyph_of(op.ch));
                bodies.push(pair_of(op.fg, op.bg));
            }
        } else {
            frame_table.extend_from_slice(&frame.delay_ms.to_le_bytes());
            frame_table.push(1); // kind: runs
            frame_table.push(0); // reserved
            frame_table
                .extend_from_slice(&u32::try_from(runs.len()).unwrap_or(u32::MAX).to_le_bytes());
            for run in &runs {
                bodies.extend_from_slice(&run.cell.to_le_bytes());
                bodies.extend_from_slice(&run.length.to_le_bytes());
                bodies.push(run.glyph);
                bodies.push(run.pair);
            }
        }
    }

    // --- assembly ---------------------------------------------------------------
    let mut payload = Vec::with_capacity(
        glyphs
            .len()
            .saturating_mul(GLYPH_SIZE)
            .saturating_add(pairs.len().saturating_mul(PAIR_SIZE))
            .saturating_add(PALETTE_SIZE)
            .saturating_add(frame_table.len())
            .saturating_add(bodies.len()),
    );
    for ch in glyphs.keys() {
        payload.extend_from_slice(&u32::from(*ch).to_le_bytes());
    }
    for (fg, bg) in pairs.keys() {
        payload.push(*fg);
        payload.push(*bg);
    }
    if let Some(rgb) = movie.palette_rgb {
        for entry in rgb {
            payload.extend_from_slice(&entry);
        }
    }
    payload.extend_from_slice(&frame_table);
    payload.extend_from_slice(&bodies);

    let total = HEADER_SIZE.saturating_add(payload.len());
    let mut flags = 0u16;
    if movie.looping {
        flags |= FLAG_LOOP;
    }
    if movie.palette_rgb.is_some() {
        flags |= FLAG_PALETTE;
    }

    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&flags.to_le_bytes());
    out.extend_from_slice(&movie.columns.to_le_bytes());
    out.extend_from_slice(&movie.lines.to_le_bytes());
    out.extend_from_slice(&u32::try_from(movie.frames.len()).unwrap_or(u32::MAX).to_le_bytes());
    out.extend_from_slice(&u32::try_from(total).unwrap_or(u32::MAX).to_le_bytes());
    out.push(movie.palette.to_byte());
    out.push(movie.scaling.to_byte());
    out.extend_from_slice(&table_len(glyphs.len()).to_le_bytes());
    out.extend_from_slice(&table_len(pairs.len()).to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes()); // reserved
    out.extend_from_slice(&crc32(&payload).to_le_bytes());
    out.extend_from_slice(&payload);
    out
}

/// A table length as the header states it.
///
/// Saturating at [`limits::MAX_TABLE`] rather than wrapping: a movie with more than
/// 256 distinct characters cannot be expressed, and the file this produces is one
/// the decoder refuses by name. `raba-gen` checks first and reports the count, which
/// is the only place a person can do anything about it.
fn table_len(len: usize) -> u16 {
    u16::try_from(len).unwrap_or(u16::MAX).min(limits::MAX_TABLE.saturating_add(1))
}

/// Whether these ops are exactly the canvas, in order — the condition a dense body
/// needs, since it has no cell indices of its own.
fn covers_canvas(ops: &[Op], cells: usize) -> bool {
    ops.len() == cells && ops.iter().enumerate().all(|(index, op)| op.cell as usize == index)
}

/// Merge consecutive cells that share a character and a colour pair.
///
/// Only merges where the cells are genuinely adjacent and ascending, so the result
/// satisfies what the decoder checks. Ops that are not ascending come out as one
/// run each, which keeps this a pure size optimisation rather than a repair.
fn runs_of(
    ops: &[Op],
    glyph_of: &impl Fn(char) -> u8,
    pair_of: &impl Fn(u8, u8) -> u8,
) -> Vec<Run> {
    let mut runs: Vec<Run> = Vec::new();
    for op in ops {
        let glyph = glyph_of(op.ch);
        let pair = pair_of(op.fg, op.bg);
        if let Some(last) = runs.last_mut() {
            let next = last.cell.saturating_add(u32::from(last.length));
            if next == op.cell && last.glyph == glyph && last.pair == pair && last.length < u16::MAX
            {
                last.length = last.length.saturating_add(1);
                continue;
            }
        }
        runs.push(Run { cell: op.cell, length: 1, glyph, pair });
    }
    runs
}
