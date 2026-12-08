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
| parser | JSON + inflate (a dependency) | ~150 lines, no dependencies |
| stability | changed between v7 and v8 | ours |

The hostile-input row is the decisive one. A corrupt or hostile `.dur` can decompress
to gigabytes; early in boot, as root, with no swap, that is an unbootable machine. A
format whose total size is stated in a fixed header and validated before the first
allocation cannot express that failure.

Stability is the second. Tracking both Durdraw's format version and whatever a display
manager accepts is a maintenance cost with no return at run time.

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

Little-endian throughout. A 32-byte header, a frame table, then cell operations.

```
header, 32 bytes
  0   magic           "RABA"           4
  4   version         u16              2
  6   flags           u16              2    bit 0: loop
  8   columns         u16              2
 10   lines           u16              2
 12   frame_count     u32              4
 16   total_bytes     u32              4    must equal the file length
 20   palette         u8               1    0 = ANSI 16, 1 = xterm-256
 21   scaling         u8               1    0 = auto, 1 = resample, 2 = crop
 22   reserved        u8 x2            2    must be zero
 24   op_count        u32              4    total across all frames
 28   crc32           u32              4    over everything after the header

frame table, frame_count entries of 8 bytes
  0   delay_ms        u16              2    0 means use the movie frame rate
  2   op_count        u16              2
  4   op_start        u32              4    index into the op array

op, 12 bytes
  0   cell            u32              4    line * columns + column
  4   codepoint       u32              4
  8   fg              u8               1
  9   bg              u8               1
 10   reserved        u16              2    must be zero
```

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
4. canvas, frame count and palette against their ceilings; scaling known; reserved fields zero
5. **the layout arithmetic** — do the declared counts add up to the declared size?
6. CRC over the payload
7. *only now* allocate, then check every frame's op range, and for every op: its cell
   against the canvas, its codepoint against Unicode, and its colours against the
   declared palette

Steps 1–6 use 32 bytes and some arithmetic in `u64`. Nothing is allocated on a file that
is going to be rejected, which is the property that makes the gzip-bomb class of failure
inexpressible here.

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
console needs, and it keeps the op at 12 bytes with clean alignment, which matters more
than the two bits it would save. `raba-gen` downsamples 256-colour art at build time so
the runtime never carries a palette it cannot display; `palette = 1` exists for preview
in a capable terminal.

## What this buys

- The runtime parser has no dependencies, which removes the largest item from the
  dependency budget.
- `serde_json` and `flate2` both disappear, shrinking the binary that goes into an
  initramfs.
- The gzip bomb failure mode is gone, not mitigated.
- The format is ours, so an upstream release cannot break a boot.
- A fuzz target over a fixed-layout binary format reaches meaningful coverage quickly.

## What this costs

- A converter to maintain per source format.
- No existing editor writes `.raba` directly. `raba-gen convert` is the answer, and
  `raba --preview` closes the loop.
- One more thing to document and version.

The converters are the real cost, and also the cheapest code in the project: pure
functions, fully testable, and a failure in one is a build error rather than a boot
failure.
