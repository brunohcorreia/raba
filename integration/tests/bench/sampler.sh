#!/bin/bash
# Watch whichever splash is running, for as long as it runs.
#
# Two numbers come out of this, and only one of them is comparable between the
# two projects.
#
#   peak resident memory — comparable, and the least interesting of the five
#     things worth measuring. Recorded because it is free once something is
#     sampling the process anyway.
#
#   process start time, from field 22 of /proc/<pid>/stat, in clock ticks since
#     the kernel started — *not* comparable, and written down as two separate
#     facts rather than one comparison. plymouthd survives switch_root, so its
#     start time is when the splash first drew. RABA's initramfs instance is
#     killed at switch_root by design and the real-root instance resumes from
#     the frame it reached, so what this sees is the resume and not the start.
#     The time a person actually waits for is measured from outside, by
#     photographing the screen; see scripts/benchmark.sh --frames.
#
# Started with no default dependencies so that it is sampling before either
# splash is handed over to, and it stops on its own: a sampler that outlives the
# boot it is sampling is a sampler that shows up in the boot it is measuring.
set -u

out_rss=/run/raba-bench-rss
out_start=/run/raba-bench-start
out_artifact=/run/raba-bench-artifact
deadline=$((SECONDS + 40))
peak=0
seen=0

echo 0 > "$out_rss"

# Microseconds from kernel start to the moment the splash first wrote to /run.
#
# Taken here and not by the driver, because by the time the driver runs both
# splashes have quit and removed the files. The sampler starts beside them.
#
#   plymouth   /run/plymouth/pid, written by plymouthd as it comes up
#   raba       /run/raba.sock, bound by the server as it comes up; the
#              mkinitcpio busybox hook's /run/raba.early.log where there is one
#
# Neither is the first frame on the screen; both are a few milliseconds before
# it, on both sides, measured the same way.
#
# The arithmetic is a file's mtime against the clock the kernel booted with, so
# a clock sync during the boot would corrupt it. That shows up as repetitions
# that disagree, which is why the report prints the spread beside the median.
artifact_us() {
    local path mtime now uptime
    for path in "$@"; do
        [ -e "$path" ] || continue
        mtime="$(stat -c %.6Y "$path" 2> /dev/null)" || continue
        now="$(date +%s.%6N)"
        uptime="$(cut -d" " -f1 /proc/uptime)"
        awk -v m="$mtime" -v n="$now" -v u="$uptime" \
            'BEGIN { v = (m - (n - u)) * 1000000; if (v > 0 && v < 120000000) printf "%.0f\n", v }'
        return
    done
}

while [ "$SECONDS" -lt "$deadline" ]; do
    alive=0
    for pid in /proc/[0-9]*; do
        name="$(cat "${pid}/comm" 2> /dev/null)" || continue
        case "$name" in
            raba | plymouthd) ;;
            *) continue ;;
        esac
        alive=1
        seen=1
        rss="$(awk '/^VmRSS:/{print $2}' "${pid}/status" 2> /dev/null)"
        [ -n "${rss:-}" ] && [ "$rss" -gt "$peak" ] && { peak="$rss"; echo "$peak" > "$out_rss"; }
        [ -s "$out_start" ] || awk -v n="$name" '{print n, $22}' "${pid}/stat" > "$out_start" 2> /dev/null
        if [ ! -s "$out_artifact" ]; then
            case "$name" in
                plymouthd) artifact_us /run/plymouth/pid /run/plymouth.pid > "$out_artifact" ;;
                raba) artifact_us /run/raba.early.log /run/raba.sock /run/raba.state > "$out_artifact" ;;
            esac
        fi
    done
    # The splash has come and gone: stop, rather than sampling an idle system
    # for another half minute inside the boot this is meant to be measuring.
    [ "$seen" = 1 ] && [ "$alive" = 0 ] && break
    sleep 0.2
done
