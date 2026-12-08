#!/bin/bash
# First boot, Gentoo: emerge a toolchain, then build from source.
#
# What the published cloud image already has, read from its own .CONTENTS
# listing rather than assumed: gcc, make, binutils, sys-kernel/dracut and
# app-text/scdoc, a dracut-built initramfs in /boot, and systemd. What it does
# not have is any Rust at all, so unlike Debian and Fedora this run starts by
# installing one.
#
# `rust-bin` and not `rust`: compiling the compiler from source is hours of a
# test that is about RABA, and a Gentoo user wanting a boot splash would reach
# for the binary package too. The finding this tier can still produce is
# whether the Rust in Gentoo's tree today meets the MSRV.
#
# dracut and scdoc are named in the emerge anyway. `--noreplace` makes that
# free when they are present, and it means a future image without them
# installs them here instead of failing three steps later with a message about
# something else.
#
# SPDX-License-Identifier: GPL-3.0-or-later

set -ex
trap '/usr/local/bin/raba-say "raba-test-install-failed: line ${LINENO}: ${BASH_COMMAND}"' ERR

# A screen the host can photograph; see raba-test-console.
/usr/local/bin/raba-test-console

# A snapshot, not an rsync: `emerge --sync` against a mirror is several minutes
# of a run that has other things to do.
emerge-webrsync

# Gentoo stabilises `dev-lang/rust-bin` slowly, and the version in the tree on
# any given day may be ~amd64 only. Without this the run ends on a keyword mask
# — a Portage decision about Gentoo's release policy, nothing to do with RABA,
# and an hour to discover. A user who wanted the current Rust would write the
# same line.
mkdir -p /etc/portage/package.accept_keywords
echo 'dev-lang/rust-bin ~amd64' > /etc/portage/package.accept_keywords/raba-test

# `--getbinpkg` so the binhost is used where it can be. Anything with no binary
# package is still built, which is Gentoo working as designed.
emerge --quiet --getbinpkg --noreplace dev-lang/rust-bin app-text/scdoc sys-kernel/dracut

cargo --version
rustc --version

mkdir -p /mnt/raba /usr/src/raba
mount -L RABAPKGS /mnt/raba
tar -C /usr/src/raba --strip-components=1 -xf /mnt/raba/raba-source.tar.gz
umount /mnt/raba

cd /usr/src/raba
make all
make install

printf '[Boot]\nTheme=gentoo\nTimeout=25\n' > /etc/raba/raba.conf
raba --check
raba-setup

dracut --force
systemctl enable raba-start.service raba-quit.service raba-quit-wait.service

trap - ERR
