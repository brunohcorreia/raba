//! Choosing sixteen colours for art that was drawn in more.
//!
//! A console shows sixteen colours at a time, but [`ESC ] P`][codes] lets a program
//! say *which* sixteen. Art imported from a 256-colour source therefore has two
//! quite different paths to a console:
//!
//! 1. **Fit it to the console's own sixteen.** [`crate::palette::downsample`] does
//!    this, mapping each colour to the nearest of the VGA defaults. No palette is
//!    stored, and the art lands in whatever the console already had.
//! 2. **Pick sixteen colours for this art and send them.** What this module does.
//!    A picture of a fire gets sixteen oranges; a picture of the sea gets sixteen
//!    blues. Both are impossible in the first path, where there is exactly one
//!    orange and one blue.
//!
//! The second is better for photographic or video-derived art and no better for a
//! two-colour logo, which is why it is a flag and not the default.
//!
//! # The eight-background rule shapes the choice
//!
//! A console's attribute byte gives the background three bits, not four: only the
//! first eight slots can be a background at all (see [`crate::palette`]). So the
//! sixteen are not interchangeable, and which colour goes in which slot is part of
//! the problem rather than a detail of storing the answer. Backgrounds are clustered
//! into the low slots and foregrounds into what is left.
//!
//! [codes]: https://man7.org/linux/man-pages/man4/console_codes.4.html

use crate::palette::rgb_of_xterm;
use raba_core::format::{Movie, Palette};

/// How many of the sixteen slots a background can reach.
const BACKGROUND_SLOTS: usize = 8;

/// A colour and how many cells are drawn in it.
type Weighted = ((u8, u8, u8), u64);

/// Refit a movie's colours into sixteen chosen for it.
///
/// Rewrites every op's `fg` and `bg` to an index in 0-15, sets
/// [`Movie::palette_rgb`] to the sixteen colours chosen, and moves the movie to
/// [`Palette::Ansi16`].
///
/// Does nothing to a movie that is already sixteen-colour: its indices mean the
/// console's own palette, and replacing that palette would change colours the
/// author picked by name. A theme that says "red" wants the console's red.
///
/// Returns how many distinct colours the art used before, which is worth printing:
/// the number is how much was given up, and it is the difference between "fitted
/// 2 colours into 16" and "fitted 180".
pub fn to_sixteen(movie: &mut Movie) -> Option<usize> {
    if movie.palette == Palette::Ansi16 {
        return None;
    }

    // Weighted by cells drawn, not by how many ops mention a colour. An op is a
    // run, and a run of 200 cells is 200 cells of that colour on the screen --
    // weighting by ops would let a hundred one-cell specks outvote the
    // background of the whole canvas.
    let mut foreground = Census::new();
    let mut background = Census::new();
    for op in &movie.ops {
        // One op is one cell here. Runs are built by the encoder, after this.
        foreground.add(rgb_of_xterm(op.fg), 1);
        background.add(rgb_of_xterm(op.bg), 1);
    }
    let distinct = foreground.distinct().union(&background.distinct()).count();

    // Backgrounds first, and only as many slots as there are distinct
    // backgrounds. Art on a single black background would otherwise spend eight
    // of its sixteen slots on eight shades of black and leave eight for
    // everything that is actually drawn.
    let wanted = background.distinct_count().clamp(1, BACKGROUND_SLOTS);
    let lows = median_cut(&background.into_vec(), wanted);
    let highs = median_cut(&foreground.into_vec(), 16usize.saturating_sub(lows.len()));

    let mut chosen = [[0u8; 3]; 16];
    for (place, rgb) in chosen.iter_mut().zip(lows.iter().chain(highs.iter())) {
        *place = [rgb.0, rgb.1, rgb.2];
    }

    // A background may only name the first `lows.len()` slots, because those are
    // the ones below eight that were filled. A foreground may name any of the
    // sixteen -- the colours chosen for backgrounds are usually the art's
    // dominant ones, and are as useful in front as behind.
    let background_slots = lows.len();
    for op in &mut movie.ops {
        op.fg = nearest(&chosen, rgb_of_xterm(op.fg), 0..16);
        op.bg = nearest(&chosen, rgb_of_xterm(op.bg), 0..background_slots);
    }

    movie.palette = Palette::Ansi16;
    movie.palette_rgb = Some(chosen);
    Some(distinct)
}

/// The slot in `palette[range]` closest to `rgb`.
fn nearest(palette: &[[u8; 3]; 16], rgb: (u8, u8, u8), range: std::ops::Range<usize>) -> u8 {
    let mut best = 0u8;
    let mut best_distance = u64::MAX;
    for slot in range {
        let Some(candidate) = palette.get(slot) else { continue };
        let distance = crate::palette::distance(rgb, (candidate[0], candidate[1], candidate[2]));
        if distance < best_distance {
            best_distance = distance;
            best = u8::try_from(slot).unwrap_or(0);
        }
    }
    best
}

/// How many cells are drawn in each colour.
struct Census {
    counts: std::collections::BTreeMap<(u8, u8, u8), u64>,
}

impl Census {
    fn new() -> Self {
        Self { counts: std::collections::BTreeMap::new() }
    }

    fn add(&mut self, rgb: (u8, u8, u8), cells: u64) {
        let slot = self.counts.entry(rgb).or_insert(0);
        *slot = slot.saturating_add(cells);
    }

    fn distinct(&self) -> std::collections::BTreeSet<(u8, u8, u8)> {
        self.counts.keys().copied().collect()
    }

    fn distinct_count(&self) -> usize {
        self.counts.len()
    }

    fn into_vec(self) -> Vec<Weighted> {
        self.counts.into_iter().collect()
    }
}

/// Median cut: split the colours into `want` boxes, each represented by its mean.
///
/// The classic algorithm, and chosen over k-means for being deterministic without
/// a seed -- building the same theme twice has to give the same bytes, or a
/// distribution's reproducible builds fail on a file nobody edited.
///
/// Repeatedly takes the box with the widest spread in any one channel and splits it
/// at the weighted median of that channel. Splitting the widest box keeps the error
/// even, and splitting at the median rather than the midpoint puts the boundary
/// where the colours are rather than where the arithmetic is: a picture that is 90%
/// dark and 10% bright gets more of its slots spent on the dark.
fn median_cut(colours: &[Weighted], want: usize) -> Vec<(u8, u8, u8)> {
    if colours.is_empty() || want == 0 {
        return Vec::new();
    }
    let mut boxes: Vec<Vec<Weighted>> = vec![colours.to_vec()];

    while boxes.len() < want {
        // The box worth splitting: widest spread, and more than one colour in it.
        let Some((index, channel)) = boxes
            .iter()
            .enumerate()
            .filter(|(_, box_)| box_.len() > 1)
            .map(|(index, box_)| {
                let (channel, spread) = widest(box_);
                let score = total_weight(box_).saturating_mul(u64::from(spread));
                (score, index, channel)
            })
            .max()
            .map(|(_, index, channel)| (index, channel))
        else {
            // Every box holds one colour: the art has fewer distinct colours
            // than slots asked for, and the rest would be duplicates.
            break;
        };

        let Some(box_) = boxes.get_mut(index) else { break };
        box_.sort_by_key(|(rgb, _)| channel_of(*rgb, channel));
        let half = total_weight(box_).checked_div(2).unwrap_or(0);
        let mut running = 0u64;
        let mut split = 0usize;
        for (position, (_, weight)) in box_.iter().enumerate() {
            running = running.saturating_add(*weight);
            if running > half {
                split = position;
                break;
            }
        }
        // Both halves must be non-empty, or the loop never terminates: a box
        // whose first colour already carries more than half the weight would
        // otherwise split into nothing and itself, forever.
        let split = split.max(1).min(box_.len().saturating_sub(1));
        let tail = box_.split_off(split);
        boxes.push(tail);
    }

    boxes.iter().map(|box_| mean(box_)).collect()
}

/// Which channel this box is most spread across, and by how much.
fn widest(box_: &[Weighted]) -> (usize, u8) {
    let mut best = (0usize, 0u8);
    for channel in 0..3 {
        let values = box_.iter().map(|(rgb, _)| channel_of(*rgb, channel));
        let low = values.clone().min().unwrap_or(0);
        let high = values.max().unwrap_or(0);
        let spread = high.saturating_sub(low);
        if spread > best.1 {
            best = (channel, spread);
        }
    }
    best
}

fn channel_of(rgb: (u8, u8, u8), channel: usize) -> u8 {
    match channel {
        0 => rgb.0,
        1 => rgb.1,
        _ => rgb.2,
    }
}

fn total_weight(box_: &[Weighted]) -> u64 {
    box_.iter().fold(0u64, |sum, (_, weight)| sum.saturating_add(*weight))
}

/// The colour that stands for a box: its cell-weighted mean.
fn mean(box_: &[Weighted]) -> (u8, u8, u8) {
    let total = total_weight(box_);
    if total == 0 {
        return (0, 0, 0);
    }
    let mut sums = [0u64; 3];
    for (rgb, weight) in box_ {
        for (channel, sum) in sums.iter_mut().enumerate() {
            let value = u64::from(channel_of(*rgb, channel)).saturating_mul(*weight);
            *sum = sum.saturating_add(value);
        }
    }
    let average = |sum: u64| u8::try_from(sum.checked_div(total).unwrap_or(0)).unwrap_or(255);
    let at = |channel: usize| average(sums.get(channel).copied().unwrap_or(0));
    (at(0), at(1), at(2))
}

#[cfg(test)]
mod tests {
    use super::{to_sixteen, BACKGROUND_SLOTS};
    use crate::palette::{distance, rgb_of_xterm};
    use raba_core::format::{Frame, Movie, Op, Palette, Scaling};

    /// A movie whose ops use the given `(fg, bg)` xterm indices.
    fn movie(palette: Palette, pairs: &[(u8, u8)]) -> Movie {
        let ops: Vec<Op> = pairs
            .iter()
            .enumerate()
            .map(|(cell, (fg, bg))| Op {
                cell: u32::try_from(cell).unwrap_or(0),
                ch: '#',
                fg: *fg,
                bg: *bg,
            })
            .collect();
        let count = u32::try_from(ops.len()).unwrap_or(0);
        Movie {
            columns: 64,
            lines: 16,
            palette,
            scaling: Scaling::Crop,
            looping: true,
            palette_rgb: None,
            frames: vec![Frame { delay_ms: 100, op_start: 0, op_count: count }],
            ops,
        }
    }

    /// Every index the art ends up using must be one the console has, and every
    /// background must be one it can show *as a background*.
    #[test]
    fn backgrounds_stay_in_the_low_slots() {
        // Spread across the cube, so the clustering has real work to do and the
        // backgrounds are not accidentally all in range already.
        let pairs: Vec<(u8, u8)> =
            (16u8..=231).map(|index| (index, index.wrapping_add(37).max(16))).collect();
        let mut art = movie(Palette::Xterm256, &pairs);
        assert!(to_sixteen(&mut art).is_some());

        for op in &art.ops {
            assert!(op.fg < 16, "foreground {} is not a console colour", op.fg);
            assert!(
                usize::from(op.bg) < BACKGROUND_SLOTS,
                "background {} is past slot 7, where the attribute byte means blink",
                op.bg
            );
        }
        assert_eq!(art.palette, Palette::Ansi16);
        assert!(art.palette_rgb.is_some());
    }

    /// Sixteen-colour art means the console's own sixteen. Replacing them would
    /// repaint a theme whose author picked colours by name.
    #[test]
    fn leaves_sixteen_colour_art_alone() {
        let pairs = [(1u8, 0u8), (2, 0), (7, 4)];
        let mut art = movie(Palette::Ansi16, &pairs);
        let before = art.ops.clone();
        assert_eq!(to_sixteen(&mut art), None);
        assert_eq!(art.ops, before);
        assert_eq!(art.palette_rgb, None);
    }

    /// Art already within sixteen colours comes back exact: clustering must not
    /// lose a colour it had room for.
    #[test]
    fn few_colours_survive_exactly() {
        // Six foregrounds and two backgrounds: eight distinct, well inside the
        // sixteen slots, so every one should be reproduced to the byte.
        let pairs = [(196u8, 16u8), (46, 16), (21, 16), (226, 17), (51, 17), (201, 17)];
        let mut art = movie(Palette::Xterm256, &pairs);
        let before: Vec<(u8, u8)> = art.ops.iter().map(|op| (op.fg, op.bg)).collect();
        assert_eq!(to_sixteen(&mut art), Some(8));

        assert!(art.palette_rgb.is_some(), "no palette was chosen");
        let chosen = art.palette_rgb.unwrap_or([[0u8; 3]; 16]);
        for (op, (fg, bg)) in art.ops.iter().zip(&before) {
            for (original, slot) in [(*fg, op.fg), (*bg, op.bg)] {
                let want = rgb_of_xterm(original);
                let got = chosen.get(usize::from(slot)).copied().unwrap_or([0; 3]);
                assert_eq!(
                    distance(want, (got[0], got[1], got[2])),
                    0,
                    "index {original} became {got:?}, which is not the colour it was"
                );
            }
        }
    }

    /// The same art twice is the same bytes twice.
    ///
    /// Not a style point: a distribution that rebuilds a theme and gets a
    /// different file fails a reproducible-build check on something nobody
    /// edited. It is why the clustering is median cut and not k-means.
    #[test]
    fn is_deterministic() {
        let pairs: Vec<(u8, u8)> =
            (16u8..=231).map(|index| (index, index.wrapping_mul(7).max(16))).collect();
        let mut first = movie(Palette::Xterm256, &pairs);
        let mut second = movie(Palette::Xterm256, &pairs);
        to_sixteen(&mut first);
        to_sixteen(&mut second);
        assert_eq!(first.palette_rgb, second.palette_rgb);
        assert_eq!(first.ops, second.ops);
    }

    /// Art with one background spends one slot on it, not eight.
    #[test]
    fn a_single_background_does_not_eat_half_the_palette() {
        let pairs: Vec<(u8, u8)> = (16u8..=231).map(|index| (index, 0u8)).collect();
        let mut art = movie(Palette::Xterm256, &pairs);
        to_sixteen(&mut art);
        for op in &art.ops {
            assert_eq!(op.bg, 0, "the only background should be the only low slot used");
        }
        // Fifteen slots left for the foregrounds, so they should be well spread
        // rather than crowded into eight.
        assert!(art.palette_rgb.is_some(), "no palette was chosen");
        let chosen = art.palette_rgb.unwrap_or([[0u8; 3]; 16]);
        let distinct: std::collections::BTreeSet<[u8; 3]> = chosen.iter().copied().collect();
        assert!(distinct.len() >= 12, "only {} distinct colours chosen", distinct.len());
    }
}
