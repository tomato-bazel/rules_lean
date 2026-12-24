#!/usr/bin/env bash
# Point versions.sh at an Aeneas release: the newest one, or TAG. Linux x86-64.
#
#   update.sh [TAG]
#
# Try it with `install.sh` and `example/check.sh` before you commit it.
set -euo pipefail
[ $# -le 1 ] || { echo "usage: update.sh [TAG]" >&2; exit 2; }

here="$(cd "$(dirname "$0")" && pwd)"
downloads="$(mktemp -d)"
trap 'rm -r "$downloads"' EXIT
base=https://github.com/AeneasVerif/aeneas

fetch() { # URL FILE
  curl --fail --silent --show-error --location --retry 3 --output "$downloads/$2" "$1"
}
sha256() { sha256sum "$downloads/$1" | cut -d' ' -f1; }

if [ $# -eq 1 ]; then
  tag="$1"
else
  # The date comes first in the name, so the last one is the newest.
  tag="$(git ls-remote --refs --tags "$base" 'nightly-*' | sed 's|.*refs/tags/||' | sort | tail -n 1)"
fi
[[ "$tag" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "not a tag I can use: $tag" >&2; exit 1; }

fetch "$base/releases/download/$tag/aeneas-linux-x86_64.tar.gz" aeneas.tgz
fetch "$base/releases/download/$tag/lean-build-aeneas-x86_64-unknown-linux-gnu.tar.gz" library.tgz
lean_version="$(tar --extract --gzip --to-stdout --file "$downloads/aeneas.tgz" \
  --wildcards '*backends/lean/lean-toolchain' | sed -n 's|^leanprover/lean4:v\([A-Za-z0-9.-]*\)$|\1|p')"
[ -n "$lean_version" ] || { echo "$tag does not say which Lean it needs" >&2; exit 1; }
fetch "https://github.com/leanprover/lean4/releases/download/v$lean_version/lean-$lean_version-linux.zip" lean.zip

cat > "$here/versions.sh" <<VERSIONS
# The Aeneas release to use. It brings the Charon, the Lean library, and the Rust and Lean
# versions that belong together. \`update.sh\` writes this file.
aeneas_tag=$tag
aeneas_sha256=$(sha256 aeneas.tgz)
aeneas_lib_sha256=$(sha256 library.tgz)
lean_version=$lean_version
lean_sha256=$(sha256 lean.zip)
VERSIONS
echo "versions.sh: $tag, with Lean $lean_version"
