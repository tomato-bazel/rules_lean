#!/usr/bin/env bash
# Prove that double.rs is right, and that the proof rejects a broken copy. A small
# example of a script that uses rust_proofs.sh.
#
#   check.sh TOOLS
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: check.sh TOOLS" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
. "$1/rust_proofs.sh"
work="$(mktemp -d)"

# Returns 1 if the proof fails, and 2 if a step before it does.
check() { # RUST DIR
  mkdir -p "$2/src" && cp "$1" "$2/src/lib.rs" && cp "$here/DoubleProof.lean" "$2/" &&
    printf '[package]\nname = "double"\nversion = "0.0.0"\nedition = "2021"\n[workspace]\n' > "$2/Cargo.toml" &&
    rust_to_lean "$2" && lean_modules "$2" Double || return 2
  lean_modules "$2" DoubleProof && only_standard_axioms "$2" DoubleProof double.double_ok || return 1
}

check "$here/double.rs" "$work/shipped"

broken_copy "$here/double.rs" 's/n > /n >= /' "$work/off-by-one.rs"
rejected "a bound that is off by one" "$work/log" check "$work/off-by-one.rs" "$work/off-by-one"
rm -r "$work"
