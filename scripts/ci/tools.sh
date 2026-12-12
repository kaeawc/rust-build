#!/usr/bin/env bash
# Pinned tool versions from ci/tools.txt, in the form each installer wants.
#
#   scripts/ci/tools.sh version <tool>             1.53.0
#   scripts/ci/tools.sh install-action <tool>...   cargo-nextest@0.9.152,typos@1.53.0
#   scripts/ci/tools.sh binstall <tool>...         cargo-nextest@0.9.152 typos-cli@1.53.0
#
# An unknown tool is an error, so a workflow can't silently install "latest".
set -euo pipefail

file="$(dirname "$0")/../../ci/tools.txt"

line() {
  local found
  found=$(awk -v t="$1" '$1 == t { print; exit }' "$file")
  [[ -n "$found" ]] || { echo "tools.sh: $1 is not in ci/tools.txt" >&2; exit 1; }
  echo "$found"
}

cmd=${1:-}
shift || true
case "$cmd" in
  version)
    l=$(line "$1") || exit 1
    read -r _ v _ <<<"$l"
    echo "$v"
    ;;
  install-action)
    out=()
    for t in "$@"; do
      l=$(line "$t") || exit 1
      read -r name v _ <<<"$l"
      out+=("$name@$v")
    done
    (IFS=,; echo "${out[*]}")
    ;;
  binstall)
    out=()
    for t in "$@"; do
      l=$(line "$t") || exit 1
      read -r name v crate <<<"$l"
      [[ "$crate" == - ]] && continue
      out+=("${crate:-$name}@$v")
    done
    echo "${out[*]}"
    ;;
  *)
    sed -n '2,7s/^# \{0,1\}//p' "$0" >&2
    exit 2
    ;;
esac
