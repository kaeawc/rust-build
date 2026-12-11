#!/usr/bin/env bash
# Tests for scripts/check.sh: which steps a change plans, the timing lines, and the runner's
# stop-at-first-failure and rerun output. No cargo, no network: steps are stubbed.
# Run: bash scripts/check_test.sh (CI runs it in the fmt job).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/check.sh
source "$here/check.sh"

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# plan MODE paths... -> the planned steps on one line.
plan() {
  local mode="$1"
  shift
  printf '%s\n' "$@" | plan_steps "$mode" | tr '\n' ' ' | sed 's/ $//'
}

expect_plan() {
  local want="$1" got
  shift
  got="$(plan "$@")"
  [[ "$got" == "$want" ]] || fail "plan $*: want [$want], got [$got]"
}

# Docs-only and CI-only changes run nothing.
expect_plan "" normal README.md docs/guide.md
expect_plan "" normal .github/workflows/release.yml
expect_plan "" normal ""

# A Rust change outside the DTO crates: fmt, both clippy passes, tests; no deny, types, web.
expect_plan "fmt fmt-desktop unsafe clippy clippy-all-features test" normal crates/rb-tls/src/lib.rs
expect_plan "fmt fmt-desktop unsafe clippy clippy-all-features test" normal apps/rb/src/cmd/serve.rs

# The ts-rs DTO crates also check web/src/api/gen for drift.
expect_plan "fmt fmt-desktop unsafe clippy clippy-all-features types test" normal crates/rb-server/src/api.rs

# Dependency changes add the dependency policy.
expect_plan "fmt fmt-desktop unsafe deny clippy clippy-all-features types test" normal Cargo.lock
expect_plan "fmt fmt-desktop unsafe deny clippy clippy-all-features test" normal crates/rb-tls/Cargo.toml
# A DTO crate's manifest plans both deny and the ts-rs drift check.
expect_plan "fmt fmt-desktop unsafe deny clippy clippy-all-features types test" normal crates/rb-server/Cargo.toml
expect_plan "fmt fmt-desktop unsafe deny clippy clippy-all-features types test" normal crates/rb-core/Cargo.toml
expect_plan "fmt fmt-desktop unsafe deny clippy clippy-all-features types test" normal crates/rb-tokens/Cargo.toml
expect_plan "deny" normal deny.toml

# Web and desktop only run their own steps.
expect_plan "web" normal web/src/routes/index.tsx
expect_plan "fmt-desktop unsafe desktop-clippy desktop-test" normal desktop/src/view.rs

# The unsafe-boundary list (AGENTS.md) and its checker plan only the unsafe check.
expect_plan "unsafe" normal AGENTS.md
expect_plan "unsafe" normal scripts/check-unsafe.sh

# The gate tests itself when it changes.
expect_plan "script-tests" normal scripts/check.sh
expect_plan "script-tests" normal .githooks/pre-push

# --quick: fmt, host clippy, tests, and still only when Rust changed.
expect_plan "fmt fmt-desktop clippy test" quick crates/rb-server/src/api.rs Cargo.lock web/x.ts
expect_plan "" quick README.md

# --all, or no merge-base ("*"): everything, whatever changed.
all_steps="fmt fmt-desktop script-tests unsafe deny clippy clippy-all-features types test web desktop-clippy desktop-test"
expect_plan "$all_steps" all README.md
expect_plan "$all_steps" normal "*"
expect_plan "fmt fmt-desktop clippy test" quick "*"

# Every planned step has a command.
for step in $ALL_STEPS; do
  step_cmd "$step" >/dev/null || fail "no command for $step"
done

# Timing formatting.
[[ "$(fmt_ms 0)" == "0.0s" ]] || fail "fmt_ms 0: $(fmt_ms 0)"
[[ "$(fmt_ms 1234)" == "1.2s" ]] || fail "fmt_ms 1234: $(fmt_ms 1234)"
[[ "$(fmt_ms 59999)" == "59.9s" ]] || fail "fmt_ms 59999: $(fmt_ms 59999)"
[[ "$(fmt_ms 125000)" == "2m05s" ]] || fail "fmt_ms 125000: $(fmt_ms 125000)"
[[ "$(timing_line clippy ok 12300)" == "check: clippy ok 12.3s" ]] || fail "timing_line: $(timing_line clippy ok 12300)"
got="$(printf '400 fmt\n41200 test\n12000 clippy\n100 deny\n' | slowest_summary)"
[[ "$got" == "check: slowest: test 41.2s, clippy 12.0s, fmt 0.4s" ]] || fail "slowest_summary: $got"
[[ -z "$(printf '' | slowest_summary)" ]] || fail "slowest_summary of nothing printed a line"

# The runner, with stubbed steps: start lines before each step, stop at the first failure,
# print the failing step's output and its rerun command.
step_cmd() {
  case "$1" in
    one) echo "echo hidden-on-success" ;;
    two) echo "echo boom-output; exit 3" ;;
    three) echo "echo should-not-run" ;;
  esac
}
step_missing() { return 0; }
rc=0
out="$(run_plan "one two three")" || rc=$?
[[ "$rc" == 3 ]] || fail "run_plan exit: want 3, got $rc"
grep -q '^check: one \.\.\. start$' <<<"$out" || fail "no start line for one: $out"
grep -q '^check: one ok [0-9.]*s$' <<<"$out" || fail "no ok line for one: $out"
grep -q 'hidden-on-success' <<<"$out" && fail "a passing step's output was printed: $out"
grep -q '^boom-output$' <<<"$out" || fail "failing output not printed: $out"
grep -q '^check: two FAILED [0-9.]*s$' <<<"$out" || fail "no FAILED line: $out"
grep -q '^rerun: echo boom-output; exit 3$' <<<"$out" || fail "no rerun line: $out"
grep -q 'three' <<<"$out" && fail "ran a step after the failure: $out"
grep -q '^check: slowest: ' <<<"$out" || fail "no slowest summary: $out"

# A missing tool skips its step instead of failing the gate.
step_missing() { [[ "$1" == one ]] && echo "tool not installed"; return 0; }
out="$(run_plan "one")" || fail "a skipped step failed the gate"
grep -q '^check: one skipped (tool not installed)$' <<<"$out" || fail "no skip line: $out"

# End to end: a docs-only change exits at once with nothing run.
out="$(CHECK_CHANGED=$'README.md\ndocs/x.md' bash "$here/check.sh")" || fail "docs-only run failed"
[[ "$out" == "check: nothing to check (no file this gate covers changed)" ]] || fail "docs-only output: $out"
out="$(CHECK_CHANGED=crates/rb-core/src/lib.rs bash "$here/check.sh" --quick --plan | tr '\n' ' ')"
[[ "$out" == "fmt fmt-desktop clippy test " ]] || fail "--quick --plan: $out"
rc=0
bash "$here/check.sh" --quick --all >/dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || fail "--quick --all: want exit 2, got $rc"

if ((failures > 0)); then
  echo "check_test: $failures failure(s)" >&2
  exit 1
fi
echo "check_test: ok"
