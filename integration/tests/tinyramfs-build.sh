#!/bin/bash
# Run RABA's tinyramfs hook against a stub of tinyramfs.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The third of these harnesses, for the generator the KISS family uses. The
# shape of the problem is the same one dracut-build.sh and mkinitcpio-build.sh
# cover, with one difference that decides every case below: tinyramfs runs
# under `set -ef` and its `copy_*` helpers call `panic`, so a command that
# returns non-zero in a hook does not fail the hook — it ends the image build.
# The hook is therefore sourced here under `set -ef`, with a `panic` that
# aborts the way the real one does, and every case asserts it was never
# reached.
#
# Usage: tinyramfs-build.sh [path-to-raba-setup]

set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
hook_source="$here/../tinyramfs/raba/raba"
real_setup="${1:-}"

passed=0
failed=0

declare -a calls warnings
declare sandbox tmpdir calls_file warnings_file panic_file hook_status

# ---------------------------------------------------------------- the stub ---

record() { printf '%s\n' "$*" >> "$calls_file"; }

# common.sh: two arguments, the message and a prefix. `~>` is the warning one.
print() {
    if [[ "${2:-}" == '~>' ]]; then
        printf '%s\n' "$1" >> "$warnings_file"
    fi
    record "print $1"
}

# The real one writes to stderr and then either runs an interactive shell or
# exits 1. Nothing in this hook may reach it.
panic() {
    printf '%s\n' "${1:-unexpected error occurred}" >> "$panic_file"
    record "PANIC: ${1:-unexpected error occurred}"
    exit 1
}

copy_file() {
    if [[ ! -e "$1" ]]; then
        panic "unable to copy file: $1"
        return 1
    fi
    record "copy_file $1 -> $2"
    mkdir -p "$tmpdir/${2%/*}"
    cp -- "$1" "$tmpdir/$2"
}

copy_exec() {
    if ! type -P "$1" > /dev/null; then
        panic "unable to find command: $1"
        return 1
    fi
    record "copy_exec $1"
}

collect() {
    mapfile -t calls < "$calls_file"
    mapfile -t warnings < "$warnings_file"
}

# ------------------------------------------------------------- the sandbox ---

make_sandbox() {
    sandbox="$(mktemp -d)"
    tmpdir="$sandbox/initramfs"
    mkdir -p "$sandbox/bin" "$sandbox/themes" "$sandbox/etc" "$tmpdir"
    calls_file="$sandbox/calls"
    warnings_file="$sandbox/warnings"
    panic_file="$sandbox/panic"
    : > "$calls_file"
    : > "$warnings_file"
    : > "$panic_file"
    calls=()
    warnings=()

    printf 'not really a theme\n' > "$sandbox/themes/generic.raba"
    printf 'ID=generic\n' > "$sandbox/etc/os-release"
    printf '[Boot]\nTheme=generic\n' > "$sandbox/etc/raba.conf"

    install_binary raba
    install_setup
}

install_binary() {
    printf '#!/bin/sh\nexit 0\n' > "$sandbox/bin/$1"
    chmod +x "$sandbox/bin/$1"
}

install_setup() {
    {
        printf '#!/bin/sh\n'
        if [[ -n "$real_setup" ]]; then
            printf 'exec %q "$@" --config %q --defaults /nonexistent \\\n' \
                "$real_setup" "$sandbox/etc/raba.conf"
            printf '  --themes %q --cmdline /nonexistent --os-release %q\n' \
                "$sandbox/themes" "$sandbox/etc/os-release"
        else
            printf 'theme=%q\n' "$sandbox/themes/generic.raba"
            printf '[ -f "$theme" ] || exit 1\n'
            printf 'case "$1" in\n'
            printf '  --freeze) printf "[Boot]\\nTheme=%%s\\n" "$theme" ;;\n'
            printf '  --print-files) printf "%%s\\n" "$theme" ;;\n'
            printf '  *) exit 2 ;;\n'
            printf 'esac\n'
        fi
    } > "$sandbox/bin/raba-setup"
    chmod +x "$sandbox/bin/raba-setup"
}

clean_sandbox() { rm -rf -- "$sandbox"; }

# -------------------------------------------------------------- the checks ---

source_hook() {
    # shellcheck disable=SC1090  # the path is a variable by design
    . "$hook_source"
}

# `set -ef` and a subshell, which is how the generator runs it: errexit on,
# globbing off, and `panic` ending the build rather than returning.
run_hook() {
    (
        set -ef
        PATH="$sandbox/bin:$PATH"
        source_hook
    )
    hook_status=$?
    collect
}

expect() {
    local name="$1"
    shift
    local problem
    if problem="$("$@")"; then
        printf 'ok %d - %s\n' "$(( ++passed + failed ))" "$name"
    else
        (( ++failed ))
        printf 'not ok %d - %s\n' "$(( passed + failed ))" "$name"
        printf '#   %s\n' "$problem"
        printf '#   calls: %s\n' "${calls[*]:-none}"
        printf '#   warnings: %s\n' "${warnings[*]:-none}"
    fi
}

assert_no_panic() {
    if [[ -s "$panic_file" ]]; then
        printf 'tinyramfs would have aborted: %s' "$(cat "$panic_file")"
        return 1
    fi
    if (( hook_status != 0 )); then
        printf 'the hook returned %d, which ends the build under set -e' "$hook_status"
        return 1
    fi
    return 0
}

called() {
    local pattern="$1" call
    for call in "${calls[@]}"; do
        # shellcheck disable=SC2053  # the pattern is a pattern
        [[ "$call" == $pattern ]] && return 0
    done
    printf 'no call matched %s' "$pattern"
    return 1
}

not_called() {
    local pattern="$1" call
    for call in "${calls[@]}"; do
        # shellcheck disable=SC2053  # the pattern is a pattern
        if [[ "$call" == $pattern ]]; then
            printf 'called %s' "$call"
            return 1
        fi
    done
    return 0
}

warned() {
    (( ${#warnings[@]} )) && return 0
    printf 'nothing was reported to the person building the image'
    return 1
}

in_image() {
    [[ -f "$tmpdir/$1" ]] && return 0
    printf '%s is not in the image' "$1"
    return 1
}

# 1. The ordinary machine: a binary, a theme, a generator that works.
make_sandbox
run_hook
expect 'a complete machine builds an image' assert_no_panic
expect 'the splash goes in' called 'copy_exec raba'
expect 'the frozen configuration goes in' in_image etc/raba/raba.conf
expect 'and it names the theme that was resolved' \
    grep -q "$sandbox/themes/generic.raba" "$tmpdir/etc/raba/raba.conf"
expect 'the art goes in at the path the configuration names' \
    in_image "${sandbox#/}/themes/generic.raba"
expect 'and nothing was reported as wrong' not_called 'print *'
clean_sandbox

# 2. RABA is not installed, but its hook is still listed in `hooks=`.
make_sandbox
rm -f "$sandbox/bin/raba"
run_hook
expect 'a missing binary does not abort the image' assert_no_panic
expect 'and nothing is copied' not_called 'copy_exec *'
expect 'and it says so' warned
clean_sandbox

# 3. No theme resolves for this distribution.
make_sandbox
cat > "$sandbox/bin/raba-setup" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$sandbox/bin/raba-setup"
run_hook
expect 'no theme is a warning, not an aborted image' assert_no_panic
expect 'and the binary is left out too, rather than shipped with nothing to play' \
    not_called 'copy_exec raba'
expect 'and it says so' warned
clean_sandbox

# 4. The art disappears between being named and being copied.
make_sandbox
cat > "$sandbox/bin/raba-setup" <<'STUB'
#!/bin/sh
case "$1" in
  --freeze) printf '[Boot]\nTheme=/vanished/theme.raba\n' ;;
  --print-files) printf '/vanished/theme.raba\n' ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$sandbox/bin/raba-setup"
run_hook
expect 'art that vanished mid-build does not abort the image' assert_no_panic
expect 'and copy_file is never handed the missing path' not_called 'copy_file /vanished/*'
clean_sandbox

# 5. The runtime half has to be there under the name the generator copies.
make_sandbox
expect 'the init hook ships next to the build hook' test -f "$here/../tinyramfs/raba/raba.init"
clean_sandbox

printf '1..%d\n' "$(( passed + failed ))"
if (( failed )); then
    printf 'tinyramfs-build: %d of %d failed\n' "$failed" "$(( passed + failed ))"
    exit 1
fi
printf 'tinyramfs-build: passed\n'
