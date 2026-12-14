#!/usr/bin/env bash
# Unit tests for strip.py and init.py (scripts/lint.sh `scripts`); strip-check.sh strips real copies.
set -euo pipefail
here="$(dirname "$0")"
if ! out=$({ python3 "$here/strip_test.py" && python3 "$here/init_test.py"; } 2>&1); then
  echo "$out" >&2
  exit 1
fi
echo "strip.py, init.py: ok"
