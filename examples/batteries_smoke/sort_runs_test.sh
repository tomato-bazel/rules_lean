#!/usr/bin/env bash
# The executable must be a real binary (no `lean --run` wrapper) and sort
# with the Lake package's code.
set -euo pipefail
bin="$1"
if head -c 2 "$bin" | grep -q '#!'; then
  echo "FAIL: $bin is a script, not a native executable" >&2
  exit 1
fi
out="$("$bin" pear apple fig)"
if [[ "$out" != "apple fig pear" ]]; then
  echo "FAIL: expected 'apple fig pear', got '$out'" >&2
  exit 1
fi
echo "ok: $out"
