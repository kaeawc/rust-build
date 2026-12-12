#!/usr/bin/env bash
# Run the tests the way a loaded CI runner does: one CPU burner per core, and nextest at four
# test threads per core with no retries, so a test that only passes on an idle machine fails
# here on purpose (docs/development.md#tests-on-a-loaded-host).
#
#   scripts/stress.sh [nextest args...]     e.g. scripts/stress.sh -p rb-tunnel
#   STRESS_FACTOR=8 scripts/stress.sh       more test threads per core
set -euo pipefail

cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)
factor=${STRESS_FACTOR:-4}

burners=()
cleanup() { [[ ${#burners[@]} -eq 0 ]] || kill "${burners[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM
for _ in $(seq "$cores"); do
  (while :; do :; done) &
  burners+=($!)
done

echo "stress: $cores burners, $((cores * factor)) test threads, no retries"
cargo nextest run --test-threads "$((cores * factor))" --retries 0 --no-fail-fast "$@"
