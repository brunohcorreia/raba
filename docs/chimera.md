# Chimera Linux

> What RABA does on a musl, dinit, BSD-userland system, and what has to be true for it
> to get there at all.

## The machine these numbers come from

| | |
|---|---|
| Chimera | `20261103` x86_64 bootstrap rootfs, `current/main` |
| kernel | `linux-lts` 6.18.66, `simpledrm` then `bochs-drm` bound |
| libc | musl |
| PID 1 | dinit 0.23.0, with `dinit-chimera` 0.99.25 |
| userland | chimerautils 15.1.2, derived from FreeBSD |
| compiler | clang 23.1.6; there is no host GCC |
| make | `gmake` 4.4.1 — Chimera has no `make` |
| initramfs | `initramfs-tools` 0.148.3 |
| Rust | 1.100.1, `rust` and `cargo` packages |
| apk | apk-tools 3.0.8 |

Everything below was observed on that machine, through
[`scripts/rootfs-test.sh`](../scripts/rootfs-test.sh). Nothing here is inferred from
another distribution.

## Getting a Chimera machine at all

Chimera publishes live ISOs and rootfs tarballs for x86_64 and nothing else — no disk
image, and no cloud-init anywhere. Tier 3b drives a guest through cloud-init, so it
cannot reach this distribution; [tier 3d](development.md#tier-3d--a-machine-built-from-a-rootfs-tarball)
builds the machine instead.

Use the **bootstrap** tarball, 8 MiB. The `full` one is 189 MiB and is a desktop: it
pins `llvm-libs` 22 for Mesa, which conflicts with the current `llvm-clang` the moment
anything is installed.

## What works without changes

The workspace builds from a clean checkout with `gmake`, `rust`, `cargo`, `scdoc`,
`clang` and `lld`. `gmake all` takes 1 minute 10 seconds for a release build of the six
crates. `gmake install` places every file correctly, `raba --check` reports no problems,
and `raba-setup` names both the initramfs generator and the init system.

**`gmake`, not `make`.** Chimera's userland is chimerautils, and it ships no GNU make
under any name; `gmake` is a separate package. A person following the README here types
`gmake all && sudo gmake install`.

**There is no bash either.** Nothing RABA installs needs one — the build, `raba --check`
and `raba-setup` all run on a machine that has never had bash on it. The test harness
does: `integration/tests/distro/check.sh` is shared with every other tier and is a bash
script, so `scripts/rootfs-test.sh` installs bash for its own benefit. The first run
without it booted correctly, drew the splash, started the check service, found no
interpreter, and ended as a silent timeout.

`install -Dm755` works. chimerautils' `install` is FreeBSD-derived but takes `-D` with
GNU's meaning — create the leading directories — rather than FreeBSD's, where `-D` names
a destdir and takes an argument. Nothing in the Makefile had to change for it.

## The initramfs carries the splash

`raba-setup` reports `initramfs-tools`, which is the same generator Debian and Ubuntu
use and which RABA already ships a hook and an `init-premount` script for. After
`update-initramfs -u` the image holds `usr/bin/raba`, `usr/bin/raba-ctl`,
`etc/raba/raba.conf`, the resolved theme and `scripts/init-premount/raba`.

The splash therefore starts in the initramfs, takes a terminal there, and survives
`switch_root` — the same path as on Debian, and the path the dinit service is *not* on.

### The dinit service is the second instance, and it declines

On a machine whose initramfs already started the splash, the `raba` service finds the
control socket taken and refuses:

```
raba: not drawing: another raba is already running
```

dinit then reports `[STOPPD] raba`, which is the service succeeding at the only thing
left for it to do. **This is the expected shape of a correct boot here**, not a failure,
and a check that reads `STOPPED` as a problem is reading it wrong. The service matters on
a machine with no initramfs, or one whose generator was never run.

### A finished service's state depends on how it was declared

dinit has no list of failed services to read, so a check asks each one in turn — and
what it should expect of the answer comes from the service file, not from the name:

| declaration | state once the service has finished |
|---|---|
| `type = process` | `STOPPED`, because dinit watches the process and it exits |
| `type = scripted` | `STARTED`, from the moment the command exits 0, and it stays there |

`raba` is a process and `raba-quit` is a script. Expecting `STOPPED` of both reported a
quit that had worked — `raba` stopped, the splash gone, the console handed back — as a
failed service.

### A transient complaint during `switch_root`

`/run/raba.early.log` holds one line on a healthy boot:

```
raba: could not write the resume state: /run/raba.state.new: No such file or directory
```

`/run` is writable when the `init-premount` script runs — the log it is writing to is
proof of that — and `/run/raba.state` is present and correct after the boot. The window
is `switch_root` itself, where the old root is being torn down. The splash recovers and
nothing downstream is missing; the line is noise in a log nobody reads unless something
else went wrong.

## dinit orders with `after`, never with `depends-on`

The three ordering keywords are not interchangeable, and the difference decides whether a
service starts at all. Measured on dinit 0.23.0:

| in the service file | the named service does not exist |
|---|---|
| `depends-on = X` | `Could not load service X`, then `Could not load service raba: could not load dependency` — **the service never starts** |
| `after = X` | ignored; the service starts normally |
| `before = X` | ignored; the service starts normally |

`dinit-service(5)` says as much of `after` and `before`: neither "by itself cause[s] the
named service to be loaded".

A service file that ships to more than one distribution cannot know their target names,
so [`integration/init/dinit-raba`](../integration/init/dinit-raba) uses only the two
keywords that cost nothing when a name is absent. It names Chimera's
`early-root-rw.target` and `early-console.target`, and both spellings of the login
service — `login.target` here, `login` elsewhere.

`dinitctl enable` is what puts a service in the boot bundle; installing the file does
nothing on its own. In a chroot, where there is no dinit to talk to, `dinitctl --offline
enable` links it and parses the description — so a file dinit would reject is rejected
there rather than at boot.

## The console changes size under the splash

Chimera boots into a BIOS text mode at 720x400 — an 80x25 console — and binds a
framebuffer a second or two later, at 1280x800, which is 160x50. The splash is already
drawing when that happens.

It is the clearest reproduction of this the suite has, and it found a defect: the
console was showing the splash **twice**, the live one centred in the new geometry and
the one from before the mode change still lit at the old coordinates. A mode change does
not empty the console — the kernel keeps the character cells and re-renders them into
the new geometry — and redrawing a frame in full only covers the cells the new layout
uses. The console is now erased when its size changes. See the CHANGELOG.

Nothing about this is particular to Chimera. It is reachable on any machine whose
graphics driver is not in the initramfs, which is the default on several of the
distributions in tier 3b; they did not show it because their consoles happen not to
change size while the splash is up.

## Where the splash lands

```
terminal=15
previous=1
phase=boot
theme=/usr/share/raba/themes/generic.raba
```

`Boot.Tty=auto` chooses from the top of the allocation mask down, so the splash takes
tty15 and `login.target`'s agetty keeps tty1. There is no `chimera.raba`; `Theme=auto`
resolves to `generic`.

The full lifecycle runs: `Boot.Timeout` moves the splash to `revealed` and leaves the
process alive, as designed, and `raba-ctl quit --wait` ends it with status 0.
