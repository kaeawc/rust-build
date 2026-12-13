#!/usr/bin/env bash
# Run several checks at the same time and report each one, in the order given: its output, how long
# it took, and an error for each that failed. Every check runs to its end, whatever the others do.
# Exits 1 if any failed.
#
#   scripts/ci/together.sh <name> <command> [<name> <command>]...
#
# Each command is a string for `bash -c`, run in the current directory.
set -uo pipefail

(($# >= 2 && $# % 2 == 0)) || { sed -n 's/^#   //p' "$0" >&2; exit 2; }

logs=$(mktemp -d) || exit 1
trap 'rm -rf "$logs"' EXIT

names=() pids=()
while (($#)); do
  i=${#names[@]}
  names+=("$1")
  (
    SECONDS=0
    bash -c "$2" >"$logs/$i" 2>&1 </dev/null
    status=$?
    echo "$SECONDS" >"$logs/$i.seconds"
    exit "$status"
  ) &
  pids+=($!)
  shift 2
done

failed=()
for i in "${!names[@]}"; do
  name=${names[$i]} status=0
  wait "${pids[$i]}" || status=$?
  result=ok
  ((status == 0)) || { result="failed, exit $status"; failed+=("$name"); }
  title="$name: $result ($(cat "$logs/$i.seconds" 2>/dev/null || echo "?") s)"
  # A failed check's output stays unfolded.
  if [[ "${GITHUB_ACTIONS:-}" == true && $status == 0 ]]; then
    echo "::group::$title"
    cat "$logs/$i"
    echo "::endgroup::"
  else
    echo "== $title"
    cat "$logs/$i"
  fi
  if [[ "${GITHUB_ACTIONS:-}" == true && $status != 0 ]]; then
    echo "::error title=$name::$name failed (exit $status)"
  fi
done

if ((${#failed[@]})); then
  echo "failed: ${failed[*]}" >&2
  exit 1
fi
