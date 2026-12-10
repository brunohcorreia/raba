# Changelog

Dates are the day the tag was pushed. Versions follow [semantic
versioning](https://semver.org/), with the reservation that the `.raba` format and the
control protocol have version numbers of their own — see
[docs/format.md](docs/format.md) and [docs/protocol.md](docs/protocol.md).

## Unreleased

### Added

- **A theme can bring its own sixteen colours.** The `.raba` format has carried a
  palette field since version 2 without honouring it. `raba-gen convert
  --palette 16` now fills it, choosing sixteen colours from the art by median cut,
  and `raba(8)` loads them with `ESC ] P` before the first frame and restores the
  console's own with `ESC ] R` on every path that gives the terminal back. This
  changes which sixteen colours a theme draws in, not how many: a background still
  reaches only the first eight, so the chosen colours are ordered with the art's
  backgrounds in the low slots. Art that already fits in sixteen is reproduced
  exactly; a 113-colour animation measured 2.3 times closer to its original colours
  than the same art fitted to the console's defaults. Closes
  [issue #7](https://github.com/brunohcorreia/raba/issues/7).
- **`raba --preview --at <cols>x<lines>`** lays a theme out for a console of that
  size instead of the terminal doing the showing, so art authored for 240x67 can be
  checked at the 80x25 `raba(8)` falls back to. It warns separately about art that
  will not fit the layout and a layout that will not fit the window, which are
  different problems with different fixes.
- **`raba-gen --check` prints a theme's palette** when it carries one, in the two
  groups the attribute byte creates: the eight slots a background can reach, and
  the eight that are foreground-only.
- **A benchmark against Plymouth**, run with `scripts/benchmark.sh`. One machine,
  a no-splash baseline in every run, interleaved repetitions, and medians with
  their ranges — the rules are in [docs/benchmark.md](docs/benchmark.md) and come
  before the results, because the README's claim that Plymouth's reputation is
  partly a measurement artefact has to be held to the standard it implies. The
  size figure is the one that does not depend on a boot: RABA adds 292 KiB to an
  initramfs where Plymouth adds 3.39 MiB. On timing, RABA draws first and both
  splashes' effect on total boot time overlaps the baseline, so neither is
  reported as costing anything. The document also records what the method cannot
  do — the start time is a file's mtime and not a frame on screen, only Plymouth
  gets a memory figure, and the case RABA exists for is a slow GPU driver that
  QEMU cannot reproduce.

- **The splash leaves the screen on init systems that are not systemd.**
  `raba-quit.service` had no counterpart, so everywhere else the splash revealed the
  console on `Boot.Timeout` and then stayed resident for the rest of the uptime,
  holding `/run/raba.sock`. Quit services now ship for OpenRC, dinit and s6. runit has
  no ordering and its file says so, offering a condition to wait for instead.
- **A tinyramfs hook**, for the fourth initramfs generator and the first one
  outside the three the distributions with the largest user counts use. tinyramfs
  is POSIX shell, is what the KISS family builds images with, and has real hooks:
  a build-time file that places the binary, the art and the frozen configuration,
  and an init-time file sourced before the root filesystem is mounted — the
  position dracut's `pre-trigger` gives. Two differences from the other three are
  written down rather than discovered. `hooks=` is evaluated in the order it is
  written and nothing enforces it, so `raba-setup` reports where `raba` sits
  relative to the device manager and `luks` and prints the corrected line. And
  tinyramfs writes the image named on its command line with no
  rebuild-everything mode, so it is deliberately not a `Generator`: `--apply`
  will not invent a path to overwrite. See [docs/integration.md](docs/integration.md).
- **Tier 3b covers Alpine and Gentoo.** Alpine is the first distribution in the suite
  that does not run systemd — musl, busybox init, OpenRC — and the first boot of that
  path produced six defects. Gentoo builds from an image with no Rust installed. See
  [docs/alpine.md](docs/alpine.md).
- **A tier that builds a machine from a rootfs tarball**, `scripts/rootfs-test.sh`, for
  the distributions that publish no cloud image and so can never be in tier 3b — which is
  every dinit, runit and s6 machine there is. The first of them is Chimera Linux: musl,
  dinit, clang, a FreeBSD-derived userland and no GNU make at all. Like every other tier
  it needs no root on the host. See [docs/chimera.md](docs/chimera.md) and
  [docs/void.md](docs/void.md). The second machine is Void: runit, dracut, glibc, and the
  last init system RABA shipped files for without ever having booted one.
- **Tier 3b covers Ubuntu 26.04 LTS**, which is Debian's initramfs generator and
  Debian's init on somebody else's coreutils: that release replaced GNU's with
  uutils' Rust rewrite for every command RABA's build-time hooks use except `cp`.
  It is also the second distribution whose own `cargo` decides the minimum Rust
  version, after Debian's. See [docs/development.md](docs/development.md).

### Changed

- **The `.raba` format is version 2, and a theme is six times smaller.** Version 1
  spent twelve bytes on every cell drawn: a `u32` cell index, a `u32` codepoint, two
  colour bytes and two reserved. Measured across the fifty-one themes here, the
  richest of them uses 50 distinct characters and 6 distinct colour pairs — so
  thirty-two bits addressed fifty values and sixteen bits of colour addressed six.
  A movie now carries a glyph table and a colour pair table and each cell carries a
  one-byte index into each, and a frame is written either dense, as two bytes a cell
  with no indices at all, or as runs of identical cells, whichever is smaller. The
  themes went from 476,640 bytes to 78,704. Nothing here is compression and the
  parser still has no dependencies; the bound on memory moved from the file size to
  an explicit ceiling on decoded cells, which is what a dense body being two bytes
  and twelve bytes at once requires. The header also gained room for sixteen RGB
  triples, so a theme can bring its own palette without another version. See
  [docs/format.md](docs/format.md).
- **The minimum Rust version is 1.75, down from 1.85, and it was measured.** The
  old pin was a stable release's number rather than anything the code needed; the
  real constraint was `toml` 1, whose own dependencies require edition 2024 and so
  Cargo 1.85, and `raba-gen` uses none of what `toml` 1 added over 0.8. Five
  conveniences went with it — `&raw const`, `reason =` on a lint attribute,
  `iter::repeat_n`, `const fn` taking `&mut self`, `Option::is_none_or` — each
  replaced by what it is sugar for. `Cargo.lock` is back to format 3, because
  format 4 fails a `--locked` build on any Cargo before 1.78 before a crate is
  compiled, and `.cargo/config.toml` keeps `cargo update` from resolving past the
  pin. The CI job that was supposed to catch all of this checked neither the
  lockfile nor the test targets, and now does both. The whole workspace and all
  888 tests build and pass on 1.75.0, which is what Ubuntu 24.04 LTS ships and
  what it is supported with until 2029. See
  [docs/compatibility.md](docs/compatibility.md), rule 9.
- **The Makefile separates installing from developing.** `make` built the whole
  workspace, so anybody packaging RABA also compiled `raba-vmtest`, the QEMU test
  harness, which is never installed and whose dependencies are nobody's business
  at package time. The first half of the file now builds and installs exactly the
  four binaries that ship; the second half holds the test tiers and the linters,
  depends on nothing in the first, and is listed separately by `make help`. The
  boot binary is byte-for-byte what it was.
- **The AUR package declares `x86_64` only.** It also claimed `aarch64`, which no
  test tier has ever started. Nothing in RABA is x86-specific and the claim may
  well be true; it is removed because it was never checked, and
  [docs/compatibility.md](docs/compatibility.md) now says what an architecture has
  to do to be listed.

- **`Boot.Tty=auto` takes the highest free terminal rather than the lowest.**
  `VT_OPENQRY` reports a terminal that is free when it is called and reserves nothing,
  so a splash that starts before the gettys do is handed a terminal `inittab` is about
  to claim. The choice now comes from the allocation mask `VT_GETSTATE` reports, from
  the top down, which keeps the splash out of the range getty tables and greeters name.
  `VT_OPENQRY` remains the fallback. This lowers the chance of a collision; nothing
  reserves a terminal, and the documentation no longer says otherwise.
- `raba-setup` detects the init system instead of printing `systemctl enable` on every
  machine, and reports `mkinitfs` — which cannot carry RABA into an image — where it
  finds it. Under dinit it now also prints the `dinitctl enable` that puts the service
  in the boot bundle; installing the file enables nothing on its own.
- **The runit quit service waits for the splash instead of for the boot.** It took a
  condition to poll and suggested naming whatever takes the screen — a getty, a display
  manager. `runsvdir` starts every enabled service at the same instant, so that condition
  is true a second into the boot: on Void the quit went out before `raba` had bound its
  socket, `raba-ctl` exited 0 because nothing was listening, the service took itself down,
  and the splash held a terminal for the rest of the uptime. It now waits for the splash's
  own `phase: revealed`, which is the moment the console has been handed back and the
  process is all that is left of it. `RABA_QUIT_WHEN` remains an override and is now read
  from `/etc/sv/raba-quit/conf`, which the script sources; before this there was no way to
  set it at all, and with nothing set the service did nothing.
- `raba-setup` no longer tells a runit machine to `cp -r` the whole `runit/` directory into
  `/etc/sv/raba/`. That directory holds the quit service's script too, so the copy put
  `raba-quit-run` inside the splash's own service directory, where `runsv` ignores it.
- **`serde_json` moves to 1.0.157 and `serde` to 1.0.230.** Three advisories were
  filed against the `serde_json` releases the lockfile named — RUSTSEC-2026-0649,
  -0650 and -0659 — and `serde` 1.0.229 was yanked. None of the three is reachable
  from RABA: they need `serde_json::Value`, a `RawValue`, or a map keyed on `bool`,
  and `raba-gen` reads `.dur` files into typed structs using none of them. The bump
  is for the dependency audit, not for a defect anyone can trigger. Neither crate is
  linked into the boot binary; both exist only in the authoring tool, which never
  enters an initramfs.

### Fixed

- **The dinit service file could not start on Chimera**, the first distribution its
  own header names. It declared `depends-on = early-filesystems`; Chimera's targets are
  `early-root-rw.target` and `early-console.target`, and `depends-on` fails a service
  whose dependency cannot be loaded. The ordering is now `after`/`before`, which
  `dinit-service(5)` documents as doing nothing when the named service is absent — so
  one file can order itself on machines whose target names it cannot know.
- **A console that changed size showed the splash twice.** A mode change does not
  empty the console: the kernel keeps the character cells and re-renders them into the
  new geometry. The splash forgot what it had drawn, so the next frame was written out
  in full — but "in full" covers the cells the new layout uses, and every cell the old
  one lit outside that rectangle stayed lit. The console is now erased when its size
  changes. Visible wherever the kernel hands the console from a BIOS or EFI text mode to
  fbcon mid-boot, which is most machines with a graphics driver outside the initramfs;
  measured on Chimera, going from 80x25 to 160x50.
- A console larger than 1024 cells in either axis now gets a splash. The format's
  canvas limits were applied to the screen grid as well, so `Player::new` returned
  `None` and `play` drew nothing. Screen grids are now bounded by total cells
  (`limits::MAX_SCREEN_CELLS`, 1024 × 1024) and accept any shape within that; past
  it each axis is clamped to 1024. See [docs/console-size.md](docs/console-size.md).

## 0.1.0 — 13 November 2026

The first release. A boot splash that plays an ASCII animation from inside the
initramfs, across `switch_root`, and gets out of the way when the display manager takes
the screen.

### What it does

- **`raba`** — the splash. Takes a free virtual terminal with `VT_OPENQRY`, plays a
  `.raba` animation on it, and restores what was there. Never hardcodes tty1.
- **`raba-ctl`** — `deactivate`, `quit`, `quit --wait`, `message`, `ping`, `status`.
  Exits 0 when no instance is running, so a display manager ordered after it cannot
  fail to start because the splash was absent.
- **`raba-setup`** — shows what it would change and changes nothing, until `--apply`.
  It will not edit configuration owned by another package and will not enable services
  on install.
- **`raba-gen`** — builds a `.raba` from a ten-line TOML recipe and a text file, and
  imports Durdraw `.dur` v7 and v8.
- **50 logo themes** plus the generic fallback, art and colours from fastfetch, covering the most-used distributions
  on desktop, server and gaming. Logos are the trademarks of their projects; see
  [themes/README.md](themes/README.md).

### Where it has been booted

Arch (mkinitcpio), Debian (initramfs-tools) and Fedora (dracut), installed from the
packages or from source with each distribution's own toolchain, booted in QEMU, and
checked from inside the guest: that the art was on the console, that nothing of ours
was left running, that the login prompt took the screen back. Plus, on each:

- **five power cuts** — `kill -9` to the virtual machine at 1.0, 1.6, 2.2, 3.0 and
  4.5 seconds, then the same disk booted again, asserting that the full check suite
  passes on the boot after the cut;
- **seven sabotage cases** — the binary deleted, every theme truncated, the
  configuration replaced with nonsense, a terminal that does not exist, a plain file at
  the control socket's path, a directory at the resume file's path — each asserting
  that the machine comes up anyway and that the reason is in the log, once, in words.

### Deliberately not in this release

- **No LUKS passphrase prompt.** On an encrypted root the splash gets out of the way
  and lets `systemd-cryptsetup` ask. Hiding and resuming around the prompt is the next
  substantial piece of work.
- **No init system but systemd is proven.** `integration/init/` ships service files for
  runit, OpenRC, s6 and dinit, written with care and never booted. Void is the first
  one that will be.
- **No Alpine.** The binary builds static against musl — `rustix` reaches the kernel
  through `linux-raw-sys`, with no C library — but there is no `mkinitfs` hook, so
  there is no early splash there.
- **No immutable distributions.** Nothing about `rpm-ostree`, ostree layering or a
  read-only `/usr` is implemented or designed.
- **The screen is handed to the display manager, not to the compositor.**
  `raba-quit.service` is ordered after `display-manager.service`, so the greeter takes
  the terminal and RABA leaves without restoring anything. Holding the animation past
  the greeter to a compositor's first frame is a different problem and is not solved.

### Size

| | |
|---|---|
| `raba`, static against musl | 521 KiB |
| `raba`, dynamic against glibc | 424 KiB |
| `raba-ctl` | 310 KiB |
| `raba-setup` | 437 KiB |
| all 50 logo themes together | 464 KiB, of which exactly one enters an initramfs |

Two direct dependencies outside the project's own crates: `rustix` for the VT ioctls
and `libc` for the signal mask, which between them pull in `bitflags` and
`linux-raw-sys` and nothing else. `rustix` reaches the kernel through `linux-raw-sys`
rather than a C library, which is why the static build needs no libc at all.
[DEPENDENCIES.md](DEPENDENCIES.md) justifies each one against the budget it is spent
from.

### If it goes wrong

`raba.enable=0` on the kernel command line, from your bootloader. It needs no working
RABA and no filesystem of ours. `man 8 raba` and
[docs/troubleshooting.md](docs/troubleshooting.md).
