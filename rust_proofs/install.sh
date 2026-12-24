#!/usr/bin/env bash
# Download the tools that read Rust into Lean. Linux x86-64; needs curl, unzip and rustup.
#
#   install.sh TOOLS     TOOLS is a directory for them, about 7 GB. See README.md.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: install.sh TOOLS" >&2; exit 2; }

here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
tools="$(cd "$1" && pwd)"
. "$here/versions.sh"

fetch() { # URL SHA256 FILE
  curl --fail --silent --show-error --location --retry 3 --output "$3" "$1"
  echo "$2  $3" | sha256sum --check --quiet
}

downloads="$(mktemp -d)"
release="https://github.com/AeneasVerif/aeneas/releases/download/$aeneas_tag"
fetch "$release/aeneas-linux-x86_64.tar.gz" "$aeneas_sha256" "$downloads/aeneas.tgz"
fetch "$release/lean-build-aeneas-x86_64-unknown-linux-gnu.tar.gz" "$aeneas_lib_sha256" "$downloads/library.tgz"
fetch "https://github.com/leanprover/lean4/releases/download/v$lean_version/lean-$lean_version-linux.zip" \
  "$lean_sha256" "$downloads/lean.zip"

library="$tools/aeneas/backends/lean"
mkdir -p "$library/.lake/build"
tar --extract --gzip --file "$downloads/aeneas.tgz" --directory "$tools/aeneas"
tar --extract --gzip --file "$downloads/library.tgz" --directory "$library/.lake/build"
unzip -q "$downloads/lean.zip" -d "$downloads"
mv "$downloads/lean-$lean_version-linux" "$tools/lean"
rm -r "$downloads"

cp "$here/rust_proofs.sh" "$tools/"
. "$tools/rust_proofs.sh"
rustup toolchain install "$rust_toolchain" --profile minimal --component rustc-dev,llvm-tools,rust-src

cd "$library"
# Only the Mathlib modules the Aeneas library imports, and what they import.
# Without them Lake would compile about 1,200 Mathlib files.
mapfile -t modules < <(grep -rhoE '^(public )?(meta )?import Mathlib[.A-Za-z0-9_]*' \
  Aeneas Aeneas.lean AeneasMeta AeneasMeta.lean | awk '{ print $NF }' | sort -u)
lake exe cache get "${modules[@]}"
lake build Aeneas
