# Colours

A Linux virtual console gives sixteen foreground colours and eight background
colours. Not sixteen and sixteen, and not a number RABA chose — it is what the
hardware the console inherits from could address, and it is the ceiling on
everything below.

---

## Sixteen in front, eight behind

The console encodes a cell's colour in one byte: four bits of foreground, three
bits of background, one bit left over. On VGA that last bit drove blinking, and
the Linux console kept the behaviour.

So a background index of 9 is not bright red. It is red that flashes, and the
flashing is on the character, not the background. A splash that asks for a bright
background gets a strobing screen on somebody else's machine, and the author sees
nothing wrong on theirs — a terminal emulator reads the same byte as a sixteenth
background colour and renders it.

`raba-gen` therefore clamps backgrounds to 0–7 at build time and says what it
changed. The clamping is in the build tool rather than the renderer on purpose:
the generator knows the art is destined for a console, and it is the only one of
the two that can tell an author about it.

## The palette itself

These are the sixteen, as a Linux console draws them. They are *not* xterm's: the
two disagree on every hue, and xterm's blue is `0,0,238` where the console's is
`0,0,170`.

| | colour | RGB | | | colour | RGB |
|---|---|---|---|---|---|---|
| 0 | black | `0,0,0` | | 8 | dark grey | `85,85,85` |
| 1 | red | `170,0,0` | | 9 | light red | `255,85,85` |
| 2 | green | `0,170,0` | | 10 | light green | `85,255,85` |
| 3 | brown | `170,85,0` | | 11 | yellow | `255,255,85` |
| 4 | blue | `0,0,170` | | 12 | light blue | `85,85,255` |
| 5 | magenta | `170,0,170` | | 13 | light magenta | `255,85,255` |
| 6 | cyan | `0,170,170` | | 14 | light cyan | `85,255,255` |
| 7 | light grey | `170,170,170` | | 15 | white | `255,255,255` |

Indices 0–7 are the ones usable as a background. The table is
`CONSOLE_PALETTE` in `crates/raba-gen/src/palette.rs`, and it is what 256-colour
art is fitted against.

## What a theme can choose, and what it cannot

A theme chooses **indices**. It does not choose what those indices look like.

```toml
[logo]
colors = [14, 14]        # what $1 and $2 resolve to
background = 0
default_color = 7        # art outside any marker

[spinner]
color = 14
```

The `$1`..`$9` markers in the art select from `colors`, so a logo can use up to
nine colours plus its default, each one of the sixteen. Every character in the
art has its own foreground and background; there is no per-theme or per-frame
restriction beyond the sixteen and the eight.

What a theme **cannot** do today is change what index 4 looks like. The console
supports it — `console_codes(4)` defines `ESC ] P n rrggbb`, which rewrites one
palette entry for one virtual terminal — and doing it per theme is
[issue #7](https://github.com/brunohcorreia/raba/issues/7). Until that exists,
the sixteen RGB values above are what a user sees, whatever the theme says.

## 256 colours

The `.raba` format has a palette field with two values: `0` for the console's
sixteen, `1` for xterm-256. Both are real; only one of them is for booting.

256-colour art is accepted at authoring time because that is what Durdraw and
ANSI art tools produce, and refusing it would mean refusing most of the art that
exists. `raba-gen` fits it to sixteen when building a theme, choosing the nearest
colour in the console's palette rather than xterm's, and reports every index it
moved. `palette = 256` survives into a file only for `raba --preview` in a
terminal that can show it.

The practical rule: if the file is going into an initramfs, it is sixteen
colours by the time it gets there.

## Out of range is an error, not a clamp

The decoder checks every foreground and background index against the movie's
declared palette and rejects the file if one is outside it. It does not mask the
high bits and it does not substitute a default.

There is no correct fallback for a colour. Masking and clamping are equally
arbitrary inventions, and both draw the wrong thing without telling anyone. The
check is against the *declared* palette rather than a constant, so index 200 is
malformed in a sixteen-colour movie and ordinary in a 256-colour one — and
because it is caught at decode, it is reported with the offending op number,
which is something a theme author can act on.

This is the opposite of what happens to an unreliable glyph, and the difference
is whether a correct fallback exists. For a character there is one: draw a space.
See [glyphs.md](glyphs.md).

## See also

- [glyphs.md](glyphs.md) — which characters a console can draw
- [format.md](format.md) — where the palette field lives in a `.raba` file
- [ansi-support.md](ansi-support.md) — which SGR sequences the ANSI importer reads
- `console_codes(4)` — the kernel's own description of the palette escape
