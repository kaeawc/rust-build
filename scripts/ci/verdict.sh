#!/usr/bin/env bash
# Verdict cache (#105): a pull request job whose inputs match a pass main recorded reports green
# without running. docs/ci.md, "Verdict cache", has the model; crates/rb-classify/src/verdict.rs
# has the rules as a model test, and a test that drives this script through them.
#
#   scripts/ci/verdict.sh key JOB [REV]        # the key of JOB's inputs at REV (default HEAD)
#   scripts/ci/verdict.sh text JOB [REV]       # what the key hashes
#   EVENT=… RUST=… scripts/ci/verdict.sh lookup JOB
#       # key=<key>, run=true|false (to $GITHUB_OUTPUT too): run=false when RUST isn't true, or
#       # on a pull request whose key has a pass and no poison. Anything else runs: only a pull
#       # request reads the cache, so every run on main executes.
#   EVENT=… REF=… SHA=… RUN=… scripts/ci/verdict.sh record KEY RESULT
#       # RESULT is the job's result (success, failure, cancelled, skipped). Records only from a
#       # push to main (the trusted writer) and only a run that executed (RUN=true): a success
#       # creates the pass ref, a failure on a key with a pass creates the poison ref.
#   scripts/ci/verdict.sh clear KEY             # deletes both refs, after a look at the flake
#
# Store: refs/ci/verdicts/pass/<key> and refs/ci/verdicts/poison/<key> on REMOTE (default
# origin), each pointing at the commit whose run wrote it. TOKEN, when set, authenticates pushes.
# A key is SHA-256 over JOB, the runner image and `git ls-tree -r` of every path a change to which
# runs the Rust jobs (changes.sh --rust-inputs): the input set rb-classify's audit keeps sound.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
remote=${REMOTE:-origin}
PASS=refs/ci/verdicts/pass
POISON=refs/ci/verdicts/poison

usage() {
  echo "usage: verdict.sh (key|text) JOB [REV] | lookup JOB | record KEY RESULT | clear KEY" >&2
  exit 2
}

git_() { git -c core.quotePath=false "$@"; }

# git with TOKEN as the credential, when there is one (actions/checkout's header; never printed).
git_auth() {
  if [[ -n "${TOKEN:-}" ]]; then
    local basic
    basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
    git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $basic" "$@"
  else
    git "$@"
  fi
}

text() {
  local job=$1 rev=${2:-HEAD} inputs
  inputs=$(git_ ls-tree -r --name-only "$rev" | "$here/changes.sh" --rust-inputs)
  printf 'rb-ci-verdict v1\njob %s\n' "$job"
  # The runner: a new image (toolchain, tools, kernel) is a new key. Unset outside GitHub's runners.
  printf 'runner %s %s %s %s-%s\n' "${RUNNER_ENVIRONMENT:-}" "${RUNNER_OS:-}" "${RUNNER_ARCH:-}" "${ImageOS:-}" "${ImageVersion:-}"
  git_ ls-tree -r "$rev" | awk -F'\t' 'NR == FNR { keep[$0] = 1; next } ($2 in keep)' <(printf '%s\n' "$inputs") -
}

key() { text "$@" | sha256sum | cut -d' ' -f1; }

# The refs for KEY on the remote, one name per line; fails when the remote can't be reached.
refs() { git_auth ls-remote "$remote" "$PASS/$1" "$POISON/$1" | cut -f2; }

valid_key() { [[ "$1" =~ ^[0-9a-f]{64}$ ]] || { echo "verdict.sh: not a key: $1" >&2; exit 2; }; }

out() {
  echo "$1"
  [[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$1" >>"$GITHUB_OUTPUT"
}

case "${1:-}" in
  text) [[ $# -ge 2 && $# -le 3 ]] || usage; text "${@:2}" ;;
  key) [[ $# -ge 2 && $# -le 3 ]] || usage; key "${@:2}" ;;
  lookup)
    [[ $# -eq 2 ]] || usage
    k=$(key "$2")
    out "key=$k"
    if [[ "${RUST:-}" != true ]]; then
      out run=false
    elif [[ "${EVENT:-}" != pull_request ]]; then
      out run=true
    else
      # An unreachable store is a miss: the job runs.
      have=$(refs "$k") || { echo "::warning title=verdict cache::could not read $remote: running"; have=; }
      if grep -qxF "$PASS/$k" <<<"$have" && ! grep -qxF "$POISON/$k" <<<"$have"; then
        echo "::notice title=verdict cache::$2 passed on main with these exact inputs (key $k): not run again"
        out run=false
      else
        out run=true
      fi
    fi
    ;;
  record)
    [[ $# -eq 3 ]] || usage
    k=$2 result=$3
    valid_key "$k"
    if [[ "${EVENT:-}" != push || "${REF:-}" != refs/heads/main ]]; then
      echo "not recorded: only a push to main writes verdicts"
      exit 0
    fi
    if [[ "${RUN:-}" != true ]]; then
      echo "not recorded: the job's steps did not run"
      exit 0
    fi
    [[ -n "${SHA:-}" ]] || { echo "verdict.sh: SHA is unset" >&2; exit 2; }
    have=$(refs "$k")
    new=
    case "$result" in
      success) grep -qxF "$PASS/$k" <<<"$have" || new="$PASS/$k" ;;
      failure) if grep -qxF "$PASS/$k" <<<"$have" && ! grep -qxF "$POISON/$k" <<<"$have"; then new="$POISON/$k"; fi ;;
    esac
    if [[ -z "$new" ]]; then
      echo "nothing to record for $result on $k"
      exit 0
    fi
    git_auth push -q "$remote" "$SHA:$new"
    echo "recorded $new"
    ;;
  clear)
    [[ $# -eq 2 ]] || usage
    valid_key "$2"
    have=$(refs "$2")
    for r in $have; do git_auth push -q "$remote" ":$r"; done
    echo "cleared ${have:-nothing}" | paste -sd' ' -
    ;;
  *) usage ;;
esac
