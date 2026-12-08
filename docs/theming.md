# Making a theme

Everything needed to build, preview, install and share a RABA theme, in the
order someone doing it for the first time needs it.

This is the guide. `raba-theme`(5) is the reference for every key, `raba-gen`(1)
for every command, and both are worth having open.

---

## Two files, and only one of them is yours

| | | |
|---|---|---|
| `mytheme.toml` | **the recipe** | what you write, edit and send in a pull request |
| `mytheme.raba` | **the built theme** | what `raba`(8) plays, and what goes in an initramfs |

The relationship is the one between a `.c` and a `.o`. The recipe is the source:
it names the art, the colours, the spinner and the timing. The `.raba` is the
object — a fixed-layout binary file with every colour resolved, every frame
composed and every glyph already checked.

Nobody edits a `.raba`. There is no editor for one and there does not need to be:
change the recipe and build again. This is why `themes/` in this repository holds
51 recipes and not a single `.raba`, and why `.gitignore` refuses them — a built
file committed next to a recipe is a file that will one day disagree with it.

## Where everything lives

**On the root filesystem**, installed by the packages:

```
/usr/bin/raba-gen                      the build tool
/usr/share/raba/themes/*.raba          the 50 logos            (package raba-themes)
/usr/share/raba/themes/generic.raba    the fallback            (package raba)
/usr/share/raba/raba.defaults          package defaults, never edited by hand
/etc/raba/raba.conf                    yours; the only file you edit
```

**Inside the initramfs**, put there by the hook when the image is built:

```
/usr/bin/raba                          the splash
/etc/raba/raba.conf                    a frozen copy, generated, every path resolved
/usr/share/raba/themes/<one>.raba      exactly one theme, at the same path it has on disk
```

**Which partition is the art on?** At boot, none. The initramfs is unpacked into
RAM by the kernel before any filesystem is mounted, so while the splash is
playing the theme exists only in memory. The *file* it came from is the initramfs
image itself, which lives next to the kernel — `/boot`, which on a UEFI machine
is often the EFI System Partition.

That is the single most important consequence of the design, and the one that
surprises people:

> **A theme change does not take effect until the initramfs is rebuilt.**

Copying a new `.raba` into `/usr/share/raba/themes` changes nothing about the
next boot. `raba-setup --set-theme <name>` edits `raba.conf` *and* rebuilds the
image, which is why it exists as one command. `raba-setup --check` reports an
image that has gone stale against the art on disk, and on Arch a pacman hook
reports it after every upgrade.

## The shortest theme that works

```toml
# mytheme.toml
[logo]
source = "inline"
art = """
   ___
  |o_o|
  |:_/|
"""
```

That is a complete recipe, and it builds a **static** theme: one frame, one
colour, no spinner. Omitting `[spinner]` is how you say you do not want one.

```toml
[spinner]
style = "ascii"
```

Two more lines and the logo has a spinner under it, in the logo's colour, at ten
frames a second.

```sh
raba-gen build mytheme.toml --preview     # play it here, in this terminal
raba-gen build mytheme.toml               # writes mytheme.raba beside it
```

`--preview` is the loop that makes this bearable. It plays the result in the
terminal you are sitting at, using the same renderer the boot splash uses, so
what you see is what the console will draw.

One thing it cannot show you is a console of a different size. Your terminal is
one shape; the machines a theme boots on are many, and `raba(8)` falls back to
80x25 when it cannot read the real size. `raba --preview --at <cols>x<lines>`
lays the art out for a console that size instead:

```sh
raba --preview mytheme.raba --at 80x25      # the fallback, the smallest case
raba --preview mytheme.raba --at 240x67     # 1920x1080 at an 8x16 font
```

A layout larger than your window is still drawn correctly and then folded by the
terminal, which says so — use a smaller font to see it whole.

## Where the art comes from

**Write it inline**, as above, for anything small.

**Point at a file**, which is what every shipped theme does:

```toml
[logo]
source = "file:mylogo.txt"
```

The path is relative to the recipe. Keeping art in its own file means a diff
shows the picture changing instead of a wall of quoted string.

**Take one from fastfetch.** RABA vendors fastfetch's logo database:

```sh
raba-gen --list-logos arch        # what is available under that name
```

```toml
[logo]
source = "fastfetch:arch"
```

Mind which variant. Several fastfetch logos are drawn in quadrant or sextant
characters, which a Linux console cannot draw at all — the current NixOS logo is
one, and arrives full of holes. Look for the ASCII variant first (`NixOS2`, in
that case). `raba-gen` tells you: the glyph check runs on every build and
refuses art a console cannot show.

**Convert something you already have.** `raba-gen convert` reads Durdraw `.dur`,
ANSI art `.ans`, and plain text, and decides which from the file's contents
rather than its name. See [format.md](format.md).

## Colours

A theme chooses **indices**, from the sixteen a Linux console has. Nine of them
can be named per logo, through the `$1`..`$9` markers in the art:

```
$1  ___
$1 |$2o_o$1|
$1 |$2:_/$1|
```

```toml
[logo]
colors = [14, 15]        # $1 is light cyan, $2 is white
default_color = 7        # anything outside a marker
background = 0
```

Three rules worth knowing before you spend an evening on this:

1. **Backgrounds are 0–7, not 0–15.** On a console the high background bit drives
   blinking, not brightness. `raba-gen` clamps and tells you.
2. **Markers are a recipe feature.** `raba-gen convert` takes a `$1` in a text
   file literally, because a dollar sign in somebody else's file is a dollar
   sign.
3. **The sixteen RGB values are the console's, not your terminal's.** A preview in
   a terminal emulator shows that emulator's idea of "blue". See
   [colours.md](colours.md) for the table and the whole story.

## Characters

144 characters are safe: 95 printable ASCII and 49 CP437 drawing characters.
Nine of those forty-nine are what art is actually made of — `█ ▀ ▄ ▌ ▐` for
shape, `░ ▒ ▓` plus a space for a four-step shading ramp.

Braille, quadrants, sextants, arrows and emoji are not safe, however good they
look in your terminal. The reason is that RABA draws *before anyone knows which
console font is loaded*: the splash starts inside the initramfs and `setfont`
runs later, possibly replacing the font under a running animation. See
[glyphs.md](glyphs.md).

The glyph check is an error, not a warning, and
`--allow-unsafe-glyphs` downgrades it — which is right for a theme you are only
ever going to preview in a terminal, and wrong for one that will boot a machine.

## Spinner, caption, canvas

```toml
[spinner]
style = "ascii"      # ascii, dots, bar, arc, blocks, custom
position = "below"   # above, below, left, right, overlay
gap = 1
color = 14

[text]
content = "starting"
position = "below"

[canvas]
framerate = 8
padding = 1
repeat = true
```

`style = "custom"` takes a `frames = [...]` list, padded to the widest. Every key
and its default is in `raba-theme`(5).

## Installing your own

```sh
raba-gen build mytheme.toml
sudo install -Dm644 mytheme.raba /usr/share/raba/themes/mytheme.raba
sudo raba-setup --set-theme mytheme
```

The third command is the one that matters: it writes `Theme=mytheme` into
`/etc/raba/raba.conf` and rebuilds the initramfs, which is the only way the
change reaches a boot.

To try it without installing anything, point at the file directly — a theme given
as a path is looked for exactly there:

```ini
[Boot]
Theme=/home/you/mytheme.raba
```

That still needs an image rebuild, and the file still has to be readable when the
hook runs, not when the machine boots.

## Contributing one

Send the **recipe and the art**, never the `.raba`. A pull request that adds
`themes/mydistro.toml` and `themes/mydistro.txt` is reviewable: the picture and
the colours are both in the diff. `make` builds every recipe in the directory, and
`themes/golden/*.txt` pins what each one renders to, so a change to a logo shows
up as a change to its golden file.

Logos are trademarks of the projects they belong to. `themes/README.md` says so
and ships with the art.

## When it does not look right

| | |
|---|---|
| nothing changed after I copied a theme in | the initramfs was not rebuilt — `raba-setup --set-theme` |
| holes where characters should be | unsafe glyphs; the build refuses these unless overridden |
| colours right in the terminal, wrong on the console | the terminal is not using the console's palette — [colours.md](colours.md) |
| a background that flashes | a background index above 7 — see above |
| the logo is cropped | the console is smaller than the art; see [console-size.md](console-size.md) |
| no splash at all | `raba --check` and `raba-setup --check` both say what was looked for |

## See also

- `raba-theme`(5) — every recipe key and its default
- `raba-gen`(1) — every command and option
- `raba.conf`(5) — the configuration a theme is selected in
- [colours.md](colours.md) — sixteen colours and eight backgrounds
- [glyphs.md](glyphs.md) — the 144 safe characters, and why the set is that small
- [format.md](format.md) — the input formats, and what a `.raba` is inside
- [console-size.md](console-size.md) — how big the grid is, and what decides it
