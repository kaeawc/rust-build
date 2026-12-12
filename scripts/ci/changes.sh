#!/usr/bin/env bash
# Which parts of CI a change needs, decided inside each job as its first step (not in a separate
# `changes` job: `needs:` would put a whole job in front of `test`, the critical path). A job that
# skips its steps still reports success, so required checks stay green.
#
#   EVENT=pull_request scripts/ci/changes.sh   # PR checkout (fetch-depth: 2): diffs HEAD^1..HEAD
#   scripts/ci/changes.sh --stdin < paths      # classify a list of paths (tests)
#
# Prints and appends to $GITHUB_OUTPUT: rust=true|false. Anything but a pull request (push to
# main, merge queue, dispatch, schedule) runs everything.
set -euo pipefail

# A path that can't affect the Rust jobs (lint, test, coverage, build). Everything else can: when
# unsure, a path is Rust. Tests read README.md and docs/benchmarks.md.
# The web UI has its own workflow and web/dist isn't committed. # strip:web
not_rust() {
  case "$1" in
    docs/benchmarks.md | README.md | AGENTS.md) return 1 ;;
    docs/* | .claude/* | .github/ISSUE_TEMPLATE/* | changelog.d/*) return 0 ;;
    web/* | .github/workflows/web.yml) return 0 ;; # strip:web
    .github/workflows/desktop.yml) return 0 ;; # strip:desktop
    .github/workflows/miri.yml) return 0 ;; # strip:boundary-example
    .github/workflows/strip.yml) return 0 ;;
    .github/workflows/ci-tick.yml | .github/workflows/app-broker.yml | .github/workflows/audit.yml) return 0 ;;
    .github/workflows/interaction-limits.yml | .github/dependabot.yml | .github/CODEOWNERS) return 0 ;;
    .github/workflows/changelog.yml | .github/workflows/hosts.yml) return 0 ;;
    fuzz/* | .github/workflows/fuzz.yml) return 0 ;; # strip:fuzz
    scripts/template/* | .github/workflows/template.yml) return 0 ;;
    scripts/repo/*) return 0 ;;
    .github/labels.tsv | .github/home-repository) return 0 ;;
    _typos.toml | .shellcheckrc | .editorconfig) return 0 ;;
    .github/*.md | LICENSE* | *.md) [[ "$1" != */* || "$1" == .github/* ]] ;;
    *) return 1 ;;
  esac
}

classify() {
  local rust=false path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    if ! not_rust "$path"; then rust=true; fi
  done
  echo "rust=$rust"
}

if [[ "${1:-}" == --stdin ]]; then
  classify
  exit
fi

if [[ "${EVENT:-}" == pull_request ]]; then
  # A PR checkout is the merge commit; its first parent is the base branch tip.
  out=$(git diff --name-only HEAD^1 HEAD | classify)
else
  out=rust=true
fi
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
