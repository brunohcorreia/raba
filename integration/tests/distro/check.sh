#!/bin/bash
# The second boot, on any distribution: did the install actually take?
#
# Run by raba-check.service after multi-user.target, prints TAP on the console,
# and powers the machine off. Everything here is evidence available *after* the
# splash is gone — what was on the screen is the host's business, through QEMU's
# monitor.
#
# Nothing distribution-specific is passed in: the three initramfs generators are
# told apart by which tool is installed, the same way raba-setup does it.

# Where the host is listening. See integration/tests/distro/say.sh: a write to
# /dev/console does not reach the serial line on every distribution, and TAP
# the host cannot read is a run with no result.
for device in /dev/ttyS0 /dev/console; do
    if [ -w "$device" ]; then
        exec >> "$device" 2>&1
        break
    fi
done

count=0
failed=0

# Which init is running. This tier was systemd on every distribution until
# Alpine and Gentoo joined it, which made it blind to the path that had never
# booted — see docs/alpine.md. Nothing below asks a distribution what it is;
# it asks the machine what is running, the way raba-setup does.
if [ -d /run/systemd/system ] && command -v systemctl > /dev/null; then
    init=systemd
elif command -v rc-status > /dev/null; then
    init=openrc
elif command -v dinitctl > /dev/null && [ -d /etc/dinit.d ]; then
    init=dinit
elif command -v sv > /dev/null && [ -d /etc/sv ]; then
    init=runit
else
    init=unknown
fi

# Everything the boot said, from wherever this machine keeps it.
#
# On OpenRC there is no journal, and a service started through
# `start-stop-daemon` has its stderr on /dev/null. What survives is the kernel
# log: raba writes its refusals to /dev/kmsg precisely when stderr is neither a
# socket nor a terminal, which is that case. See crates/raba/src/report.rs.
boot_log() {
    if [ "$init" = systemd ]; then
        journalctl -b --no-pager 2>&1
    else
        dmesg 2> /dev/null
        cat /var/log/messages 2> /dev/null
        cat /run/raba.log 2> /dev/null
        # Where the harness points a dinit service's output; see
        # scripts/rootfs-test.sh. Absent everywhere else, and `cat` of a file
        # that is not there costs a line of stderr nobody reads.
        cat /run/raba.svc.log 2> /dev/null
    fi
}

# Which processes are running, by name — asked of /proc rather than of a tool.
#
# `pgrep` is not a given. Alpine's busybox build does not provide it, and the
# failure is silent in the worst possible direction: `pgrep -x raba` finds
# nothing on a machine where raba is running, so "nothing of raba is left
# holding the screen" passes for the wrong reason while "a login prompt is up"
# fails for the same one. Both happened in the same Alpine run.
#
# /proc/PID/comm is the kernel's own name for the process, it is there on every
# Linux this project supports, and nothing has to be installed to read it.
# Prints the pids it found and returns 0 when there were any.
running() {
    want=$1
    found=
    for entry in /proc/[0-9]*/comm; do
        [ -r "$entry" ] || continue
        read -r comm < "$entry" 2> /dev/null || continue
        # systemd renames a child it has forked but not yet finished
        # exec'ing to `(agetty)`, and a process can still be read in that
        # state. The parentheses are systemd's bookkeeping and not part of
        # the program's name, so a literal comparison misses a getty that
        # is running. Gentoo failed this way with two live agettys.
        case $comm in '('*')') comm=${comm#'('}; comm=${comm%')'} ;; esac
        if [ "$comm" = "$want" ]; then
            pid=${entry#/proc/}
            found="${found}${pid%/comm} "
        fi
    done
    [ -n "$found" ] && printf '%s' "${found% }"
    [ -n "$found" ]
}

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

tap() {
    count=$((count + 1))
    if [ "$1" = 0 ]; then
        echo "ok ${count} - $2"
    else
        failed=$((failed + 1))
        echo "not ok ${count} - $2"
        if [ -n "$3" ]; then
            echo "#   $3"
        fi
    fi
}

# Is there a console a person could have looked at? CONFIG_VT gives a kernel 64
# terminals whether or not anything displays them; when no real driver binds,
# `dummycon` takes over, every VT ioctl succeeds and the splash is invisible.
# The host's screenshots mean nothing without this answered.
# `bind` is the one that says whether a driver is actually driving; the names
# alone list every driver the kernel knows about, dummy included.
bound=
for console in /sys/class/vtconsole/*; do
    [ -r "${console}/bind" ] || continue
    if [ "$(cat "${console}/bind")" = 1 ]; then
        bound="${bound}$(cat "${console}/name" 2> /dev/null), "
    fi
done
bound=${bound%, }
echo "# bound console drivers: ${bound:-none}"
if [ -n "$bound" ] && grep -qv dummy <<< "${bound//, /$'\n'}"; then
    tap 0 'a real console driver is bound'
else
    tap 1 'a real console driver is bound' "only ${bound:-nothing} — a VT would accept everything and display nothing"
fi

# Which initramfs, and how to look inside it.
if command -v lsinitcpio > /dev/null; then
    family=mkinitcpio
    image=$(find /boot -maxdepth 1 -name 'initramfs-*.img' ! -name '*fallback*' \
        -printf '%T@ %p\n' 2> /dev/null | sort -rn | head -1 | cut -d' ' -f2-)
    contents=$(lsinitcpio "$image" 2> /dev/null)
elif command -v lsinitramfs > /dev/null; then
    family=initramfs-tools
    image=/boot/initrd.img-$(uname -r)
    contents=$(lsinitramfs "$image" 2> /dev/null)
elif command -v lsinitrd > /dev/null; then
    family=dracut
    image=/boot/initramfs-$(uname -r).img
    contents=$(lsinitrd "$image" 2> /dev/null)
elif [ -f /etc/mkinitfs/mkinitfs.conf ]; then
    # Alpine. There is nothing to look inside for, because there is no way to
    # put RABA in: mkinitfs has no hook at build time or boot time, so a
    # feature file can place the binary in the image and nothing in the image
    # will run it. The splash comes from the init system instead, and the four
    # image checks below are skipped rather than failed. See docs/alpine.md.
    family=mkinitfs
    image=
    contents=
else
    family=unknown
    image=
    contents=
fi
echo "# ${family}, ${image}"
echo "# init: ${init}"

if [ "$family" = mkinitfs ]; then
    echo "# mkinitfs has no hook: the splash is started by ${init}, not by the image"
elif [ -n "$contents" ]; then
    tap 0 'the initramfs can be read back'
else
    tap 1 'the initramfs can be read back' "no listing for ${image:-no image found}"
fi

# What the image is supposed to contain, asked only where an image can contain
# it. On mkinitfs these are not failures and not passes: they are questions
# that do not apply, and counting them either way would make the totals lie.
if [ "$family" = mkinitfs ]; then
    echo "# skipped: four image checks, which need a generator that can carry RABA"
else
    if grep -q 'usr/bin/raba$' <<< "$contents"; then
        tap 0 'the binary is in the real initramfs'
    else
        tap 1 'the binary is in the real initramfs' 'no usr/bin/raba'
    fi

    if grep -q 'etc/raba/raba.conf' <<< "$contents"; then
        tap 0 'so is the frozen configuration'
    else
        tap 1 'so is the frozen configuration' 'no etc/raba/raba.conf'
    fi

    if grep -qE 'raba/themes/.*\.raba' <<< "$contents"; then
        tap 0 'and the theme it resolved to'
    else
        tap 1 'and the theme it resolved to' 'no theme in the image'
    fi

    if raba-setup --check > /tmp/check.out 2>&1; then
        tap 0 'raba-setup says the image is current'
    else
        tap 1 'raba-setup says the image is current' "$(tr '\n' ' ' < /tmp/check.out)"
    fi
fi

# `not drawing` is what raba prints when it gave up: no theme, no terminal,
# somebody else on the screen. A boot that drew says nothing at all.
#
# One of those reasons is not a fault: a second instance finding the first and
# declining is the conflict check doing its job, and on an initramfs that does
# not kill its own processes at switch_root it is the *expected* path — the
# instance from the initramfs is still drawing.
journal=$(boot_log)
refusals=$(grep 'raba: not drawing' <<< "$journal" | grep -v 'another raba is already running')
if [ -z "$refusals" ]; then
    tap 0 'raba did not refuse to draw for a bad reason'
else
    tap 1 'raba did not refuse to draw for a bad reason' "$(head -1 <<< "$refusals")"
fi
if grep -q 'another raba is already running' <<< "$journal"; then
    echo "#   a second instance declined, which means the first survived switch_root"
fi

if [ "$init" = systemd ]; then
    if systemctl is-failed --quiet 'raba-*.service'; then
        tap 1 'no raba service failed' "$(systemctl list-units --failed --no-legend 'raba-*' | tr '\n' ' ')"
    else
        tap 0 'no raba service failed'
    fi
elif [ "$init" = openrc ]; then
    # `crashed` is OpenRC's word for a pid file with no process behind it. The
    # splash ends on purpose, so the quit service zaps it; anything still
    # crashed here is a service that ended in a way nothing accounted for.
    # RABA's own two services and not every name containing "raba": the
    # harness installs raba-watch and raba-case, and a harness service in a
    # state of its own making is not a finding about the thing under test.
    crashed=$(rc-status --crashed 2> /dev/null | awk '{print $1}' \
        | grep -xE 'raba|raba-quit' | tr '\n' ' ')
    if [ -n "$crashed" ]; then
        tap 1 'no raba service is left crashed' "$crashed"
    else
        tap 0 'no raba service is left crashed'
    fi
elif [ "$init" = dinit ]; then
    # dinit has no "failed" list to read, so each service is asked in turn, and
    # what counts as a finished service depends on how it was declared:
    #
    #   type = process    dinit watches the process, so the service is STOPPED
    #                     once it exits. That is raba: the splash runs once per
    #                     boot and exiting is how it succeeds.
    #   type = scripted   dinit runs a command to completion, so the service is
    #                     STARTED from the moment the command exits 0 and stays
    #                     that way. That is raba-quit, and expecting STOPPED of
    #                     it reported a working quit as a failure on Chimera.
    #
    # The declaration is read rather than assumed, so the two cannot drift:
    # changing a service file changes what this expects of it.
    stuck=
    for name in raba raba-quit; do
        state=$(dinitctl status "$name" 2>&1 | sed -n 's/^ *State: *//p')
        type=$(sed -n 's/^ *type *= *//p' "/etc/dinit.d/${name}" 2>/dev/null | head -1)
        echo "#   dinit says ${name} is ${state:-unknown} (type ${type:-unknown})"
        case "${type}:${state}" in
            # Either end is accepted for a scripted service: dinit stops it
            # along with the rest at shutdown, and the checks can run on the
            # far side of that.
            scripted:STARTED* | scripted:STOPPED*) ;;
            process:STOPPED*) ;;
            *) stuck="${stuck}${name}=${state:-unloadable} " ;;
        esac
    done
    if [ -n "$stuck" ]; then
        tap 1 'both raba services ran and ended' "$stuck"
    else
        tap 0 'both raba services ran and ended'
    fi
elif [ "$init" = runit ]; then
    # runit supervises: a service that exits is restarted, so "finished" is not
    # a state it has. Both of RABA's shipped scripts end with `sv down`, which
    # is how a run-once job spells finishing under a supervisor that has no
    # such concept — see integration/init/runit/raba/finish. `down` is
    # therefore the expected end of both, and `run` here means the splash is
    # still up or the quit service is still waiting for its condition.
    stuck=
    for name in raba raba-quit; do
        state=$(sv status "$name" 2>&1 | cut -d: -f1)
        echo "#   runit says ${name} is ${state:-unknown}"
        case "$state" in
            down) ;;
            *) stuck="${stuck}${name}=${state:-unknown} " ;;
        esac
    done
    if [ -n "$stuck" ]; then
        tap 1 'both raba services ran and ended' "$stuck"
    else
        tap 0 'both raba services ran and ended'
    fi
fi

# A process, not a file. The socket file outliving the process is normal and
# documented: systemd SIGKILLs whatever the initramfs left behind at
# switch_root, so Drop never runs, and the next bind() replaces the stale file
# anyway. What would be a bug is a daemon still holding a terminal.
if left=$(running raba); then
    tap 1 'nothing of raba is left running' "pids ${left}"
elif raba-ctl ping > /dev/null 2>&1; then
    tap 1 'nothing of raba is left running' 'something still answers the control socket'
else
    tap 0 'nothing of raba is left running'
    if [ -e /run/raba.sock ]; then
        echo "#   a stale socket file remains; bind() replaces it"
    fi
fi

# The splash was holding a terminal. Somebody else has it now, which is the
# whole point of handing it back.
# A process and not a unit name, so that this means the same thing under an
# init system that spawns its gettys from /etc/inittab as under one that has a
# unit per terminal.
# One name at a time, through `running`: the program is `agetty` on one
# distribution, busybox `getty` on another and `login` on a third, and the
# combined `pgrep -ax 'getty|agetty'` that used to stand here returned nothing
# on Alpine for two separate reasons at once.
login=
for name in getty agetty login sulogin; do
    if found=$(running "$name"); then
        login="${login}${name}(${found}) "
    fi
done
if [ -n "$login" ]; then
    tap 0 "the login prompt took the screen back (${login% })"
elif [ "$init" = systemd ] && systemctl is-active --quiet display-manager.service; then
    tap 0 'the login prompt took the screen back (display manager)'
else
    tap 1 'the login prompt took the screen back' 'no getty and no display manager is running'
    # Everything that is running, because the alternative is another
    # twenty-five minute run to find out what a login prompt is called here.
    echo '#   what is running:'
    for entry in /proc/[0-9]*/comm; do
        [ -r "$entry" ] && cat "$entry"
    done | sort | uniq -c | sort -rn | head -25 | sed 's/^/#     /'
fi

# Which terminal the screen was actually showing while the splash was meant to
# be on it. Written by the harness's own watcher, not by anything RABA ships.
if [ -s /run/raba-watch.log ]; then
    echo "#   screen was showing: $(awk '{print $2}' /run/raba-watch.log \
        | uniq -c | awk '{printf "%s x%s  ", $2, $1}')"
fi

# Every console in the range RABA can choose from, and what is on it at the
# moment the checks run. Reading this costs nothing and answers "was anything
# ever drawn anywhere" when the watcher comes back empty-handed.
#
# Counted out rather than globbed over /dev. The glob reports what something
# chose to create, which on Alpine is /dev/vcs1 and nothing else, and a
# diagnostic that lists one console on a machine with sixteen is worse than no
# diagnostic at all.
console_report=
for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    vcs_of "$n" > /run/raba-console.tmp 2> /dev/null || continue
    [ -s /run/raba-console.tmp ] || continue
    ink=$(ink_of /run/raba-console.tmp)
    [ "${ink:-0}" -gt 0 ] || continue
    console_report="${console_report}tty${n}=${ink} "
done
rm -f /run/raba-console.tmp
echo "#   ink on each console: ${console_report:-none anywhere}"
if [ -s /run/raba-watch-proc.log ]; then
    echo "#   the splash process, while it lasted:"
    # First and last of each run of identical states, so twelve seconds of
    # sampling reads as a story rather than as a hundred identical lines.
    awk '{key=$3" "$4} key!=last {print "#     "$0; last=key}' /run/raba-watch-proc.log | head -12
    echo "#     last seen: $(tail -1 /run/raba-watch-proc.log)"
fi
if [ -s /run/raba-watch-status.log ]; then
    echo "#   what the splash said about itself:"
    awk '{$1=""; key=$0} key!=last {print "#     "$0; last=key}' /run/raba-watch-status.log | head -8
fi
if [ -s /run/raba-watch.err ]; then
    sed 's/^/#   watcher: /' /run/raba-watch.err
fi

# The console RABA actually drew on, named by RABA, and what was on it.
#
# This is the assertion the screenshots were supposed to make and could not: a
# console with no KMS driver under it is drawn correctly and photographs black,
# because the emulator is still rendering a video mode the guest stopped using.
# The characters are read out of /dev/vcs instead, which is the kernel's own
# copy of the screen.
#
# Named by RABA, because asking "which console has the most on it" — an earlier
# version of this — gets you the boot log on tty1 every time, three thousand
# characters of it, and a check that passes on a machine where the splash never
# drew. Two ways to have been told, and a machine offers one or the other:
#
#   while it was drawing   The watcher asked RABA which terminal it held and
#                          read that console there and then. The only way on a
#                          machine where the splash ends properly, because
#                          ending properly means handing the console back and
#                          clearing it.
#   after the fact         On an initramfs that does not kill its own
#                          processes, the instance is still holding its
#                          terminal when the checks run and the art is still on
#                          it. The state file names the terminal.
#
# The floor is a measurement and not a round number. `generic` is the smallest
# theme RABA ships — a 20x7 terminal prompt, 40 characters of art and a spinner
# — and it is what `Theme=auto` resolves to on a distribution with no theme of
# its own, which is every machine this tier was built for. A floor of 100 was
# read off the distribution logos, which are three to twenty times that, and it
# failed Chimera for drawing its whole theme correctly. Below this line are a
# login prompt (about sixteen characters), a shell prompt, and a cursor.
art_floor=25
splash_tty=$(cat /run/raba-watch-tty 2>/dev/null)
ink=$(cat /run/raba-held-ink 2>/dev/null || echo 0)
art=/run/raba-held.txt
if [ "${ink:-0}" -le "$art_floor" ]; then
    # A second place to look, and not a replacement for the first. This used to
    # assign straight into $splash_tty, so a boot where the watcher had asked
    # the splash which terminal it held — and been told — reported "nothing
    # ever said which terminal it took" as soon as the *ink* reading was thin.
    # Alpine produced exactly that: a status log full of `terminal: 15` and a
    # check claiming no terminal was ever named.
    state_tty=$(sed -n 's/.*terminal=\([0-9]*\).*/\1/p' /run/raba.state 2>/dev/null | head -1)
    [ -n "$state_tty" ] && splash_tty=$state_tty
    if [ -n "$splash_tty" ]; then
        # On a splash that ended properly there is nothing left to find here,
        # and saying so is a better failure than claiming ignorance. On an
        # initramfs instance still holding its terminal there is the whole
        # logo.
        later=/run/raba-art.txt
        vcs_of "$splash_tty" > "$later" 2> /dev/null
        later_ink=$(ink_of "$later")
        # The better of the two readings, not the later one. They are two
        # moments, not two attempts: a thin reading now says nothing about what
        # the watcher saw while the splash was up, and overwriting the one with
        # the other throws away the only evidence there was.
        if [ "${later_ink:-0}" -gt "${ink:-0}" ]; then
            ink=$later_ink
            art=$later
        fi
    fi
fi
# Where the numbers came from, because "the art was on the console" is the one
# check whose failure is almost never about the art.
echo "#   watcher: tty=${splash_tty:-none} held-ink=$(cat /run/raba-held-ink 2>/dev/null || echo none) best-ink=$(cat /run/raba-watch-ink 2>/dev/null || echo none)"
if [ -s /run/raba-watch.err ]; then
    echo "#   watcher errors: $(tr '\n' ';' < /run/raba-watch.err | cut -c1-200)"
fi
# A console nobody drew on reads zero, and a cursor or a stray prompt is a
# handful. See $art_floor above for where the line is and why it is there.
if [ -z "$splash_tty" ]; then
    tap 1 'the art was on the console' 'nothing ever said which terminal it took'
elif [ "${ink:-0}" -gt "$art_floor" ]; then
    tap 0 "the art was on tty${splash_tty} (${ink} characters)"
    fold -w 160 "$art" 2>/dev/null | sed 's/^/#   |/' | grep -v '^#   |  *$' | head -22
else
    tap 1 "the art was on tty${splash_tty}" "that console held ${ink} characters"
    # The console as it was read, and what the splash said about itself while
    # it was being read. A console the camera photographed as a drawn logo and
    # the kernel reports as nearly empty is a contradiction, and the two things
    # that resolve it are the bytes themselves and the phase the splash was in
    # when they were taken. Without both, the next step is another run.
    echo "#   size of that console: $(vcs_of "$splash_tty" | wc -c) bytes"
    if [ -s "$art" ]; then
        echo "#   what is on it now (${art}):"
        fold -w 160 "$art" 2> /dev/null | grep -v '^ *$' | head -8 | sed 's/^/#     |/'
    fi
    # What the watcher photographed *while* the splash held the terminal, which
    # is a different moment and the only one where there is anything to see.
    # The bytes themselves, because "32 printable characters on a console the
    # camera photographed as a drawn logo" is a contradiction that no further
    # counting resolves.
    if [ -s /run/raba-held.txt ]; then
        echo "#   what the watcher caught on it ($(wc -c < /run/raba-held.txt) bytes):"
        fold -w 160 /run/raba-held.txt 2> /dev/null | grep -v '^ *$' \
            | head -10 | cat -A 2> /dev/null | cut -c1-170 | sed 's/^/#     |/'
    fi
    if [ -s /run/raba-watch-screen.txt ]; then
        echo "#   the fullest console the watcher saw anywhere:"
        fold -w 160 /run/raba-watch-screen.txt 2> /dev/null | grep -v '^ *$' \
            | head -6 | cut -c1-170 | sed 's/^/#     |/'
    fi
    if [ -s /run/raba-watch-status.log ]; then
        echo '#   what the splash said about itself:'
        head -2 /run/raba-watch-status.log | sed 's/^/#     /'
        tail -2 /run/raba-watch-status.log | sed 's/^/#     /'
    fi
    if [ -s /run/raba-watch-proc.log ]; then
        echo "#   and what it was doing: $(tail -1 /run/raba-watch-proc.log)"
    fi
fi

# What the instance inside the initramfs said, if anything. This is the only
# window onto the half of the boot that happens before the journal exists.
if [ -s /run/raba.early.log ]; then
    sed 's/^/#   early: /' /run/raba.early.log
else
    echo "#   early: /run/raba.early.log is empty or absent"
fi
if [ -e /run/raba.state ]; then
    echo "#   state: $(tr -d '\000' < /run/raba.state | tr '\n' ' ')"
else
    echo "#   state: /run/raba.state is absent"
fi

# Whatever raba wrote down, which is where a quiet ending leaves its reason.
if [ -s /run/raba.log ]; then
    sed 's/^/#   log: /' /run/raba.log
else
    echo "#   log: /run/raba.log is empty or absent"
fi
# Everything the boot said about raba, verbatim and in order, with the monotonic
# clock. A failure here is a timing story — who bound the socket, who declined,
# who was killed and when — and no amount of summarising substitutes for the
# lines themselves.
echo "# --- what the boot said about raba ---"
# --no-hostname, because the hostname *is* "raba-<distro>" and without it
# every kernel line in the boot matches the filter.
if [ "$init" = systemd ]; then
    journalctl -b -o short-monotonic --no-hostname --no-pager 2>/dev/null \
        | grep -iE 'raba|switch_root|frame buffer device|dummy device' \
        | sed 's/^/#   /' | head -60
else
    # dmesg carries the kernel's own timestamps, which is the same story told
    # from the only place an OpenRC machine keeps it.
    boot_log \
        | grep -iE 'raba|switch_root|frame buffer device|dummy device' \
        | sed 's/^/#   /' | head -60
fi
echo "# --- services ---"
if [ "$init" = systemd ]; then
    systemctl list-units --no-legend --no-pager 'raba-*' 2>/dev/null | sed 's/^/#   /'
else
    rc-status --all 2>/dev/null | grep -i raba | sed 's/^/#   /'
fi
# /sys, not fgconsole(1): that one is in a package a cloud image may not have.
echo "# active terminal now: $(cat /sys/class/tty/tty0/active 2> /dev/null || echo unknown)"
# `-x`, because without it this matches raba-check — the script printing the
# line — and every healthy run has reported the harness as a surviving splash.
# The `|| echo nothing` that used to be on the end could never fire either:
# `tr` succeeds on empty input, so the fallback was unreachable.
still=$(pgrep -ax raba | tr '\n' ';')
echo "# still running: ${still:-nothing}"
raba-ctl ping > /dev/null 2>&1
echo "# raba-ctl ping says: $?"

echo "1..${count}"
if [ "$failed" = 0 ]; then
    echo "# in-guest: all passed"
else
    echo "# in-guest: ${failed} failed"
fi
# `poweroff` is in every init system's path and means the same thing in all of
# them; `systemctl poweroff` is in one.
# The machine has said everything it is going to say. Four spellings, because
# `poweroff` is a systemd command on one distribution, a util-linux one on the
# next and a dinit one on a third, and a guest that will not switch itself off
# costs the whole of the harness's timeout for a run that already finished.
poweroff 2> /dev/null \
    || shutdown -p now 2> /dev/null \
    || dinitctl shutdown -p 2> /dev/null \
    || halt -p 2> /dev/null
