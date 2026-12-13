#!/usr/bin/env bash
# Checks repo-rules.toml with the pinned repo-rules binary (scripts/ci/pinned-binary.sh). Compiles
# nothing.
#
#   scripts/ci/repo-rules.sh [base]     base: the commit a ratchet compares with (default: HEAD^1)
#
# The default suits CI (fetch-depth: 2): a pull request's merge commit against main, or a push
# against the commit before it. Locally, pass `origin/main`.
#
# A download that fails after its retries is a warning and exit 0: GitHub being slow must not block
# every merge while the checks these rules will replace still run. Once those are deleted, make it
# an error. A wrong SHA-256, a broken rule and a rule that can't be checked always fail.
set -euo pipefail
cd "$(dirname "$0")/../.."

bin=$(scripts/ci/pinned-binary.sh kaeawc/repo-rules) || {
  rc=$?
  [[ $rc == 3 ]] || exit "$rc"
  echo "::warning title=repo-rules didn't run::could not download it; its rules were not checked"
  exit 0
}

base=${1:-HEAD^1}
# A repository's first commit has nothing before it: compare it with itself. A shallow clone still
# lists the parent it didn't fetch, so there `HEAD^1` stays and fails.
head=$(git cat-file -p HEAD)
if [[ $# -eq 0 && "${head%%$'\n\n'*}" != *$'\nparent '* ]]; then base=HEAD; fi
"$bin" check --base "$base"
