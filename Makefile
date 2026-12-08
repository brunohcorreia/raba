# One description of where RABA's files go, so that the PKGBUILD, a .deb, an
# .rpm and somebody doing it by hand cannot disagree about it.
#
# The file has two halves, and they are for two different people.
#
#   Part 1, installing      what a packager or a person building from git runs.
#                           Needs cargo, scdoc and a C linker, and nothing else.
#   Part 2, development     what this repository's own work runs. Needs QEMU,
#                           clippy, rustfmt and several gigabytes of
#                           downloaded distribution images, by target.
#
# Part 1 never builds anything that is not installed, and never invokes anything
# from Part 2. A packager who has only the first half's tools gets a working
# `make && make install`; `make help` lists both halves.
#
# The three install targets match the three packages: the program, the art and
# the authoring tool. See docs/packaging.md for why they are separate.
#
# `manpages` and not `man`, because a target named after a directory that exists
# is a target make will quietly call up to date.

PREFIX     ?= /usr
DESTDIR    ?=
BINDIR     ?= $(PREFIX)/bin
DATADIR    ?= $(PREFIX)/share
LIBDIR     ?= $(PREFIX)/lib
SYSCONFDIR ?= /etc
MANDIR     ?= $(DATADIR)/man

CARGO       ?= cargo
CARGO_FLAGS ?= --release
TARGETDIR   ?= target/release
SCDOC       ?= scdoc

# The four binaries that get installed, and the only crates Part 1 compiles.
# `raba-ctl` is a second binary of the `raba` crate; `raba-core` and `raba-term`
# come in as their dependencies. Naming them is what keeps `crates/raba-vmtest`
# — the QEMU harness, which is never shipped — out of a packager's build.
SHIPPED_CRATES = -p raba -p raba-setup -p raba-gen

INSTALL         = install
INSTALL_PROGRAM = $(INSTALL) -Dm755
INSTALL_DATA    = $(INSTALL) -Dm644

MANPAGES = man/raba.8 man/raba-setup.8 man/raba-ctl.1 man/raba.conf.5 \
           man/raba-gen.1 man/raba-theme.5

.PHONY: all help binaries themes manpages install install-raba install-themes \
        install-gen install-pacman-hook clean \
        dev check lint fmt fmt-check clippy \
        vm-test image-test distro-test resilience rootfs-test coverage

all: binaries themes manpages

help:
	@echo 'Installing:'
	@echo '  make                   binaries, themes and man pages'
	@echo '  sudo make install      all three packages into $(PREFIX)'
	@echo '  make install-raba DESTDIR=/tmp/stage'
	@echo '                         just the program, staged'
	@echo '  make install-themes    just the logo art'
	@echo '  make install-gen       just the authoring tool'
	@echo '  make clean             drop build output, generated themes and man pages'
	@echo
	@echo 'Development:'
	@echo '  make check             the host test suites (tiers 1 and 2)'
	@echo '  make lint              clippy and rustfmt'
	@echo '  make dev               build everything, including the QEMU harness'
	@echo '  make vm-test           tier 3a: a real kernel in QEMU, about a second'
	@echo '  make image-test        a real mkinitcpio image, booted'
	@echo '  make distro-test       tier 3b: real distributions from cloud images'
	@echo '  make rootfs-test       tier 3d: machines built from rootfs tarballs'
	@echo '  make resilience        tier 3c: boot a machine RABA has been sabotaged on'
	@echo '  make coverage          what the tests execute, line by line'
	@echo
	@echo 'See docs/development.md for what each tier is for and what it needs.'

# ---------------------------------------------------------------------------
# Part 1: building and installing
# ---------------------------------------------------------------------------

binaries:
	$(CARGO) build $(CARGO_FLAGS) $(SHIPPED_CRATES)

# Generated from their recipes, never committed: a stale .raba is a theme that
# does not match the format the binary next to it reads.
themes: binaries
	@for recipe in themes/*.toml; do $(TARGETDIR)/raba-gen build "$$recipe" >/dev/null; done

manpages: $(MANPAGES)

man/%.8: man/%.8.scd
	$(SCDOC) < $< > $@
man/%.5: man/%.5.scd
	$(SCDOC) < $< > $@
man/%.1: man/%.1.scd
	$(SCDOC) < $< > $@

install: install-raba install-themes install-gen

# The program, its configuration, every initramfs and init-system integration,
# and the one theme that is not a logo.
install-raba:
	$(INSTALL_PROGRAM) $(TARGETDIR)/raba       $(DESTDIR)$(BINDIR)/raba
	$(INSTALL_PROGRAM) $(TARGETDIR)/raba-ctl   $(DESTDIR)$(BINDIR)/raba-ctl
	$(INSTALL_PROGRAM) $(TARGETDIR)/raba-setup $(DESTDIR)$(BINDIR)/raba-setup
	$(INSTALL_DATA) packaging/raba.defaults $(DESTDIR)$(DATADIR)/raba/raba.defaults
	$(INSTALL_DATA) packaging/raba.conf     $(DESTDIR)$(SYSCONFDIR)/raba/raba.conf
	$(INSTALL_DATA) themes/generic.raba     $(DESTDIR)$(DATADIR)/raba/themes/generic.raba
	$(INSTALL_DATA) integration/mkinitcpio/install/raba $(DESTDIR)$(LIBDIR)/initcpio/install/raba
	$(INSTALL_DATA) integration/mkinitcpio/hooks/raba   $(DESTDIR)$(LIBDIR)/initcpio/hooks/raba
	$(INSTALL_PROGRAM) integration/dracut/50raba/module-setup.sh \
	    $(DESTDIR)$(LIBDIR)/dracut/modules.d/50raba/module-setup.sh
	$(INSTALL_PROGRAM) integration/dracut/50raba/raba-start.sh \
	    $(DESTDIR)$(LIBDIR)/dracut/modules.d/50raba/raba-start.sh
	$(INSTALL_PROGRAM) integration/initramfs-tools/hooks/raba \
	    $(DESTDIR)$(DATADIR)/initramfs-tools/hooks/raba
	$(INSTALL_PROGRAM) integration/initramfs-tools/scripts/init-premount/raba \
	    $(DESTDIR)$(DATADIR)/initramfs-tools/scripts/init-premount/raba
	$(INSTALL_DATA) integration/tinyramfs/raba/raba \
	    $(DESTDIR)$(LIBDIR)/tinyramfs/hook.d/raba/raba
	$(INSTALL_DATA) integration/tinyramfs/raba/raba.init \
	    $(DESTDIR)$(LIBDIR)/tinyramfs/hook.d/raba/raba.init
	@for unit in integration/systemd/*.service; do \
	    $(INSTALL_DATA) "$$unit" "$(DESTDIR)$(LIBDIR)/systemd/system/$$(basename $$unit)"; \
	done
	$(INSTALL_PROGRAM) integration/init/openrc-raba       $(DESTDIR)$(DATADIR)/raba/init/openrc-raba
	$(INSTALL_PROGRAM) integration/init/runit/raba/run    $(DESTDIR)$(DATADIR)/raba/init/runit/run
	$(INSTALL_PROGRAM) integration/init/runit/raba/finish $(DESTDIR)$(DATADIR)/raba/init/runit/finish
	$(INSTALL_PROGRAM) integration/init/s6/raba/run       $(DESTDIR)$(DATADIR)/raba/init/s6/run
	$(INSTALL_DATA)    integration/init/dinit-raba        $(DESTDIR)$(DATADIR)/raba/init/dinit-raba
	$(INSTALL_PROGRAM) integration/init/openrc-raba-quit      $(DESTDIR)$(DATADIR)/raba/init/openrc-raba-quit
	$(INSTALL_PROGRAM) integration/init/runit/raba-quit/run   $(DESTDIR)$(DATADIR)/raba/init/runit/raba-quit-run
	$(INSTALL_PROGRAM) integration/init/s6/raba-quit/up       $(DESTDIR)$(DATADIR)/raba/init/s6/raba-quit-up
	$(INSTALL_DATA)    integration/init/dinit-raba-quit       $(DESTDIR)$(DATADIR)/raba/init/dinit-raba-quit
	$(INSTALL_DATA) man/raba.8       $(DESTDIR)$(MANDIR)/man8/raba.8
	$(INSTALL_DATA) man/raba-setup.8 $(DESTDIR)$(MANDIR)/man8/raba-setup.8
	$(INSTALL_DATA) man/raba-ctl.1   $(DESTDIR)$(MANDIR)/man1/raba-ctl.1
	$(INSTALL_DATA) man/raba.conf.5  $(DESTDIR)$(MANDIR)/man5/raba.conf.5
	$(INSTALL_DATA) LICENSE   $(DESTDIR)$(DATADIR)/licenses/raba/LICENSE
	$(INSTALL_DATA) README.md $(DESTDIR)$(DATADIR)/doc/raba/README.md
	@for doc in docs/integration.md docs/luks.md docs/secure-boot.md docs/security.md \
	            docs/troubleshooting.md docs/compatibility.md docs/colours.md \
	            docs/glyphs.md docs/theming.md; do \
	    $(INSTALL_DATA) "$$doc" "$(DESTDIR)$(DATADIR)/doc/raba/$$(basename $$doc)"; \
	done

# Arch only: the hook that reports an initramfs gone stale against its art.
# Separate because a file under /usr/share/libalpm on a Debian machine is litter.
install-pacman-hook:
	$(INSTALL_DATA) packaging/90-raba.hook $(DESTDIR)$(DATADIR)/libalpm/hooks/90-raba.hook

# The logos, which are the part a trademark complaint would be about.
# generic.raba is not here: it belongs to the program, which has to draw
# something even with this uninstalled.
install-themes:
	@for theme in themes/*.raba; do \
	    case "$$(basename $$theme)" in generic.raba) continue ;; esac; \
	    $(INSTALL_DATA) "$$theme" "$(DESTDIR)$(DATADIR)/raba/themes/$$(basename $$theme)"; \
	done
	$(INSTALL_DATA) themes/README.md $(DESTDIR)$(DATADIR)/doc/raba-themes/README.md

install-gen:
	$(INSTALL_PROGRAM) $(TARGETDIR)/raba-gen $(DESTDIR)$(BINDIR)/raba-gen
	$(INSTALL_DATA) man/raba-gen.1   $(DESTDIR)$(MANDIR)/man1/raba-gen.1
	$(INSTALL_DATA) man/raba-theme.5 $(DESTDIR)$(MANDIR)/man5/raba-theme.5

clean:
	$(CARGO) clean
	rm -f $(MANPAGES)
	rm -f themes/*.raba

# ---------------------------------------------------------------------------
# Part 2: development
#
# Nothing above this line depends on anything below it. These targets are
# thin names for the scripts in scripts/, which take the options and carry
# the explanations; the list of what each tier is for is in
# docs/development.md.
# ---------------------------------------------------------------------------

# The whole workspace, raba-vmtest included. `make` deliberately does not.
dev:
	$(CARGO) build $(CARGO_FLAGS) --workspace

# Tiers 1 and 2: everything that runs on this machine with no kernel of its own.
# `--workspace` here is right where it is wrong in `binaries` — the harness has
# tests too, and a harness that does not compile is a tier 3a that cannot run.
check:
	$(CARGO) test --workspace $(CARGO_FLAGS)

# Rust only. The shell lint is not here: shellcheck has to be told a shell for
# each of the hooks and service files, because none of them has a shebang it can
# trust, and a second copy of that list would be a list that drifts. CI holds
# the one copy — `.github/workflows/ci.yml`, the `lint` job.
lint: clippy fmt-check

clippy:
	$(CARGO) clippy --workspace --all-targets -- -D warnings

fmt:
	$(CARGO) fmt --all

fmt-check:
	$(CARGO) fmt --all -- --check

vm-test:
	scripts/vm-test.sh

image-test:
	scripts/image-test.sh

distro-test:
	scripts/distro-test.sh

rootfs-test:
	scripts/rootfs-test.sh

resilience:
	scripts/resilience.sh

coverage:
	scripts/coverage.sh
