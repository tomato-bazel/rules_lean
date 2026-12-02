#!/usr/bin/env bash
set -euo pipefail

scratch=$(mktemp -d "${RUNNER_TEMP:?}/lean-proof-rejections.XXXXXX")
trap 'rm -f "$scratch/diagnostic"; rmdir "$scratch"' EXIT

for target in tightened_allowlist_is_rejected admitted_is_rejected sorry_is_rejected; do
  if "$@" "//examples/axiom_audit:$target" >"$scratch/diagnostic" 2>&1; then
    echo "::error::$target passed unexpectedly"
    exit 1
  fi
  cat "$scratch/diagnostic"
  case "$target" in
    tightened_allowlist_is_rejected) pattern='DISALLOWED.*Classical.choice' ;;
    admitted_is_rejected) pattern='DISALLOWED.*sorryAx' ;;
    sorry_is_rejected) pattern='declaration uses .*sorry|forbid_sorry.*sorry' ;;
  esac
  if ! grep -Eq "$pattern" "$scratch/diagnostic"; then
    echo "::error::$target failed without the expected proof diagnostic"
    exit 1
  fi
done
