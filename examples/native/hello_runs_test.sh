#!/usr/bin/env bash
# The executable must be a real binary (no `lean --run` wrapper) and print the
# greeting for its argument.
set -euo pipefail
bin="$1"
if head -c 2 "$bin" | grep -q '#!'; then
  echo "FAIL: $bin is a script, not a native executable" >&2
  exit 1
fi
out="$("$bin" bazel)"
if [[ "$out" != "hello bazel" ]]; then
  echo "FAIL: expected 'hello bazel', got '$out'" >&2
  exit 1
fi
echo "ok: $out"
