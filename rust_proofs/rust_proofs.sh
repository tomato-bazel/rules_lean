# Functions for a script that checks Lean proofs about Rust. See README.md.
#
#   . "$TOOLS/rust_proofs.sh"      # TOOLS is what install.sh filled
#
# Callers often test the result of these functions, which turns `set -e` off inside them,
# so their steps are chained with && or return.

rust_proofs_tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rust_toolchain="$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$rust_proofs_tools/aeneas/rust-toolchain")"
export PATH="$rust_proofs_tools/lean/bin:$PATH"
# Lake extends an inherited LEAN_PATH, which could supply other modules of the same name.
unset LEAN_PATH

# Read the crate in DIR into Lean, in DIR. A crate `foo` becomes Foo.lean, or with --split
# Foo/Types.lean and Foo/Funs.lean, plus a template in DIR/templates for each part of a library
# that Aeneas does not know. Define those in Foo/TypesExternal.lean and Foo/FunsExternal.lean.
# The other arguments go to Charon, such as `--start-from crate::module::function`. The tools'
# output is shown only if they fail.
rust_to_lean() { # DIR [--split] [CHARON_ARG...]
  local dir="$1" split= llbc module
  shift
  if [ "${1-}" = --split ]; then split=1; shift; fi
  (
    cd "$dir" &&
      rm -f ./*.llbc &&
      RUSTUP_TOOLCHAIN="$rust_toolchain" "$rust_proofs_tools/aeneas/charon" cargo --preset=aeneas "$@" &&
      llbc="$(ls ./*.llbc)" || exit 1
    if [ -z "$split" ]; then
      "$rust_proofs_tools/aeneas/aeneas" -backend lean "$llbc" -dest .
    else
      "$rust_proofs_tools/aeneas/aeneas" -backend lean "$llbc" -split-files -dest templates &&
        module="$(sed -n 's/^public import \(.*\)\.Types$/\1/p' templates/Funs.lean)" &&
        [ -n "$module" ] && mkdir -p "$module" &&
        mv templates/Types.lean templates/Funs.lean "$module/"
    fi
  ) > "$dir/rust_to_lean.log" 2>&1 || { cat "$dir/rust_to_lean.log"; return 1; }
}

# Compile modules in DIR, in this order, with the Aeneas library. Foo/Bar is module Foo.Bar.
lean_modules() { # DIR MODULE...
  local dir module
  dir="$(cd "$1" && pwd)" || return 1
  shift
  # Asked for once: it takes Lake about a second.
  [ -n "${rust_proofs_library-}" ] ||
    rust_proofs_library="$(cd "$rust_proofs_tools/aeneas/backends/lean" && lake env printenv LEAN_PATH)" || return 1
  for module in "$@"; do
    (cd "$dir" && LEAN_PATH="$rust_proofs_library:$dir" lean -o "$module.olean" "$module.lean") || return 1
  done
}

# Fail unless each theorem rests on Lean's three standard axioms or fewer. Run it after
# lean_modules. It asks from a file of its own, so editing a proof cannot hide a gap.
only_standard_axioms() { # DIR MODULE THEOREM...
  local dir="$1" module="$2" theorem
  shift 2
  [ $# -gt 0 ] || { echo "only_standard_axioms: no theorems" >&2; return 1; }
  {
    printf 'import Lean\nimport %s\nopen Lean Elab Command\n' "$module"
    cat <<'LEAN'
elab "#only_standard_axioms " thm:ident : command => do
  let theorem_ ← liftCoreM <| realizeGlobalConstNoOverload thm
  for used in ← liftCoreM <| collectAxioms theorem_ do
    unless [``propext, ``Classical.choice, ``Quot.sound].contains used do
      throwError "{theorem_} rests on {used}"
LEAN
    printf '#only_standard_axioms %s\n' "$@"
  } > "$dir/OnlyStandardAxioms.lean"
  lean_modules "$dir" OnlyStandardAxioms || return 1
  for theorem in "$@"; do echo "proved: $theorem"; done
}

# Copy FILE to COPY through a sed script, which has to change something.
broken_copy() { # FILE SED COPY
  sed "$2" "$1" > "$3" || return 1
  if cmp -s "$1" "$3"; then
    echo "this changes nothing in $(basename "$1"); update it: $2" >&2
    return 1
  fi
}

# Run a command that has to return 1. A check that cannot fail proves nothing. Have the
# command return 2 for a failure that is not the proof's, such as Rust that does not compile.
rejected() { # NAME LOG COMMAND...
  local name="$1" log="$2" status=0
  shift 2
  "$@" > "$log" 2>&1 || status=$?
  if [ "$status" -ne 1 ]; then
    cat "$log"
    echo "expected the proof to reject $name (status $status)" >&2
    return 1
  fi
  echo "rejected, as it should be: $name"
}
