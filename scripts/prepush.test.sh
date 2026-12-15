#!/usr/bin/env bash
# Tests for scripts/prepush.sh: which steps a change plans, the timing lines, and the runner's
# stop-at-first-failure and rerun output. No cargo, no network: steps are stubbed.
# Run: bash scripts/prepush.test.sh (scripts/lint.sh runs it, so CI's `static` job does).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/prepush.sh
source "$here/prepush.sh"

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

# Prose plans nothing, or the tests when a test reads the file.
expect_plan "" normal ""
# repo-rules reads any file, so a change to prose still plans it.
expect_plan "repo-rules" normal docs/logo.svg
expect_plan "repo-rules" normal docs/guide.md changelog.d/x.fixed.md
expect_plan "repo-rules test" normal README.md
expect_plan "repo-rules test" normal docs/benchmarks.md
expect_plan "repo-rules test" normal .github/workflows/release.yml
expect_plan "repo-rules test" normal CONTRIBUTING.md
expect_plan "repo-rules" normal .github/workflows/web.yml # strip:web

# A Rust change outside the DTO crates: fmt, both clippy passes, tests; no deny, types, web.
expect_plan "fmt unsafe repo-rules shear clippy clippy-all-features doc test" normal crates/rb-tls/src/lib.rs
expect_plan "fmt unsafe repo-rules shear clippy clippy-all-features doc test" normal apps/rb/src/cmd/serve.rs

# The ts-rs DTO crates also check web/src/api/gen for drift. # strip:web
expect_plan "fmt unsafe repo-rules shear clippy clippy-all-features doc types test" normal crates/rb-server/src/api.rs # strip:web

# Dependency changes add the dependency policy.
expect_plan "fmt unsafe repo-rules lock-rules deny shear clippy clippy-all-features doc types test" normal Cargo.lock # strip:web
expect_plan "fmt unsafe repo-rules lock-rules deny shear clippy clippy-all-features doc test" normal crates/rb-tls/Cargo.toml
# A DTO crate's manifest plans both deny and the ts-rs drift check. # strip:web
expect_plan "fmt unsafe repo-rules lock-rules deny shear clippy clippy-all-features doc types test" normal crates/rb-server/Cargo.toml # strip:web
expect_plan "fmt unsafe repo-rules lock-rules deny shear clippy clippy-all-features doc types test" normal crates/rb-core/Cargo.toml # strip:web
expect_plan "fmt unsafe repo-rules lock-rules deny shear clippy clippy-all-features doc types test" normal crates/rb-tokens/Cargo.toml # strip:web
expect_plan "repo-rules lock-rules deny shear test" normal deny.toml

# Web and desktop only run their own steps.
expect_plan "repo-rules web" normal web/src/routes/index.tsx # strip:web
expect_plan "fmt-desktop unsafe repo-rules test desktop-clippy desktop-test" normal desktop/src/view.rs # strip:desktop

# The unsafe-boundary list (repo-rules.toml) and its checker plan the unsafe check. No test reads
# either, so the tests don't run.
expect_plan "unsafe repo-rules" normal repo-rules.toml
expect_plan "unsafe repo-rules" normal scripts/check-unsafe.sh

# Without a prebuilt repo-rules for the machine, the unsafe step says so and is skipped.
intel=$(mktemp -d)
printf '#!/bin/sh\nif [ "$1" = -m ]; then echo x86_64; else echo Darwin; fi\n' >"$intel/uname"
chmod +x "$intel/uname"
out="$(PATH="$intel:$PATH" step_missing unsafe)"
rm -rf "$intel"
[[ "$out" == *"no prebuilt binary"* || "$out" == *"needs python"* ]] || fail "unsafe isn't skipped on an Intel Mac: $out"

# When changes.sh can't answer (ci/paths.txt missing or broken), the plan is everything, never
# nothing.
broken=$(mktemp -d)
mkdir "$broken/ci"
printf '#!/bin/sh\necho "changes.sh: no ci/paths.txt" >&2\nexit 1\n' >"$broken/ci/changes.sh"
chmod +x "$broken/ci/changes.sh"
got="$(PREPUSH_DIR="$broken" plan normal crates/rb-core/src/lib.rs 2>/dev/null)"
rm -rf "$broken"
[[ "$got" == "$(echo "$ALL_STEPS" | tr '\n' ' ' | sed 's/ $//')" ]] || fail "a failing changes.sh plans [$got], not every step"

# The gate tests itself when it changes.
expect_plan "script-tests repo-rules" normal scripts/prepush.sh
expect_plan "script-tests repo-rules" normal .githooks/pre-push

# --quick: fmt, `one-unit affected` in front of host clippy and tests, and still only what the
# change affects.
expect_plan "fmt affected clippy test" quick crates/rb-tls/src/lib.rs Cargo.lock
expect_plan "" quick docs/guide.md
expect_plan "affected test" quick README.md

# --all, or no merge-base ("*"): everything, whatever changed.
expect_plan "$ALL_STEPS" all README.md
expect_plan "$ALL_STEPS" normal "*"
# Without a merge-base one-unit can't tell either: clippy and the tests run.
expect_plan "${QUICK_STEPS/affected /}" quick "*"

# `one-unit affected` is told to ignore the changed files that no Rust check needs (ci/paths.txt),
# and only those: a file a test reads is in its crate's `reads`, and a Rust file is never ignored.
got="$(PREPUSH_BASE=main PREPUSH_CHANGED=$'README.md\ndocs/a guide.md\nscripts/lint.sh\ncrates/rb-core/src/lib.rs\nscripts/ci/changes.sh\nchangelog.d/x.fixed.md' affected_cmd)"
want="cargo metadata --locked --format-version 1 >/dev/null && \"\$(scripts/ci/pinned-binary.sh tinkworks/one-unit)\" affected main --ignore docs/a\\ guide.md --ignore scripts/lint.sh --ignore changelog.d/x.fixed.md"
[[ "$got" == "$want" ]] || fail "affected_cmd: want [$want], got [$got]"
# Without a prebuilt one-unit for the machine, the step says so and is skipped.
intel=$(mktemp -d)
printf '#!/bin/sh\nif [ "$1" = -m ]; then echo x86_64; else echo Darwin; fi\n' >"$intel/uname"
chmod +x "$intel/uname"
out="$(PATH="$intel:$PATH" step_missing affected)"
rm -rf "$intel"
[[ "$out" == "one-unit not available: "* ]] || fail "affected isn't skipped without a binary: $out"

# Every planned step has a command.
for step in $ALL_STEPS; do
  PREPUSH_CHANGED="" step_cmd "$step" >/dev/null || fail "no command for $step"
done

# The tests leave out the e2e release-script tests with CI's own filter (changes.sh
# --skip-release-tests, never a copy) when no input of theirs changed; with --all, without a
# merge-base or when changes.sh can't answer, they run.
skip="$("$here/ci/changes.sh" --skip-release-tests)"
[[ "$skip" == "not (binary(e2e) & "* ]] || fail "changes.sh --skip-release-tests: $skip"
want_filter=" -E $(printf %q "$skip")"
filter_of() { # MODE paths... -> release_filter's output
  local mode="$1"
  shift
  MODE="$mode" PREPUSH_CHANGED="$(printf '%s\n' "$@")" release_filter
}
for mode in normal quick; do
  [[ "$(filter_of "$mode" apps/rb/src/main.rs)" == "$want_filter" ]] || fail "$mode, rb only: release tests not left out"
  [[ "$(filter_of "$mode" crates/rb-core/src/lib.rs README.md docs/ci.md)" == "$want_filter" ]] || fail "$mode, crates and prose: release tests not left out"
done
[[ -z "$(ATTEST=1 filter_of normal apps/rb/src/main.rs)" ]] || fail "--attest left the release tests out"
for input in scripts/release/publish.sh apps/rb/tests/e2e.rs Cargo.lock ci/paths.txt scripts/ci/changes.sh .github/workflows/ci.yml; do
  [[ -z "$(filter_of normal apps/rb/src/main.rs "$input")" ]] || fail "$input changed, release tests still left out"
done
[[ -z "$(filter_of all apps/rb/src/main.rs)" ]] || fail "--all left out the release tests"
[[ -z "$(filter_of normal "*")" ]] || fail "no merge-base, release tests still left out"
broken=$(mktemp -d)
mkdir "$broken/ci"
printf '#!/bin/sh\nexit 1\n' >"$broken/ci/changes.sh"
chmod +x "$broken/ci/changes.sh"
got="$(PREPUSH_DIR="$broken" filter_of normal apps/rb/src/main.rs)"
rm -rf "$broken"
[[ -z "$got" ]] || fail "a failing changes.sh still left out the release tests: $got"
if command -v cargo-nextest >/dev/null 2>&1; then
  got="$(MODE=normal PREPUSH_CHANGED=apps/rb/src/main.rs step_cmd test)"
  [[ "$got" == *"$want_filter" ]] || fail "the test step doesn't take the filter: $got"
  got="$(MODE=normal PREPUSH_CHANGED=scripts/release/publish.sh step_cmd test)"
  [[ "$got" != *" -E "* ]] || fail "the test step left out the release tests for a release change: $got"
fi
grep -qF 'test(/^(' "$here/prepush.sh" && fail "prepush.sh spells out a release-test filter: take it from changes.sh"
# `one-unit affected` takes the same filter, as `--filterset`, and runs its nextest under the test
# step's profile; when the release tests run, it gets neither.
affected_of() { # MODE paths... -> affected_cmd's output
  local mode="$1"
  shift
  MODE="$mode" PREPUSH_BASE=main PREPUSH_CHANGED="$(printf '%s\n' "$@")" affected_cmd
}
want="cargo metadata --locked --format-version 1 >/dev/null && NEXTEST_PROFILE=ci \"\$(scripts/ci/pinned-binary.sh tinkworks/one-unit)\" affected main --ignore docs/ci.md --filterset $(printf %q "$skip")"
got="$(affected_of quick apps/rb/src/main.rs docs/ci.md)"
[[ "$got" == "$want" ]] || fail "affected, rb only: want [$want], got [$got]"
for input in scripts/release/publish.sh apps/rb/tests/e2e.rs Cargo.lock; do
  got="$(affected_of quick apps/rb/src/main.rs "$input")"
  [[ "$got" != *"--filterset"* && "$got" != *NEXTEST_PROFILE* ]] || fail "$input changed, affected still filters: $got"
done
got="$(ATTEST=1 affected_of quick apps/rb/src/main.rs)"
[[ "$got" != *"--filterset"* ]] || fail "--attest: affected left the release tests out: $got"
got="$(affected_of quick "*")"
[[ "$got" != *"--filterset"* ]] || fail "no merge-base: affected left the release tests out: $got"
# The filter is one shell word to the command: what bash -c hands one-unit is the expression itself.
args="$(bash -c "set -- ${want#*affected main }; printf '%s\n' \"\$@\"")"
[[ "$args" == "--ignore"$'\n'"docs/ci.md"$'\n'"--filterset"$'\n'"$skip" ]] || fail "affected's --filterset isn't quoted: $args"

# The steps and the `static` job's checks name the same things. The names come from the workflow's
# `checks=(NAME ...)`, `checks+=(NAME ...)` and `for check in NAMES; do` lines in that job; a check
# only CI runs is listed in CI_ONLY_STATIC (prepush.sh) with its reason. PREPUSH_TEST_WORKFLOW
# points the test at another copy of the workflow.
workflow="${PREPUSH_TEST_WORKFLOW:-$here/../.github/workflows/ci.yml}"
ci_names="$(awk '/^  static:/ { in_job = 1; next } in_job && /^  [a-z]/ { exit } in_job { print }' "$workflow" |
  sed -n -e "s/^.*checks+\{0,1\}=(\([a-z][a-z0-9-]*\) .*/\1/p" -e 's/^ *for check in \(.*\); do.*/\1/p' | tr ' ' '\n' | sort -u)"
[[ -n "$ci_names" ]] || fail "found no check in the static job of $workflow"
own_names="$( { for step in $ALL_STEPS; do static_checks "$step"; done; echo "$CI_ONLY_STATIC"; } | tr ' ' '\n' | grep -v -e '^-$' -e '^$' | sort -u)"
only_ci="$(comm -23 <(echo "$ci_names") <(echo "$own_names") | tr '\n' ' ')"
only_us="$(comm -13 <(echo "$ci_names") <(echo "$own_names") | tr '\n' ' ')"
[[ -z "$only_ci" ]] || fail "the static job runs [${only_ci% }], which prepush.sh doesn't: add a step (ALL_STEPS, static_checks) or list it in CI_ONLY_STATIC with a reason"
[[ -z "$only_us" ]] || fail "prepush.sh runs [${only_us% }] as part of static, which the job doesn't: fix static_checks or CI_ONLY_STATIC"

# Timing formatting.
[[ "$(fmt_ms 0)" == "0.0s" ]] || fail "fmt_ms 0: $(fmt_ms 0)"
[[ "$(fmt_ms 1234)" == "1.2s" ]] || fail "fmt_ms 1234: $(fmt_ms 1234)"
[[ "$(fmt_ms 59999)" == "59.9s" ]] || fail "fmt_ms 59999: $(fmt_ms 59999)"
[[ "$(fmt_ms 125000)" == "2m05s" ]] || fail "fmt_ms 125000: $(fmt_ms 125000)"
[[ "$(timing_line clippy ok 12300)" == "prepush: clippy ok 12.3s" ]] || fail "timing_line: $(timing_line clippy ok 12300)"
got="$(printf '400 fmt\n41200 test\n12000 clippy\n100 deny\n' | slowest_summary)"
[[ "$got" == "prepush: slowest: test 41.2s, clippy 12.0s, fmt 0.4s" ]] || fail "slowest_summary: $got"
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
grep -q '^prepush: one \.\.\. start$' <<<"$out" || fail "no start line for one: $out"
grep -q '^prepush: one ok [0-9.]*s$' <<<"$out" || fail "no ok line for one: $out"
grep -q 'hidden-on-success' <<<"$out" && fail "a passing step's output was printed: $out"
grep -q '^boom-output$' <<<"$out" || fail "failing output not printed: $out"
grep -q '^prepush: two FAILED [0-9.]*s$' <<<"$out" || fail "no FAILED line: $out"
grep -q '^rerun: echo boom-output; exit 3$' <<<"$out" || fail "no rerun line: $out"
grep -q 'three' <<<"$out" && fail "ran a step after the failure: $out"
grep -q '^prepush: slowest: ' <<<"$out" || fail "no slowest summary: $out"

# A missing tool skips its step instead of failing the gate.
step_missing() { [[ "$1" == one ]] && echo "tool not installed"; return 0; }
out="$(run_plan "one")" || fail "a skipped step failed the gate"
grep -q '^prepush: one skipped (tool not installed)$' <<<"$out" || fail "no skip line: $out"

# `one-unit affected`, stubbed: 0 skips clippy and test; 1 and 2 stop the gate; 125, any other
# code and a missing binary run clippy and test, and are never a pass on their own.
step_cmd() {
  case "$1" in
    affected) echo "echo 'one-unit: affected said $AFFECTED_SAYS'; exit $AFFECTED_RC" ;;
    clippy) echo "echo clippy-ran; exit $CLIPPY_RC" ;;
    test) echo "echo test-ran" ;;
  esac
}
step_missing() { return 0; }
affected_run() { # rc of affected, of clippy -> the gate's output; its exit code in $rc
  rc=0
  out="$(AFFECTED_RC=$1 CLIPPY_RC=$2 AFFECTED_SAYS="exit $1" run_plan "affected clippy test")" || rc=$?
}
affected_run 0 1
[[ "$rc" == 0 ]] || fail "affected 0: want exit 0, got $rc: $out"
grep -q '^prepush: affected ok [0-9.]*s$' <<<"$out" || fail "affected 0: no ok line: $out"
grep -q '^prepush: clippy skipped (one-unit affected passed)$' <<<"$out" || fail "affected 0: clippy not skipped: $out"
grep -q '^prepush: test skipped (one-unit affected passed)$' <<<"$out" || fail "affected 0: test not skipped: $out"
grep -q -e clippy-ran -e test-ran <<<"$out" && fail "affected 0: clippy or test ran: $out"
for code in 1 2; do
  affected_run "$code" 0
  [[ "$rc" == "$code" ]] || fail "affected $code: want exit $code, got $rc: $out"
  grep -q "^one-unit: affected said exit $code\$" <<<"$out" || fail "affected $code: its output isn't shown: $out"
  grep -q '^prepush: affected FAILED [0-9.]*s$' <<<"$out" || fail "affected $code: no FAILED line: $out"
  grep -q '^rerun: ' <<<"$out" || fail "affected $code: no rerun line: $out"
  grep -q -e clippy-ran -e test-ran <<<"$out" && fail "affected $code: the gate went on: $out"
done
for code in 125 3; do
  affected_run "$code" 0
  [[ "$rc" == 0 ]] || fail "affected $code, clippy passing: want exit 0, got $rc: $out"
  grep -q "^one-unit: affected said exit $code\$" <<<"$out" || fail "affected $code: its reason isn't shown: $out"
  grep -q "^prepush: affected can't tell (exit $code) [0-9.]*s\$" <<<"$out" || fail "affected $code: no can't-tell line: $out"
  grep -q '^clippy-ran$' <<<"$out" && fail "affected $code: a passing step's output was printed: $out"
  grep -q '^prepush: clippy ok ' <<<"$out" || fail "affected $code: clippy didn't run: $out"
  grep -q '^prepush: test ok ' <<<"$out" || fail "affected $code: test didn't run: $out"
  affected_run "$code" 1
  [[ "$rc" == 1 ]] || fail "affected $code, clippy failing: want exit 1, got $rc: $out"
done
step_missing() { [[ "$1" == affected ]] && echo "one-unit not available"; return 0; }
affected_run 0 1
[[ "$rc" == 1 ]] || fail "no one-unit, clippy failing: want exit 1, got $rc: $out"
grep -q '^prepush: affected skipped (one-unit not available)$' <<<"$out" || fail "no one-unit: no skip line: $out"
affected_run 0 0
[[ "$rc" == 0 ]] || fail "no one-unit, clippy passing: want exit 0, got $rc: $out"
grep -q '^prepush: test ok ' <<<"$out" || fail "no one-unit: test didn't run: $out"
# A filtered `one-unit affected` says what it leaves out, as the test step does.
step_missing() { return 0; }
step_cmd() { echo "true --filterset x"; }
out="$(run_plan affected)"
grep -q '^prepush: affected leaves out the release-script tests: ' <<<"$out" || fail "filtered affected doesn't say so: $out"

# End to end: a change no step covers exits at once with nothing run.
out="$(PREPUSH_CHANGED='' bash "$here/prepush.sh")" || fail "nothing-to-check run failed"
[[ "$out" == "prepush: nothing to check (no file this gate covers changed)" ]] || fail "nothing-to-check output: $out"
out="$(PREPUSH_CHANGED=crates/rb-core/src/lib.rs bash "$here/prepush.sh" --quick --plan | tr '\n' ' ')"
[[ "$out" == "fmt affected clippy test " ]] || fail "--quick --plan: $out"
rc=0
bash "$here/prepush.sh" --quick --all >/dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || fail "--quick --all: want exit 2, got $rc"

# The steps never see the hook's GIT_DIR: their tests run git in scratch repositories.
out="$(
  run_plan() { echo "GIT_DIR=${GIT_DIR-unset}"; }
  GIT_DIR="$(git rev-parse --absolute-git-dir)"
  export GIT_DIR
  main --quick
)" || fail "main with GIT_DIR set failed"
[[ "$out" == "GIT_DIR=unset" ]] || fail "the hook's git environment reached the steps: $out"

# --publish without --attest is a usage error.
rc=0
bash "$here/prepush.sh" --publish origin >/dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || fail "--publish alone: want exit 2, got $rc"

# --attest, with the steps and the signer stubbed, in a scratch repository: the plan runs in a clean
# worktree of HEAD (an untracked file in the checkout isn't there), the steps that ran are signed,
# and the attestation lands in refs/attest/<sha>.
TIMINGS=$'12 fmt\n40 clippy\n'
[[ "$(ran_steps)" == "fmt,clippy" ]] || fail "ran_steps: $(ran_steps)"
TIMINGS=""
[[ -z "$(ran_steps)" ]] || fail "ran_steps of nothing: $(ran_steps)"
# Git in a scratch repository: no host config, a fixed identity. A function, so each subshell
# sets it the same way (exporting in several subshells trips shellcheck's SC2030/SC2031).
scratch_git_env() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
    GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
}
attest_repo="$(mktemp -d "${TMPDIR:-/tmp}/rb-test-attest.XXXXXX")"
trap 'rm -rf "$attest_repo"' EXIT
out="$(
  set -e
  scratch_git_env
  export RB_ATTEST_KEY="$attest_repo/key"
  cd "$attest_repo"
  git init -q
  echo key >key
  echo 'fn main() {}' >main.rs
  echo key >.gitignore
  git add main.rs .gitignore
  git commit -q -m one
  echo dirty >untracked.rs
  PREPUSH_CHANGED=main.rs
  run_plan() { [[ ! -e untracked.rs ]] || echo "untracked file in the worktree"; TIMINGS=$'5 fmt\n9 test\n'; }
  attest_sign() { printf 'signed %s %s %s\n' "$1" "$2" "$3"; }
  attest_head normal ""
  git show "refs/attest/$(git rev-parse HEAD):attestation"
  attest_head normal "" >/dev/null # a second run reuses the worktree
)" || fail "attest_head failed: $out"
sha="$(git -C "$attest_repo" rev-parse HEAD)"
grep -q 'untracked file in the worktree' <<<"$out" && fail "the attested worktree saw an untracked file: $out"
grep -q "^prepush: attested pass (fmt,test): refs/attest/$sha\$" <<<"$out" || fail "no attested line: $out"
grep -q "^signed $sha fmt,test pass\$" <<<"$out" || fail "stored attestation: $out"
out="$(RB_ATTEST_KEY="$attest_repo/missing" attest_head normal "" 2>&1)" && fail "attest_head without a key passed"
grep -q 'needs a signing key' <<<"$out" || fail "no missing-key message: $out"

# The changed files, from git: a rename at its old path too (code moved to docs/ still runs the
# tests), and a non-ASCII name as it is.
out="$(
  set -e
  scratch_git_env
  cd "$attest_repo"
  mkdir docs sql
  seq 40 >sql/committed.sql
  seq 50 90 >sql/staged.sql
  git add sql
  git commit -q -m two
  base="$(git rev-parse HEAD)"
  git mv sql/committed.sql docs/committed.sql
  git commit -q -m three
  git mv sql/staged.sql docs/staged.sql
  echo x >docs/é.md
  unset PREPUSH_CHANGED
  PREPUSH_BASE="$base" changed_files
)" || fail "changed_files failed: $out"
for p in sql/committed.sql docs/committed.sql sql/staged.sql docs/staged.sql docs/é.md; do
  grep -qxF "$p" <<<"$out" || fail "changed_files misses $p: $out"
done

if ((failures > 0)); then
  echo "prepush.test: $failures failure(s)" >&2
  exit 1
fi
echo "prepush.test: ok"
