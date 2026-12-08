# RABA against Plymouth

> What was measured, how, and what each number is allowed to be used for.
> Reproduce with `scripts/benchmark.sh`; re-read a finished run with
> `scripts/benchmark.sh --report-only`.

[README.md](../README.md) states that Plymouth's reputation for slowing boot is partly
a measurement artefact. A benchmark published alongside that sentence has to be held to
the standard the sentence implies, so the rules below come before the results.

## Rules

| rule | why |
|---|---|
| One machine | The kernel, the initramfs generator, the bootloader, the disk and the emulated hardware are identical for every number. Both splashes are installed together and the machine is switched between them between reboots. |
| A baseline in every run | Every cost is a difference against the same machine booting with no splash at all, measured in the same run. An absolute boot time is a property of the emulator and the host's load. |
| Interleaved repetitions | The plan is `none, plymouth, raba, none, plymouth, raba, …`, never three of one in a row, so drift in the host's load cannot land on one configuration. |
| systemd's timestamps, not `systemd-analyze blame` | Blame is recorded because the gap between it and the clock is one of the findings. It is never one of the numbers. |
| The median, with the range beside it | Three boots of a virtual machine do not support a mean. A range that overlaps the baseline's range is reported as "too close to call". |
| Each splash where its own project puts it | Plymouth goes after `base udev`, per the Arch wiki. RABA goes after `consolefont`, per [boot-order.md](boot-order.md). The placements are not equivalent and the report says so. |

Firmware and bootloader time is excluded. It is identical across the three
configurations and is the noisiest part of a QEMU boot, so including it would widen
every interval without distinguishing anything.

## What is measured

| measurement | method | what it is good for |
|---|---|---|
| boot time, three phases | `UserspaceTimestampMonotonic` and `FinishTimestampMonotonic` from systemd | the cost of each splash, as a difference against the baseline |
| initramfs size | `stat` on the generated image, per configuration | the claim most likely to hold, and the one hardest to argue with |
| when the splash started | mtime of the first file it writes to `/run`, against the clock the kernel booted with | an approximation of time-to-first-frame, symmetric between the two |
| peak resident memory | `VmRSS` sampled every 200 ms while the splash runs | Plymouth only — see below |
| `blame` against the clock | `systemd-analyze blame` for each wait-for-quit unit, beside the measured cost | the artefact itself |

### What the start-time number is not

It is the moment each splash first wrote to `/run` — `/run/plymouth/pid` for Plymouth,
`/run/raba.early.log` for RABA — and not the moment a frame reached the screen. Both
files are created by the splash's own startup, a few milliseconds before it draws, and
both are measured the same way. The difference between them is meaningful; the absolute
value of either is not a claim about pixels.

The arithmetic is a file's mtime against `now − uptime`, so a clock sync during boot
would corrupt it. That failure shows up as repetitions that disagree, which is why the
report prints the spread beside every median.

### Why only one splash has a memory number

The sampler is a unit in the real root. Plymouth is a daemon that is still
running there, so it is sampled. RABA has done its drawing by then: it starts
inside the initramfs and the real root is mounted around a second later, so
every repetition came back empty for it and the table says `not sampled`
rather than a number.

This is a limitation of the method and not a finding about either program.
Plymouth's figure is the resident size of a long-lived daemon; the figure RABA
would need is the resident size of a process in an initramfs, which is a
different measurement taken a different way. They are not comparable, and the
report does not subtract one from the other.

### What is not measured, and why

| not measured | reason |
|---|---|
| time to a display manager's first frame | Needs a greeter in the image. This is where Plymouth's reputation comes from and it is the next thing worth adding. |
| boot with a slow GPU driver | The case RABA exists for — `amdgpu` or `nouveau` taking seconds to bind, where a graphical splash shows nothing at all. QEMU's emulated display binds instantly and cannot reproduce it. |
| anything on real hardware | Every number here is from a virtual machine. Differences between two configurations of one VM transfer; absolute times do not. |

## How a run works

The host boots one Arch cloud image and reads one serial log. Everything else is a
state machine inside the guest, because the only numbers worth having come from
systemd's own timestamps, which exist in the guest and nowhere else.

```
boot 1    cloud-init installs both splashes, enables neither, reboots
boot 2    the driver writes the plan, applies the first configuration, reboots
boot 3    measures the configuration boot 2 applied, applies the next, reboots
   …
boot 11   measures the last, prints the table, powers off
```

The driver is started by a timer and not by a unit in `multi-user.target`. A unit in
that target is part of the job that has to complete before `FinishTimestampMonotonic`
exists, so a driver placed there measures a boot that is waiting for the driver. It
reads zero.

The memory sampler runs in all three configurations, baseline included, so whatever it
costs is subtracted by the comparison rather than charged to one side of it.

## Results

<!-- RESULTS -->

## Reproducing

```sh
scripts/benchmark.sh              # three repetitions of each, about forty minutes
scripts/benchmark.sh --reps 5
scripts/benchmark.sh --report-only
```

Requires `qemu-system-x86_64`, `qemu-img`, `mkfs.vfat`, `mcopy`, OVMF and `python3`. The
Arch cloud image is cached in `target/distro/arch/`, shared with
[development.md](development.md)'s tier 3b. Nothing is installed on the host and no step
needs root.
