# Compatibility

An upgrade must not stop a machine from booting, and must not stop a theme
somebody made from playing. This is the list of things that are promises and the
rules for changing each of them.

It exists because RABA has an unusual failure mode: a copy of the binary and a
copy of the configuration live *inside an initramfs*, and that copy is not
upgraded when the package is. Any given boot can therefore run last month's
`raba` against this month's `/etc`, or this month's `raba-ctl` against last
month's daemon.

---

## When these take effect

**At the first announced release.** RABA has not been published anywhere, no
distribution packages it, and no `.raba` written by an earlier build exists outside
this repository's history. Until that stops being true, the format and the protocol
are free to change outright rather than in two versions forever — and the honest
place to say so is here, in the document those rules live in, rather than leaving it
as a tacit permission somebody has to infer.

One change has already used that freedom. Version 2 of the `.raba` format replaced
version 1 rather than being added beside it, and the committed version 1 fixture was
deleted rather than kept, which rule 1 would otherwise forbid. The reasoning is in
`crates/raba-core/tests/compatibility.rs`.

What does **not** wait for a release is the part of rule 3 that says an unreadable
file must still boot the machine. A version 1 file is refused by name today, with
exit status 0 and no splash, exactly as a version 3 file would be. The difference
between *refused* and *misread* has no start date.

---

## What is a promise

| | versioned by | if it meets something newer |
|---|---|---|
| the `.raba` format | `RABA` magic + a `u16` version | refused by name, `raba` exits 0, the machine boots |
| the control protocol | `protocol: 1` in `status` | an unknown command is rejected cleanly; `raba-ctl` exits 0 |
| `raba.conf`(5) | nothing, on purpose | unknown keys and sections are stepped over |
| `/run/raba.state` | freshness, not version | an unreadable state file is a fresh start |
| the initramfs hooks | nothing | a missing flag must not fail an image build |
| installed paths | the package | a file another package references is never moved |

---

## The rules

**1. A new build reads every file an old build could.**
`tests/fixtures/valid/v1-generic.raba` is committed as bytes and decoded by
`crates/raba-core/tests/compatibility.rs`. A decoder change that would stop a
user's theme from playing fails there. Fixtures are added, never edited.

**2. A new format version is a last resort, and the generator keeps emitting the
old one.**
The decoder refuses a version it does not know — it does not guess. So a version
bump splits the world, and `raba-gen` must keep writing the *lowest* version that
expresses the art: a theme that uses nothing new stays a v1 file forever. Prefer
an additive change inside the current version to a bump. The palette and movement
ops sketched in [milestones.md](milestones.md) are the cases where a bump will
eventually be justified; neither is justified yet.

**3. An old `raba` meeting a new file must boot the machine.**
This is what makes rule 2 survivable. A version it cannot read is reported and
skipped, the exit status is 0, and the boot continues with no splash — the same
path as a missing theme. There is no "best effort" partial decode, because a
half-read animation is drawn on a console as root.

**4. No `raba.conf` key may change behaviour by being absent.**
Defaults are compiled in, and a file written for a newer RABA has to boot an
older one. That is why unknown keys are recorded and stepped over instead of
rejected, and why `config::NOT_HONOURED` names keys that are accepted and not yet
acted on: the key exists, the file is valid, and the version that implements it
will read the same file.

**5. The protocol adds, it does not rename.**
`status` field names are API — `docs/protocol.md` says so. A client must tolerate
fields it does not know. A new command is a new verb; an old daemon rejecting it
is a clean rejection, and `raba-ctl` still exits 0 where a boot script depends on
that (`man 1 raba-ctl`).

**6. An initramfs hook may not require a flag the installed binary might not
have.**
The hooks call `raba-setup --freeze` and `--print-files`. Adding a required flag
to either breaks an image build on a machine mid-upgrade. New flags are optional,
and the hook checks before using one. The rule the hooks already live by —
*nothing here may fail an image build* — covers this case too.

**7. The binary and the theme inside an image travel together.**
Whatever the image carries is internally consistent, because the same hook run
put both in. The upgrade hazard is the image as a whole going stale, which
`raba-setup --check` and the pacman hook report, not the two halves disagreeing.

---

## Architectures and toolchains

**8. The package declares only architectures that have booted.**
Nothing in RABA is x86-specific: the VT ioctls, the console palette and the
framebuffer handover are architecture-independent kernel interfaces, and the
binary is ordinary portable Rust. But an entry in a package's architecture list
is a claim that the thing runs there, and the only architecture any test tier
has ever started is `x86_64`. `packaging/aur/raba/PKGBUILD` therefore names that
one. An architecture is added to it when a tier boots on it, not when the code
is believed to be portable.

**9. The minimum Rust version is what the code actually needs.**
`rust-version` in the workspace manifest is a promise to packagers, and raising
it drops distributions whose stable toolchain is older. The pin is therefore set
to the oldest toolchain that compiles the three shipped crates, measured by
building with it, and it is raised only when a newer feature is worth the
distributions it costs. `Cargo.lock` is part of this promise: a lockfile format
newer than the pinned toolchain's Cargo fails a `--locked` build before anything
is compiled.

---

## What is explicitly not a promise

The art. Logos change because distributions change them, and a theme is rebuilt
from its recipe on every package build. `themes/golden/*.txt` pins what each one
renders to, so a change is visible in a diff and deliberate — but a logo that
upstream redraws will be redrawn here too.

Internal crate APIs. `raba-core`, `raba-term` and `raba`-as-a-library are not
published and have no semver obligation to anybody outside this repository.
