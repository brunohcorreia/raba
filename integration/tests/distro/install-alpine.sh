#!/bin/sh
# First boot, Alpine: build from source with the distribution's own toolchain,
# and start the splash from OpenRC rather than from the initramfs.
#
# `/bin/sh` and not bash, because Alpine does not ship bash and this script runs
# before anything has been installed. The shared guest scripts are bash, so bash
# is the first package fetched.
#
# There is no initramfs step here, and that is the finding rather than an
# omission: Alpine builds its image with mkinitfs, which has no hook at build
# time or boot time. A feature file can put RABA inside the image and nothing in
# the image will run it. See docs/alpine.md. What this tier exercises instead is
# the OpenRC path — the one that shipped for a year without ever being booted.
#
# `set -e` with an EXIT trap, not bash's ERR trap, which ash does not have. The
# trap is cleared on the last line, so it fires only on a failure.
set -e
trap '/usr/local/bin/raba-say "raba-test-install-failed: line ${LINENO}"' EXIT
set -x

# community carries rust and cargo; main does not. The cloud image may already
# have it, so this is written to be harmless when it is a no-op.
sed -i '/^#.*\/community$/s/^#//' /etc/apk/repositories
apk update
apk add --no-cache bash build-base musl-dev rust cargo scdoc make

# A screen the host can photograph; see raba-test-console. Needs bash, hence
# after the apk above and not before it.
/usr/local/bin/raba-test-console

# The question this tier asks of a source build: can somebody on this
# distribution build RABA with what is in its repositories today.
cargo --version
rustc --version

mkdir -p /mnt/raba /usr/src/raba
mount -L RABAPKGS /mnt/raba
tar -C /usr/src/raba --strip-components=1 -xf /mnt/raba/raba-source.tar.gz
umount /mnt/raba

cd /usr/src/raba
make all
make install

printf '[Boot]\nTheme=alpine\nTimeout=25\n' > /etc/raba/raba.conf
raba --check
raba-setup

# The OpenRC pair. `boot` and not `sysinit` for the splash: openrc-raba needs
# localmount, which the sysinit runlevel runs before. `default` for the quit
# service, which declares `after *` and is therefore last in that runlevel.
install -Dm755 /usr/share/raba/init/openrc-raba      /etc/init.d/raba
install -Dm755 /usr/share/raba/init/openrc-raba-quit /etc/init.d/raba-quit
rc-update add raba boot
rc-update add raba-quit default

trap - EXIT
