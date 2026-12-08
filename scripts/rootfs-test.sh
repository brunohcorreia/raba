#!/usr/bin/env bash
# Tier 3d: build a bootable machine from a rootfs tarball, and boot it.
#
# Tier 3b drives a distribution's own cloud image through cloud-init, which
# means it can only reach distributions that publish one. That rules out every
# dinit, runit and s6 machine there is: Chimera, Void and Artix ship live ISOs
# and rootfs tarballs and nothing else. The service files for those init
# systems were written from their documentation and had never been booted.
#
# This tier builds the machine instead of downloading it. A rootfs tarball is
# unpacked, a toolchain and a kernel are installed into it with the
# distribution's own package manager, RABA is built from the working tree and
# installed the way its own `raba-setup` says to, and the result is turned into
# a filesystem image and booted.
#
#   chimera   musl, dinit, clang/LLVM, BSD userland, initramfs-tools
#   void      glibc, runit, xbps, dracut
#
# runit is the reason void is here. It has no ordering between services at all,
# so there is no moment a quit service can be scheduled at that means "the boot
# is done" — see integration/init/runit/raba-quit/run. Everything RABA ships
# for it was written from the documentation and had never been booted.
#
# No root on the host, and that is not a convenience. `unshare --map-auto` maps
# this user's subuid range into a namespace where the unpacked tree can own
# files as uid 0, 81 and 998 the way the tarball says it should; `mke2fs -d`
# builds the filesystem image from that tree without ever mounting it. Both are
# ordinary user operations. A tier that needed root would be a tier nobody ran.
#
# There is no bootloader. QEMU is handed the kernel and the initramfs out of
# the tree directly, which skips an install step that would say nothing about
# RABA.
#
# Usage:
#   scripts/rootfs-test.sh [--distro chimera|void] [--keep] [--refresh]
#   scripts/rootfs-test.sh --rebuild      reuse the unpacked root, rebuild RABA
#
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
distro=chimera
keep=0
refresh=0
rebuild=0

die() {
    echo "rootfs-test: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --distro) distro="$2"; shift 2 ;;
        --keep) keep=1; shift ;;
        --refresh) refresh=1; shift ;;
        --rebuild) rebuild=1; shift ;;
        -h | --help) sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

# --- what the host needs ------------------------------------------------------

for tool in unshare mke2fs qemu-system-x86_64 curl tar; do
    command -v "$tool" > /dev/null || die "${tool} is not installed"
done
# `--map-auto` needs a subuid range for this user. Without one the unpack
# cannot create a file owned by uid 81, and the failure arrives as a tar error
# three minutes in rather than as a sentence here.
grep -q "^${USER}:" /etc/subuid 2> /dev/null \
    || die "no subuid range for ${USER}; see subuid(5). Needed to unpack a root tree as root."

# --- the distribution ---------------------------------------------------------

case "$distro" in
    chimera)
        # The bootstrap tarball and not the full one: `full` is a desktop, and
        # its pinned llvm-libs conflicts with the current clang the moment
        # anything is installed.
        rootfs_url_base=https://repo.chimera-linux.org/live/latest
        rootfs_name=chimera-linux-x86_64-ROOTFS-20261103-bootstrap.tar.gz
        repo=https://repo.chimera-linux.org/current/main
        # `gmake` and not `make`: Chimera's userland is chimerautils, derived
        # from FreeBSD, and it has no GNU make at all. A person installing RABA
        # here types `gmake`.
        make=gmake
        packages=(
            chimerautils gmake rust cargo scdoc clang lld
            linux-lts initramfs-tools udev-initramfs-tools
            dinit dinit-chimera dinit-chimera-udev util-linux procps
            # Chimera's getty, and the services that put one on tty1. Without
            # them nothing on the machine ever wants the console back, so the
            # splash hands it to an empty screen and the one behaviour this
            # tier exists to watch — the login prompt taking the screen — has
            # nothing to happen. `-links` is the part that enables them.
            nyagetty nyagetty-dinit nyagetty-dinit-links
            # The harness's dependency and not RABA's. Chimera ships no bash
            # at all, and `integration/tests/distro/check.sh` is a bash script
            # shared with every other tier. Without this the guest boots, the
            # check service starts, the interpreter is not there, and the run
            # ends as a silent timeout with a correct splash behind it.
            bash
        )
        init=dinit
        # apk needs to be told where the repository is; the bootstrap tarball
        # carries no list.
        pkg_setup='mkdir -p /etc/apk/repositories.d && echo "'"${repo}"'" > /etc/apk/repositories.d/main.list && /usr/bin/apk update'
        pkg_add='/usr/bin/apk add --no-interactive'
        initrd_name='initrd.img-%s'
        initramfs_build='update-initramfs -u'
        initramfs_list='lsinitramfs'
        ;;
    void)
        # The ROOTFS tarball and not the live ISO: this is `base-voidstrap`,
        # which is the smallest thing Void publishes that xbps can build on.
        rootfs_url_base=https://repo-default.voidlinux.org/live/current
        rootfs_name=void-x86_64-ROOTFS-20250202.tar.xz
        repo=https://repo-default.voidlinux.org/current
        make="make"
        packages=(
            # Named one by one rather than through a metapackage: the tarball
            # is already base-voidstrap, and pulling a second base metapackage
            # over it is a way to be told about a conflict instead of getting a
            # toolchain.
            bash make gcc rust cargo scdoc pkg-config
            linux-lts dracut
            # `runit-void` is the part that makes this a bootable machine
            # rather than a chroot: it carries PID 1's stage scripts and the
            # agetty services, without which nothing on the machine ever wants
            # the console back and the one behaviour this tier exists to watch
            # has nothing to happen.
            runit-void util-linux procps-ng eudev kbd
        )
        init=runit
        # xbps reads its repositories from the tarball's own configuration, so
        # there is nothing to write. The sync is still needed: the tarball is
        # older than the packages it is about to install against.
        pkg_setup='xbps-install -Suy xbps && xbps-install -Suy'
        pkg_add='xbps-install -y'
        initrd_name='initramfs-%s.img'
        # `--kver` because dracut defaults to `uname -r`, which inside a chroot
        # is the *host's* running kernel: without it the image is built for a
        # kernel that is not in the tree and written under that kernel's name.
        # `--no-hostonly` because hostonly reads the machine dracut is running
        # on to decide which drivers to include, and that machine is this one,
        # not the guest.
        initramfs_build='dracut --force --no-hostonly --kver @KVER@ @INITRD@'
        initramfs_list='lsinitrd'
        ;;
    *) die "unknown distribution: ${distro}" ;;
esac

work="${root}/target/rootfs/${distro}"
tree="${work}/root"
image="${work}/disk.ext4"
tarball="${work}/rootfs.tar"
mkdir -p "$work"

# --- running a command inside the tree ----------------------------------------

# in_root <command...>
#
# A user namespace with the subuid range mapped, a private mount namespace with
# /proc, /sys and /dev bound in, and a chroot. The mounts live and die with the
# namespace, so nothing is left behind on the host and nothing has to be
# unmounted on the way out — which also means they are never visible to the
# `mke2fs` below, and the host's /proc cannot end up inside the image.
in_root() {
    unshare --user --map-auto --map-root-user --mount --propagation private \
        bash -c '
            tree=$1; shift
            mount --rbind /proc "${tree}/proc"
            mount --rbind /sys  "${tree}/sys"
            mount --rbind /dev  "${tree}/dev"
            cp /etc/resolv.conf "${tree}/etc/resolv.conf" 2> /dev/null || true
            exec chroot "$tree" "$@"
        ' -- "$tree" "$@"
}

# --- the root tree ------------------------------------------------------------

if [ "$refresh" = 1 ] || [ ! -s "$tarball" ]; then
    echo "rootfs-test: downloading the ${distro} rootfs (cached after this)"
    curl -fSL --progress-bar -o "${tarball}.part" "${rootfs_url_base}/${rootfs_name}" \
        || die "the download failed"
    mv "${tarball}.part" "$tarball"
fi

if [ "$rebuild" = 0 ] || [ ! -d "${tree}/usr" ]; then
    echo "rootfs-test: unpacking and installing a toolchain (several minutes)"
    rm -rf "$tree"
    mkdir -p "$tree"
    # Inside the namespace, so the tarball's uids land as themselves.
    unshare --user --map-auto --map-root-user \
        tar -C "$tree" -xf "$tarball" 2> /dev/null \
        || die "the rootfs would not unpack"

    in_root /bin/sh -c "$pkg_setup" > "${work}/pkg.log" 2>&1 \
        || { tail -20 "${work}/pkg.log" >&2; die "could not reach ${repo}"; }
    in_root /bin/sh -c "${pkg_add} $(printf '%q ' "${packages[@]}")" >> "${work}/pkg.log" 2>&1 \
        || { tail -25 "${work}/pkg.log" >&2; die "the packages did not install"; }
fi

# The kernel the tree actually got, rather than a version pinned in this script
# that goes stale the first time the distribution updates. One kernel is
# installed, so the first match is the only match.
kernel_version=$(
    find "${tree}/boot" -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2> /dev/null \
        | sed 's/^vmlinuz-//' | sort | head -1
)
[ -n "$kernel_version" ] || die "no kernel in ${tree}/boot"
# shellcheck disable=SC2059  # the format string is this script's, not input
initrd_path="/boot/$(printf "$initrd_name" "$kernel_version")"
initrd="${tree}${initrd_path}"

# --- RABA, built the way a person on this distribution would -------------------

echo "rootfs-test: building RABA from the working tree"
rm -rf "${tree}/usr/src/raba"
mkdir -p "${tree}/usr/src/raba"
# The tracked tree, so an experiment left in target/ is not what gets tested.
( cd "$root" && git ls-files -z | tar --null -T - -cf - ) \
    | tar -C "${tree}/usr/src/raba" -xf - \
    || die "could not copy the working tree in"

in_root /bin/sh -c "cd /usr/src/raba && ${make} all && ${make} install" \
    > "${work}/build.log" 2>&1 \
    || { tail -25 "${work}/build.log" >&2; die "RABA did not build on ${distro}"; }

# --- install it the way raba-setup says ----------------------------------------

in_root /bin/sh -c '
    set -e
    printf "[Boot]\nTheme=auto\nTimeout=25\n" > /etc/raba/raba.conf
    raba --check
    echo "--- raba-setup ---"
    raba-setup
' > "${work}/setup.log" 2>&1 || { cat "${work}/setup.log" >&2; die "raba --check failed"; }
sed 's/^/  /' "${work}/setup.log"

install_services_dinit() {
    in_root /bin/sh -c '
    set -e
    install -Dm644 /usr/share/raba/init/dinit-raba      /etc/dinit.d/raba
    install -Dm644 /usr/share/raba/init/dinit-raba-quit /etc/dinit.d/raba-quit
    # The harness adds this line and the shipped file does not. Without it a
    # process service'\''s output goes to the console, where RABA sees a
    # terminal on stderr and so does not also write to the kernel log — and the
    # in-guest check, which has no journal to read on this init, is blind to a
    # refusal the host can see on the serial line. Pointing it at a file both
    # keeps the output and makes RABA treat stderr as it would in an initramfs.
    echo "logfile = /run/raba.svc.log" >> /etc/dinit.d/raba
    # `--offline` because there is no dinit running in a chroot to talk to.
    # It still parses the service description, so a file dinit would reject
    # is rejected here rather than at boot.
    #
    # Idempotent by hand: `dinitctl enable` on a service that is already
    # enabled exits non-zero with `service already enabled`, which is the
    # correct state and not a failure. `--rebuild` reuses the tree, so the
    # second run of this script would otherwise always stop here.
    for service in raba raba-quit; do
        dinitctl --offline enable "$service" \
            || [ -L "/etc/dinit.d/boot.d/${service}" ] \
            || exit 1
    done
'
}

# runit has no service descriptions and no ordering: a service is a directory
# with a `run` in it, and it is enabled by a symlink into the directory
# runsvdir watches. Everything the shipped files do, they do by hand.
install_services_runit() {
    in_root /bin/sh -c '
    set -e
    install -Dm755 /usr/share/raba/init/runit/run           /etc/sv/raba/run
    install -Dm755 /usr/share/raba/init/runit/finish        /etc/sv/raba/finish
    install -Dm755 /usr/share/raba/init/runit/raba-quit-run /etc/sv/raba-quit/run
    # No `conf`, on purpose. The shipped script has a default condition and
    # this tier exists to find out whether it is the right one. Writing a
    # condition here would test an opinion held by the harness rather than the
    # one RABA ships.
    mkdir -p /etc/runit/runsvdir/default
    for service in raba raba-quit; do
        ln -sf "/etc/sv/${service}" "/etc/runit/runsvdir/default/${service}"
    done
'
}

"install_services_${init}" > "${work}/initramfs.log" 2>&1 \
    || { tail -20 "${work}/initramfs.log" >&2; die "enabling the services failed"; }

initramfs_build=${initramfs_build//@KVER@/$kernel_version}
initramfs_build=${initramfs_build//@INITRD@/$initrd_path}
in_root /bin/sh -c "$initramfs_build" >> "${work}/initramfs.log" 2>&1 \
    || { tail -25 "${work}/initramfs.log" >&2; die "the initramfs would not build"; }

# Did the generator actually carry it in? This is the question the whole
# initramfs half of the project turns on, and `update-initramfs` exits 0
# whether or not a hook found anything.
inside=$(in_root /bin/sh -c "${initramfs_list} ${initrd_path}" 2> /dev/null || true)
# The two listers print different shapes: `lsinitramfs` gives bare paths,
# `lsinitrd` gives an `ls -l` line whose last field is the path. Anchoring on
# the separator covers both and still refuses a path that merely ends in these
# characters.
grep -qE '(^|[ /])usr/bin/raba$' <<< "$inside" \
    || die "the initramfs was rebuilt and raba is not in it"
echo "rootfs-test: raba is in ${initrd_path}"

# --- the harness inside the guest ----------------------------------------------

install -Dm755 "${root}/integration/tests/distro/say.sh"   "${tree}/usr/local/bin/raba-say"
install -Dm755 "${root}/integration/tests/distro/watch.sh" "${tree}/usr/local/bin/raba-watch"
install -Dm755 "${root}/integration/tests/distro/check.sh" "${tree}/usr/local/bin/raba-check"

harness_dinit() {
    # Beside the splash, and ordered the same way, so it is sampling while
    # there is something to sample.
    cat > "${tree}/etc/dinit.d/raba-watch" << 'SVC'
type = scripted
command = /bin/sh -c "/usr/local/bin/raba-watch &"
restart = false
after = early-console.target
SVC
    # After everything, and then ten seconds more. The check asks whether the
    # screen was handed back, so there has to be something to hand it to, and
    # the thing that takes it is a getty this machine starts after
    # `local.target`.
    #
    # `after = local.target` and not `after = login.target`. Ordering on the
    # login target looks more precise and is how this was written first; the
    # boot then stopped at `local.target` and the check never ran at all.
    # `after` waits for a service that is *starting*, and waiting for one that
    # has not got there yet is indistinguishable from hanging. A sleep is
    # cruder and it finishes.
    #
    # The marker is printed before the sleep so that a run which produces no
    # TAP can still say whether dinit ever started this.
    cat > "${tree}/etc/dinit.d/raba-check" << 'SVC'
type = scripted
command = /bin/sh -c "echo 'raba-check: dinit started it' > /dev/ttyS0; sleep 10; /usr/local/bin/raba-check"
restart = false
# dinit cancels a start that takes longer than 60 seconds. This one waits for
# the gettys and then reads every console on the machine, and a cancelled check
# is a run with no verdict rather than a failing one.
start-timeout = 0
after = local.target
SVC
    ln -sf ../raba-watch "${tree}/etc/dinit.d/boot.d/raba-watch"
    ln -sf ../raba-check "${tree}/etc/dinit.d/boot.d/raba-check"
}

# The same two jobs with none of the ordering, because runit has none to offer.
# Every enabled service starts at once, so "after the splash" and "after the
# boot" are both spelled `sleep`, and each service takes itself down when it is
# done — runsv restarts anything that exits.
harness_runit() {
    mkdir -p "${tree}/etc/sv/raba-watch" "${tree}/etc/sv/raba-check"
    cat > "${tree}/etc/sv/raba-watch/run" << 'SVC'
#!/bin/sh
exec 2>&1
/usr/local/bin/raba-watch
exec sv down raba-watch
SVC
    # Long enough for the splash to run its course and for the quit service to
    # see `sv check agetty-tty1` succeed. The marker goes out first so that a
    # run with no TAP at all still says whether runsvdir ever started this.
    cat > "${tree}/etc/sv/raba-check/run" << 'SVC'
#!/bin/sh
exec 2>&1
echo 'raba-check: runsvdir started it' > /dev/ttyS0
sleep 40
/usr/local/bin/raba-check
exec sv down raba-check
SVC
    chmod 755 "${tree}/etc/sv/raba-watch/run" "${tree}/etc/sv/raba-check/run"
    mkdir -p "${tree}/etc/runit/runsvdir/default"
    for service in raba-watch raba-check; do
        ln -sf "/etc/sv/${service}" "${tree}/etc/runit/runsvdir/default/${service}"
    done
}

"harness_${init}"
printf '/dev/vda  /  ext4  rw,relatime  0 1\n' > "${tree}/etc/fstab"

# --- the disk ------------------------------------------------------------------

echo "rootfs-test: building the filesystem image"
rm -f "$image"
# Outside `in_root`, and that is the point: nothing is mounted here, so what
# mke2fs copies is the tree and not the host's /proc. The uids are read inside
# the same kind of namespace that wrote them, so root in the image is root.
unshare --user --map-auto --map-root-user \
    mke2fs -q -t ext4 -L RABAROOT -d "$tree" "$image" 8G \
    || die "could not build the filesystem image"

# --- boot it -------------------------------------------------------------------

serial="${work}/serial.log"
shots="${work}/shots"
rm -rf "$shots"
mkdir -p "$shots"
rm -f "$serial"

accel=(-cpu max)
[ -w /dev/kvm ] && accel=(-enable-kvm -cpu host)

monitor="${work}/monitor.in"
rm -f "$monitor"
mkfifo "$monitor"

qemu_pid=
monitor_path="$monitor"
# shellcheck disable=SC2329  # invoked by the trap below
cleanup_guest() {
    [ -n "$qemu_pid" ] && kill "$qemu_pid" 2> /dev/null
    rm -f "$monitor_path"
}
trap cleanup_guest EXIT INT TERM

echo "rootfs-test: booting ${distro}"
# `console=ttyS0` last. The kernel's preferred console — the one userspace
# writes reach through /dev/console — is the last one named, and a verdict the
# host cannot read is a run with no result. tty0 is still there for the splash
# to draw on; see integration/tests/distro/say.sh.
qemu-system-x86_64 \
    -kernel "${tree}/boot/vmlinuz-${kernel_version}" \
    -initrd "$initrd" \
    -append "root=/dev/vda rw console=tty0 console=ttyS0 loglevel=4" \
    -drive "file=${image},if=virtio,format=raw" \
    -m 2048 -smp 2 "${accel[@]}" \
    -display none -vga std \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -serial "file:${serial}" \
    -monitor stdio \
    < "$monitor" > "${work}/monitor.log" 2>&1 &
qemu=$!
qemu_pid=$qemu
exec 3> "$monitor"

# Four frames a second from the start. This machine boots in seconds, so unlike
# tier 3b there is no long install to sample through and no reason to follow the
# guest: the whole run is the window worth photographing.
#
# The frame cap stops the *camera*, not the run. A frame is three megabytes, so
# a guest that boots and then sits there must not fill the disk — but ending
# the loop on that cap also kills qemu, which is what the first version did:
# the checks were still running at a hundred seconds, the guest was killed
# underneath them, and the run was reported as a timeout.
#
# Ten minutes, and not the three the cap used to impose by accident. The in-
# guest checks list a fifty-megabyte initramfs to see whether RABA is in it,
# and that is not quick on two shared cores.
#
# Waiting for qemu to exit is waiting for the guest to power itself off, and
# that is not the same thing as the guest having finished. Chimera's dinit
# takes `poweroff`, stops every service in order, and then stops: the machine
# never goes down, and a run with a complete TAP plan in the serial log was
# reported as a ten-minute timeout. The plan line is the guest saying it is
# done, so it ends the wait. The grace period after it is for the machines that
# do power off, whose shutdown belongs in the log and in the screenshots.
# qemu exiting closes the monitor fifo, and the next screendump written into
# it raises SIGPIPE in this shell. The loop below stops when qemu is gone, but
# between that test and the write there is a window, and a run that dies of
# signal 13 reports nothing at all: Void booted, ran every check and powered
# itself off cleanly, and this script was killed before it printed a verdict.
trap '' PIPE

count=0
finished=0
deadline=$((SECONDS + 600))
while kill -0 "$qemu" 2> /dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    if [ "$finished" = 0 ] && grep -qaE '^1\.\.[0-9]+' "$serial" 2> /dev/null; then
        finished=1
        deadline=$((SECONDS + 30))
    fi
    if [ "$count" -lt 400 ]; then
        count=$((count + 1))
        printf 'screendump %s/%04d.ppm\n' "$shots" "$count" >&3 2> /dev/null || true
        sleep 0.25
    else
        sleep 2
    fi
done
# A machine still up here either finished and would not power off, which is
# Chimera and is not a finding, or ran out of time, which is.
timed_out=0
if kill -0 "$qemu" 2> /dev/null; then
    [ "$finished" = 1 ] || timed_out=1
    kill "$qemu" 2> /dev/null || true
fi
exec 3>&-
wait "$qemu" 2> /dev/null || true
qemu_pid=

# --- what came back -------------------------------------------------------------

[ -s "$serial" ] || die "${distro}: the guest said nothing at all"
tap="${work}/tap.log"
sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r$//; s/^\[[ 0-9.]+\] //' "$serial" > "$tap"

grep -aE '^(ok|not ok|# |1\.\.)' "$tap" || true

plan="$(grep -aoE '^1\.\.[0-9]+' "$tap" | tail -1 || true)"
failures="$(grep -ac '^not ok' "$tap" || true)"

verdict="no screen analysis"
best=''
if command -v python3 > /dev/null; then
    analysis="$(python3 -I "${root}/scripts/screen-colours.py" "$shots" || true)"
    verdict="$(head -1 <<< "$analysis")"
    best="$(sed -n 's/^best=//p' <<< "$analysis")"
fi
echo "# screen: ${verdict}"
if [ -n "$best" ] && [ -f "$best" ]; then
    cp "$best" "${work}/screen.ppm"
    command -v magick > /dev/null && magick "${work}/screen.ppm" "${work}/screen.png" 2> /dev/null
    echo "# kept: ${work}/screen.$( [ -f "${work}/screen.png" ] && echo png || echo ppm )"
fi
[ "$keep" = 1 ] || rm -f "${shots}"/*.ppm

[ "$timed_out" = 1 ] && echo "rootfs-test: ${distro} timed out" >&2
if [ -z "$plan" ]; then
    echo "rootfs-test: ${distro} never ran the checks. The last of what it said:" >&2
    tail -25 "$tap" | sed 's/^/#   /' >&2
    exit 1
fi
if [ "$failures" != "0" ]; then
    echo "rootfs-test: ${distro}: ${failures} failed" >&2
    exit 1
fi
echo "rootfs-test: ${distro} passed"
