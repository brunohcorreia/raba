# Which characters a console can draw

ASCII art is made of characters, and the Linux console can draw fewer of them than the
terminal you authored the art in. A character outside the loaded font is replaced and
**the kernel discards the original codepoint**, so there is no error, no fallback and no
way to recover at runtime. The art is simply wrong on the user's screen and right on
yours.

`raba-gen --check` is the only place this can be caught.

## Why the loaded font cannot be assumed

"What is in the console font" is the usual framing and the wrong one here, because
**RABA draws before anyone knows which font the console will end up with.**

The splash starts in the initramfs. `systemd-vconsole-setup`, or the distribution's
equivalent, runs `setfont` later — possibly while the animation is already playing, which
can change the glyphs under it mid-frame. So the only defensible rule is an intersection:

> **Safe** means present in the kernel's built-in font *and* in the fonts a distribution
> is likely to load over it.

The built-in font is CP437. The common replacements — `lat2-16`, `lat9w-16`, `ter-116n` —
all keep ASCII and the drawing characters, and all differ about everything else.

## Three levels

| level | what it means | examples |
|---|---|---|
| **safe** | draws on any console, before or after `setfont` | ASCII `0x20`–`0x7E`, `█ ▀ ▄ ▌ ▐ ░ ▒ ▓ ■`, box drawing `─ │ ┌ ┤ ╬ ═ ║` |
| **unreliable** | in the built-in font, missing from some that replace it | `é à ü ñ ç`, `α Γ π Σ Ω`, `∞ ≡ ± ≥ ÷ √`, `£ ¥ ½ ¬` |
| **unsafe** | not in a console font at all | braille `⠋ ⠙ ⠹`, quadrants `▘ ▝ ▖ ▗`, sextants, arrows `→ ←`, emoji, CJK, control characters |

### How many, exactly

| level | count | what it is |
|---|---|---|
| **safe** | **144** | 95 printable ASCII (`0x20`–`0x7E`) plus 49 CP437 drawing characters |
| **unreliable** | **250** | Latin-1 and Latin-A (`U+00A0`–`U+017F`), 224 of them, plus 26 CP437 symbols outside that block |
| **unsafe** | everything else | every other codepoint, including all control characters |

The 49 safe drawing characters, in full — this is the complete set beyond ASCII
that a theme can rely on:

```
─ │ ┌ ┐ └ ┘ ├ ┤ ┬ ┴ ┼
═ ║ ╒ ╓ ╔ ╕ ╖ ╗ ╘ ╙ ╚ ╛ ╜ ╝ ╞ ╟ ╠ ╡ ╢ ╣ ╤ ╥ ╦ ╧ ╨ ╩ ╪ ╫ ╬
▀ ▄ █ ▌ ▐ ░ ▒ ▓ ■
```

Nine of those are the ones art is actually made of: the four half blocks and the
full block give shape, and `░▒▓` plus space give a four-step shading ramp that
`Scaling::Auto` recognises. The other forty draw frames and tables.

The 26 unreliable symbols outside the Latin block are CP437's mathematics and
Greek: `ƒ Γ Θ Σ Φ Ω α δ ε π σ τ φ ⁿ ₧ ∙ √ ∞ ∩ ≈ ≡ ≤ ≥ ⌐ ⌠ ⌡`.

**Unreliable is the level that earns its place.** CP437's accented letters, Greek and
mathematical symbols work on most machines and stop working the moment `setfont` loads a
font that drops them. A boolean would have to call that either safe, which is a lie, or
unsafe, which would reject half the logos that render perfectly well. The author decides;
the validator reports.

### Characters that look safe and are not

**Braille.** The obvious choice for a smooth spinner, and the reason that idea died here:
at 256 codepoints a braille set would consume half the console's entire glyph budget,
which is exactly why distributions ship it as a separate console font package rather
than in the default.

**Quadrant and sextant blocks.** `▘▝▖▗` and the Symbols for Legacy Computing block are
what terminal art tools reach for to get sub-cell resolution. The full blocks `█▀▄▌▐` are
CP437 and safe; the quadrants sitting beside them in Unicode are not. Sextants were added
in 2019 and need a terminal like kitty or Ghostty — see [3d-logos.md](3d-logos.md), where
this decides which shading modes could ever work at boot.

This is not hypothetical. **Several fastfetch logos are drawn this way and cannot be used
at boot at all.** NixOS is the example: its current logo is quadrants, `nixos_small` is
sextants, and on a console both arrive as a logo full of holes. The fix is to find the
distribution's ASCII variant — `NixOS2`, in that case — which is what
[themes/README.md](../themes/README.md) tells a contributor to look for first.

## Why an unsafe glyph is a warning and a bad colour is an error

The decoder *rejects* a colour index outside its palette. It does *not* reject an unsafe
glyph. The difference is whether a correct fallback exists.

For a colour there is none. A renderer handed index 200 in a 16-colour palette can mask
the high bits or clamp to the default, and both are arbitrary inventions that show the
wrong pixel without saying so.

For a glyph there is one: draw a space. That is already what the renderer does with
control characters, which it filters at the last moment before writing — C1 `0x9B` is a
single-byte CSI on a terminal in 8-bit mode, so filtering `ESC` alone would not be
enough. A boot splash with one wrong character beats no boot splash.

So the glyph rule lives at authoring time, where it can be reported to someone who can
act on it, and the runtime degrades instead of failing. See [format.md](format.md) on the
validation the decoder does do.

## Checking

```sh
raba-gen --check theme.raba
```

Reports each problem character once, with how many cells use it and where it first
appears — worst first, so the top line is the one worth fixing. A logo drawn entirely in
braille is one finding with a large count, not four hundred findings.

`--allow-unsafe-glyphs` builds anyway. It exists for themes aimed at a console you
control, and it is the first thing to suspect when art looks wrong on someone else's
machine.

---

## Loading a font instead, and what that costs

All of the above follows from RABA not knowing which font is loaded. It could load
one itself — that is all `setfont`(8) does — and then it would know. The catch is
that a font with more than 256 glyphs costs the intensity bit and halves the
console to eight colours, and that the font has to be put back on every exit path.
See [console-size.md](console-size.md).

## See also

- [colours.md](colours.md) — the other half of a cell: sixteen colours and eight backgrounds
- [format.md](format.md) — what goes into a `.raba`, and which input format to use
