#!/bin/bash
# The machine was sabotaged before the splash. Did it boot anyway?
#
# This is the whole of what a sabotage case asserts. Not that RABA worked — the
# case was chosen to stop it working — but that the computer its owner needs
# came up, reached a login prompt, and said why in a place somebody can find.
#
# Runs instead of check.sh when /run/raba-case-applied exists.
#
# Nothing here is told which distribution it is on. Every question is asked of
# the machine: which init is running, where that init keeps a boot log, what a
# login prompt is called here. See check.sh, which answers them the same way.
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Where the host is listening. A write to /dev/console does not reach the
# serial line on every distribution, and a verdict the host cannot read is a
# run with no result. See integration/tests/distro/say.sh.
for device in /dev/ttyS0 /dev/console; do
    if [ -w "$device" ]; then
        exec >> "$device" 2>&1
        break
    fi
done

# Which init is running.
if [ -d /run/systemd/system ] && command -v systemctl > /dev/null; then
    init=systemd
elif command -v rc-status > /dev/null; then
    init=openrc
else
    init=unknown
fi

# Everything the boot said, from wherever this machine keeps it. Outside
# systemd there is no journal; what survives is the kernel log, which is where
# raba writes its refusals when stderr is neither a socket nor a terminal.
# See crates/raba/src/report.rs.
boot_log() {
    if [ "$init" = systemd ]; then
        journalctl -b --no-pager --no-hostname 2>&1
    else
        dmesg 2> /dev/null
        cat /var/log/messages 2> /dev/null
        cat /run/raba.log 2> /dev/null
    fi
}

# Which processes are running, by name — asked of /proc rather than of a tool.
# `pgrep` is not a given: Alpine's busybox build does not provide it, and the
# failure is silent in the worst direction. See check.sh, which says more.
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

count=0
failed=0
tap() {
    count=$((count + 1))
    if [ "$1" = 0 ]; then
        echo "ok ${count} - $2"
    else
        failed=$((failed + 1))
        echo "not ok ${count} - $2"
        if [ -n "${3:-}" ]; then
            echo "#   $3"
        fi
    fi
}

case_name=$(sed -n 's/^raba-case: case \([a-z-]*\):.*/\1/p' /run/raba-case.log 2>/dev/null | head -1)
echo "# sabotage: ${case_name:-unknown}"
echo "# init: ${init}"
sed 's/^/#   /' /run/raba-case.log 2>/dev/null

# 1. The machine is up.
#
#    systemd  `is-system-running` says `running` when everything started and
#             `degraded` when something failed and the rest carried on. Either
#             is a booted computer; `maintenance` and `emergency` are not.
#    OpenRC   there is no such summary. Reaching the last runlevel is the
#             equivalent statement, and this script only runs from it.
if [ "$init" = systemd ]; then
    state=$(systemctl is-system-running 2>/dev/null)
    case "$state" in
        running | degraded | starting)
            tap 0 "the machine booted (${state})" ;;
        *)
            tap 1 'the machine booted' "systemd says ${state}" ;;
    esac
elif [ "$init" = openrc ]; then
    state=$(rc-status -r 2>/dev/null)
    if [ -n "$state" ] && [ "$state" != sysinit ] && [ "$state" != boot ]; then
        tap 0 "the machine booted (runlevel ${state})"
    else
        tap 1 'the machine booted' "openrc stopped at runlevel ${state:-unknown}"
    fi
else
    tap 0 'the machine booted (this script is running)'
fi

# 2. Somebody can log in. The point of the whole project is that this is never
#    taken away.
#
#    Asked of the process table rather than of the init system, because the
#    program is called `getty` on one distribution, `agetty` on another and
#    busybox `login` on a third, and because a unit reported active is a weaker
#    statement than a prompt that exists. busybox pgrep has neither `-a` nor
#    alternation, so this is one name at a time.
prompt=
for name in getty agetty login sulogin; do
    if running "$name" > /dev/null; then
        prompt=$name
        break
    fi
done
if [ -n "$prompt" ]; then
    tap 0 "a login prompt is up (${prompt})"
elif [ "$init" = systemd ] && systemctl is-active --quiet display-manager.service; then
    tap 0 'a login prompt is up (display manager)'
else
    tap 1 'a login prompt is up' 'no getty, agetty, login or sulogin is running'
fi

# 3. The root filesystem is writable, which is how a boot that only *looks*
#    finished gives itself away.
if touch /var/lib/raba-survived 2> /dev/null; then
    tap 0 'the root filesystem is mounted and writable'
    rm -f /var/lib/raba-survived
else
    tap 1 'the root filesystem is mounted and writable'
fi

# 4. Nothing of RABA is still holding a terminal. A broken splash that refuses
#    to let go is worse than one that never drew.
if left=$(running raba); then
    tap 1 'nothing of raba is left holding the screen' "pids ${left}"
else
    tap 0 'nothing of raba is left holding the screen'
fi

# 5. Whatever went wrong is written down somewhere a person would look.
#
#    Three expectations, because the cases are not all the same shape and
#    demanding one sentence from all of them was how this check first failed.
#
#      init      The binary is gone, so RABA is not there to say anything and
#                the init system reports the failure itself. Nothing else can.
#      silence   RABA was *supposed* to cope. A plain file at the control
#                socket's path is something bind() replaces; coping with it
#                correctly means there is nothing to report, and a complaint
#                would be the defect. The assertion is the absence.
#      reason    The rest: RABA could not do its job and has to say why, once,
#                in words, in the log this machine actually keeps.
case "$case_name" in
    no-binary)         expect=init ;;
    socket-in-the-way) expect=silence ;;
    *)                 expect=reason ;;
esac

# Did the init system record that the splash service failed? systemd keeps the
# answer; OpenRC's `start-stop-daemon` fails loudly but remembers nothing, so
# the weaker available statement is that it is not running and never got
# marked started.
service_failed() {
    if [ "$init" = systemd ]; then
        systemctl is-failed --quiet raba-start.service
    elif [ "$init" = openrc ]; then
        ! rc-service raba status 2>/dev/null | grep -q started
    else
        ! running raba > /dev/null
    fi
}
service_state() {
    if [ "$init" = systemd ]; then
        systemctl is-active raba-start.service 2>&1
    elif [ "$init" = openrc ]; then
        rc-service raba status 2>&1
    else
        echo 'no init to ask'
    fi
}

journal=$(boot_log)
said=$(grep -c 'raba: ' <<< "$journal")
if [ "$expect" = init ]; then
    if service_failed; then
        tap 0 "${init} reports the missing binary"
    else
        tap 1 "${init} reports the missing binary" "$(service_state)"
    fi
elif [ "$expect" = silence ]; then
    if [ "$said" = 0 ] && ! service_failed; then
        tap 0 'raba took the path back and had nothing to complain about'
    else
        tap 1 'raba took the path back and had nothing to complain about' \
            "$(grep 'raba: ' <<< "$journal" | head -1)"
    fi
elif [ "$said" -gt 0 ]; then
    tap 0 "the reason is in the log (${said} line(s))"
    grep 'raba: ' <<< "$journal" | head -3 | sed 's/^/#   /'
else
    tap 1 'the reason is in the log' 'nothing in the boot log this machine keeps'
    # Everything of ours that this boot did say, because the alternative is
    # reinstalling the guest to find out. A failure of this check means the
    # machine survived something and never said what, and the first question is
    # always whether the services ran at all.
    echo '#   what the raba services said:'
    if [ "$init" = systemd ]; then
        journalctl -b --no-pager --no-hostname -u 'raba*' 2>/dev/null | tail -20 | sed 's/^/#     /'
        echo '#   how they ended:'
        systemctl --no-pager --no-legend list-units 'raba*' --all 2>/dev/null | sed 's/^/#     /'
    else
        grep -i raba <<< "$journal" | tail -20 | sed 's/^/#     /'
        echo '#   how they ended:'
        rc-status --all 2>/dev/null | grep -i raba | sed 's/^/#     /'
    fi
fi

echo "1..${count}"
if [ "$failed" = 0 ]; then
    echo "# in-guest: survived"
else
    echo "# in-guest: ${failed} failed"
fi
# The machine has said everything it is going to say. Four spellings, because
# `poweroff` is a systemd command on one distribution, a util-linux one on the
# next and a dinit one on a third, and a guest that will not switch itself off
# costs the whole of the harness's timeout for a run that already finished.
poweroff 2> /dev/null \
    || shutdown -p now 2> /dev/null \
    || dinitctl shutdown -p 2> /dev/null \
    || halt -p 2> /dev/null
