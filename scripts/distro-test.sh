#!/usr/bin/env bash
# Tier 3b: install RABA on a real distribution, reboot it, and look at the screen.
#
# Everything before this tier runs against a kernel plus an initramfs we built.
# This one takes the distribution's own cloud image, installs RABA the way a
# person on that distribution would, rebuilds the real initramfs with the real
# generator, and reboots into it. The checks then run inside the booted system,
# and the host watches the screen through QEMU's monitor while it happens.
#
#   arch     the packages the PKGBUILD produces, with pacman -U, plus mkinitcpio
#   debian   from source with the distribution's own cargo, plus initramfs-tools
#   ubuntu   the same, on the LTS most packaging is done against, and on uutils
#   fedora   from source with the distribution's own cargo, plus dracut
#   alpine   from source, musl and OpenRC, started by the init system
#   gentoo   from source with a toolchain emerged first, plus dracut
#
# The source builds are a real question and not a formality: they say whether
# somebody on that distribution can build RABA with what is in its repositories
# today.
#
# Ubuntu is Debian's generator and Debian's init on a different userland: 26.04
# LTS replaced GNU coreutils with uutils' Rust rewrite for everything except
# `cp`, `mv` and `rm`. RABA's build-time hooks call `printf`, `mkdir -p`,
# `dirname` and `cat`, and this is where those run on an implementation that is
# not GNU and is not BSD. Its `cargo` is also the second real test of the
# minimum Rust version, after Debian's.
#
# Alpine is not systemd, which is the whole reason it is here. The service
# files for OpenRC, runit, s6 and dinit shipped for a year without ever being
# booted, and the first boot of one of them produced six defects. See
# docs/alpine.md.
#
# It is also the only one of the five that could be here: of the distributions
# that do not run systemd, Alpine alone publishes a bootable disk image with
# cloud-init in it. Void, Chimera and Artix publish live ISOs and rootfs
# tarballs, which this harness cannot drive, and Gentoo's two disk images both
# carry systemd.
#
# Alpine has no initramfs step on purpose: mkinitfs has no hook, so the splash
# is started by OpenRC and the image checks are skipped rather than failed.
#
# No root on the host: the image is a copy-on-write overlay, the cloud-init seed
# and the payload are FAT filesystems made with mkfs.vfat, and QEMU runs as you.
#
# Usage:
#   scripts/distro-test.sh [--distro arch|debian|ubuntu|fedora|alpine|gentoo] [--keep]
#   scripts/distro-test.sh --all          each of them in turn
#   scripts/distro-test.sh --refresh      download the cloud image again
#
# The download is cached in target/distro/<distro>/base.qcow2 and is the only
# slow part on a second run. See docs/development.md.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
distros=(arch)
keep=0
keep_installed=0
show_console=0
refresh=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --distro)
            shift
            distros=("${1:-arch}")
            ;;
        --all) distros=(arch debian ubuntu fedora alpine gentoo) ;;
        --keep) keep=1 ;;
        # Leave an installed disk behind for scripts/resilience.sh, which boots
        # one over and over — power cut at a chosen second, a sabotage case on a
        # disk — and has no business spending ten minutes installing each time.
        --keep-installed) keep_installed=1 ;;
        --console) show_console=1 ;;
        --refresh) refresh=1 ;;
        -h | --help)
            sed -n '2,28p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *)
            echo "distro-test: unknown option $1" >&2
            exit 2
            ;;
    esac
    shift
done

die() {
    echo "distro-test: $*" >&2
    exit 1
}

skip() {
    echo "# skipped: $*"
    exit 0
}

for tool in qemu-system-x86_64 qemu-img mkfs.vfat mcopy curl; do
    command -v "$tool" > /dev/null || skip "$tool is not installed"
done
firmware=/usr/share/edk2/x64/OVMF.4m.fd
[ -r "$firmware" ] || firmware=/usr/share/OVMF/OVMF_CODE.fd
[ -r "$firmware" ] || skip "no OVMF firmware found (package: edk2-ovmf)"

# Indent a file so it can be the body of a cloud-config `content: |` block.
indented() {
    sed 's/^/      /' "$1"
}

# The service files the guest needs, in two halves because `raba-watch` is
# written between them by `indented`.
#
# Two init systems and not one: tier 3b used to be systemd everywhere, which
# made it blind to exactly the path that had never booted. See docs/alpine.md.
# The four services say the same thing in both spellings:
#
#   raba-case      before the splash, on a writable root — the sabotage window
#   raba-watch     beside the splash — which terminal is on screen
#   raba-check     after the boot is up, when nothing was sabotaged
#   raba-survived  after the boot is up, when something was
services_before_watch() {
    case "$1" in
        systemd)
            cat << 'UNITS'
  - path: /etc/systemd/system/raba-case.service
    content: |
      [Unit]
      Description=RABA test: break the splash on purpose
      # Before the splash and after the root filesystem is writable, which is
      # the whole window in which an installed RABA can be sabotaged.
      DefaultDependencies=no
      After=systemd-remount-fs.service
      Before=raba-start.service
      [Service]
      Type=oneshot
      RemainAfterExit=yes
      ExecStart=/usr/local/bin/raba-case
      StandardOutput=journal+console
      StandardError=journal+console
      [Install]
      WantedBy=sysinit.target
  - path: /etc/systemd/system/raba-survived.service
    content: |
      [Unit]
      Description=RABA post-boot checks after a sabotage
      After=multi-user.target
      ConditionPathExists=/run/raba-case-applied
      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/raba-survived
      StandardOutput=journal+console
      StandardError=journal+console
      [Install]
      WantedBy=multi-user.target
UNITS
            ;;
        openrc)
            # `depend()` and not unit ordering: OpenRC has `before`, `after` and
            # `need`, and `after *` for last in the runlevel. The conditions
            # that systemd spells as `ConditionPathExists` are a test at the top
            # of `start()`, which is the only place OpenRC offers.
            cat << 'UNITS'
  - path: /etc/init.d/raba-case
    permissions: '0755'
    content: |
      #!/sbin/openrc-run
      # shellcheck disable=SC2034
      description="RABA test: break the splash on purpose"
      depend() {
          need localmount
          before raba
      }
      start() {
          ebegin "$description"
          /usr/local/bin/raba-case
          eend 0
      }
      stop() {
          return 0
      }
  - path: /etc/init.d/raba-survived
    permissions: '0755'
    content: |
      #!/sbin/openrc-run
      # shellcheck disable=SC2034
      description="RABA post-boot checks after a sabotage"
      depend() {
          after *
      }
      start() {
          # The sabotage marker is this service's whole reason to run. Without
          # it raba-check is the right question and this one is the wrong one.
          [ -f /run/raba-case-applied ] || return 0
          # Backgrounded for the same reason as raba-check: this runlevel is
          # what busybox init is waiting on before it starts a single getty,
          # and "a login prompt is up" is the one thing this script exists to
          # assert.
          start-stop-daemon --start --background \
              --exec /bin/sh -- -c 'sleep 6; exec /usr/local/bin/raba-survived'
          eend 0
      }
      stop() {
          return 0
      }
UNITS
            ;;
        *) die "no service files for init: $1" ;;
    esac
}

services_after_watch() {
    case "$1" in
        systemd)
            cat << 'UNITS'
  - path: /etc/systemd/system/raba-watch.service
    content: |
      [Unit]
      Description=RABA test: which terminal is on screen
      # No default dependencies, so this starts beside the splash rather than
      # after the filesystems — and therefore no condition on a file under
      # /var either, which on Fedora is not mounted yet at that point and
      # skipped the whole unit. Running on the install boot too costs twelve
      # seconds of sampling a console nobody is drawing on.
      DefaultDependencies=no
      After=raba-start.service
      [Service]
      Type=simple
      ExecStart=/usr/local/bin/raba-watch
      [Install]
      WantedBy=sysinit.target
  - path: /etc/systemd/system/raba-check.service
    content: |
      [Unit]
      Description=RABA post-boot checks
      After=multi-user.target
      ConditionPathExists=/var/lib/raba-installed
      # A sabotaged boot gets raba-survived.service instead: asking whether the
      # initramfs still has a theme in it, on a machine whose themes were
      # truncated on purpose, is asking the wrong question.
      ConditionPathExists=!/run/raba-case-applied
      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/raba-check
      StandardOutput=journal+console
      StandardError=journal+console
      [Install]
      WantedBy=multi-user.target
runcmd:
  - /usr/local/bin/raba-install
  - systemctl enable raba-check.service raba-watch.service raba-case.service raba-survived.service
  - touch /var/lib/raba-installed
  - /usr/local/bin/raba-say raba-test-rebooting
  - systemctl reboot
UNITS
            ;;
        openrc)
            cat << 'UNITS'
  - path: /etc/init.d/raba-watch
    permissions: '0755'
    content: |
      #!/sbin/openrc-run
      # shellcheck disable=SC2034
      description="RABA test: which terminal is on screen"
      depend() {
          after raba
      }
      start() {
          # Backgrounded by hand and with no pid file. `command_background`
          # wants one, and OpenRC then calls the service `crashed` for the rest
          # of the boot once the watcher finishes its twelve seconds — which is
          # the watcher succeeding.
          start-stop-daemon --start --background \
              --exec /usr/local/bin/raba-watch
          eend 0
      }
      stop() {
          return 0
      }
  - path: /etc/init.d/raba-check
    permissions: '0755'
    content: |
      #!/sbin/openrc-run
      # shellcheck disable=SC2034
      description="RABA post-boot checks"
      depend() {
          after *
      }
      start() {
          [ -f /var/lib/raba-installed ] || return 0
          # A sabotaged boot gets raba-survived instead.
          [ -f /run/raba-case-applied ] && return 0
          # Backgrounded, and that is not a convenience. busybox init runs
          # `/sbin/openrc default` as a `::wait:` entry and spawns the gettys
          # in /etc/inittab only once it returns. A check that runs inside that
          # runlevel cannot see a login prompt no matter how correct the boot
          # was: it is asking whether the screen was handed back before there
          # was anything to hand it to. Six seconds on the far side of the
          # runlevel asks the machine a person would be sitting at.
          start-stop-daemon --start --background \
              --exec /bin/sh -- -c 'sleep 6; exec /usr/local/bin/raba-check'
          eend 0
      }
      stop() {
          return 0
      }
runcmd:
  - /usr/local/bin/raba-install
  - rc-update add raba-case boot
  - rc-update add raba-watch boot
  - rc-update add raba-check default
  - rc-update add raba-survived default
  - touch /var/lib/raba-installed
  - /usr/local/bin/raba-say raba-test-rebooting
  - reboot
UNITS
            ;;
        *) die "no service files for init: $1" ;;
    esac
}

# The URL of the current Gentoo cloud-init disk image.
#
# The pointer file is PGP-signed and its body is one line: the path under
# `autobuilds/`, then a size. Only the path is wanted, and only the first
# match, because the signature block below it contains base64 that a looser
# pattern will happily mistake for a filename.
gentoo_image_url() {
    local base="https://distfiles.gentoo.org/releases/amd64/autobuilds"
    local path
    path=$(curl -fsSL --max-time 60 "${base}/latest-di-amd64-cloudinit.txt" 2> /dev/null \
        | grep -oE '^[0-9TZ]+/di-amd64-cloudinit-[0-9TZ]+\.qcow2' \
        | head -1) || return 1
    [ -n "$path" ] || return 1
    printf '%s/%s\n' "$base" "$path"
}

one_distro() {
    local distro="$1"
    local work="${root}/target/distro/${distro}"
    local base="${work}/base.qcow2"
    local url timeout_seconds
    local payload_kind=source

    local init=systemd
    # Empty keeps the backing file's own size. Set where that size cannot hold
    # what the installer is about to put on it: Alpine's cloud image is 447 MiB
    # and a Rust toolchain is not going to fit in what is left of it.
    local disk_size=
    case "$distro" in
        arch)
            url="https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2"
            payload_kind=packages
            timeout_seconds=600
            ;;
        debian)
            url="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
            # Installs a toolchain from the network and builds the workspace.
            timeout_seconds=2400
            ;;
        ubuntu)
            # `releases/26.04/release/` and not `/current/`: the former is the
            # published LTS, the latter follows whatever is newest and would
            # change what this test means without the file changing.
            url="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
            # The cloud image is 3.5 GiB sparse and has little room left for a
            # toolchain and a workspace build.
            disk_size=12G
            timeout_seconds=2400
            ;;
        fedora)
            url="https://download.fedoraproject.org/pub/fedora/linux/releases/43/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-43-1.6.x86_64.qcow2"
            timeout_seconds=2400
            ;;
        alpine)
            # The cloudinit variant and not the tiny one: tiny-cloud is Alpine's
            # own provisioner and does not read the cloud-config this harness
            # writes. The version is in the path because Alpine publishes no
            # stable alias for the newest cloud image.
            url="https://cdn.alpinelinux.org/v3.25/releases/cloud/alpine-3.25.0-x86_64-cloudinit-r0.qcow2"
            init=openrc
            disk_size=12G
            timeout_seconds=2400
            ;;
        gentoo)
            # Resolved rather than pinned: Gentoo rebuilds these weekly and
            # deletes the old ones, so a hardcoded filename stops working
            # within the month. `latest-di-amd64-cloudinit.txt` is signed and
            # names the current build.
            url="$(gentoo_image_url)" || die "could not resolve the Gentoo image"
            # systemd, and checked rather than assumed: both published disk
            # images carry sys-apps/systemd, as their own .CONTENTS listings
            # say. Gentoo ships OpenRC only as a stage3 tarball, which is not a
            # bootable image. What this run adds is a source build with no
            # toolchain preinstalled, on a package manager unlike any other
            # here.
            disk_size=12G
            timeout_seconds=5400
            ;;
        *) die "unknown distribution: ${distro}" ;;
    esac
    timeout_seconds="${RABA_DISTRO_TIMEOUT:-$timeout_seconds}"

    local installer="${root}/integration/tests/distro/install-${distro}.sh"
    [ -r "$installer" ] || die "no installer for ${distro}"

    mkdir -p "${work}/shots"
    rm -f "${work}/shots"/*.ppm "${work}/serial.log"

    # --- the payload ---------------------------------------------------------

    local payload="${work}/payload.img"
    local staging="${work}/payload"
    rm -rf "$staging"
    mkdir -p "$staging"

    if [ "$payload_kind" = packages ]; then
        local packages="${root}/target/package-test"
        # Rebuilt whenever the tree has moved on. Caching them on existence
        # alone meant an Arch run could install a package built before the fix
        # it was meant to be testing — which happened, and cost a run and the
        # half hour of looking at the wrong thing afterwards.
        local newest_package
        # `|| true` is load-bearing. On a tree that has never built a package
        # the glob matches nothing, `ls` exits 2, `pipefail` carries that out of
        # the command substitution and `set -e` ends the run — exit 2, no
        # message, before a single line of output. Which is what a new
        # contributor got for running this first.
        newest_package=$(find "$packages" -maxdepth 1 -name '*.pkg.tar.*' \
            -printf '%T@ %p\n' 2> /dev/null | sort -rn | head -1 | cut -d' ' -f2-)
        if [ -z "$newest_package" ] || [ -n "$(find "$root" -type f \
                -not -path "${root}/target/*" -not -path "${root}/.git/*" \
                -newer "$newest_package" -print -quit 2> /dev/null)" ]; then
            echo "distro-test: building the packages (the tree is newer than the last build)"
            rm -f "${packages}"/*.pkg.tar.*
            "${root}/packaging/tests/package.sh" > /dev/null \
                || die "the packages did not build"
        fi
        cp "${packages}"/*.pkg.tar.* "$staging/"
    else
        # The working tree, the same tarball the packaging test uses: this is
        # run while changing the thing it checks.
        ( cd "$root" && bsdtar -czf "${staging}/raba-source.tar.gz" \
            -s "|^\./|raba/|" \
            --exclude ./.git --exclude ./target --exclude ./notas . )
    fi

    # --- the cloud image -----------------------------------------------------

    if [ "$refresh" = 1 ] || [ ! -s "$base" ]; then
        echo "distro-test: downloading the ${distro} cloud image (cached after this)"
        curl -fSL --progress-bar -o "${base}.part" "$url" || die "the download failed"
        mv "${base}.part" "$base"
    fi

    local run="${work}/run.qcow2"
    rm -f "$run"
    # The size goes on the overlay, not the backing file, which stays the
    # pristine download. cloud-init's growpart extends the root partition into
    # it on the first boot.
    #
    # Never *smaller* than the image it is an overlay of. `qemu-img create`
    # accepts a size below the backing file's and truncates the disk to it
    # without a word, which takes the GPT's backup header and whatever else was
    # near the end of the disk with it. Gentoo's image is 20 GiB and this
    # script asked for 12: the guest saw a `vda` with no partitions on it, the
    # initramfs waited three minutes for a root filesystem that could not
    # appear, and dropped to an emergency shell — an hour of a run, reported as
    # a Gentoo problem.
    local want_size=()
    if [ -n "$disk_size" ]; then
        local have_bytes want_bytes
        # The plain output and not `--output=json`. The JSON nests a
        # `virtual-size` under each child, and the first one is the qcow2
        # file's own length — 1.13 GiB for a 20 GiB Gentoo image, which would
        # have made this guard agree with the bug it is here to prevent.
        have_bytes=$(qemu-img info "$base" \
            | sed -n 's/^virtual size:.*(\([0-9]*\) bytes).*/\1/p' | head -1)
        want_bytes=$(numfmt --from=iec "$disk_size" 2> /dev/null || echo 0)
        if [ "${want_bytes:-0}" -gt "${have_bytes:-0}" ]; then
            want_size=("$disk_size")
        else
            echo "distro-test: ${base##*/} is already $((have_bytes / 1073741824))G; leaving it"
        fi
    fi
    qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$run" "${want_size[@]}" > /dev/null \
        || die "could not make a copy-on-write overlay"

    # --- what the guest is told to do ----------------------------------------

    local seed="${work}/seed.img"
    rm -f "$seed"
    mkdir -p "${work}/seed"

    cat > "${work}/seed/meta-data" << META
instance-id: raba-${distro}
local-hostname: raba-${distro}
META

    # First boot installs and reboots; second boot runs the checks and powers
    # off. The condition on the unit is what keeps the first boot from running
    # the checks before anything is installed.
    # `output:` sends everything cloud-init does to the line the host reads.
    # Without it the only things in the serial log are the markers written
    # through raba-say, and a run that fails in the middle of an installer
    # leaves one line to debug from; with it, `set -x` traces, apk and emerge
    # output and cloud-init's own complaints all land there too.
    #
    # The comment is here and not in the heredoc because the guard below reads
    # an unindented line it does not recognise as a script that escaped its
    # delimiter — which is what it is for, and it caught this.
    {
        cat << 'HEAD'
#cloud-config
output:
  all: '| tee -a /dev/ttyS0'
write_files:
  - path: /usr/local/bin/raba-test-console
    permissions: '0755'
    content: |
HEAD
        indented "${root}/integration/tests/distro/console.sh"
        cat << 'SAY'
  - path: /usr/local/bin/raba-say
    permissions: '0755'
    content: |
SAY
        indented "${root}/integration/tests/distro/say.sh"
        cat << 'INSTALL'
  - path: /usr/local/bin/raba-install
    permissions: '0755'
    content: |
INSTALL
        indented "$installer"
        cat << 'MID'
  - path: /usr/local/bin/raba-check
    permissions: '0755'
    content: |
MID
        indented "${root}/integration/tests/distro/check.sh"
        cat << 'CASE'
  - path: /usr/local/bin/raba-case
    permissions: '0755'
    content: |
CASE
        indented "${root}/integration/tests/distro/case.sh"
        cat << 'SURVIVED'
  - path: /usr/local/bin/raba-survived
    permissions: '0755'
    content: |
SURVIVED
        indented "${root}/integration/tests/distro/survived.sh"
        services_before_watch "$init"
        cat << 'WATCH'
  - path: /usr/local/bin/raba-watch
    permissions: '0755'
    content: |
WATCH
        indented "${root}/integration/tests/distro/watch.sh"
        services_after_watch "$init"
    } > "${work}/seed/user-data"

    # Look at it before a VM has to. cloud-init does not fail a boot over a
    # broken cloud-config: it logs a warning nobody is reading, installs
    # nothing, and leaves a login prompt that looks exactly like a machine still
    # working. One mismatched heredoc delimiter in the block above cost a
    # forty-minute run that way, and the script it was supposed to embed ended
    # up in the file as prose.
    #
    # Not a YAML parser — PyYAML is not a dependency this harness is allowed to
    # grow. The check is narrower and catches the thing that actually happens:
    # everything the heredocs emit is either a top-level key we know about or
    # indented under one, so an unindented line that is not in this list is text
    # that escaped a heredoc.
    local leaked
    leaked=$(grep -vn '^[[:space:]]' "${work}/seed/user-data" \
        | grep -Ev '^[0-9]+:(#cloud-config|write_files:|runcmd:|users:|output:)?$' || true)
    [ -z "$leaked" ] || die "the cloud-config has lines that escaped a heredoc: ${leaked}"

    mkfs.vfat -n CIDATA -C "$seed" 1440 > /dev/null 2>&1 || die "could not make the seed"
    mcopy -i "$seed" "${work}/seed/meta-data" "${work}/seed/user-data" :: \
        || die "could not write the seed"

    local size_kib
    size_kib=$(du -sk "$staging" | cut -f1)
    # `-C` refuses to create a file that is already there, so a run killed
    # before its cleanup would otherwise poison every run after it with
    # "could not make the payload disk" and no further explanation.
    rm -f "$payload"
    mkfs.vfat -n RABAPKGS -C "$payload" $((size_kib + 8192)) > /dev/null 2>&1 \
        || die "could not make the payload disk (mkfs.vfat on ${payload})"
    mcopy -i "$payload" "$staging"/* :: || die "could not copy the payload"

    # --- boot it -------------------------------------------------------------

    echo "distro-test: booting ${distro} (up to ${timeout_seconds}s)"
    local monitor="${work}/monitor.in"
    rm -f "$monitor"
    mkfifo "$monitor"

    # Ctrl-C has to take the guest with it. Each distribution runs in its own
    # subshell, so this trap belongs to that subshell and is undone when the
    # next one starts. Without it an interrupted run leaves a headless qemu
    # photographing a screen nobody is watching into target/ — a gigabyte and a
    # half of frames, found days later.
    # Not `local`: an EXIT trap runs after the function has returned, when its
    # locals are already gone, and reading one there is an unbound variable
    # under `set -u` rather than a cleanup.
    qemu_pid=
    monitor_path="$monitor"
    # shellcheck disable=SC2329  # invoked by the trap below
    cleanup_guest() {
        [ -n "$qemu_pid" ] && kill "$qemu_pid" 2> /dev/null
        rm -f "$monitor_path"
    }
    trap cleanup_guest EXIT INT TERM

    local display=(-display none)
    [ "$show_console" = 1 ] && display=()
    local accel=(-cpu max)
    [ -w /dev/kvm ] && accel=(-enable-kvm -cpu host)

    # `isa-fdc.fdtypeA=none` below is not a detail. QEMU's default machine has
    # a floppy controller with nothing in it, and anything that probes every
    # block device waits minutes for each failing read of /dev/fd0. A Gentoo
    # run stopped inside `grub-mkconfig`, which runs os-prober, which does
    # exactly that; the kernel logged `I/O error, dev fd0` and nothing else
    # happened for the rest of the run.
    qemu-system-x86_64 \
        -drive "file=${run},if=virtio,format=qcow2" \
        -drive "file=${seed},if=virtio,format=raw" \
        -drive "file=${payload},if=virtio,format=raw" \
        -bios "$firmware" \
        -m 2048 \
        -smp 2 \
        "${accel[@]}" \
        "${display[@]}" \
        -vga std \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
        -global isa-fdc.fdtypeA=none \
        -serial "file:${work}/serial.log" \
        -monitor stdio \
        < "$monitor" > "${work}/monitor.log" 2>&1 &
    local qemu=$!
    qemu_pid=$qemu

    # Held open for the life of the loop: qemu quits the monitor at EOF.
    exec 3> "$monitor"

    # The splash is on the screen for about a second and a half, somewhere
    # inside a run that lasts ten minutes. Sampling the whole run at that rate
    # would be fourteen gigabytes of screenshots; sampling it at one a second
    # misses the splash more often than it finds it — a Fedora run caught it in
    # exactly one frame out of 378, and a Debian run that did everything right
    # caught it in none.
    #
    # So: follow the guest. The installer says `raba-test: rebooting` on the
    # console when it is done, and the checks print a TAP plan once the splash
    # is long over. Between those two lines is the second boot, which is the
    # only part of this worth photographing, and it is sampled four times a
    # second. Outside them a frame every three seconds is plenty to notice that
    # a machine is stuck on a firmware screen.
    # A frame is three megabytes, so the fast window is capped as well as
    # bounded: a guest that reboots and then hangs forever must not fill the
    # disk while nobody is watching.
    local shots=0 fast=0
    local deadline=$((SECONDS + timeout_seconds))
    local interval
    while kill -0 "$qemu" 2> /dev/null && [ "$SECONDS" -lt "$deadline" ]; do
        interval=3
        if [ "$fast" -lt 400 ] \
            && grep -qa 'raba-test-rebooting' "${work}/serial.log" 2> /dev/null \
            && ! grep -qa 'in-guest:' "${work}/serial.log" 2> /dev/null; then
            interval=0.25
            fast=$((fast + 1))
        fi
        shots=$((shots + 1))
        printf 'screendump %s/shots/%04d.ppm\n' "$work" "$shots" >&3 2> /dev/null || true
        sleep "$interval"
    done

    local timed_out=0
    if kill -0 "$qemu" 2> /dev/null; then
        timed_out=1
        kill "$qemu" 2> /dev/null || true
    fi
    exec 3>&-
    wait "$qemu" 2> /dev/null || true
    qemu_pid=

    # --- what came back ------------------------------------------------------

    local serial="${work}/serial.log"
    local tap="${work}/tap.log"
    local plan failures
    [ -s "$serial" ] || die "${distro}: the guest said nothing at all"

    # The guest's TAP arrives through the journal, so each line comes wrapped in
    # a kernel timestamp and a unit prefix — `[   40.414569] raba-check[442]: ok
    # 1 - ...` — and the console is full of colour. Both are stripped before
    # anything is read, because a harness that cannot see a passing test is
    # worse than one that fails.
    sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r$//; s/^\[[ 0-9.]+\] //; s/^[A-Za-z0-9_.@-]+\[[0-9]+\]: //' \
        "$serial" > "$tap"

    grep -aE '^(ok|not ok|# |1\.\.)' "$tap" || true

    plan="$(grep -aoE '^1\.\.[0-9]+' "$tap" | tail -1 || true)"
    failures="$(grep -ac '^not ok' "$tap" || true)"

    # Did anything reach the screen, and was it ours? The classifier tells a
    # centred block of console text from a boot log and from the firmware's own
    # logo; see scripts/screen-colours.py.
    local verdict="no screen analysis" best='' drew=0
    if command -v python3 > /dev/null; then
        local analysis
        analysis="$(python3 -I "${root}/scripts/screen-colours.py" "${work}/shots" || true)"
        verdict="$(head -1 <<< "$analysis")"
        best="$(sed -n 's/^best=//p' <<< "$analysis")"
        case "$verdict" in *splash*) drew=1 ;; esac
    fi
    echo "# screen: ${verdict}"

    # One frame kept as evidence, the rest thrown away: a run leaves a hundred
    # three-megabyte screenshots behind otherwise.
    if [ -n "$best" ] && [ -f "$best" ]; then
        cp "$best" "${work}/screen.ppm"
        if command -v magick > /dev/null; then
            magick "${work}/screen.ppm" "${work}/screen.png" 2> /dev/null || true
        fi
        echo "# kept: ${work}/screen.$( [ -f "${work}/screen.png" ] && echo png || echo ppm )"
    fi
    [ "$keep" = 1 ] || rm -f "${work}/shots"/*.ppm

    if [ "$keep_installed" = 1 ]; then
        # The overlay as the guest left it: RABA installed, the units enabled,
        # cloud-init already done with this instance. The seed stays with it
        # because a boot without the datasource it was installed from spends a
        # minute looking for it.
        mv -f "$run" "${work}/installed.qcow2"
        echo "distro-test: kept ${work}/installed.qcow2"
    fi
    if [ "$keep" != 1 ]; then
        rm -f "$run" "$payload" "$monitor"
        [ "$keep_installed" = 1 ] || rm -f "$seed"
        rm -rf "$staging"
    fi

    [ "$timed_out" = 1 ] && echo "distro-test: ${distro} timed out" >&2
    if [ -z "$plan" ]; then
        echo "distro-test: ${distro} never ran the checks. The last of what it said:" >&2
        tail -30 "$tap" | sed 's/^/#   /' >&2
        # Which half failed, named out loud. A run where the guest never even
        # reached the reboot is a *harness* failure — most likely this file's
        # own cloud-config, which cloud-init will have complained about and then
        # carried on without, leaving a machine sitting at a login prompt doing
        # nothing for the whole timeout. That happened, cost forty minutes, and
        # the cause was a colon inside an unquoted YAML scalar.
        # Anchored on the line number the trap prints. Unanchored, `set -x`
        # echoing the trap's own definition is a match, and the run is reported
        # as a failed install that in fact succeeded. That cost a benchmark run
        # once; see integration/tests/bench/.
        if grep -qaE 'raba-test-install-failed: line [0-9]' "$tap"; then
            echo "distro-test: the install script failed. Where:" >&2
            grep -aE 'raba-test-install-failed: line [0-9]' "$tap" | tail -3 | sed 's/^/#   /' >&2
        elif ! grep -qa 'raba-test-rebooting' "$tap"; then
            echo "distro-test: it never got as far as installing. The seed:" >&2
            grep -aiE 'cloud-init.*(error|traceback|failed|invalid|yaml)' "$tap" \
                | tail -5 | sed 's/^/#   /' >&2
            echo "#   (user-data is at ${work}/seed/user-data)" >&2
        fi
        return 1
    fi
    if [ "$failures" != "0" ]; then
        echo "distro-test: ${distro}: ${failures} failed" >&2
        return 1
    fi
    # A photograph is evidence, not the verdict. QEMU renders the VGA device in
    # whatever mode it last saw programmed, and a guest whose initramfs carries
    # no KMS driver writes into a firmware framebuffer the emulator is not
    # looking at — so a correctly drawn console photographs black on Debian and
    # in colour on Fedora, for reasons that have nothing to do with RABA. The
    # guest reads its own console out of /dev/vcs and that check is in the plan
    # above; this only says what the camera saw.
    if [ "$drew" != 1 ]; then
        echo "distro-test: ${distro}: nothing the camera caught looked like a splash;" >&2
        echo "             the console check in the plan above is what settles it." >&2
    fi
    echo "distro-test: ${distro} passed"
    return 0
}

status=0
for distro in "${distros[@]}"; do
    # In a subshell, so that `die` inside it ends that distribution and not the
    # run. It exits, because a failed download or a missing payload has to stop
    # the function right there — and without the subshell that exit took the
    # other two distributions with it, in a loop written precisely to keep
    # going.
    ( one_distro "$distro" ) || status=1
done
exit "$status"
