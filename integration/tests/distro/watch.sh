#!/bin/sh
# Which terminal the screen is showing, and what is on it, while the splash is
# meant to be up.
#
# Harness only: nothing here ships in any package. Started by raba-watch.service
# beside the splash, it samples for the first twelve seconds of the boot and
# leaves its findings in /run for check.sh to read afterwards.
#
# This is the view from inside the machine, and it is the half the screenshots
# cannot give: a splash drawn on a terminal nobody is looking at is invisible
# for a reason no amount of photographing the monitor will explain.
#
# A file rather than a heredoc inside the cloud-config, like its five siblings
# in this directory. Ninety lines of shell inside a YAML block are ninety lines
# nothing can check, in the exact construct that once swallowed a whole script
# and cost a forty-minute run.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# The text of virtual console N, with the device node made if it is missing.
#
# /dev/vcsN is created by whatever populates /dev, and not every machine
# creates all of them: Alpine's mdev makes /dev/vcs1 and stops there, so an
# Alpine boot where RABA correctly drew a logo on tty15 reported an empty
# console — the node the check read did not exist, and "cannot read it" and
# "nothing was on it" came out as the same answer.
#
# The numbers are not a guess: vcs is character major 7, minor N for /dev/vcsN,
# fixed in the kernel's Documentation/admin-guide/devices.txt. Making the node
# is reading the console the long way round, not writing to it.
vcs_of() {
    n=$1
    node="/dev/vcs${n}"
    if [ ! -e "$node" ]; then
        mknod "$node" c 7 "$n" 2> /dev/null || return 1
    fi
    cat "$node" 2> /dev/null
}

# How much ink is on a console: every byte that is not blank.
#
# Not `tr -cd '[:graph:]'`, which is what this used to be. busybox's tr does
# not implement POSIX character classes and reads `[:graph:]` as the literal
# set {[ : g r a p h ]} — so on Alpine it counted how many of those eight
# characters the art happened to contain. The Alpine logo contains exactly 32,
# which is the number this check reported for three runs while the watcher's
# own capture held the whole logo, 8000 bytes of it.
#
# Explicit characters, because they are the one thing every tr agrees on.
ink_of() {
    tr -d ' \t\n\r\f\v\000' < "$1" 2> /dev/null | wc -c
}

end=$(( $(cut -d. -f1 /proc/uptime) + 12 ))
best=0
while [ "$(cut -d. -f1 /proc/uptime)" -lt "$end" ]; do
    now=$(cat /sys/class/tty/tty0/active 2>/dev/null)
    printf '%s %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$now" >> /run/raba-watch.log
    # What is *on* that console, read from the kernel's own copy of the
    # screen rather than from a photograph of the monitor. /dev/vcsN is
    # the text of virtual console N, and it is the only answer that does
    # not depend on whether the emulator and the guest agree about the
    # video mode — which on a machine with no KMS driver in its initramfs
    # they do not, and a correct splash photographs as a black screen.
    case "$now" in
        tty[0-9]*)
            n=${now#tty}
            # Every console, tty1 included. An earlier version skipped
            # tty1 on the assumption that it belongs to the login prompt,
            # and reported that nothing was ever drawn on an Arch machine
            # whose splash the camera had photographed: with a systemd
            # initramfs, RABA adopts the console that is already active,
            # and that is tty1. The fullest snapshot wins, so a login
            # prompt's handful of characters never displaces a screen of
            # art.
            if ! vcs_of "$n" > /run/raba-watch-screen.new 2>> /run/raba-watch.err
            then
                echo "could not read /dev/vcs$n" >> /run/raba-watch.err
            fi
            ink=$(ink_of /run/raba-watch-screen.new)
            if [ "$ink" -gt "$best" ]; then
                best=$ink
                mv /run/raba-watch-screen.new /run/raba-watch-screen.txt
            fi
            ;;
    esac
    # What the splash process is doing, if it is still there: the
    # state letter from /proc/PID/stat (R running, S sleeping, D in
    # uninterruptible I/O, T stopped) and the kernel function it is
    # waiting in. A splash that has stopped drawing but is still alive
    # is the failure this was written to catch, and "which syscall is
    # it sitting in" is the question that distinguishes a wedged write
    # from a loop that has decided there is nothing to draw.
    # /proc and not `pgrep`: Alpine's busybox has no pgrep, and a watcher
    # that silently records nothing about the process it is watching is worse
    # than one that cannot start.
    for pid in $(for e in /proc/[0-9]*/comm; do
            read -r c < "$e" 2>/dev/null || continue
            case $c in '('*')') c=${c#'('}; c=${c%')'} ;; esac
            [ "$c" = raba ] && { p=${e#/proc/}; echo "${p%/comm}"; }
        done); do
        printf '%s pid=%s state=%s wchan=%s\n' \
            "$(cut -d' ' -f1 /proc/uptime)" "$pid" \
            "$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)" \
            "$(cat "/proc/$pid/wchan" 2>/dev/null)" >> /run/raba-watch-proc.log
    done
    # And ask the splash itself what it thinks it is doing. The process
    # answers the socket while wedged — that is how a second instance
    # finds it — so `status` is the one probe that reports the phase and
    # the frame from inside the loop rather than inferring them.
    if [ -S /run/raba.sock ]; then
        said=$(raba-ctl status 2>&1 | tr '\n' ' ')
        printf '%s %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$said" \
            >> /run/raba-watch-status.log
        # The console the splash says it holds, photographed while it
        # still holds it. Reading it after the boot works only where the
        # instance was killed and left the art behind; where the splash
        # ends properly it hands the console back and clears it, and by
        # then there is nothing to find.
        held=$(printf '%s' "$said" | sed -n 's/.*terminal: \([0-9]*\).*/\1/p')
        if [ -n "$held" ] && [ "$held" != 0 ]; then
            echo "$held" > /run/raba-watch-tty
            if vcs_of "$held" > /run/raba-held.new 2>> /run/raba-watch.err; then
                held_ink=$(ink_of /run/raba-held.new)
                if [ "$held_ink" -gt "$(cat /run/raba-held-ink 2>/dev/null || echo 0)" ]
                then
                    echo "$held_ink" > /run/raba-held-ink
                    mv /run/raba-held.new /run/raba-held.txt
                fi
            fi
        fi
    fi
    # Written every pass, not at the end: the post-boot checks run while
    # this is still sampling, and a verdict that arrives after they have
    # read it is no verdict at all.
    echo "$best" > /run/raba-watch-ink
    sleep 0.1
done
echo "$best" > /run/raba-watch-ink
