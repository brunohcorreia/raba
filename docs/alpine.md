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

## The two positions that do work

### dracut

Alpine packages dracut. RABA's dracut module already carries a non-systemd branch, which
installs `raba-start.sh` at `pre-trigger` priority 10 — udev is running, the console driver
has bound, and the root filesystem is still ahead. This is the only position on Alpine from
which the splash covers the whole boot.

It costs an initramfs generator the distribution does not use by default.

### OpenRC

`/usr/share/raba/init/openrc-raba` installs as `/etc/init.d/raba`. The service declares
`need localmount`, which places it in the `boot` runlevel; `sysinit` runs before
`localmount` and is not available to it.

The splash therefore starts **after** the kernel, after the initramfs, and after the
`sysinit` runlevel. Every boot message produced up to that point has already been printed.
This position is for machines that do not rebuild their initramfs, and it is visibly later.

## What the OpenRC path leaves unsolved

### Nothing sends `Quit`

`Boot.Timeout` reveals the console; it does not end the process. `Phase::Revealed` leaves
only on `Event::Quit`, so that a boot which resumes can take the screen back.

Under systemd, `raba-quit.service` sends that event. **Under OpenRC, runit, s6 and dinit,
nothing does.** `stop_pre` in the OpenRC service fires on `rc-service raba stop`, which no
boot performs.

The observed consequence: the splash holds the screen for the full `Boot.Timeout`, then
reveals the console and stays resident, holding `/run/raba.sock`, for the remaining uptime.
A later instance finds it on the socket and declines, correctly, forever.

### The service is modelled as a daemon that does not end

`command_background="yes"` has `start-stop-daemon` write `/run/raba-openrc.pid`. When RABA
does exit — which is the correct end of a splash — the pid file outlives it and
`rc-service raba status` reports `crashed`. `rc-status` shows the service in that state for
the rest of the boot.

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

## `raba-setup` does not describe this machine

| reported | actual |
|---|---|
| `initramfs: none found` | `mkinitfs`, which `machine::Generator` does not know |
| `/boot/initramfs-virt ... probably stale` | the image never carried RABA, and rebuilding it will not change that |
| `sudo systemctl enable raba-quit.service raba-quit-wait.service` | there is no systemd; `crates/raba-setup/src/main.rs` prints this line unconditionally |
| `not checked: lsblk is not installed` | correct, and the intended degradation |

## Options accepted and not honoured

`raba --check` lists them under `set, and not honoured by this version`. On this machine
that is `Log.Level`, which is why `/run/raba.log` is absent however the level is set: the
log file is written only for `raba.debug=1` and for `Outcome::Displaced`.

`Handoff.Mode` and `Handoff.RestoreTty` are on the same list. Restoring the previously
active terminal, with whatever was printed on it, is fixed behaviour in this version. On
Alpine that means the boot messages return to the screen when the splash ends, and
`Handoff.Mode=clear` is the setting that would address it.
