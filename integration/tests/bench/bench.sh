#!/bin/bash
# Benchmark driver: one machine, three configurations, measured by one clock.
#
# Runs once per boot. Each boot measures the configuration the previous boot
# applied, applies the next one, and reboots; the last boot prints the table and
# powers off. The state lives in /var/lib/raba-bench, so a run that is killed
# can be looked at rather than guessed about.
#
# Why a state machine in the guest and not a loop on the host: the only numbers
# worth having come from systemd's own timestamps, which exist inside the guest
# and nowhere else. The host can time a QEMU process; it cannot tell firmware
# from kernel from initrd, and the difference between those is the whole
# question.
#
# What is deliberately not measured here: anything from `systemd-analyze blame`
# taken as a cost. Blame is recorded, because the gap between what it says and
# what the clock says is one of the findings, but it is never the finding.
set -u

state=/var/lib/raba-bench
plan="${state}/plan"
step_file="${state}/step"
results="${state}/results.tsv"
applied="${state}/applied"
reps="${RABA_BENCH_REPS:-3}"

mkdir -p "$state"

say() { echo "raba-bench: $*" > /dev/console; }

# --- the machine's boot configuration ---------------------------------------

# One HOOKS line, rewritten. Each splash goes where its own project's
# documentation puts it — plymouth after `base udev`, per the Arch wiki; raba
# after `consolefont`, per docs/boot-order.md — rather than both in one
# arbitrary slot. The placements are not equivalent and the report says so.
hooks_set() {
    local want="$1" line tokens=() out=() token
    line="$(grep -E '^HOOKS=' /etc/mkinitcpio.conf | tail -1)"
    line="${line#HOOKS=(}"
    line="${line%)}"
    read -r -a tokens <<< "$line"

    for token in "${tokens[@]}"; do
        case "$token" in
            raba | plymouth | sd-plymouth | plymouth-encrypt) continue ;;
        esac
        out+=("$token")
        # plymouth: immediately after udev or systemd, whichever this image has.
        if [ "$want" = plymouth ] && { [ "$token" = udev ] || [ "$token" = systemd ]; }; then
            out+=(plymouth)
        fi
        # raba: after consolefont, which must have run before the terminal is
        # measured.
        if [ "$want" = raba ] && { [ "$token" = consolefont ] || [ "$token" = sd-vconsole ]; }; then
            out+=(raba)
        fi
    done

    # An image without the anchor still gets the splash, late rather than never.
    case " ${out[*]} " in
        *" ${want} "*) ;;
        *) [ "$want" = none ] || out+=("$want") ;;
    esac

    sed -i "s|^HOOKS=.*|HOOKS=(${out[*]})|" /etc/mkinitcpio.conf
    grep -E '^HOOKS=' /etc/mkinitcpio.conf > /dev/console
}

# `splash` on the kernel command line is Plymouth's own switch: without it
# plymouthd runs and shows the boot log instead of the theme. RABA has no
# equivalent — it draws unless `raba.enable=0` says not to — so this is one
# place the two configurations must differ to be comparable.
cmdline_set() {
    local want="$1" extra=''
    [ "$want" = plymouth ] && extra='splash'

    if [ -f /etc/default/grub ] && command -v grub-mkconfig > /dev/null; then
        local current
        current="$(sed -nE 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"$/\1/p' /etc/default/grub | tail -1)"
        current="$(tr ' ' '\n' <<< "$current" | grep -vxE 'splash|quiet' | tr '\n' ' ')"
        sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${current} quiet ${extra}\"|" \
            /etc/default/grub
        grub-mkconfig -o /boot/grub/grub.cfg > /dev/null 2>&1
        echo grub
        return
    fi
    if compgen -G '/boot/loader/entries/*.conf' > /dev/null; then
        local entry
        for entry in /boot/loader/entries/*.conf; do
            sed -i -E "s/^(options\s+)(.*)$/\1\2/" "$entry"
            # Rewrite the options line with the splash words removed, then add.
            local opts
            opts="$(sed -nE 's/^options[[:space:]]+(.*)$/\1/p' "$entry" | tail -1)"
            opts="$(tr ' ' '\n' <<< "$opts" | grep -vxE 'splash|quiet' | tr '\n' ' ')"
            sed -i -E "s|^options[[:space:]]+.*|options ${opts} quiet ${extra}|" "$entry"
        done
        echo systemd-boot
        return
    fi
    echo none
}

units_set() {
    local want="$1"
    systemctl disable raba-start.service raba-quit.service raba-quit-wait.service > /dev/null 2>&1
    systemctl disable plymouth-quit.service plymouth-quit-wait.service > /dev/null 2>&1
    case "$want" in
        raba) systemctl enable raba-start.service raba-quit.service raba-quit-wait.service > /dev/null 2>&1 ;;
        plymouth) systemctl enable plymouth-quit.service plymouth-quit-wait.service > /dev/null 2>&1 ;;
    esac
}

apply() {
    local want="$1" loader
    say "configuring ${want}"
    hooks_set "$want"
    loader="$(cmdline_set "$want")"
    units_set "$want"
    # Diagnostics, not measurement. mkinitcpio's own warnings were discarded
    # here, and `install/raba` emits one -- "this image gets no splash" -- in
    # exactly the case where the splash then never draws. Discarding the output
    # of the step that builds the thing under test is how a run can report that
    # nothing happened without saying why.
    if ! mkinitcpio -P > "${state}/mkinitcpio.log" 2>&1; then
        say "mkinitcpio reported a problem for ${want}"
    fi
    grep -iE '(^|[^a-z])(raba|warning|error)' "${state}/mkinitcpio.log" 2>/dev/null \
        | while IFS= read -r l; do echo "#mkinitcpio[${want}] $l" > /dev/console; done
    # What actually landed in the image. The unit is the whole mechanism on a
    # systemd initramfs, and whether it is present is not something the boot
    # can be asked afterwards -- the real root has no such unit file.
    if command -v lsinitcpio > /dev/null; then
        for image in /boot/initramfs-linux.img /boot/initrd.img-* /boot/initramfs-*.img; do
            [ -f "$image" ] || continue
            lsinitcpio "$image" 2>/dev/null | grep -iE 'raba' \
                | while IFS= read -r l; do echo "#image[${want}] $l" > /dev/console; done
            break
        done
    fi
    echo "$want" > "$applied"
    echo "$loader" > "${state}/loader"
}

# --- what a boot is worth ----------------------------------------------------

# systemd's own microsecond timestamps, not the prose `systemd-analyze time`
# prints. Firmware and loader are left out on purpose: they are identical across
# the three configurations and are the noisiest part of a QEMU boot, so
# including them would widen every interval without telling anyone anything.
prop() {
    systemctl show -p "$1" --value 2> /dev/null | tr -d '\n'
}

# The driver is started by a timer, which can fire before the default target is
# reached on a slow boot. Reading the timestamps then gives zeros that look like
# a very fast boot, so wait for the one that marks the end.
wait_for_finish() {
    local waited=0
    while case "$(prop FinishTimestampMonotonic)" in '' | 0) true ;; *) false ;; esac \
        && [ "$waited" -lt 90 ]; do
        sleep 1
        waited=$((waited + 1))
    done
    if case "$(prop FinishTimestampMonotonic)" in '' | 0) true ;; *) false ;; esac; then
        say 'the boot never finished. Still running:'
        systemctl list-jobs --no-pager > /dev/console 2>&1
    fi
    return 0
}

unit_start() {
    local value
    value="$(systemctl show -p InactiveExitTimestampMonotonic --value "$1" 2> /dev/null | tr -d '\n')"
    case "$value" in '' | 0) echo '' ;; *) echo "$value" ;; esac
}

# When systemd said it was starting a unit, in microseconds since the kernel
# started, read out of the journal rather than off the unit.
#
# The unit property cannot answer this for RABA. raba-initrd.service exists only
# inside the initramfs; the real root has no such unit file, so `systemctl show`
# in the booted system reports nothing and the first run recorded RABA's start
# as "not recorded" -- and when a fallback was used, it recorded the real root's
# *resume* instead, three and a half seconds late, which is a wrong number
# rather than a missing one.
#
# The journal does carry it. systemd's initramfs journal is in /run and is
# flushed into the booted system's, so the line systemd logged when it started
# the splash is still there afterwards, with its monotonic timestamp. Same
# source, same clock, same phrasing for both projects.
#
# Not `journalctl -u`. A unit that only ever existed inside the initramfs is not
# attributed to its own name in the merged journal: the line PID 1 logs when it
# starts one carries the unit's *Description*, and `-u` matches neither. Asking
# that way returned nothing for raba-initrd.service and the report then
# announced that RABA had never started, in a boot where the journal plainly
# says `Started RABA boot splash (initramfs).` at 1.75s. The second argument is
# that description, so both projects are found the same way.
journal_start() {
    local unit="$1" description="${2:-}" pattern
    pattern="$unit"
    [ -n "$description" ] && pattern="${unit}|${description}"
    journalctl -b -o short-monotonic --no-pager 2> /dev/null \
        | grep -E "$pattern" \
        | grep -m1 -E 'Starting|Started' \
        | sed -nE 's/^\[[[:space:]]*([0-9]+)\.([0-9]{6})\].*/\1\2/p' \
        | sed -E 's/^0+([0-9])/\1/'
}

initramfs_size() {
    local image
    for image in /boot/initramfs-linux.img /boot/initrd.img-* /boot/initramfs-*.img; do
        [ -f "$image" ] && { stat -c%s "$image"; return; }
    done
    echo 0
}

blame_usec() {
    local line
    line="$(systemd-analyze blame --no-pager 2> /dev/null | grep -F " $1" | head -1 | awk '{print $1}')"
    [ -n "$line" ] || { echo ''; return; }
    case "$line" in
        *ms) echo $(( $(printf '%.0f' "${line%ms}") * 1000 )) ;;
        *s) printf '%.0f\n' "$(awk -v v="${line%s}" 'BEGIN{print v*1000000}')" ;;
        *) echo '' ;;
    esac
}

measure() {
    wait_for_finish
    local label="$1" splash_unit='' initrd_unit='' initrd_desc='' quit_unit='' rss=0
    # Two different moments, and the first run conflated them. plymouthd is one
    # process that survives switch_root, so plymouth-start.service is both the
    # start and the whole life of the splash. RABA is two processes by design:
    # raba-initrd.service draws in the initramfs and is killed at switch_root,
    # raba-start.service resumes from the frame it reached. Comparing
    # raba-start.service against plymouth-start.service compares RABA's *second*
    # instance against Plymouth's first, which made RABA look 2.5 seconds late
    # when it was already drawing.
    case "$label" in
        plymouth)
            splash_unit=plymouth-start.service
            initrd_unit=plymouth-start.service
            initrd_desc='Show Plymouth Boot Screen'
            quit_unit=plymouth-quit-wait.service
            ;;
        raba)
            splash_unit=raba-start.service
            initrd_unit=raba-initrd.service
            initrd_desc='RABA boot splash'
            quit_unit=raba-quit-wait.service
            ;;
    esac

    # Diagnostics. A run that reports "the splash never started" has to be able
    # to say why, and neither number above can: raba-initrd.service exists only
    # inside the initramfs, and /run/plymouth.pid is gone by the time this runs.
    # The journal kept both.
    if [ "$label" = raba ]; then
        # The whole initramfs phase, unit by unit, up to the frame RABA draws.
        # The gap between the initrd starting and the splash appearing is over a
        # second, and no number collected here could say what is in it.
        journalctl -b -o short-monotonic --no-pager _PID=1 2>/dev/null \
            | awk '{ print } /RABA boot splash \(initramfs\)\./ { exit }' \
            | while IFS= read -r l; do echo "#timeline $l" > /dev/console; done
        journalctl -b -o short-monotonic --no-pager 2>/dev/null \
            | grep -iE 'raba|plymouth' | head -10 \
            | while IFS= read -r l; do echo "#journal $l" > /dev/console; done
        systemctl list-unit-files --no-pager --no-legend 2>/dev/null \
            | grep -iE 'raba|plymouth' \
            | while IFS= read -r l; do echo "#unitfile $l" > /dev/console; done
    fi

    [ -r /run/raba-bench-rss ] && rss="$(cat /run/raba-bench-rss)"

    # Read, not computed: both splashes have quit and deleted their runtime
    # files long before this runs. The sampler catches them while they exist.
    local artifact=''
    [ -r /run/raba-bench-artifact ] && artifact="$(cat /run/raba-bench-artifact)"

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$label" \
        "$(prop KernelTimestampMonotonic)" \
        "$(prop InitRDTimestampMonotonic)" \
        "$(prop UserspaceTimestampMonotonic)" \
        "$(prop FinishTimestampMonotonic)" \
        "$(systemctl show -p ActiveEnterTimestampMonotonic --value multi-user.target 2> /dev/null | tr -d '\n')" \
        "$(initramfs_size)" \
        "${splash_unit:+$(unit_start "$splash_unit")}" \
        "${initrd_unit:+$(journal_start "$initrd_unit" "${initrd_desc:-}")}" \
        "$artifact" \
        "${quit_unit:+$(blame_usec "$quit_unit")}" \
        "$rss" \
        >> "$results"
}

# --- the report --------------------------------------------------------------

report() {
    echo 'raba-bench-results-begin' > /dev/console
    echo "#plan $(tr '\n' ' ' < "$plan")" > /dev/console
    echo "#loader $(cat "${state}/loader" 2> /dev/null)" > /dev/console
    echo "#kernel $(uname -r)" > /dev/console
    echo "#plymouth $(pacman -Q plymouth 2> /dev/null | awk '{print $2}')" > /dev/console
    echo "#raba $(raba --version 2> /dev/null | head -1)" > /dev/console
    echo "#hooks $(grep -E '^HOOKS=' /etc/mkinitcpio.conf | tail -1)" > /dev/console
    echo '#columns label kernel_us initrd_us userspace_us finish_us multi_user_us initramfs_bytes splash_start_us initrd_start_us artifact_us quit_blame_us rss_kib' > /dev/console
    while IFS= read -r line; do echo "$line" > /dev/console; done < "$results"
    echo 'raba-bench-results-end' > /dev/console
}

# --- the state machine -------------------------------------------------------

if [ ! -s "$plan" ]; then
    # Interleaved, not blocked: three runs of one configuration back to back
    # would absorb any drift in the host's load into that configuration alone.
    : > "$plan"
    for _ in $(seq 1 "$reps"); do
        printf 'none\nplymouth\nraba\n' >> "$plan"
    done
    : > "$results"
    echo 0 > "$step_file"

    # cloud-init has done its one job. Leaving it enabled costs every measured
    # boot several seconds of datasource probing and network waiting, which is
    # noise in all three configurations and was worse than noise here: its
    # network stage ran with no timeout and multi-user.target was never
    # reached, so the first run came back with nine empty rows.
    touch /etc/cloud/cloud-init.disabled
    systemctl disable cloud-init.service cloud-init-local.service \
        cloud-init-network.service cloud-config.service cloud-final.service \
        > /dev/null 2>&1
    systemctl disable systemd-networkd-wait-online.service > /dev/null 2>&1
    say "plan: $(wc -l < "$plan") boots"
    apply "$(sed -n '1p' "$plan")"
    say 'rebooting into step 1'
    systemctl reboot
    exit 0
fi

step="$(cat "$step_file")"
step=$((step + 1))
echo "$step" > "$step_file"

config="$(sed -n "${step}p" "$plan")"
if [ -n "$config" ]; then
    measure "$config"
    say "measured ${config} (${step}/$(wc -l < "$plan"))"
fi

next="$(sed -n "$((step + 1))p" "$plan")"
if [ -n "$next" ]; then
    apply "$next"
    systemctl reboot
    exit 0
fi

report
systemctl poweroff
