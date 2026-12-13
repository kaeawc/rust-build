#!/usr/bin/env bash
# Table test for changes.sh: each row is one expected output line (key=value), then the changed
# paths. The formal-check rows read the checkout: rb-core's quota.rs has loom tests.
# rb-tunnel has Kani harnesses. strip:tunnel
set -euo pipefail
here=$(dirname "$0")
fail=0
check() {
  local want=$1
  shift
  local got
  got=$(printf '%s\n' "$@" | "$here/changes.sh" --stdin | grep "^${want%%=*}=" || true)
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
check rust=false .bazelrc bazel/crate.bzl buildbuddy.yaml docs/bazel.md # strip:bazel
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
check tla=true docs/verification/JobLease.cfg
check tla=true scripts/verify.sh
check tla=false docs/ci.md crates/rb-jobs/src/mem.rs
check loom=true crates/rb-core/src/quota.rs
check loom=true Cargo.lock
check loom=false crates/rb-core/src/retry.rs docs/verification/JobLease.tla
check kani=rb-tunnel crates/rb-tunnel/src/target.rs crates/rb-tunnel/src/allow.rs crates/rb-core/src/quota.rs # strip:tunnel
check kani= crates/rb-core/src/retry.rs crates/rb-tunnel/Cargo.toml docs/verification/JobLease.tla # strip:tunnel
check kani=rb-tunnel ci/tools.txt # strip:tunnel
check kani=rb-tunnel scripts/verify.sh # strip:tunnel
check loom=false crates/rb-boundary-example/Cargo.toml # strip:boundary-example
check loom=true crates/rb-core/Cargo.toml
check kani=
[[ $fail == 0 ]] && echo "changes.sh: ok"
exit $fail
