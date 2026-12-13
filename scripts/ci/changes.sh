#!/usr/bin/env bash
# Which parts of CI a change needs, decided inside each job as its first step (not in a separate
# `changes` job: `needs:` would put a whole job in front of `test`, the critical path). A job that
# skips its steps still reports success, so required checks stay green.
#
#   EVENT=pull_request scripts/ci/changes.sh   # PR checkout (fetch-depth: 2): diffs HEAD^1..HEAD
#   scripts/ci/changes.sh --stdin < paths      # classify a list of paths (tests)
#
# Prints and appends to $GITHUB_OUTPUT:
#   rust=true|false   the Rust jobs' steps
#   tla=true|false    TLC on the TLA+ safety configs (docs/verification.md)
#   loom=true|false   the loom model tests
#   kani=<crates>     the crates whose Kani harnesses to run (space-separated; empty: none)
#   release=true|false  the e2e release-script tests (the slowest e2e tests; `test` skips them when false)
# Anything but a pull request (push to main, merge queue, dispatch, schedule) runs everything.
# The release-script tests run on a PR only when something they read or run changed (`release_tests`).
# Kani is the exception, because installing it takes over a minute. A PR and the merge queue never run
# it. A push to main runs it for the crates its last commit changed; the nightly Properties workflow
# runs every harness, which covers the commits a coalesced run skipped. A dispatch runs every harness,
# so a red one can be bisected, and checked on a branch before it merges.
set -euo pipefail
cd "$(dirname "$0")/../.."

# A path that can't affect the Rust jobs a PR runs (lint, cross, test). Everything else can: when
# unsure, a path is Rust. Tests read README.md, CONTRIBUTING.md, docs/benchmarks.md and every
# Cargo.toml (e2e's license test). crates/rb-classify/src/rules.rs has the same rules.
# Workflows and scripts are the other way round: Rust only when listed, because a Rust job runs them
# or a test reads them. `static` lints every script and runs their tests. rb-classify's tests fail
# when one is missing from the list: `rust_jobs_scripts_are_rust` for what the jobs run, the read
# audit (and the Reads workflow on main) for what the tests read.
# The web UI has its own workflow and web/dist isn't committed. # strip:web
not_rust() {
  case "$1" in
    docs/benchmarks.md | README.md | AGENTS.md | CONTRIBUTING.md) return 1 ;;
    Cargo.toml | */Cargo.toml) return 1 ;;
    docs/* | .claude/* | .github/ISSUE_TEMPLATE/* | changelog.d/*) return 0 ;;
    web/*) return 0 ;; # strip:web
    fuzz/*) return 0 ;; # strip:fuzz
    .bazel* | buildbuddy.yaml | bazel/*) return 0 ;; # strip:bazel
    .github/workflows/ci.yml | .github/workflows/release.yml) return 1 ;;
    .github/workflows/*) return 0 ;;
    scripts/release/* | scripts/leak-check.sh) return 1 ;;
    scripts/ci/changes.sh | scripts/ci/recover.sh | scripts/ci/target-cap.sh) return 1 ;;
    scripts/ci/tools.sh | scripts/ci/flaky.sh | scripts/cross-clippy.sh) return 1 ;;
    scripts/stub-cc.sh | scripts/verify.sh | scripts/ci/workspace-cache.sh) return 1 ;;
    # What a VM of the pool installs before a Rust job.
    scripts/ci/vm-tools.sh | scripts/cloud-env-setup.sh) return 1 ;;
    scripts/low-disk.sh | scripts/ci/actionlint.sh | scripts/ci/stale-base.py) return 1 ;;
    scripts/* | ci/vm/* | ci/Dockerfile | .githooks/* | Makefile) return 0 ;;
    repo-rules.toml | bacon.toml) return 0 ;;
    .github/dependabot.yml | .github/CODEOWNERS) return 0 ;;
    .github/labels.tsv | .github/home-repository) return 0 ;;
    _typos.toml | .shellcheckrc | .editorconfig) return 0 ;;
    .github/*.md | LICENSE* | *.md) [[ "$1" != */* || "$1" == .github/* ]] ;;
    *) return 1 ;;
  esac
}

# The formal checks run only when their own files change (docs/verification.md): a spec or its
# configs for TLC, a file with `cfg(loom)` tests (dependency-free by rule) for loom, any source of
# a crate with `cfg(kani)` harnesses for that crate's Kani. Their runner and the CI wiring rerun
# the cheap two; dependency bumps rerun loom.
# Every crate with Kani harnesses: what a change to the tool or its runner must re-check.
kani_crates() {
  local dir
  for dir in crates/*/src apps/*/src; do
    if grep -rqsE 'cfg\(.*\bkani\b' "$dir"; then dir=${dir%/src}; echo "kani:${dir##*/}"; fi
  done
}

formal() {
  case "$1" in
    scripts/verify.sh | .github/workflows/ci.yml | ci/tools.txt) echo tla loom; kani_crates ;;
    docs/verification/* | ci/tools.sha256) echo tla ;;
    Cargo.toml | Cargo.lock) echo loom ;;
  esac
  if [[ "$1" == *.rs ]] && grep -qsE 'cfg\(.*\bloom\b' "$1"; then echo loom; fi
  # The loom dev-dependency, not the workspace-wide `check-cfg` line a crate may repeat.
  if [[ "$1" == */Cargo.toml ]] && grep -qsE "^\[target\.'cfg\(loom\)'\.dev-dependencies\]" "$1"; then echo loom; fi
  if [[ "$1" =~ ^(crates|apps)/([^/]+)/src/ ]] && grep -rqsE 'cfg\(.*\bkani\b' "${1%%/src/*}/src"; then
    echo "kani:${BASH_REMATCH[2]}"
  fi
  return 0
}

# A path the e2e release-script tests (publish, set-version, changelog, release, preflight) read or
# run: the scripts, the manifests they copy, the tests and their support, and the CI wiring that
# skips them. They build no workspace code (the release scripts run on a throwaway workspace with a
# stand-in cargo), so a change to the crates alone doesn't rerun them on a pull request.
release_tests() {
  case "$1" in
    scripts/release/* | .github/workflows/release.yml) return 0 ;;
    Cargo.toml | */Cargo.toml | Cargo.lock | rust-toolchain.toml) return 0 ;;
    apps/rb/tests/* | crates/rb-testkit/* | .config/nextest.toml) return 0 ;;
    .github/workflows/ci.yml | scripts/ci/changes.sh) return 0 ;;
    scripts/leak-check.sh | scripts/ci/recover.sh | ci/tools.txt) return 0 ;;
    *) return 1 ;;
  esac
}

classify() {
  local rust=false tla=false loom=false kani="" release=false path f
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    if ! not_rust "$path"; then rust=true; fi
    if release_tests "$path"; then release=true; fi
    for f in $(formal "$path"); do
      case "$f" in
        tla) tla=true ;;
        loom) loom=true ;;
        kani:*) [[ " $kani " == *" ${f#kani:} "* ]] || kani="${kani:+$kani }${f#kani:}" ;;
      esac
    done
  done
  printf 'rust=%s\ntla=%s\nloom=%s\nkani=%s\nrelease=%s\n' "$rust" "$tla" "$loom" "$kani" "$release"
}

if [[ "${1:-}" == --stdin ]]; then
  classify
  exit
fi

# --no-renames: a rename is listed at its old path too. Without it, code moved to docs/ looks like a
# change to docs/ alone, and the Rust jobs skip.
changed() { git -c core.quotePath=false diff --name-only --no-renames HEAD^1 HEAD; }

if [[ "${EVENT:-}" == pull_request ]]; then
  # A PR checkout is the merge commit; its first parent is the base branch tip.
  out=$(changed | classify | sed 's/^kani=.*/kani=/')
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
