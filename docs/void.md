# Void Linux

> What RABA does on a runit machine — the init system with no ordering at all —
> and what that costs the splash.

## The machine these numbers come from

| | |
|---|---|
| Void | `void-x86_64-ROOTFS-20250202`, repository `current` |
| kernel | `linux-lts` 6.12.121_1 |
| libc | glibc |
| PID 1 | runit, with `runit-void` |
| initramfs | dracut, image `/boot/initramfs-6.12.121_1.img` |
| packages | xbps 0.60 |
| theme | `void.raba`, 4 frames, 45x20 |

Everything below was observed on that machine, through
[`scripts/rootfs-test.sh`](../scripts/rootfs-test.sh). Nothing here is inferred from
another distribution.

## Getting a Void machine at all

Void publishes live ISOs and rootfs tarballs and no cloud image, so
[tier 3b](development.md) cannot reach it; [tier 3d](development.md#tier-3d--a-machine-built-from-a-rootfs-tarball)
builds the machine instead. The `ROOTFS` tarball is `base-voidstrap`, which is the
smallest thing xbps can build on. Name the packages one at a time rather than pulling a
second base metapackage over it.

## What works without changes

The workspace builds with `make`, `gcc`, `rust`, `cargo` and `scdoc`. `make install`
places every file correctly, `raba --check` reports no problems, and `raba-setup` names
both dracut and runit.

dracut carries the splash into the initramfs with no configuration: the `50raba` module's
`check()` asks only that `raba` and `raba-setup` are installed. The image holds
`usr/bin/raba`, `usr/bin/raba-ctl`, `etc/raba/raba.conf`, `usr/share/raba/themes/void.raba`
and `var/lib/dracut/hooks/pre-trigger/10-raba-start.sh`.

## The initramfs instance does not survive `switch_root`

On Chimera, which builds with initramfs-tools, the splash started in the initramfs is
still running after the pivot and the service started by the init system finds the socket
taken and declines. **Here it is the other way round.** dracut kills what the initramfs
started before it pivots, so:

| | |
|---|---|
| in the initramfs | pid 242 draws from 137 ms, reaching frame 4 |
| at `switch_root` | the process is killed; `raba-ctl` reports `Connection reset by peer` |
| in the real root | the runit service starts pid 516, which reads `/run/raba.state` and continues from the frame the first one reached |

The splash is therefore continuous on screen and discontinuous in process. That is what
`/run/raba.state` is for, and this is the first machine in the suite where it is load-bearing
rather than a precaution.

## runit has no ordering, and that decides how the splash ends

`runsvdir` starts every enabled service at the same moment. There is no `after`, no
dependency, and no "last in the runlevel". There is no instant a service can be scheduled
at that means *the boot is done*.

### What not to wait for

`integration/init/runit/raba-quit/run` used to suggest waiting for whatever takes the
screen — `sv check agetty-tty1`, or a display manager. It reads as the obvious condition
and it is wrong on this init. Measured:

```
#   runit says raba is run
not ok 8 - both raba services ran and ended
not ok 9 - nothing of raba is left running  (pids 516)
```

The gettys were up a second into the boot, in parallel with everything else. The quit went
out before `raba` had bound its socket; `raba-ctl` exits 0 when nothing is listening,
because its callers are boot-time units that must not fail when the splash is absent; the
quit service then took itself down. The splash started a moment later and held tty15 for
the rest of the uptime.

### What to wait for instead

The splash's own state, and not the init's. `Boot.Timeout` moves it to `revealed` — the
console is handed back and the art is cleared — and deliberately leaves the process alive
so that a boot which resumes can take the screen back. Past that point the process is
holding a terminal nobody is looking at, and ending it is the whole job of the quit
service:

```sh
RABA_QUIT_WHEN='raba-ctl status | grep -q "phase: revealed"'
```

That is the shipped default. The splash lasts exactly as long as `Boot.Timeout` says, and
the quit service decides nothing about how long a splash is. `RABA_QUIT_WHEN` remains an
override, set in `/etc/sv/raba-quit/conf`, for a machine with a better condition.

The other honest way is not this service at all: call `raba-ctl quit --wait` from the `run`
script of whatever takes the screen. That names the event directly.

### Finishing, under a supervisor that has no such concept

`runsv` restarts a service that exits, and a boot splash that came back after the handoff
would draw over whatever took the screen. Both shipped scripts end with `sv down` —
[`raba/finish`](../integration/init/runit/raba/finish) for the splash,
`raba-quit/run` for the quit — which is how a run-once job spells finishing here. `down` is
therefore the state a finished RABA service is in, and a check that expects anything else
is reading runit wrong.

## Where the splash lands

```
terminal=15
previous=1
theme=/usr/share/raba/themes/void.raba
```

`Boot.Tty=auto` takes tty15; `runit-void` keeps agetty on tty1 through tty6. The art reads
back as 416 printable characters on tty15, and the six gettys take the screen when the
splash ends.
