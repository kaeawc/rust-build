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
#     `!cancelled()` (no other condition, which could skip it); without, it has no `if:`. Its keys
#     are read at whatever indentation the job uses, and it has no `continue-on-error`;
#   - it needs every other job of the workflow, but those OUTSIDE lists with a reason.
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

# Its jobs, one line each, tab-separated: id, check name (`name:`, else the id), the jobs it needs
# (comma-separated; `-` none; `?` a `needs:` this doesn't read: only one id or a whole `[a, b]` on
# its line), `if:` (or -), `continue-on-error:` (or -). A job's keys are read at the indentation of
# its first line, whatever it is. A line at a job key's indentation that isn't one is a job `?`.
jobs_of() {
  awk -v q="'" '
    function out() { if (id != "") printf "%s\t%s\t%s\t%s\t%s\n", id, (name == "" ? id : name), (needs == "" ? "-" : needs), (cond == "" ? "-" : cond), (coe == "" ? "-" : coe) }
    /^jobs:/ { in_jobs = 1; next }
    !in_jobs { next }
    /^[^ #]/ { exit }
    /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ { out(); id = $0; sub(/^  /, "", id); sub(/:.*/, "", id); name = ""; needs = ""; cond = ""; coe = ""; ind = ""; next }
    /^[ \t]*(#.*)?$/ { next }
    /^  [^ ]/ { out(); id = "?"; name = "?"; needs = ""; cond = ""; coe = ""; ind = ""; next }
    id == "" { next }
    ind == "" { match($0, /^ */); ind = substr($0, 1, RLENGTH) }
    index($0, ind) != 1 || substr($0, length(ind) + 1, 1) == " " { next }
    {
      line = substr($0, length(ind) + 1); key = line; sub(/:.*/, "", key); gsub(q, "", key); gsub(/"/, "", key); sub(/[ \t]+$/, "", key)
      val = line; sub(/^[^:]*:[ \t]*/, "", val); sub(/[ \t]+#.*/, "", val); gsub(q, "", val); gsub(/"/, "", val)
      if (key == "name") name = val
      else if (key == "if") cond = val
      else if (key == "continue-on-error") coe = val
      else if (key == "needs") {
        gsub(/[ \t]/, "", val)
        if (val ~ /^\[[A-Za-z0-9_,-]*\]$/) { gsub(/\[/, "", val); gsub(/\]/, "", val); needs = val }
        else if (val ~ /^[A-Za-z0-9_-]+$/) needs = val
        else needs = "?"
      }
    }
    END { out() }' "$1"
}

# Jobs deliberately left out of a required job's needs: "<workflow file>:<job>", each with its reason.
# - ci.yml:cache-prune: it prunes caches after a main push; a failed prune doesn't judge the merge.
OUTSIDE=(ci.yml:cache-prune)

for f in "$dir"/*.yml "$dir"/*.yaml; do
  [[ -f "$f" ]] || continue
  w=${f##*/}
  posts=()
  all=$(jobs_of "$f")
  if grep -q $'^?\t' <<<"$all"; then
    bad "$w: a line at a job key's indentation isn't a plain \`<id>:\`: can't tell which jobs post a required check"
  fi
  while IFS=$'\t' read -r id name needs cond coe; do
    for r in "${required[@]}"; do
      [[ "$name" == "$r" ]] || continue
      posts+=("$name")
      if [[ "$needs" != - ]]; then
        case "$cond" in
          'always()' | '${{ always() }}' | '!cancelled()' | '${{ !cancelled() }}') ;;
          *) bad "$w: job $id posts the required check $name and needs other jobs, but its if: is ${cond/#-/missing}: a failed need would skip it, and a skipped check counts as passing. Make it \`if: always()\`" ;;
        esac
      elif [[ "$cond" != - ]]; then
        bad "$w: job $id posts the required check $name, but its if: ($cond) can skip it, and a skipped check counts as passing"
      fi
      [[ "$coe" == - || "$coe" == false ]] || bad "$w: job $id posts the required check $name with continue-on-error: $coe: its failure wouldn't fail the run"
      if [[ "$needs" == '?' ]]; then
        bad "$w: job $id posts the required check $name, and its needs: can't be read: write it as one line, \`needs: [a, b]\`"
        continue
      fi
      # Every other job feeds the verdict, unless OUTSIDE says why not.
      while IFS=$'\t' read -r other _; do
        [[ "$other" != "$id" && ",$needs," != *",$other,"* && " ${OUTSIDE[*]} " != *" $w:$other "* ]] || continue
        bad "$w: job $id posts the required check $name but doesn't need $other: its failure wouldn't turn the check red. Add it to needs:, or to OUTSIDE with a reason"
      done <<<"$all"
    done
  done <<<"$all"
  for o in "${OUTSIDE[@]}"; do
    [[ "${o%%:*}" != "$w" ]] || grep -q "^${o#*:}"$'\t' <<<"$all" || bad "OUTSIDE names $o, which $w doesn't have"
  done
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
