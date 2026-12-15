#!/usr/bin/env bash
# A required check always reports, on a pull request and on a merge queue entry (#249). The queue
# waits for every required check of an entry; a workflow that doesn't start (a `paths:` filter, which
# `merge_group` doesn't even have, or a trigger it lacks) never posts the check, and the entry waits
# until it times out. A required job that is skipped is worse: GitHub counts a skipped check as
# passing, so a failed job it needs would merge (#250). docs/ci.md, "Merge queue".
#
#   scripts/ci/required.sh [<workflow dir>]   # default .github/workflows; exit 1 naming each problem
#
# REQUIRED: the required checks, space-separated (default `ci`, the one the ruleset requires). For
# each workflow with a job that posts one (its `name:`, else its id):
#   - it runs on `pull_request` and `merge_group`, neither filtered by `paths:` or `paths-ignore:`,
#     and a `types:` on `pull_request` keeps opened, synchronize and reopened;
#   - the job runs whatever the jobs it needs did: with `needs:`, its `if:` is `always()` or
#     `!cancelled()` (no other condition, which could skip it); without, it has no `if:`.
# A workflow that only some changes need stays path-filtered and unrequired, or decides in a first
# step and reports success (scripts/ci/changes.sh).
set -euo pipefail
dir=${1:-$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows}
read -r -a required <<<"${REQUIRED:-ci}"
fail=0
bad() {
  echo "required.sh: $*" >&2
  fail=1
}

# The triggers of a workflow, one line each: the event, then its filter keys (space-separated).
triggers() {
  awk '
    function out() { if (ev != "") print ev "\t" keys; ev = ""; keys = "" }
    /^on:[ \t]*\[/ { s = $0; sub(/^on:[ \t]*\[/, "", s); sub(/\].*/, "", s); gsub(/[ \t]/, "", s); n = split(s, a, ","); for (i = 1; i <= n; i++) print a[i] "\t"; exit }
    /^on:[ \t]*[a-z_]+[ \t]*(#.*)?$/ { s = $0; sub(/^on:[ \t]*/, "", s); sub(/[ \t]*(#.*)?$/, "", s); print s "\t"; exit }
    /^on:/ { on = 1; next }
    on && /^[^ #]/ { out(); exit }
    on && /^  [a-z_]+:/ { out(); ev = $0; sub(/^  /, "", ev); sub(/:.*/, "", ev); next }
    on && /^    [a-z_-]+:/ {
      k = $0; sub(/^    /, "", k); sub(/:.*/, "", k)
      # The types, inline: `types: [a, b]` (a block list reads as none).
      if (k == "types") { t = $0; sub(/^[^:]*:/, "", t); sub(/#.*/, "", t); gsub(/\[/, "", t); gsub(/\]/, "", t); gsub(/[ \t]/, "", t); k = k "=" t }
      keys = keys (keys == "" ? "" : " ") k
    }
    END { out() }' "$1"
}

# Its jobs, one line each, tab-separated: id, check name (`name:`, else the id), has needs (0/1),
# `if:` (or -).
jobs_of() {
  awk '
    function out() { if (id != "") printf "%s\t%s\t%d\t%s\n", id, (name == "" ? id : name), needs, (cond == "" ? "-" : cond) }
    /^jobs:/ { in_jobs = 1; next }
    in_jobs && /^[^ #]/ { exit }
    in_jobs && /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ { out(); id = $0; sub(/^  /, "", id); sub(/:.*/, "", id); name = ""; needs = 0; cond = ""; next }
    in_jobs && /^    name: / { name = $0; sub(/^    name: */, "", name); sub(/ +#.*/, "", name); gsub(/^["\x27]|["\x27]$/, "", name) }
    in_jobs && /^    needs:/ { needs = 1 }
    in_jobs && /^    if: / { cond = $0; sub(/^    if: */, "", cond); sub(/ +#.*/, "", cond) }
    END { out() }' "$1"
}

for f in "$dir"/*.yml "$dir"/*.yaml; do
  [[ -f "$f" ]] || continue
  w=${f##*/}
  posts=()
  while IFS=$'\t' read -r id name needs cond; do
    for r in "${required[@]}"; do
      [[ "$name" == "$r" ]] || continue
      posts+=("$name")
      if ((needs)); then
        case "$cond" in
          'always()' | '${{ always() }}' | '!cancelled()' | '${{ !cancelled() }}') ;;
          *) bad "$w: job $id posts the required check $name and needs other jobs, but its if: is ${cond/#-/missing}: a failed need would skip it, and a skipped check counts as passing. Make it \`if: always()\`" ;;
        esac
      elif [[ "$cond" != - ]]; then
        bad "$w: job $id posts the required check $name, but its if: ($cond) can skip it, and a skipped check counts as passing"
      fi
    done
  done < <(jobs_of "$f")
  ((${#posts[@]})) || continue
  t=$(triggers "$f")
  for ev in pull_request merge_group; do
    keys=$(awk -F'\t' -v e="$ev" '$1 == e { print $2; found = 1 } END { if (!found) print "absent" }' <<<"$t")
    if [[ "$keys" == absent ]]; then
      bad "$w posts the required check ${posts[0]} but doesn't run on $ev: the check never comes"
      continue
    fi
    for k in $keys; do
      case "$k" in
        paths | paths-ignore)
          bad "$w posts the required check ${posts[0]} but filters $ev by $k: on a change outside it the check never comes. Decide in a first step instead (docs/ci.md, \"Merge queue\")" ;;
        types=*)
          if [[ "$ev" == pull_request ]]; then
            for want in opened synchronize reopened; do
              [[ ",${k#types=}," == *",$want,"* ]] || bad "$w posts the required check ${posts[0]} but its pull_request types leave out $want"
            done
          fi
          ;;
      esac
    done
  done
done
exit $fail
