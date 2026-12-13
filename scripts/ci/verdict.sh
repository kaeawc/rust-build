#!/usr/bin/env bash
# Verdict cache (#105): a pull request job whose key matches a pass in main's own CI reports
# green without running. docs/ci.md, "Verdict cache", has the model and its limits;
# crates/rb-classify/src/verdict.rs has the rules and a test that drives this script through them.
#
#   scripts/ci/verdict.sh tree [REV]          # hash of the Rust input set at REV (default HEAD)
#   scripts/ci/verdict.sh key JOB [REV]       # JOB's key: the tree, the job and this runner
#   scripts/ci/verdict.sh text JOB [REV]      # what the key hashes
#   EVENT=… RUST=… scripts/ci/verdict.sh lookup JOB
#       # key=<key>, run=true|false (to $GITHUB_OUTPUT too). run=false when RUST isn't true, or
#       # on a pull request that main's CI already passed on the same key. On a push to main it
#       # writes the key into the job's own annotations, where a later lookup reads it.
#
# Nothing is written to the repository and no ref is trusted. A pull request looks for main's
# first-parent commits (the last DEPTH, default 50) with the same Rust input tree; for each it
# reads main's own push runs of ci.yml from the Actions API: JOB in such a run must carry the key
# annotation (so it ran, on the same runner image) and every attempt's conclusion counts. A pass
# and no failure is a hit; a failure poisons the key while that commit is within DEPTH. Anything
# that can't be read is a miss: the job runs. TOKEN (actions and checks: read) authenticates;
# API, when set, is a command that prints `GET repos/<repo>/<path>` for a path (tests).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
remote=${REMOTE:-origin}
depth=${DEPTH:-50}

usage() {
  echo "usage: verdict.sh tree [REV] | (key|text) JOB [REV] | lookup JOB" >&2
  exit 2
}

git_() { git -c core.quotePath=false "$@"; }

# `git ls-tree -r` of REV's Rust inputs: every path a change to which runs the Rust jobs.
inputs() {
  local rev=$1 paths
  paths=$(git_ ls-tree -r --name-only "$rev" | "$here/changes.sh" --rust-inputs)
  git_ ls-tree -r "$rev" | awk -F'\t' 'NR == FNR { keep[$0] = 1; next } ($2 in keep)' <(printf '%s\n' "$paths") -
}

tree() { inputs "${1:-HEAD}" | sha256sum | cut -d' ' -f1; }

text() {
  local job=$1 rev=${2:-HEAD}
  printf 'rb-ci-verdict v2\njob %s\n' "$job"
  # The runner: a new image (system libraries, tools) is a new key. Unset outside GitHub's runners.
  printf 'runner %s %s %s %s-%s\n' "${RUNNER_ENVIRONMENT:-}" "${RUNNER_OS:-}" "${RUNNER_ARCH:-}" "${ImageOS:-}" "${ImageVersion:-}"
  printf 'tree %s\n' "$(tree "$rev")"
}

key() { text "$@" | sha256sum | cut -d' ' -f1; }

api() {
  if [[ -n "${API:-}" ]]; then
    "$API" "$1"
  else
    [[ -n "${TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]] || return 1
    curl -fsS --retry 2 -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
      "${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/$1"
  fi
}

# The conclusions of JOB, every attempt, in main's push runs of ci.yml at SHA whose job carries
# KEY's annotation: one per line.
main_results() {
  local sha=$1 job=$2 k=$3 runs run jobs id conclusion notes
  runs=$(api "actions/workflows/ci.yml/runs?head_sha=$sha&event=push&branch=main&per_page=100") || return 1
  runs=$(jq -r --arg sha "$sha" '.workflow_runs[] | select(.event == "push" and .head_branch == "main" and .head_sha == $sha) | .id' <<<"$runs") || return 1
  for run in $runs; do
    jobs=$(api "actions/runs/$run/jobs?filter=all&per_page=100") || return 1
    jobs=$(jq -r --arg job "$job" '.jobs[] | select(.name == $job and .status == "completed") | "\(.id) \(.conclusion)"' <<<"$jobs") || return 1
    while read -r id conclusion; do
      [[ -n "$id" ]] || continue
      # A failed read is a miss, never "no annotation": skipping the attempt could drop a failure.
      notes=$(api "check-runs/$id/annotations?per_page=100") || return 1
      jq -e --arg m "$job $k" 'any(.[]; .title == "verdict key" and .message == $m)' >/dev/null <<<"$notes" || continue
      echo "$conclusion"
    done <<<"$jobs"
  done
}

# Whether main's CI passed JOB on key K, with no failure on it, at a commit with HEAD's tree.
passed_on_main() {
  local job=$1 k=$2 t sha results pass=false
  t=$(tree HEAD)
  git_ fetch -q --no-tags --depth="$depth" "$remote" "+refs/heads/main:refs/verdict/main" || return 1
  for sha in $(git_ rev-list --first-parent --max-count="$depth" refs/verdict/main); do
    [[ "$(tree "$sha")" == "$t" ]] || continue
    results=$(main_results "$sha" "$job" "$k") || return 1
    if grep -qx failure <<<"$results"; then
      echo "verdict cache: $job failed on main at $sha with key $k: poisoned" >&2
      return 1
    fi
    if grep -qx success <<<"$results"; then pass=true; fi
  done
  $pass
}

out() {
  echo "$1"
  [[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$1" >>"$GITHUB_OUTPUT"
}

case "${1:-}" in
  tree) [[ $# -le 2 ]] || usage; tree "${2:-HEAD}" ;;
  text) [[ $# -ge 2 && $# -le 3 ]] || usage; text "${@:2}" ;;
  key) [[ $# -ge 2 && $# -le 3 ]] || usage; key "${@:2}" ;;
  lookup)
    [[ $# -eq 2 ]] || usage
    k=$(key "$2")
    out "key=$k"
    if [[ "${RUST:-}" != true ]]; then
      out run=false
    elif [[ "${EVENT:-}" == pull_request ]] && passed_on_main "$2" "$k"; then
      echo "::notice title=verdict cache::$2 passed on main with these exact inputs (key $k): not run again"
      out run=false
    else
      # On main, the annotation is the record a pull request's lookup reads.
      [[ "${EVENT:-}" != push ]] || echo "::notice title=verdict key::$2 $k"
      out run=true
    fi
    ;;
  *) usage ;;
esac
