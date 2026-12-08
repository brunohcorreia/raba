#!/usr/bin/env python3
"""Turn the guest's result table into a report.

Reads the block scripts/benchmark.sh extracts from the serial log and writes
Markdown. Kept separate from the harness so that a finished run can be read
again -- `scripts/benchmark.sh --report-only` -- without booting anything.

Two rules about the arithmetic:

* The median is reported, with the full range beside it. Three or five boots
  of a virtual machine are not enough samples for a mean to mean anything, and
  a range that overlaps the baseline's range is a result that says "too close
  to call" rather than a number to put in a README.
* A cost is always a difference against the no-splash boot measured on the
  same machine in the same run. Absolute boot times are a property of the
  emulator and the host's load; only the differences are about the splash.
"""

import statistics
import sys

COLUMNS = (
    "label kernel_us initrd_us userspace_us finish_us multi_user_us "
    "initramfs_bytes splash_start_us initrd_start_us artifact_us "
    "quit_blame_us rss_kib"
).split()

LABELS = {
    "none": "no splash",
    "plymouth": "Plymouth",
    "raba": "RABA",
}


def read(path):
    meta, rows = {}, []
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.rstrip("\n")
        if line.startswith("#") and " " in line:
            key, _, value = line[1:].partition(" ")
            meta.setdefault(key, value.strip())
            continue
        parts = line.split("\t")
        if len(parts) == len(COLUMNS) and parts[0] in LABELS:
            rows.append(dict(zip(COLUMNS, parts)))
    return meta, rows


def number(row, key):
    try:
        return int(row[key])
    except (KeyError, ValueError):
        return None


def phases(row):
    """The three intervals, in microseconds, from systemd's own timestamps.

    On an initramfs without systemd in it -- mkinitcpio's `udev` flavour, which
    is what an Arch cloud image ships -- InitRDTimestampMonotonic is zero, and
    everything before the real root's PID 1 is one interval. That interval is
    where a splash in the initramfs spends its time, so it is reported as
    "before userspace" rather than as "kernel".
    """
    initrd = number(row, "initrd_us") or 0
    userspace = number(row, "userspace_us")
    # `systemd-analyze`'s own figure, with the moment multi-user.target went
    # active as the fallback. They are the same number on a machine whose
    # default target is multi-user.target and nothing else is still starting;
    # the fallback exists because the first run met a machine where something
    # was.
    finish = number(row, "finish_us") or number(row, "multi_user_us") or 0
    if not userspace or finish <= 0:
        return None
    return {
        "kernel": initrd,
        "initramfs": userspace - initrd,
        "userspace": finish - userspace,
        "total": finish,
    }


def group(rows):
    out = {}
    for row in rows:
        out.setdefault(row["label"], []).append(row)
    return out


def ms(value):
    return f"{value / 1000:.0f} ms"


def summarise(values):
    return statistics.median(values), min(values), max(values)


def table(header, lines):
    width = len(header)
    out = ["| " + " | ".join(header) + " |", "|" + "---|" * width]
    out += ["| " + " | ".join(str(c) for c in line) + " |" for line in lines]
    return out


def main(path):
    meta, rows = read(path)
    if not rows:
        print("bench-report: the table has no rows", file=sys.stderr)
        return 1

    by_label = group(rows)
    order = [key for key in ("none", "plymouth", "raba") if key in by_label]
    reps = min(len(by_label[key]) for key in order)

    # A configuration whose splash never started is not a slow splash, it is a
    # broken run, and the difference has to be visible before any of the tables
    # below are read. Two independent signals: the sampler saw the process, and
    # the process left its file in /run.
    #
    # Three signals, not two. Both of the original pair are real-root-only: the
    # sampler is a unit in the booted system, and the files it stats are gone by
    # then for a splash that lived in the initramfs. RABA's initramfs instance
    # is invisible to both by construction, so a correct RABA boot -- journal:
    # `Started RABA boot splash (initramfs).` at 1.75s -- was reported as a
    # splash that never started. The journal is the third signal and the only
    # one that can see across switch_root.
    ran = {}
    for key in order:
        if key == "none":
            continue
        seen = any(number(r, "rss_kib") for r in by_label[key])
        wrote = any(number(r, "artifact_us") for r in by_label[key])
        logged = any(number(r, "initrd_start_us") for r in by_label[key])
        ran[key] = (seen or logged, wrote or logged)

    out = ["# RABA against Plymouth", ""]
    broken = [LABELS[k] for k, (seen, wrote) in ran.items() if not seen and not wrote]
    if broken:
        out += [
            f"> **This run is not a comparison.** {', '.join(broken)} never started: no "
            "process was sampled and nothing was written to `/run`. Everything below is "
            "measuring a machine that booted without the splash it is labelled with.",
            "",
        ]
    out += [
        f"Arch Linux, kernel {meta.get('kernel', '?')}, "
        f"Plymouth {meta.get('plymouth', '?')}, {meta.get('raba', '?')}. "
        f"{reps} measured boots per configuration, interleaved, one virtual machine. "
        f"Bootloader: {meta.get('loader', '?')}.",
        "",
        "Firmware and bootloader time is excluded: it is the same for all three and it",
        "is the noisiest part of a QEMU boot. Every interval below comes from systemd's",
        "own microsecond timestamps.",
        "",
    ]

    # --- boot time -----------------------------------------------------------

    measured = {}
    for key in order:
        rows_for = [phases(r) for r in by_label[key]]
        rows_for = [r for r in rows_for if r]
        if rows_for:
            measured[key] = {
                phase: [r[phase] for r in rows_for] for phase in rows_for[0]
            }

    out += ["## Boot time", ""]
    lines = []
    for phase in ("kernel", "initramfs", "userspace", "total"):
        line = [phase]
        for key in order:
            if key not in measured:
                line.append("--")
                continue
            median, low, high = summarise(measured[key][phase])
            line.append(f"{ms(median)} ({ms(low)}–{ms(high)})")
        lines.append(line)
    out += table(["phase"] + [LABELS[k] for k in order], lines) + [""]

    if "none" in measured:
        base = statistics.median(measured["none"]["total"])
        out += ["### What each splash costs, against the same machine with none", ""]
        cost_lines = []
        for key in order:
            if key == "none" or key not in measured:
                continue
            values = measured[key]["total"]
            median, low, high = summarise(values)
            base_low = min(measured["none"]["total"])
            base_high = max(measured["none"]["total"])
            overlap = low <= base_high and base_low <= high
            cost_lines.append(
                [
                    LABELS[key],
                    f"{ms(median - base)} ({(median - base) / base * 100:+.1f}%)",
                    "overlaps the baseline range" if overlap else "separated from it",
                ]
            )
        out += table(["splash", "median cost", "spread"], cost_lines)
        out += [""]

    # --- when the splash started ---------------------------------------------

    out += ["## When each splash started", ""]
    out += [
        "Microseconds from kernel start to the line systemd logged when it started the",
        "splash, read out of the journal so that the initramfs instance is included.",
        "Not the first frame on the screen: a few milliseconds before it, on both",
        "sides, from the same source and the same clock.",
        "",
        "RABA runs two instances by design -- one in the initramfs, killed at",
        "`switch_root`, and one in the real root that resumes from the frame it",
        "reached. The second column is that resume, and the screen holds the last",
        "frame in between. Plymouth is one process that survives `switch_root`, so",
        "the question does not arise for it.",
        "",
        "The two are not in the same place in `HOOKS` -- Plymouth sits where the Arch",
        "wiki puts it and RABA where `docs/boot-order.md` does -- so this compares two",
        "recommended configurations, not two programs started side by side.",
        "",
    ]
    start_lines = []
    for key in order:
        if key == "none":
            continue
        line = [LABELS[key]]
        for column in ("initrd_start_us", "splash_start_us"):
            values = [number(r, column) for r in by_label[key]]
            values = [v for v in values if v]
            if not values:
                line.append("--")
                continue
            median, low, high = summarise(values)
            line.append(f"{ms(median)} ({ms(low)}-{ms(high)})")
        if key == "plymouth":
            line[2] = "one process throughout"
        start_lines.append(line)
    out += table(
        ["splash", "drawing from", "second instance"], start_lines
    ) + [""]

    # --- the artifact --------------------------------------------------------

    out += ["## What `systemd-analyze blame` says about the same boots", ""]
    blame_lines = []
    for key in order:
        if key == "none":
            continue
        values = [number(r, "quit_blame_us") for r in by_label[key]]
        values = [v for v in values if v]
        if not values:
            blame_lines.append([LABELS[key], "not in blame", "--"])
            continue
        median, _, _ = summarise(values)
        real = ""
        if "none" in measured and key in measured:
            real = ms(
                statistics.median(measured[key]["total"])
                - statistics.median(measured["none"]["total"])
            )
        blame_lines.append([LABELS[key], ms(median), real or "--"])
    out += table(
        ["splash", "blame, for the wait-for-quit unit", "measured cost of the whole splash"],
        blame_lines,
    )
    out += [""]

    # --- initramfs -----------------------------------------------------------

    out += ["## Initramfs", ""]
    size_lines = []
    base_size = None
    for key in order:
        sizes = [number(r, "initramfs_bytes") for r in by_label[key]]
        sizes = [s for s in sizes if s]
        if not sizes:
            continue
        median = int(statistics.median(sizes))
        if key == "none":
            base_size = median
        delta = "--"
        if base_size and key != "none":
            gap = median - base_size
            delta = (
                f"{gap / 1024 / 1024:+.2f} MiB"
                if abs(gap) >= 1024 * 1024
                else f"{gap / 1024:+.0f} KiB"
            )
        size_lines.append([LABELS[key], f"{median / 1024 / 1024:.2f} MiB", delta])
    out += table(["configuration", "image", "against no splash"], size_lines) + [""]

    # --- memory --------------------------------------------------------------

    out += ["## Resident memory while drawing", ""]
    rss_lines = []
    for key in order:
        if key == "none":
            continue
        values = [number(r, "rss_kib") for r in by_label[key]]
        values = [v for v in values if v]
        if not values:
            rss_lines.append([LABELS[key], "not sampled"])
            continue
        median, low, high = summarise(values)
        rss_lines.append([LABELS[key], f"{median} KiB ({low}–{high})"])
    out += table(["splash", "peak resident, sampled every 200 ms"], rss_lines) + [""]

    partial = [
        LABELS[k] for k, (seen, wrote) in ran.items() if (seen or wrote) and not (seen and wrote)
    ]
    if partial:
        out += [
            f"> One of the two signals is missing for {', '.join(partial)}: either the "
            "sampler saw the process and it left no file in `/run`, or the reverse. The "
            "numbers for it are reported but should not be quoted without a second run.",
            "",
        ]

    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "-"))
