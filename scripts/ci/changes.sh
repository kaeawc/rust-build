#!/usr/bin/env bash
# Which parts of CI a change needs, decided inside each job as its first step (not in a separate
# `changes` job: `needs:` would put a whole job in front of `test`, the critical path). A job that
# skips its steps still reports success, so required checks stay green.
#
#   EVENT=pull_request scripts/ci/changes.sh   # PR checkout (fetch-depth: 2): diffs HEAD^1..HEAD
#   scripts/ci/changes.sh --stdin < paths      # classify a list of paths (tests)
#   scripts/ci/changes.sh --needs < paths      # each path and the checks ci/paths.txt names for it
#   scripts/ci/changes.sh --skip-release-tests # the nextest filter that leaves out the release tests
#   scripts/ci/changes.sh --ci-jobs OLD NEW    # the jobs of ci.yml an edit from OLD to NEW is an input of
#
# Prints and appends to $GITHUB_OUTPUT:
#   rust=true|false   the Rust jobs' steps
#   tla=true|false    TLC on the TLA+ safety configs (docs/verification.md)
#   loom=true|false   the loom model tests
#   kani=<crates>     the crates whose Kani harnesses to run (space-separated; empty: none)
#   release=true|false  the e2e release-script tests (the slowest e2e tests; `test` skips them when false)
# Anything but a pull request (push to main, merge queue, dispatch, schedule) runs everything. On a
# pull request, an edit to ci.yml is an input only of the jobs whose blocks it touches (`ci_yml_scope`).
# Which path needs which is in ci/paths.txt. The release-script tests run on a PR only when
# something they read or run changed (`release` there).
# With release=false, CI's `test` job and scripts/prepush.sh run nextest with the filter
# `--skip-release-tests` prints, which leaves them out (one copy of it: apps/rb/tests/e2e.rs checks it
# against the names it covers).
# Kani is the exception, because installing it takes over a minute. A PR and the merge queue never run
# it. A push to main runs it for the crates its last commit changed; the nightly Properties workflow
# runs every harness, which covers the commits a coalesced run skipped. A dispatch runs every harness,
# so a red one can be bisected, and checked on a branch before it merges.
set -euo pipefail
cd "$(dirname "$0")/../.."

# The path rules (ci/paths.txt, whose header says how to read them), read once: each rule's pattern
# and the checks it names (as written: split them into words, and `-` is none).
load_rules() {
  local pat needs
  RULE_PATS=()
  RULE_NEEDS=()
  while read -r pat needs; do
    [[ -n "$pat" && "$pat" != \#* ]] || continue
    RULE_PATS+=("$pat")
    RULE_NEEDS+=("${needs%%#*}")
  done <ci/paths.txt
}

# The checks a change to path $1 needs, into NEEDS: those of the first rule that matches it, or
# `rust` when none does.
needs_of() {
  local i=0 n=${#RULE_PATS[@]}
  while ((i < n)); do
    # shellcheck disable=SC2053 # the pattern is a glob
    if [[ "$1" == ${RULE_PATS[i]} ]]; then
      NEEDS=${RULE_NEEDS[i]}
      return 0
    fi
    i=$((i + 1))
  done
  NEEDS=rust
}

# The formal checks run only when their own files change (docs/verification.md). The rules name
# a spec or its configs for TLC, and the runner and CI wiring (all three) and dependency bumps
# (loom); these read the file: one with `cfg(loom)` tests (dependency-free by rule) reruns loom, any
# source of a crate with `cfg(kani)` harnesses that crate's Kani.
# Every crate with Kani harnesses: what `kani` in a rule re-checks.
kani_crates() {
  local dir
  for dir in crates/*/src apps/*/src; do
    if grep -rqsE 'cfg\(.*\bkani\b' "$dir"; then dir=${dir%/src}; echo "kani:${dir##*/}"; fi
  done
}

# The formal checks the contents call for when path $1 changes, into FORMAL (a variable, not output:
# no subshell per path). NO_KANI=1 (a pull request) skips the search for Kani harnesses.
formal() {
  FORMAL=""
  if [[ "$1" == *.rs ]] && grep -qsE 'cfg\(.*\bloom\b' "$1"; then FORMAL=loom; fi
  # The loom dev-dependency, not the workspace-wide `check-cfg` line a crate may repeat.
  if [[ "$1" == */Cargo.toml ]] && grep -qsE "^\[target\.'cfg\(loom\)'\.dev-dependencies\]" "$1"; then FORMAL=loom; fi
  if [[ "${NO_KANI:-}" != 1 && "$1" =~ ^(crates|apps)/([^/]+)/src/ ]] && grep -rqsE 'cfg\(.*\bkani\b' "${1%%/src/*}/src"; then
    FORMAL="${FORMAL:+$FORMAL }kani:${BASH_REMATCH[2]}"
  fi
  return 0
}

# An edit to ci.yml is scoped by job block (#249): one inside `jobs.<id>` is an input of that job and
# of the jobs that `needs:` it (transitively), not of the rest. Anything else in the file (`on:`,
# `env:`, `concurrency:`), a YAML anchor or alias (one block could change another), or a line at a
# job's indentation that isn't a plain job key makes it an input of every job: when unsure, run it.
# crates/rb-classify (src/workflow.rs) holds the same rules, and a test runs both over the same edits.
CI_YML=.github/workflows/ci.yml
# The jobs that run code reading ci.yml (rb-classify's and e2e's tests): every edit is their input.
CI_YML_READERS="test"

# ci_blocks: each line of a workflow on stdin, after the block it belongs to and a tab: the job id
# for the lines of `jobs.<id>` (comment and blank lines indented two spaces or less just above a job
# key are that job's; a deeper one, the end of a `run: |` script, stays with its own job), `-` for
# the rest, `?` for a line at a job key's indentation that isn't one.
ci_blocks() {
  awk '
    function flush(to,   i) { for (i = 1; i <= n; i++) print to "\t" held[i]; n = 0 }
    function owner() { return id == "" ? "-" : id }
    !jobs { print "-\t" $0; if ($0 ~ /^jobs:[ \t]*(#.*)?$/) jobs = 1; next }
    /^[^ #]/ { flush(owner()); jobs = 0; id = ""; print "-\t" $0; next }
    /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ { id = $0; sub(/^  /, "", id); sub(/:.*/, "", id); flush(id); print id "\t" $0; next }
    /^ ?(#.*)?$/ || /^  (#.*)?$/ { held[++n] = $0; next }
    /^  [^ ]/ { flush(owner()); print "?\t" $0; next }
    { flush(owner()); print owner() "\t" $0 }
    END { flush(owner()) }'
}

# ci_needs: from block lines on stdin, "<job>\t<a job it needs>" per need. It reads only a
# `needs:` at four spaces with one id or a whole `[a, b]` on its line; any other `needs:` line (a
# block list, a flow list over several lines, another indentation) is `*`: that job counts as
# needing every job.
ci_needs() {
  awk -F'\t' -v q="'" '$1 != "-" && $2 ~ ("^[ \t]*[\"" q "]?needs[\"" q "]?[ \t]*:") {
    v = $2; sub(/#.*/, "", v); gsub(q, "", v); gsub(/"/, "", v)
    if (v !~ /^    needs:/) { print $1 "\t*"; next }
    sub(/^    needs:/, "", v); gsub(/[ \t]/, "", v)
    if (v ~ /^\[[A-Za-z0-9_,-]*\]$/) { gsub(/\[/, "", v); gsub(/\]/, "", v) }
    else if (v !~ /^[A-Za-z0-9_-]+$/) { print $1 "\t*"; next }
    n = split(v, a, ","); for (i = 1; i <= n; i++) if (a[i] != "") print $1 "\t" a[i] }'
}

# ci_jobs: from block lines on stdin, one line per job: its id, a tab, and all its lines, joined.
ci_jobs() {
  awk -F'\t' '$1 != "-" { t[$1] = t[$1] "\037" substr($0, length($1) + 2) } END { for (j in t) print j "\t" t[j] }' | LC_ALL=C sort
}

# ci_jobs_touched <old text> <new text>: the jobs of ci.yml an edit from old to new is an input of,
# one per line and sorted, or `*` for every job.
ci_jobs_touched() {
  local a b needs touched grew id d
  a=$(ci_blocks <<<"$1") b=$(ci_blocks <<<"$2")
  if grep -q $'^?\t' <<<"$a"$'\n'"$b" || ci_anchors "$1" || ci_anchors "$2" ||
    [[ "$(grep $'^-\t' <<<"$a")" != "$(grep $'^-\t' <<<"$b")" ]]; then
    echo '*'
    return
  fi
  # The jobs whose lines differ (or that one version lacks), between spaces.
  touched=" $(LC_ALL=C comm -3 <(ci_jobs <<<"$a") <(ci_jobs <<<"$b") | sed $'s/^\t//' | cut -f1 | LC_ALL=C sort -u | tr '\n' ' ')"
  # Then every job that needs a touched one, in either version, until none is added.
  needs=$({ ci_needs <<<"$a"; ci_needs <<<"$b"; } | LC_ALL=C sort -u)
  grew=1
  while ((grew)); do
    grew=0
    while IFS=$'\t' read -r id d; do
      [[ -n "$id" && "$touched" != *" $id "* ]] || continue
      if [[ ("$d" == '*' && "$touched" =~ [^\ ]) || "$touched" == *" $d "* ]]; then
        touched+="$id "
        grew=1
      fi
    done <<<"$needs"
  done
  for id in $touched; do echo "$id"; done | LC_ALL=C sort
}

# Whether a workflow's text may have a YAML anchor, alias or merge key: a `&` or `*` word at a
# line's start or after a space, `:`, `[`, `{` or `,`. Script text that looks so (`cmd &x`) only
# makes every job run.
ci_anchors() { grep -qE '(^|[[:space:]]|[:[{,])[&*][A-Za-z0-9_-]|<<:' <<<"$1"; }

# Sets CI_YML_OUT=1 when ci.yml is no input of the job running this: a pull request's job of ci.yml
# ($GITHUB_WORKFLOW_REF, $GITHUB_JOB: GitHub sets both) that doesn't read the file and whose block,
# and the blocks it needs, the merge commit left as they were. Anywhere else (another workflow, a
# local run, a job it can't name) the file is an input of everything.
ci_yml_scope() {
  local job=${GITHUB_JOB:-} touched
  CI_YML_OUT=0
  [[ "${GITHUB_WORKFLOW_REF:-}" == */"$CI_YML"@* && -n "$job" && " $CI_YML_READERS " != *" $job "* ]] || return 0
  touched=$(ci_jobs_touched "$(git show "HEAD^1:$CI_YML" 2>/dev/null)" "$(git show "HEAD:$CI_YML" 2>/dev/null)")
  if [[ "$touched" != '*' ]] && ! grep -qxF -- "$job" <<<"$touched"; then CI_YML_OUT=1; fi
}

classify() {
  local rust=false tla=false loom=false kani="" release=false path words f
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    if [[ "$path" == "$CI_YML" && "${CI_YML_OUT:-0}" == 1 ]]; then
      echo "changes.sh: $CI_YML changed outside job $GITHUB_JOB's block and the blocks it needs: not its input" >&2
      continue
    fi
    needs_of "$path"
    formal "$path"
    words=$NEEDS
    [[ " $words " != *" kani "* || "${NO_KANI:-}" == 1 ]] || words="$words $(kani_crates)"
    for f in $words $FORMAL; do
      case "$f" in
        rust) rust=true ;;
        release) release=true ;;
        tla) tla=true ;;
        loom) loom=true ;;
        kani:*) [[ " $kani " == *" ${f#kani:} "* ]] || kani="${kani:+$kani }${f#kani:}" ;;
      esac
    done
  done
  printf 'rust=%s\ntla=%s\nloom=%s\nkani=%s\nrelease=%s\n' "$rust" "$tla" "$loom" "$kani" "$release"
}

# A nextest filterset: every test but the e2e release-script tests, which take one of these name
# prefixes (and only they do: apps/rb/tests/e2e.rs, RELEASE_TEST_PREFIXES).
RELEASE_TESTS_SKIPPED='not (binary(e2e) & test(/^(changelog_|first_publish_|publish_|release_|set_version_)/))'
if [[ "${1:-}" == --skip-release-tests ]]; then
  echo "$RELEASE_TESTS_SKIPPED"
  exit
fi

# The jobs of ci.yml an edit from one version of it to another is an input of (`*`: every job).
if [[ "${1:-}" == --ci-jobs ]]; then
  (($# == 3)) || { echo "usage: changes.sh --ci-jobs <old ci.yml> <new ci.yml>" >&2; exit 2; }
  ci_jobs_touched "$(cat "$2")" "$(cat "$3")"
  exit
fi

load_rules
if [[ "${1:-}" == --stdin ]]; then
  classify
  exit
fi
# Each path on stdin, a tab, and the checks the rules name for it (scripts/prepush.sh plans from them).
if [[ "${1:-}" == --needs ]]; then
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    needs_of "$path"
    words=""
    for f in $NEEDS; do
      [[ "$f" == - ]] || words="${words:+$words }$f"
    done
    printf '%s\t%s\n' "$path" "$words"
  done
  exit
fi

# --no-renames: a rename is listed at its old path too. Without it, code moved to docs/ looks like a
# change to docs/ alone, and the Rust jobs skip.
changed() { git -c core.quotePath=false diff --name-only --no-renames HEAD^1 HEAD; }

if [[ "${EVENT:-}" == pull_request ]]; then
  # A PR checkout is the merge commit; its first parent is the base branch tip. No Kani: nothing
  # looks for harnesses.
  ci_yml_scope
  out=$(changed | NO_KANI=1 classify)
else
  case "${EVENT:-}" in
    push)
      # A new repository's first commit has no parent: everything in it is new.
      if git rev-parse -q --verify HEAD^1 >/dev/null; then
        paths=$(changed)
      else
        paths=$(git ls-files)
      fi
      kani=$(classify <<<"$paths" | sed -n 's/^kani=//p')
      ;;
    *_dispatch) kani=$(kani_crates | sed 's/^kani://' | paste -sd' ' -) ;;
    *) kani= ;;
  esac
  out=$(printf 'rust=true\ntla=true\nloom=true\nkani=%s\nrelease=true\n' "$kani")
fi
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
