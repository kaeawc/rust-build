#!/usr/bin/env bash
# CHANGELOG.md (Keep a Changelog) in the current directory.
#   changelog.sh cut X.Y.Z[-pre] YYYY-MM-DD   move the `## [Unreleased]` entries under a new
#                                             `## [X.Y.Z] - date` and leave Unreleased empty
#   changelog.sh section X.Y.Z[-pre]          print that version's entries (empty if none)
set -euo pipefail
cmd="${1:?usage: changelog.sh cut VERSION DATE | section VERSION}"
version="${2:?usage: changelog.sh cut VERSION DATE | section VERSION}"
file=CHANGELOG.md

section() {
  [[ -f "$file" ]] || return 0
  # Leading and trailing blank lines dropped.
  awk -v v="$1" '
    index($0, "## [" v "]") == 1 {f=1; next}
    /^## \[/ {f=0}
    !f {next}
    /^[[:space:]]*$/ {if (seen) blank++; next}
    {while (blank > 0) {print ""; blank--} print; seen=1}' "$file"
}

case "$cmd" in
  section) section "$version" ;;
  cut)
    date="${3:?usage: changelog.sh cut VERSION DATE}"
    [[ -f "$file" ]] || { echo "no $file" >&2; exit 1; }
    grep -q '^## \[Unreleased\]' "$file" || { echo "$file has no '## [Unreleased]' heading" >&2; exit 1; }
    if grep -q "^## \[$version\]" "$file"; then echo "$file already has a [$version] section" >&2; exit 1; fi
    [[ -n "$(section Unreleased)" ]] || { echo "nothing under '## [Unreleased]' in $file: add the user-visible changes first" >&2; exit 1; }
    perl -0pi -e 's/^## \[Unreleased\]\n/## [Unreleased]\n\n## ['"$version"'] - '"$date"'\n/m' "$file"
    ;;
  *) echo "unknown command: $cmd" >&2; exit 2 ;;
esac
