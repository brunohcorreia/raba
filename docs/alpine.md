# Alpine Linux

> What RABA does on a musl, busybox-init, OpenRC system, and what it cannot do there.

## The machine these numbers come from

| | |
|---|---|
| Alpine | 3.24, `sys` install, BIOS boot |
| kernel | `7.3.7-1-virt`, `fbcon` bound, `/dev/fb0` present |
| libc | musl |
| PID 1 | busybox init |
| services | OpenRC |
| initramfs | `mkinitfs`, image `/boot/initramfs-virt` |
| Rust | 1.100.0, Alpine package |
| `raba` | 434 848 bytes, linked against the system musl |

Everything below was observed on that machine. Nothing here is inferred from another
distribution.

## In the test suite

`scripts/distro-test.sh --distro alpine` runs this unattended: it boots Alpine's
cloud-init image, builds from source with apk's own Rust, installs the OpenRC pair, and
reboots into a machine whose splash it then interrogates from the inside. All six checks
pass, the last of them reading 647 printable characters off tty15 against a theme that
holds 648.

Alpine is the only distribution in tier 3b that does not run systemd, and the only one
that could be: of the distributions without systemd, it alone publishes a bootable disk
image with cloud-init in it. Void, Chimera and Artix publish live ISOs and rootfs
tarballs, and Gentoo's two disk images both carry systemd. See
[development.md](development.md).

Several things about that tier had to change before Alpine could be in it. Each was an
assumption nobody had written down, and each had held only because every machine the tier
had ever booted was GNU userland under systemd:

- The service files the harness installs were systemd units, so the tier could only ever
  have tested the path that already worked.
- A write to `/dev/console` reaches the console the kernel calls preferred, which is the
  last `console=` on the command line. Alpine's image ends that list with `tty0`, so every
  marker the harness prints went to a screen instead of to the serial line it greps. The
  first Alpine run produced four complete boots and an empty log.
- **busybox has no `pgrep`.** The checks used it to ask what was running, and its absence
  is silent in both directions at once: "nothing of raba is left running" passed because
  nothing could be found, and "a login prompt is up" failed for the same reason, in the
  same run. The checks read `/proc/PID/comm` now, which needs nothing installed.
- **busybox's `tr` does not implement POSIX character classes.** `tr -cd '[:graph:]'`,
  which is how much ink was counted on a console, reads `[:graph:]` as the literal set
  `{[ : g r a p h ]}`. The Alpine logo contains exactly 32 of those eight characters, and
  32 is what three consecutive runs reported for a console the watcher had captured whole:
  8000 bytes with the logo in the middle of it. The count is now over explicit
  characters.
- **`/dev/vcs15` does not exist.** Alpine's `mdev` creates `/dev/vcs1` and stops, so
  reading the terminal RABA drew on failed with `No such file or directory` — which the
  check could not tell apart from a console that was blank. `vcs` is character major 7,
  minor *N*, so the harness makes the node and reads it.
- **No getty can be running while the check runs.** busybox init runs `/sbin/openrc
  default` as a `::wait:` entry and spawns the gettys in `/etc/inittab` only once it
  returns, so a check that runs inside the default runlevel is asking whether the screen
  was handed back before there was anything to hand it to. The OpenRC check service
  backgrounds itself and asks six seconds later.

## What works without changes

The workspace builds from a clean checkout with `git`, `build-base`, `musl-dev`, `rust`,
`cargo`, `scdoc` and `make`. No patch, no feature flag, no `cfg(target_os)`.

`raba --check` reports `problems: none`. Theme resolution finds `alpine.raba` through
`ID=` in os-release(5) with no special case, and the 4-frame, 40x22 theme decodes.
Acquiring a terminal, drawing, the control socket, conflict detection and the resume state
all behave as they do under glibc.

A stale `/run/raba.state` from an earlier boot is refused with its reason — `frame 4 of a
theme with 4` is a finished animation, not a resume point.

Running as a user who cannot open `/dev/tty0` fails with the path and the errno, and draws
nothing.

## The initramfs cannot start it

Alpine builds its initramfs with `mkinitfs`, and **`mkinitfs` has no hook**. This is a
property of the tool, not a gap in RABA's packaging.

| | |
|---|---|
| build time | `feature_files()` reads `<feature>.files` and `<feature>.modules` as data: one path per line, `#` only in column 1, globs expanded, directories recursed. No per-feature script is executed. |
| boot time | `initramfs-init` has no `source`, no hook directory and no equivalent of dracut's `inst_hook`. Its only handoff to outside code is `exec switch_root`. |

A `raba.files` feature can therefore place the binary and the art inside the image, and
nothing in the image will ever run them.

The only way to execute code in an Alpine initramfs is `mkinitfs -i`, which replaces
`/init` with a private copy of the distribution's init script. RABA does not ship one: a
fork of another project's boot script breaks on that project's next release, and it would
break the boot rather than the splash.

## Plymouth is packaged here and does not start

The limitation above is the distribution's, not RABA's. Alpine packages Plymouth, in
`community`, and on a stock install it produces no splash — for the same reason: an Alpine
initramfs has nothing that can start one.

`plymouth 26.134.222-r1` contains the daemon (`usr/sbin/plymouthd`), the client
(`usr/bin/plymouth`), the splash plugins and the framebuffer renderer, its own initramfs
tooling under `usr/libexec/plymouth/`, and `etc/plymouth/plymouthd.conf`. It contains no
`/etc/init.d` entry, so nothing starts the daemon under OpenRC, and `mkinitfs` has no
`plymouth` feature, so nothing puts it in the image. The tool the package installs for
rebuilding an initramfs, `plymouth-update-initrd`, is two lines long:

```sh
#!/bin/bash
dracut -f
```

A generator Alpine does not use by default, called through a shell Alpine does not install
by default.

The systemd units ship in a separate subpackage, `plymouth-systemd`, built with
`-Dsystemd-integration=false -Dsystemd-units=true`. The patch that added that option
records its purpose: postmarketOS builds Plymouth on Alpine, where systemd is unavailable
at build time, and ships the units for its own systemd edition. Alpine's Plymouth is
packaged for a derivative.

Where Plymouth does start on an Alpine-derived system, it starts from one of two positions.

| | |
|---|---|
| dracut | `dracut-modules` carries `45plymouth`. Its non-systemd branch installs `plymouth-pretrigger.sh` at `pre-trigger` priority 10 and `plymouth-newroot.sh` at `pre-pivot` priority 90. That is the slot and the priority [`integration/dracut/50raba`](../integration/dracut/50raba) uses for `raba-start.sh`. |
| another generator | postmarketOS replaces mkinitfs outright. `postmarketos-mkinitfs` declares `replaces="mkinitfs"` and carries an apk trigger on `/usr/share/plymouth/*`. |

The two splashes cross `switch_root` differently. `plymouth --newroot="$NEWROOT"` is a
handoff: the daemon keeps running and its root moves underneath it. RABA lets the
initramfs instance end and resumes from `/run/raba.state`. Whether a handoff would keep
that instance alive where dracut currently ends it is unmeasured — see [void.md](void.md).

## The two positions that do work

### dracut

Alpine packages dracut. RABA's dracut module already carries a non-systemd branch, which
installs `raba-start.sh` at `pre-trigger` priority 10 — udev is running, the console driver
has bound, and the root filesystem is still ahead. This is the only position on Alpine from
which the splash covers the whole boot.

It costs an initramfs generator the distribution does not use by default. It is also
the only position Plymouth has here.

### OpenRC

`/usr/share/raba/init/openrc-raba` installs as `/etc/init.d/raba`. The service declares
`need localmount`, which places it in the `boot` runlevel; `sysinit` runs before
`localmount` and is not available to it.

The splash therefore starts **after** the kernel, after the initramfs, and after the
`sysinit` runlevel. Every boot message produced up to that point has already been printed.
This position is for machines that do not rebuild their initramfs, and it is visibly later.

## How the splash ends here

`Boot.Timeout` reveals the console; it does not end the process. `Phase::Revealed` leaves
only on `Event::Quit`, so that a boot which resumes can take the screen back. Under
systemd `raba-quit.service` sends that event; here
[`integration/init/openrc-raba-quit`](../integration/init/openrc-raba-quit) does, from the
`default` runlevel with `after *`, which is as close to "the boot is done" as the runlevel
model gets.

It also runs `rc-service raba zap`. `openrc-raba` is `command_background="yes"` with a pid
file, and RABA exiting — the correct end of a splash — leaves that file behind with no
process under it, which OpenRC reports as `crashed` for the rest of the boot. `zap` is
OpenRC's own way of recording that a service ended on purpose.

`Boot.Timeout` remains the backstop. A machine that never reaches the `default` runlevel
gets its console back on the timeout rather than keeping a splash.

runit, which has no ordering at all, is answered differently: its quit service waits for
the splash's own `phase: revealed` rather than for anything the init can tell it. See
[void.md](void.md).

## `VT_OPENQRY` answers for the moment it is asked

`docs/risks.md` records `getty` on the same VT as a risk, with `VT_OPENQRY` as the
mitigation. **The mitigation is incomplete, and Alpine shows where.**

Alpine's `/etc/inittab` respawns `getty` on tty1 through tty6 and on ttyS0. busybox init
runs the `sysinit` entries, waits for `openrc default`, and only then starts the `respawn`
entries. RABA in the `boot` runlevel therefore asks the kernel for a free terminal **while
no getty exists**. The kernel answers honestly, and `inittab` later sends a getty to the
same terminal.

Observed with `Tty=auto`: the animation and a login prompt on one screen.

Observed with `Tty=7` — outside the range `inittab` uses — the collision does not occur:
the login appears only after the splash ends, and `/proc/<pid>/fd` shows `4 -> /dev/tty0`
for the ioctls and `5 -> /dev/tty7` for the drawing.

`VT_OPENQRY` reports a free terminal. It does not reserve one. Any program that opens a
terminal by name afterwards — `getty` from `inittab`, a TUI greeter from a unit file — is
unaffected by the call having been made.

## Alpine ships a splash of its own

`initramfs-init` starts `fbsplash` when `splash=` is on the kernel command line and an
image is found, with `setsid` and in the background, after the root filesystem is mounted.
It is a framebuffer splash and a competitor for the console in the same sense Plymouth is.

RABA's generic check applies: a terminal already in `KD_GRAPHICS` is a terminal RABA
yields. There is no named check for `fbsplash`, so the logged reason is the generic one.

Omitting `splash=` from the kernel command line leaves `fbsplash` unstarted;
`initramfs-init` parses `quiet` independently of it.

## What `raba-setup` says here

`mkinitfs` is reported but is not a `machine::Generator`, and the distinction is the
point: a `Generator` is something `--apply` can rebuild an image with, and `mkinitfs` has
no hook to rebuild one *into*. Naming it anyway is the difference between "this machine
has no initramfs" — which is false and sends a reader looking for the wrong thing — and
"this machine has one RABA cannot get into".

The init system is detected rather than assumed, so the commands printed under `then:`
are OpenRC's. `not checked: lsblk is not installed` is correct and is the intended
degradation.

## Options accepted and not honoured

`raba --check` lists them under `set, and not honoured by this version`. On this machine
that is `Log.Level`, which is why `/run/raba.log` is absent however the level is set: the
log file is written only for `raba.debug=1` and for `Outcome::Displaced`.

`Handoff.Mode` and `Handoff.RestoreTty` are on the same list. Restoring the previously
active terminal, with whatever was printed on it, is fixed behaviour in this version. On
Alpine that means the boot messages return to the screen when the splash ends, and
`Handoff.Mode=clear` is the setting that would address it.
