#!/usr/bin/env bash
# Table test for changes.sh: each row is the expected output, then the changed paths.
set -euo pipefail
here=$(dirname "$0")
fail=0
check() {
  local want=$1
  shift
  local got
  got=$(printf '%s\n' "$@" | "$here/changes.sh" --stdin)
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $* -> $got, want $want" >&2
    fail=1
  fi
}
check rust=false docs/ci.md
check rust=false CONTRIBUTING.md CHANGELOG.md LICENSE-MIT
check rust=false web/src/main.tsx .github/workflows/web.yml # strip:web
check rust=false .github/ISSUE_TEMPLATE/bug.yml .github/pull_request_template.md
check rust=false fuzz/fuzz_targets/token_verify.rs fuzz/Cargo.toml .github/workflows/fuzz.yml # strip:fuzz
check rust=false .github/workflows/hosts.yml .github/workflows/strip.yml changelog.d/x.fixed.md
check rust=false _typos.toml .shellcheckrc
check rust=false scripts/template/init.py scripts/template/check.sh .github/workflows/template.yml
check rust=false scripts/repo/labels.sh .github/labels.tsv .github/home-repository
check rust=true ci/tools.txt
check rust=true docs/benchmarks.md
check rust=true README.md
check rust=true AGENTS.md
check rust=true crates/rb-core/README.md
check rust=true Cargo.lock
check rust=true rust-toolchain.toml
check rust=true .cargo/config.toml
check rust=true .github/workflows/ci.yml
check rust=true scripts/ci/changes.sh
check rust=true desktop/src/main.rs # strip:desktop
check rust=true docs/ci.md crates/rb-core/src/lib.rs
check rust=false
[[ $fail == 0 ]] && echo "changes.sh: ok"
exit $fail
