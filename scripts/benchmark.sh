#!/usr/bin/env bash
# RABA against Plymouth, on one machine, measured by one clock.
#
# The README says Plymouth's reputation for slowing boot is partly a
# measurement artefact. Having said that, measuring RABA with the same
# sloppiness would be worse than not measuring it, so this harness is built
# around three rules:
#
#   One machine. The same kernel, the same initramfs generator, the same
#   bootloader, the same emulated hardware, the same disk. Both splashes are
#   installed together and the machine is switched between them between
#   reboots, so nothing but the splash differs.
#
#   Interleaved repetitions. The plan is none, plymouth, raba, none, plymouth,
#   raba, ... rather than three of each in a row, so that drift in the host's
#   load cannot land on one configuration.
#
#   systemd's own timestamps, not `systemd-analyze blame`. Blame is recorded
#   because the gap between it and the clock is one of the findings, never
#   because it is one of the numbers.
#
# Firmware and bootloader time is excluded. It is identical across the three
# configurations and is the noisiest part of a QEMU boot.
#
# Usage:
#   scripts/benchmark.sh                 three repetitions of each
#   scripts/benchmark.sh --reps 5
#   scripts/benchmark.sh --keep          leave the disk for a second look
#   scripts/benchmark.sh --report-only   re-read the last run's serial log
#
# Results land in target/bench/. See docs/benchmark.md for what they mean.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${root}/target/bench"
reps=3
keep=0
report_only=0
timeout_seconds="${RABA_BENCH_TIMEOUT:-3600}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --reps)
            shift
            reps="${1:?--reps needs a number}"
            ;;
        --keep) keep=1 ;;
        --report-only) report_only=1 ;;
        -h | --help)
            sed -n '2,33p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *)
            echo "benchmark: unknown option $1" >&2
            exit 2
            ;;
    esac
    shift
done

die() {
    echo "benchmark: $*" >&2
    exit 1
}

skip() {
    echo "# skipped: $*"
    exit 0
}

report() {
    local serial="${work}/serial.log"
    [ -s "$serial" ] || die "there is no serial log to read"
    sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r$//' "$serial" > "${work}/clean.log"
    sed -n '/raba-bench-results-begin/,/raba-bench-results-end/p' "${work}/clean.log" \
        > "${work}/results.txt"
    [ -s "${work}/results.txt" ] || {
        echo "benchmark: the guest never printed a result table. The last of what it said:" >&2
        tail -30 "${work}/clean.log" | sed 's/^/#   /' >&2
        return 1
    }
    python3 -I "${root}/scripts/bench-report.py" "${work}/results.txt" \
        | tee "${work}/report.md"
}

if [ "$report_only" = 1 ]; then
    report
    exit $?
fi

for tool in qemu-system-x86_64 qemu-img mkfs.vfat mcopy curl python3; do
    command -v "$tool" > /dev/null || skip "$tool is not installed"
done
firmware=/usr/share/edk2/x64/OVMF.4m.fd
[ -r "$firmware" ] || firmware=/usr/share/OVMF/OVMF_CODE.fd
[ -r "$firmware" ] || skip "no OVMF firmware found (package: edk2-ovmf)"

mkdir -p "$work"

# --- the packages ------------------------------------------------------------

packages="${root}/target/package-test"
newest=$(find "$packages" -maxdepth 1 -name '*.pkg.tar.*' -printf '%T@ %p\n' 2> /dev/null \
    | sort -rn | head -1 | cut -d' ' -f2- || true)
if [ -z "$newest" ] || [ -n "$(find "$root" -type f -not -path "${root}/target/*" \
    -not -path "${root}/.git/*" -newer "$newest" -print -quit 2> /dev/null)" ]; then
    echo "benchmark: building the packages"
    rm -f "${packages}"/*.pkg.tar.*
    "${root}/packaging/tests/package.sh" > /dev/null || die "the packages did not build"
fi

staging="${work}/payload"
rm -rf "$staging"
mkdir -p "$staging"
cp "${packages}"/*.pkg.tar.* "$staging/"

payload="${work}/payload.img"
rm -f "$payload"
size_kib=$(du -sk "$staging" | cut -f1)
mkfs.vfat -n RABAPKGS -C "$payload" $((size_kib + 8192)) > /dev/null 2>&1 \
    || die "could not make the payload disk"
mcopy -i "$payload" "$staging"/* :: || die "could not copy the payload"

# --- the image ---------------------------------------------------------------

# Shared with the distribution tests, which have usually downloaded it already.
base="${root}/target/distro/arch/base.qcow2"
if [ ! -s "$base" ]; then
    mkdir -p "$(dirname "$base")"
    echo "benchmark: downloading the Arch cloud image (cached after this)"
    curl -fSL --progress-bar -o "${base}.part" \
        "https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2" \
        || die "the download failed"
    mv "${base}.part" "$base"
fi

run="${work}/run.qcow2"
rm -f "$run"
# Bigger than the image it is based on: nine initramfs rebuilds and a full
# `pacman -Syu` do not fit in a cloud image's own slack, and a run that fills
# the disk fails in the middle with a measurement half taken.
qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$run" 12G > /dev/null \
    || die "could not make a copy-on-write overlay"

# --- what the guest is told to do --------------------------------------------

indented() { sed 's/^/      /' "$1"; }

seed="${work}/seed.img"
rm -f "$seed"
mkdir -p "${work}/seed"

cat > "${work}/seed/meta-data" << 'META'
instance-id: raba-bench
local-hostname: raba-bench
META

{
    cat << 'HEAD'
#cloud-config
growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true
write_files:
  - path: /usr/local/bin/raba-bench-install
    permissions: '0755'
    content: |
HEAD
    indented "${root}/integration/tests/bench/install.sh"
    cat << 'BENCH'
  - path: /usr/local/bin/raba-bench
    permissions: '0755'
    content: |
BENCH
    indented "${root}/integration/tests/bench/bench.sh"
    cat << 'SAMPLER'
  - path: /usr/local/bin/raba-bench-sampler
    permissions: '0755'
    content: |
SAMPLER
    indented "${root}/integration/tests/bench/sampler.sh"
    cat << UNITS
  - path: /etc/systemd/system/raba-bench.service
    content: |
      [Unit]
      Description=RABA benchmark driver
      ConditionPathExists=/var/lib/raba-bench-ready
      [Service]
      Type=oneshot
      Environment=RABA_BENCH_REPS=${reps}
      ExecStart=/usr/local/bin/raba-bench
      StandardOutput=journal+console
      StandardError=journal+console
      TimeoutSec=900
  - path: /etc/systemd/system/raba-bench.timer
    content: |
      [Unit]
      Description=RABA benchmark driver, off the boot transaction
      # A timer and not WantedBy=multi-user.target, because the number this
      # driver reads is FinishTimestampMonotonic -- the moment the default
      # target was reached. A unit inside that target is part of the job that
      # has to complete before the timestamp exists, so the driver would have
      # been measuring a boot that was waiting for the driver. It read zero.
      ConditionPathExists=/var/lib/raba-bench-ready
      [Timer]
      OnBootSec=15s
      AccuracySec=1s
      [Install]
      WantedBy=timers.target
  - path: /etc/systemd/system/raba-bench-sampler.service
    content: |
      [Unit]
      Description=RABA benchmark sampler
      # Beside the splash rather than after it, and with no default
      # dependencies so that nothing waits for it. It runs in all three
      # configurations, baseline included, so whatever it costs is subtracted
      # by the comparison rather than charged to one side of it.
      DefaultDependencies=no
      After=sysinit.target
      [Service]
      Type=simple
      ExecStart=/usr/local/bin/raba-bench-sampler
      [Install]
      WantedBy=sysinit.target
runcmd:
  - /usr/local/bin/raba-bench-install
  - systemctl enable raba-bench.timer raba-bench-sampler.service
  - touch /var/lib/raba-bench-ready
  - [sh, -c, "echo raba-bench-installed > /dev/console"]
  - systemctl reboot
UNITS
} > "${work}/seed/user-data"

leaked=$(grep -vn '^[[:space:]]' "${work}/seed/user-data" \
    | grep -Ev '^[0-9]+:(#cloud-config|write_files:|runcmd:|growpart:|resize_rootfs: true)?$' || true)
[ -z "$leaked" ] || die "the cloud-config has lines that escaped a heredoc: ${leaked}"

mkfs.vfat -n CIDATA -C "$seed" 1440 > /dev/null 2>&1 || die "could not make the seed"
mcopy -i "$seed" "${work}/seed/meta-data" "${work}/seed/user-data" :: \
    || die "could not write the seed"

# --- boot it -----------------------------------------------------------------

echo "benchmark: ${reps} repetitions of three configurations, $((reps * 3)) measured boots"
echo "benchmark: up to ${timeout_seconds}s"
rm -f "${work}/serial.log"

accel=(-cpu max)
[ -w /dev/kvm ] && accel=(-enable-kvm -cpu host)

qemu_pid=
# shellcheck disable=SC2329  # invoked by the trap below
cleanup_guest() { [ -n "$qemu_pid" ] && kill "$qemu_pid" 2> /dev/null; }
trap cleanup_guest EXIT INT TERM

qemu-system-x86_64 \
    -drive "file=${run},if=virtio,format=qcow2" \
    -drive "file=${seed},if=virtio,format=raw" \
    -drive "file=${payload},if=virtio,format=raw" \
    -bios "$firmware" \
    -m 2048 \
    -smp 2 \
    "${accel[@]}" \
    -display none \
    -vga std \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -serial "file:${work}/serial.log" \
    -monitor none \
    > "${work}/qemu.log" 2>&1 &
qemu_pid=$!

deadline=$((SECONDS + timeout_seconds))
last=''
while kill -0 "$qemu_pid" 2> /dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    line=$(grep -a 'raba-bench: measured' "${work}/serial.log" 2> /dev/null | tail -1 || true)
    if [ -n "$line" ] && [ "$line" != "$last" ]; then
        last="$line"
        echo "# ${line#*raba-bench: }"
    fi
    sleep 5
done

timed_out=0
if kill -0 "$qemu_pid" 2> /dev/null; then
    timed_out=1
    kill "$qemu_pid" 2> /dev/null || true
fi
wait "$qemu_pid" 2> /dev/null || true
qemu_pid=

[ "$keep" = 1 ] || rm -f "$run" "$payload" "$seed"
rm -rf "$staging"

[ "$timed_out" = 1 ] && echo "benchmark: timed out" >&2

if grep -qaE 'raba-bench-install-failed: line [0-9]' "${work}/serial.log" 2> /dev/null; then
    echo "benchmark: the install failed:" >&2
    grep -aE 'raba-bench-install-failed: line [0-9]' "${work}/serial.log" | tail -3 | sed 's/^/#   /' >&2
    exit 1
fi

report
