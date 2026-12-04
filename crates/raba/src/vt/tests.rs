//! Unit tests for [`super`].
//!
//! Its own file rather than a `mod tests` block inside the module it tests, so
//! that `scripts/coverage.sh` can leave it out: test code counted as covered
//! product code makes the only number anybody reads say the wrong thing. See
//! `docs/maintenance.md`.

use super::ioctl::highest_free;

/// Bit 0 is `tty0` and is always set; nothing else is allocated.
#[test]
fn an_idle_machine_gets_the_top_of_the_checkable_range() {
    assert_eq!(highest_free(0b1), Some(15));
}

/// The terminals an init system names are at the bottom, and taking the top
/// is the whole point: a `getty` arriving later on `tty1`..`tty6` does not
/// land on the terminal the splash chose. See `docs/alpine.md`.
#[test]
fn gettys_at_the_bottom_do_not_move_the_choice() {
    let alpine = 0b1 | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5) | (1 << 6);
    assert_eq!(highest_free(alpine), Some(15));
}

#[test]
fn an_allocated_top_steps_down_one() {
    assert_eq!(highest_free(0b1 | (1 << 15)), Some(14));
    assert_eq!(highest_free(0b1 | (1 << 15) | (1 << 14)), Some(13));
}

/// `tty0` is not a terminal to draw on, so a mask with only its bit set must
/// not be read as "`tty0` is free".
#[test]
fn tty0_is_never_the_answer() {
    assert_ne!(highest_free(0), Some(0));
    assert_eq!(highest_free(0), Some(15));
}

/// Every terminal the mask covers is allocated. The caller falls back to
/// `VT_OPENQRY`, which can still find one above the range.
#[test]
fn a_full_range_has_no_answer() {
    assert_eq!(highest_free(u16::MAX), None);
}

/// One free terminal in the middle is found, and found exactly.
#[test]
fn the_search_finds_a_single_gap() {
    let all_but_nine: u16 = !(1 << 9);
    assert_eq!(highest_free(all_but_nine), Some(9));
}
