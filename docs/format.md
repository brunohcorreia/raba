# The `.raba` animation format

> **Implemented and frozen at version 1.** This describes what `raba-core` reads and
> writes, verified by the round-trip property test.

RABA has its own animation format and depends on no external program at runtime.

## Why not just use `.dur`

`.dur` is a good authoring format and a poor runtime format for this specific program.

| | `.dur` | what boot needs |
|---|---|---|
| encoding | gzipped JSON | fixed-size records |
| memory | unknown until decompressed | known from the header |
| hostile input | a gzip bomb is an OOM at boot | structurally impossible |
| static logo + spinner | every frame stores every cell | deltas |
| parser | JSON + inflate (a dependency) | ~300 lines, no dependencies |
| stability | changed between v7 and v8 | ours |
| size, `themes/arch` | 768 bytes | 1,640 bytes |

The hostile-input row is the decisive one. A corrupt or hostile `.dur` can decompress
to gigabytes; early in boot, as root, with no swap, that is an unbootable machine. A
format whose total size is stated in a fixed header and validated before the first
allocation cannot express that failure.

Stability is the second. Tracking both Durdraw's format version and whatever a display
manager accepts is a maintenance cost with no return at run time.

Size is the one row `.dur` still wins, and it is worth being honest about how much.
A `.dur` is gzipped, so it will always beat an uncompressed format on art with any
redundancy in it — the question is only by how much, and whether the gap buys
anything. Under version 1 the gap was **12x** and the answer was no; version 2 took
it to roughly **2x**, which is what decompression costs when decompression is the
thing you are not willing to do early in boot. See
[the measurements below](#why-indices-and-two-kinds-of-frame).

## What goes in

`.raba` is the only thing `raba`(8) reads. Everything else is an input to
`raba-gen`, which is a build tool and may depend on anything.

| | what it is | how | keeps |
|---|---|---|---|
| **recipe `.toml`** | **the recommended one** | `raba-gen build` | colours, spinner, caption, layout |
| `.dur` | Durdraw, gzipped JSON | `raba-gen convert` | frames, colours, delays, title, artist |
| `.ans` | ANSI art, SAUCE honoured | `raba-gen convert` | colours, SAUCE width and title |
| plain text | anything in a file | `raba-gen convert` | the characters, in one colour |
| `fastfetch:`*name* | the vendored logo database | `source =` in a recipe | art and its colour markers |
| `matrix`, `fire`, `life`, `colormix` | generated from a seed | `raba-gen generate` | reproducible from the seed alone |

**Write a recipe.** It is about ten lines, it is what belongs in a pull request,
and it is the only input that can describe a *theme* rather than a picture: a
logo, a spinner under it, a caption, and the colours each of them uses. The other
inputs produce one animation with no parts. A recipe is reviewed in the same diff
as the art, which is why `themes/` holds 51 of them and no `.raba` at all — the
built files are artifacts and are not committed.

Convert when the art already exists somewhere else. Durdraw is an ASCII animation
editor and is the right tool for drawing frames by hand; ANSI art is what the
scene has produced for thirty years; plain text covers a figlet banner or the
output of `cowsay`.

### How a file's kind is decided

By content, not by name, at `crates/raba-gen/src/main.rs:357`:

1. `--format dur|ansi|text`, if given, wins
2. the extension, if it is `.dur`, `.ans` or `.ansi`
3. gzip's magic bytes `1f 8b` → Durdraw
4. an `ESC [` anywhere in the file → ANSI art
5. otherwise plain text

So a `.nfo` full of escape sequences is read as ANSI art, which is what it is.

### Text that is not UTF-8

Plain text is decoded as UTF-8, and a file that is not valid UTF-8 is decoded as
CP437 instead. That is not a guess for its own sake: art predating UTF-8 is CP437
by default, and CP437's upper half is exactly the block and box characters the
console can draw. The same decoder handles the body of an ANSI file.

Tabs expand to eight columns. Nothing else is interpreted — in particular `$1`
is a dollar sign and a one. Colour markers are a *recipe* feature, because a file
written for something else may contain a dollar for its own reasons, and which
behaviour you get follows from which command you ran rather than from something
hidden in the file.

### Not accepted

Raster images (PNG, JPEG) are [issue #6](https://github.com/brunohcorreia/raba/issues/6)
and are the one real gap. GIF and APNG have the same answer as raster, with
frames. asciinema `.cast` is a terminal recording rather than a drawing: it
carries timing and a byte stream, so importing one means running a terminal
emulator over it, which is a larger thing than a converter. Plymouth themes are
PNG plus a script.

## Durdraw at authoring time

None of this rules out Durdraw. It is an ASCII animation editor, which is what a theme
author needs.

```sh
raba-gen convert art.dur   -o art.raba
raba-gen convert art.ans   -o art.raba      # ANSI art
raba-gen convert art.txt   -o art.raba      # plain text, static
raba-gen build  theme.toml -o theme.raba    # logo + spinner recipe
```

The distinction that matters:

> **Authoring time** may depend on anything. **Run time** depends on nothing.

`raba-gen` is a build tool. It never enters the initramfs and is never on the boot path.
If Durdraw changes its format, a converter breaks and gets fixed at leisure. Nobody's
machine stops booting.

## Design goals

1. **Bounded by construction.** Total memory is derivable from the header. A malformed
   file is rejected before allocation, not after.
2. **Validated once.** Every offset and length is checked at load. After that the
   renderer indexes without further checks.
3. **Small parser.** No compression, no JSON, no dependencies. Small enough to read in
   one sitting and to fuzz exhaustively.
4. **Delta frames.** A spinner over a static logo should cost a few cells per frame, not
   a full canvas.
5. **No clever tricks.** No self-referential offsets, no variable-length integers, no
   compression. Boring formats have boring bugs.

## Sketch

Little-endian throughout. A 32-byte header, two small tables, a frame table, then
the frames themselves.

```
header, 32 bytes
  0   magic           "RABA"           4
  4   version         u16              2    = 2
  6   flags           u16              2    bit 0: loop, bit 1: a palette follows
  8   columns         u16              2
 10   lines           u16              2
 12   frame_count     u32              4
 16   total_bytes     u32              4    must equal the file length
 20   palette         u8               1    0 = ANSI 16, 1 = xterm-256
 21   scaling         u8               1    0 = auto, 1 = resample, 2 = crop
 22   glyph_count     u16              2    distinct codepoints, 1..=256
 24   pair_count      u16              2    distinct colour pairs, 1..=256
 26   reserved        u16              2    must be zero
 28   crc32           u32              4    over everything after the header

glyph table, glyph_count entries of 4 bytes
  0   codepoint       u32              4    strictly ascending

colour pair table, pair_count entries of 2 bytes
  0   fg              u8               1
  1   bg              u8               1

palette table, 48 bytes, only when flags bit 1 is set
      sixteen entries of r, g, b

frame table, frame_count entries of 8 bytes
  0   delay_ms        u16              2    0 means use the movie frame rate
  2   kind            u8               1    0 = dense, 1 = runs
  3   reserved        u8               1    must be zero
  4   count           u32              4    dense: the cell count; runs: how many

frame bodies, concatenated in frame order
  dense, count entries of 2 bytes
    0   glyph         u8               1    index into the glyph table
    1   pair          u8               1    index into the colour pair table
  runs, count entries of 8 bytes
    0   cell          u32              4    line * columns + column
    4   length        u16              2    consecutive cells, at least 1
    6   glyph         u8               1
    7   pair          u8               1
```

### Why indices and two kinds of frame

Version 1 spent twelve bytes on every cell: a `u32` cell index, a `u32` codepoint,
two colour bytes and two reserved. Counted over the fifty-one themes in this
repository, the richest of them uses **50 distinct characters** and **6 distinct
colour pairs**. Thirty-two bits were addressing fifty values and sixteen bits of
colour were addressing six, on every cell, and the themes came to 476 KB.

An index into a per-movie table costs one byte. A frame that covers the whole
canvas then needs no cell index at all, because the cells are its order — that is
the dense form, two bytes a cell. A frame that changes a handful of cells keeps an
index and gains a run length, which is what a logo's blank margins and solid blocks
are made of. The encoder writes whichever is smaller for each frame.

| | version 1 | version 2 | |
|---|---|---|---|
| `themes/arch.raba` | 9,424 | 1,640 | 5.7x |
| `themes/void.raba` | 10,900 | 2,094 | 5.2x |
| all 51 themes | 476,640 | **78,704** | **6.06x** |

Nothing here is compression. Every length is still stated before the bytes it
describes, still checked in `u64` before anything is allocated, and the parser still
has no dependencies.

The arithmetic also prices the art. A detailed 200x60 picture cost 144,000 bytes a
frame under version 1 and costs 24,000 as a dense frame, which is the difference
between raster import being affordable and not.

### The palette

Sixteen RGB triples a theme wants the console to use, behind flags bit 1.

A console lets a program redefine its palette for one virtual terminal with
`ESC ] P n rrggbb` (`console_codes(4)`), so a theme gets *its own* sixteen
colours rather than more of them. Keeping them in the file means they travel into
an initramfs with the art — no second file for a hook to copy, and no way for the
two to disagree — and the boot binary parses nothing, because the escape is
already hexadecimal and these are already bytes.

**The sixteen are ordered, and the order is load-bearing.** A background reaches
only the first eight slots, so slots 0-7 are the colours the art uses behind
glyphs and 8-15 are foreground-only. A decoder must not reorder them.

`raba-gen convert --palette 16` sets the flag and writes the section, choosing
the sixteen from the art. Nothing else does: no recipe key sets a palette, so a
`.raba` built from a recipe always has the flag clear and means the console's own
sixteen. That asymmetry is deliberate — a recipe that says `color = 1` means the
console's red, and a recipe is written against the table in
[docs/colours.md](colours.md).

### scaling

What to do when the console is not the size the art was authored for. The renderer
has two answers and cannot pick between them from the bytes alone.

**Resampling** averages the coverage of a block of source cells into one output
cell and takes the nearest character on the shading ramp ` .·░▒▓█`. That is a true
statement about art whose characters mean *intensity*, and a false one about art
whose characters mean *things* — and both are written in the same seven characters.
A fire and a Game of Life board are indistinguishable by alphabet; `▓` is "hotter
than `▒`" in one and "a cell that died two generations ago" in the other.

**Cropping** centres the canvas and discards what hangs over the edge. It is right
for anything composed — a logo, a plasma with no subject, a board of oscillators —
and it never invents a cell that was not drawn.

So the file says which. `auto` guesses from the alphabet, resampling when every
character is on the ramp; that is the best a converter can do for art somebody else
authored, and it is what `raba-gen convert` writes. Everything RABA generates
itself states the answer outright, because it knows what it drew.

An unknown value is rejected rather than treated as `auto`: a later version could
add a mode, and guessing would draw somebody's art in a way they did not ask for,
without saying so.

Ceilings, enforced before any allocation: 16 MiB per file, 1024 columns, 1024 lines,
65535 frames. The op count is bounded by the file size rather than separately.

These bound a canvas. The screen a canvas is drawn on is bounded by total cells
rather than per axis, and may exceed 1024 in either direction; see
[console-size.md](console-size.md).

### Validation order

The order is the design, not an implementation detail:

1. at least 32 bytes
2. magic, then version
3. `total_bytes` against the real file length, and against the 16 MiB ceiling
4. canvas, frame count, table sizes and palette against their ceilings; scaling
   known; flags known; reserved fields zero
5. **the fixed sections** — do the two tables, the optional palette and the frame
   table fit inside the declared size?
6. CRC over the payload
7. the glyph table, strictly ascending and every entry a character; the colour pair
   table, every index inside the declared palette
8. **the frame table**, where each body's size is derived from its kind and count,
   and the running total must land exactly on `total_bytes`
9. *only now* expand the frames, one at a time: every run ascending, disjoint and
   inside the canvas, every index inside its table, and the op total checked against
   [`MAX_OPS`] before each frame is added

Steps 1–6 use 32 bytes and some arithmetic in `u64`. Nothing is allocated on a file
that is going to be rejected, which is the property that makes the gzip-bomb class
of failure inexpressible here.

### What bounds memory

Version 1 got this for free: ops were twelve bytes in the file and twelve bytes in
memory, so capping the file capped the allocation. A dense body is two bytes a cell
and becomes twelve bytes of `Op`, so file size alone no longer bounds anything.

The bound is therefore stated on the decoded side. `limits::MAX_OPS` is exactly the
number of ops a version 1 file of the maximum size could have carried, and the
decoder counts as it expands and stops there. One frame is bounded separately, by
the rule that runs ascend and do not overlap — which is why that rule is enforced
rather than assumed, and why the encoder refuses to reorder its input to satisfy it.

After decoding, every op's `cell` is inside the canvas, every frame's op range is inside
the op array, and every colour index exists in the palette. The renderer relies on all
three and does not check again — a guarantee the fuzz target asserts on every input it
accepts.

The colour check is rejection, not clamping. A renderer handed index 200 in a 16-colour
movie has no correct move: masking the high bits and clamping to the default are equally
arbitrary inventions, and both show the wrong pixel without saying so. Deciding it once,
here, where it can be reported with the offending op number, is the only version of this
that a theme author can act on. The check is against the *declared* palette rather than
a constant, so index 200 is malformed in one movie and ordinary in the next.

Frame 0 carries a full canvas. Later frames carry only changed cells. `raba-gen` emits a
periodic keyframe so a renderer can start mid-stream.

### Why a full byte per colour

The Linux console gives 16 foreground colours and 8 usable background colours — the high
background bit historically drives blink, not brightness. A byte each is more than the
console needs, and it is what the colour pair *table* holds; the cells themselves carry
a one-byte index into that table, so the generosity costs two bytes per distinct pair in
the whole movie rather than two bytes per cell. `raba-gen` downsamples 256-colour art at
build time so the runtime never carries a palette it cannot display; `palette = 1` exists
for preview in a capable terminal. See [colours.md](colours.md).

## What this buys

- The runtime parser has no dependencies, which removes the largest item from the
  dependency budget.
- `serde_json` and `flate2` both disappear, shrinking the binary that goes into an
  initramfs.
- The gzip bomb failure mode is gone, not mitigated.
- The format is ours, so an upstream release cannot break a boot.
- A fuzz target over a fixed-layout binary format reaches meaningful coverage quickly.
- A theme carries its own sixteen colours, which no interchange format has a field for.

## What this costs

- A converter to maintain per source format.
- Roughly twice the bytes of the same animation gzipped, which is the price of not
  decompressing anything early in boot.
- No existing editor writes `.raba` directly. `raba-gen convert` is the answer, and
  `raba --preview` closes the loop.
- One more thing to document and version.

The converters are the real cost, and also the cheapest code in the project: pure
functions, fully testable, and a failure in one is a build error rather than a boot
failure.
