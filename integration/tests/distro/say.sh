#!/bin/sh
# Say something where the host can read it.
#
# `/dev/console` is not always the line the host is reading. Writes to it from
# userspace go to the console the kernel calls preferred, which is the last
# `console=` on the command line — and Alpine's cloud image ends that list with
# `tty0`. A marker sent there lands on a screen that gets photographed instead
# of on the serial port that gets grepped, and the run looks like a guest that
# never said anything. The first Alpine run failed exactly that way: four
# complete boots, an empty serial log, and nothing wrong with the guest.
#
# The harness always attaches a serial port, so prefer it and fall back.
#
# SPDX-License-Identifier: GPL-3.0-or-later

for device in /dev/ttyS0 /dev/console; do
    if [ -w "$device" ]; then
        echo "$*" > "$device" 2> /dev/null && exit 0
    fi
done
echo "$*"
