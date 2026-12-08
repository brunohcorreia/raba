#!/bin/bash
# First boot, Ubuntu 26.04 LTS: the same build Debian does, on a userland that
# is not GNU.
#
# This machine exists for two things Debian's cannot answer.
#
# The userland. 26.04 LTS replaced GNU coreutils with uutils' Rust rewrite for
# everything except `cp`, `mv` and `rm`. The initramfs-tools hook calls
# `printf`, `mkdir -p`, `dirname` and `cat`, and this is the only machine in the
# suite where those are uutils. Chimera already proved the hooks survive a
# BSD-derived userland, which is the harder test — but "harder" is an argument,
# and a boot is evidence.
#
# The toolchain. Ubuntu's LTS is what most packaging is done against, and its
# `cargo` is the second real check of the minimum Rust version in Cargo.toml
# after Debian's. If the pin is wrong, this script fails at `cargo --version`'s
# next line and says so in the serial log.
#
# `-e`, not just `-x`. cloud-init's runcmd does not stop at a failed entry: a
# build that died halfway was followed by `touch /var/lib/raba-installed` and a
# reboot, and the guest came back presenting itself as installed. Stopping here
# puts the failing command last in the serial log instead of burying it under
# the cascade, and the marker gives the host something to grep for.
set -ex
trap '/usr/local/bin/raba-say "raba-test-install-failed: line ${LINENO}: ${BASH_COMMAND}"' ERR

# A screen the host can photograph; see raba-test-console.
/usr/local/bin/raba-test-console
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends cargo scdoc make initramfs-tools
cargo --version

# Recorded, not asserted. Which implementation is behind each name is
# Canonical's decision and changes between releases; what this machine is for
# is that the hooks work either way. The serial log says which one it was, so a
# future failure here can be read without guessing.
for tool in printf mkdir dirname cat cp; do
    command -v "$tool"
    "$tool" --version 2> /dev/null | head -1 || true
done

mkdir -p /mnt/raba /usr/src/raba
mount -L RABAPKGS /mnt/raba
tar -C /usr/src/raba --strip-components=1 -xf /mnt/raba/raba-source.tar.gz
umount /mnt/raba

cd /usr/src/raba
# --offline would need a vendored tree; this is a network test as much as a
# build test, and a packager has the network too.
make all
make install

printf '[Boot]\nTheme=ubuntu\nTimeout=25\n' > /etc/raba/raba.conf
raba --check

echo 'FRAMEBUFFER=y' > /etc/initramfs-tools/conf.d/raba
update-initramfs -u -k all
systemctl enable raba-start.service raba-quit.service raba-quit-wait.service
