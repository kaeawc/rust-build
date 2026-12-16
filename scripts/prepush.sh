#!/usr/bin/env bash
# The pre-push gate: CI's own commands, fastest first, only the ones your change can affect,
# stopping at the first failure. Usage: scripts/prepush.sh [--quick] [--all] [--plan] [--attest]
#   --quick  fmt, host clippy and tests only (still change-aware): `one-unit affected` first, and
#            clippy and the tests of the whole workspace only when it can't tell or isn't there
#   --all    every step, whatever changed (what `make ci` runs)
#   --plan   print the steps it would run, run nothing
#   --attest check HEAD in a clean worktree of the commit, sign the result into refs/attest/<sha>
#            (key: $RB_ATTEST_KEY; docs/attest.md); --publish REMOTE also pushes that ref on a pass
# Changed files: everything since the merge-base with $PREPUSH_BASE (default origin/main), plus
# uncommitted and untracked files. Prose no test reads runs nothing. As on a pull request, the e2e
# release-script tests run only when one of their inputs changed (or with --all). Each step prints a whole
# "start" line before it runs (a hung step is named) and its wall time after; a failure prints the
# step's output and a one-line `rerun:` command. Installed as the pre-push hook by
# scripts/install-hooks.sh; skip it once with `git push --no-verify`.
# Left to CI: coverage, Postgres/Valkey integration, per-feature builds, cross-target clippy, semver,
# the formal checks (scripts/verify.sh) and the jobs of the other workflows.
# Portable to macOS's bash 3.2: no associative arrays, no mapfile.
set -euo pipefail

# This file's directory, also when prepush.test.sh sources it.
PREPUSH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Steps in run order: cheapest first, so the common failure (formatting) costs seconds.
ALL_STEPS="fmt
fmt-desktop # strip:desktop
script-tests unsafe repo-rules lock-rules lint-scripts deny shear clippy clippy-all-features doc
types # strip:web
test
web # strip:web
desktop-clippy desktop-test # strip:desktop
"
QUICK_STEPS="fmt
fmt-desktop # strip:desktop
affected clippy test"
# Checks of CI's `static` job that run only there, each with the reason. Every other check of that
# job is a step above (static_checks), and scripts/prepush.test.sh compares the two lists with the
# workflow, so a check added to one side alone fails it.
# shellcheck disable=SC2034 # read by prepush.test.sh
CI_ONLY_STATIC="tla" # needs Java and a pinned tla2tools.jar; only when a spec changed (scripts/verify.sh)
# The words of a step list, without the strip markers (docs/strip.md).
steps_of() { printf '%s\n' "$1" | sed 's/#.*//' | xargs; }
ALL_STEPS="$(steps_of "$ALL_STEPS")"
QUICK_STEPS="$(steps_of "$QUICK_STEPS")"

# ci-verdict from the pinned binary (scripts/ci/verdict.sh), or PREPUSH_CI_VERDICT for tests.
ci_verdict() {
  if [[ -n "${PREPUSH_CI_VERDICT:-}" ]]; then
    "$PREPUSH_CI_VERDICT" "$@"
  else
    "$PREPUSH_DIR/ci/verdict.sh" "$@"
  fi
}

# The command for a step: CI's. (CI also runs the tests under leak-check.sh with a fixed PBT_SEED.)
step_cmd() {
  case "$1" in
    fmt) echo "cargo fmt --all --check" ;;
    # rustfmt directly (not cargo fmt) so the desktop workspace's Rune git dep isn't fetched. # strip:desktop
    fmt-desktop) echo "rustfmt --check --edition 2024 desktop/src/main.rs" ;; # strip:desktop
    script-tests) echo "bash scripts/prepush.test.sh" ;;
    affected) affected_cmd ;;
    # --all only: its findings depend on the installed tools' versions (pins: ci/tools.txt).
    lint-scripts) echo "scripts/lint.sh" ;;
    unsafe) echo "scripts/check-unsafe.sh" ;;
    repo-rules) echo "scripts/ci/repo-rules.sh ${PREPUSH_BASE:-origin/main}" ;;
    lock-rules) echo "scripts/ci/lock-rules.sh ${PREPUSH_BASE:-origin/main}" ;;
    deny) echo "cargo deny --locked check" ;;
    shear) echo "cargo shear" ;;
    clippy) echo "cargo clippy --locked --all-targets --profile ci -- -D warnings" ;;
    clippy-all-features) echo "cargo clippy --locked --all-targets --all-features --profile ci -- -D warnings" ;;
    doc) echo "RUSTDOCFLAGS='-D warnings' cargo doc --locked --workspace --no-deps --all-features --profile ci" ;;
    types) echo "make types-check" ;; # strip:web
    test)
      if command -v cargo-nextest >/dev/null 2>&1; then
        echo "cargo nextest run --locked --cargo-profile ci --profile ci$(release_filter)"
      else
        echo "cargo test --locked --profile ci"
      fi ;;
    web) echo "make web-test" ;; # strip:web
    desktop-clippy) echo "cd desktop && cargo clippy --all-targets --profile ci -- -D warnings" ;; # strip:desktop
    desktop-test) echo "cd desktop && cargo test --profile ci" ;; # strip:desktop
    *) echo "unknown step: $1" >&2; return 2 ;;
  esac
}

# The names the `static` job gives the checks a step runs, or `-` for a step of another job.
static_checks() {
  case "$1" in
    fmt | unsafe | repo-rules | lock-rules | deny | shear) echo "$1" ;;
    fmt-desktop) echo "$1" ;; # strip:desktop
    lint-scripts) echo "actionlint shellcheck typos zizmor links scripts" ;;
    *) echo "-" ;;
  esac
}

# Why a step can't run here (a missing optional tool), or nothing when it can.
step_missing() {
  case "$1" in
    deny) command -v cargo-deny >/dev/null 2>&1 || echo "cargo-deny not installed: make tools" ;;
    # Any failure to get it (no prebuilt binary, a failed download, a wrong SHA-256) only costs time:
    # clippy and the tests of the whole workspace run instead.
    affected)
      "$PREPUSH_DIR/ci/pinned-binary.sh" tinkworks/one-unit >/dev/null 2>&1 ||
        echo "one-unit not available: scripts/ci/pinned-binary.sh tinkworks/one-unit" ;;
    unsafe)
      if ! python3 -c 'import tomllib' 2>/dev/null; then
        echo "needs python 3.11 or newer on PATH"
      else
        # CI still checks it. Any other failure is the step's own to report.
        "$PREPUSH_DIR/ci/pinned-binary.sh" tinkworks/repo-rules 2>&1 | grep 'no prebuilt binary' || true
      fi ;;
    # CI still checks them. Any other failure is the step's own to report. (The repositories are
    # spelled out: scripts/template/init.py keeps only those it knows.)
    repo-rules) "$PREPUSH_DIR/ci/pinned-binary.sh" tinkworks/repo-rules 2>&1 | grep 'no prebuilt binary' || true ;;
    lock-rules) "$PREPUSH_DIR/ci/pinned-binary.sh" tinkworks/lock-rules 2>&1 | grep 'no prebuilt binary' || true ;;
    shear) command -v cargo-shear >/dev/null 2>&1 || echo "cargo-shear not installed: cargo binstall cargo-shear" ;;
    web) command -v bun >/dev/null 2>&1 || echo "bun not installed" ;; # strip:web
  esac
  return 0
}

# --quick's first check: `one-unit affected` (pinned in ci/tools.txt) lints the changed crates and
# their users and tests the changed crates, on the dev profile. A changed file that no Rust check
# needs (ci-verdict.toml) is passed as `--ignore`; one that a crate's tests read is in that crate's
# `[package.metadata.one-unit] reads`. Exit 0 skips clippy and test, 1 and 2 stop the gate, and
# 125 (it can't tell) or any other code runs them as before: never a pass. When the test step would
# leave out the e2e release-script tests (release_expr), the same filter goes to one-unit as
# `--filterset`: it then runs the tests under `cargo nextest run -E <expr>` with the test step's
# nextest profile (NEXTEST_PROFILE=ci: its slow-timeout, the default profile's leak-timeout), and
# 125 when nextest is missing, nothing matches or nextest rejects the filter. Otherwise they run
# under `cargo test`: no leak or hang timeout. Either way dependents' tests don't run.
affected_cmd() {
  local cmd path out expr
  # one-unit runs cargo without --locked, so a stale Cargo.lock is refused first: the failure
  # (101) falls back to clippy, which names it.
  cmd="\"\$(scripts/ci/pinned-binary.sh tinkworks/one-unit)\" affected $(printf %q "${PREPUSH_BASE:-origin/main}")"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    # Only a path ci-verdict can judge, and says needs no Rust check, is ignored.
    out="$(printf '%s\n' "$path" | ci_verdict plan --paths - --check rust 2>/dev/null)" || continue
    [[ "$out" == "rust=false" ]] || continue
    cmd="$cmd --ignore $(printf %q "$path")"
  done < <(changed_files)
  expr="$(release_expr)"
  [[ -z "$expr" ]] || cmd="NEXTEST_PROFILE=ci $cmd --filterset $(printf %q "$expr")"
  echo "cargo metadata --locked --format-version 1 >/dev/null && $cmd"
}

# CI's filterset that leaves out the e2e release-script tests (scripts/ci/release-filter.sh), when
# no changed file is an input of theirs (`release` in ci-verdict.toml), as CI's `test` job decides
# on a pull request. Nothing, so they run, with --all (MODE), under --attest (ATTEST: the signed
# statement names `test`, not what it left out), without a merge-base, or when ci-verdict can't
# answer. The test step and `one-unit affected` both use it.
release_expr() {
  local paths out
  [[ "${MODE:-normal}" != all && "${ATTEST:-0}" != 1 ]] || return 0
  paths="$(changed_files)"
  [[ -n "$paths" ]] || return 0
  [[ $'\n'"$paths"$'\n' != *$'\n*\n'* ]] || return 0
  out="$(printf '%s\n' "$paths" | ci_verdict plan --paths - --check release 2>/dev/null)" || return 0
  [[ "$out" == "release=false" ]] || return 0
  out="$("$PREPUSH_DIR/ci/release-filter.sh" 2>/dev/null)" || return 0
  printf '%s' "$out"
}

# The test step's ` -E <expr>`, or nothing (release_expr).
release_filter() {
  local expr
  expr="$(release_expr)"
  [[ -z "$expr" ]] || printf ' -E %q' "$expr"
}

# Files that differ from the base: committed since the merge-base, uncommitted, untracked.
# PREPUSH_CHANGED (newline-separated paths, may be empty) replaces the git query, for tests.
changed_files() {
  if [[ -n "${PREPUSH_CHANGED+x}" ]]; then
    printf '%s\n' "$PREPUSH_CHANGED"
    return 0
  fi
  local base mb
  base="${PREPUSH_BASE:-origin/main}"
  if ! mb="$(git merge-base HEAD "$base" 2>/dev/null)"; then
    echo "prepush: no merge-base with $base; checking everything" >&2
    echo "*"
    return 0
  fi
  {
    # A rename is listed at its old path too, and names are unquoted.
    git -c core.quotePath=false diff --name-only --no-renames "$mb" HEAD
    git -c core.quotePath=false diff --name-only --no-renames HEAD
    git -c core.quotePath=false ls-files --others --exclude-standard
  } | sort -u
}

# The steps to run, one per line, for MODE (normal|quick|all) and the changed paths on stdin. Which
# path needs which check is in ci-verdict.toml, which ci-verdict reads.
# shellcheck disable=SC2034 # stripping a component (docs/strip.md) removes its flag's only reader
plan_steps() {
  local mode="$1" paths path check value any=0 rust=0 desktop=0 unsafe=0 deny=0 types=0 web=0 self=0 test=0 all=0 steps step out
  paths="$(cat)"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    any=1
    # No merge-base: changed_files says "*".
    [[ "$path" == "*" ]] && all=1
  done <<<"$paths"
  # Read the answer whole first: a process substitution would drop ci-verdict's exit status. If it
  # can't answer (a broken config or no binary), check everything rather than nothing.
  if ((all == 0 && any == 1)); then
    local config checks=()
    config="$(dirname "$PREPUSH_DIR")/ci-verdict.toml"
    for check in rust cargo deny types desktop web unsafe prepush; do
      if [[ ! -f "$config" ]] || grep -q "^\[check\.$check\]$" "$config"; then checks+=(--check "$check"); fi
    done
    if ! out=$(printf '%s\n' "$paths" | ci_verdict plan --paths - "${checks[@]}" 2>/dev/null); then
      echo "prepush: scripts/ci/verdict.sh plan failed; checking everything" >&2
      all=1
    else
      while IFS='=' read -r check value; do
        [[ "$value" == true ]] || continue
        case "$check" in
          # Tests read files outside the crates too (README.md, AGENTS.md, scripts/): run them for
          # every change CI runs them for.
          rust) test=1 ;;
          cargo) rust=1 ;;
          deny) deny=1 ;;
          types) types=1 ;;
          desktop) desktop=1 ;;
          web) web=1 ;;
          unsafe) unsafe=1 ;;
          prepush) self=1 ;;
        esac
      done <<<"$out"
    fi
  fi
  [[ "$mode" == all ]] && all=1
  steps="$ALL_STEPS"
  [[ "$mode" == quick ]] && steps="$QUICK_STEPS"
  for step in $steps; do
    if [[ "$step" == affected ]]; then
      # Without a merge-base it can't tell either.
      [[ "$all" == 0 && ("$rust" == 1 || "$test" == 1) ]] && echo "$step"
      continue
    fi
    if [[ "$all" == 1 ]]; then echo "$step"; continue; fi
    case "$step" in
      test) [[ "$rust" == 1 || "$test" == 1 ]] && echo "$step" ;;
      fmt | clippy | clippy-all-features | doc) [[ "$rust" == 1 ]] && echo "$step" ;;
      fmt-desktop) [[ "$desktop" == 1 ]] && echo "$step" ;; # strip:desktop
      script-tests) [[ "$self" == 1 ]] && echo "$step" ;;
      unsafe) [[ "$rust" == 1 || "$desktop" == 1 || "$unsafe" == 1 ]] && echo "$step" ;;
      deny) [[ "$deny" == 1 ]] && echo "$step" ;;
      # Any file may be under a rule of repo-rules.toml; CI runs it on every change.
      repo-rules) [[ "$any" == 1 ]] && echo "$step" ;;
      # Cargo.lock, and the other lock files it checks against that one.
      lock-rules) [[ "$deny" == 1 ]] && echo "$step" ;;
      # A source edit can drop a dependency's last use.
      shear) [[ "$rust" == 1 || "$deny" == 1 ]] && echo "$step" ;;
      types) [[ "$types" == 1 ]] && echo "$step" ;; # strip:web
      web) [[ "$web" == 1 ]] && echo "$step" ;; # strip:web
      desktop-clippy | desktop-test) [[ "$desktop" == 1 ]] && echo "$step" ;; # strip:desktop
    esac
  done
  return 0
}

now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local us="${EPOCHREALTIME/[.,]/}"
    echo $((10#$us / 1000))
  else
    echo $(($(date +%s) * 1000))
  fi
}

# 1234 -> 1.2s; 125000 -> 2m05s.
fmt_ms() {
  local ms="$1"
  if ((ms >= 60000)); then
    printf '%dm%02ds' $((ms / 60000)) $((ms % 60000 / 1000))
  else
    printf '%d.%ds' $((ms / 1000)) $((ms % 1000 / 100))
  fi
}

# The line after a step: "prepush: clippy ok 12.3s".
timing_line() {
  echo "prepush: $1 $2 $(fmt_ms "$3")"
}

# "ms step" lines on stdin -> "prepush: slowest: test 41.2s, clippy 12.0s, fmt 0.4s" (top 3).
slowest_summary() {
  local out="" ms step
  while read -r ms step; do
    [[ -z "$step" ]] && continue
    out="${out:+$out, }$step $(fmt_ms "$ms")"
  done < <(sort -rn | head -n 3)
  [[ -n "$out" ]] && echo "prepush: slowest: $out"
  return 0
}

# Run one step with its output captured; on failure print the output and how to rerun it.
run_step() {
  local step="$1" cmd start rc=0 log elapsed
  cmd="$(step_cmd "$step")"
  [[ ("$step" != test || "$cmd" != *" -E "*) && ("$step" != affected || "$cmd" != *" --filterset "*) ]] ||
    echo "prepush: $step leaves out the release-script tests: none of their inputs changed (--all runs them)"
  echo "prepush: $step ... start"
  log="$(mktemp)"
  start="$(now_ms)"
  bash -c "$cmd" >"$log" 2>&1 || rc=$?
  elapsed=$(($(now_ms) - start))
  TIMINGS="${TIMINGS}${elapsed} ${step}"$'\n'
  if [[ "$step" == affected && "$rc" != 0 && "$rc" != 1 && "$rc" != 2 ]]; then
    # 125, or a code one-unit doesn't document: no answer, so the checks it stands for run.
    grep '^one-unit: ' "$log" | tail -n 20 || true
    timing_line "$step" "can't tell (exit $rc)" "$elapsed"
    echo "prepush: clippy and test check the whole workspace instead"
    rm -f "$log"
    return 0
  fi
  [[ "$step" == affected && "$rc" == 0 ]] && AFFECTED=pass
  if [[ "$rc" == 0 ]]; then
    timing_line "$step" ok "$elapsed"
  else
    cat "$log"
    timing_line "$step" FAILED "$elapsed"
    echo "rerun: $cmd"
  fi
  rm -f "$log"
  return "$rc"
}

# Run the planned steps in order, stopping at the first failure.
run_plan() {
  local plan="$1" step why rc=0 start
  TIMINGS=""
  AFFECTED=""
  if [[ -z "$plan" ]]; then
    echo "prepush: nothing to check (no file this gate covers changed)"
    return 0
  fi
  start="$(now_ms)"
  for step in $plan; do
    if [[ "$AFFECTED" == pass && ("$step" == clippy || "$step" == test) ]]; then
      echo "prepush: $step skipped (one-unit affected passed)"
      continue
    fi
    why="$(step_missing "$step")"
    if [[ -n "$why" ]]; then
      echo "prepush: $step skipped ($why)"
      continue
    fi
    run_step "$step" || { rc=$?; break; }
  done
  printf '%s' "$TIMINGS" | slowest_summary
  if [[ "$rc" == 0 ]]; then
    timing_line all ok $(($(now_ms) - start))
  fi
  return "$rc"
}

# The steps that ran, from run_plan's TIMINGS ("ms step" lines), comma-separated in run order.
ran_steps() {
  local ms step out=""
  while read -r ms step; do
    [[ -n "$step" ]] && out="${out:+$out,}$step"
  done <<<"$TIMINGS"
  echo "$out"
}

# The signer: prints the attestation for commit $1, checks $2, result $3. Run in the worktree.
attest_sign() {
  cargo run --locked -q -p rb-attest --profile ci -- sign --key-file "$ATTEST_KEY" --commit "$1" --checks "$2" --result "$3"
}

# Stores attestation text $2 for commit $1 as refs/attest/<commit>: a parentless commit whose tree
# holds one file, `attestation`. Read one back: git show refs/attest/<commit>:attestation
store_attestation() {
  local sha="$1" blob tree commit
  blob="$(printf '%s\n' "$2" | git hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\tattestation\n' "$blob" | git mktree)"
  commit="$(GIT_AUTHOR_NAME=rb-attest GIT_AUTHOR_EMAIL=rb-attest@localhost GIT_COMMITTER_NAME=rb-attest \
    GIT_COMMITTER_EMAIL=rb-attest@localhost git commit-tree --no-gpg-sign "$tree" -m "rb-attest $sha")"
  git update-ref "refs/attest/$sha" "$commit"
}

# --attest: run the plan for HEAD in a clean worktree of it (kept under the git dir, so its own
# target/ stays warm between pushes, and nothing uncommitted or ignored in your checkout is read),
# then sign (tree key, the steps that ran, tools hash, result). Returns the gate's status.
attest_head() {
  local mode="$1" remote="$2" sha wt plan rc=0 checks result att
  ATTEST_KEY="${RB_ATTEST_KEY:-$HOME/.config/rb-attest/key.pk8}"
  if [[ ! -f "$ATTEST_KEY" ]]; then
    echo "prepush: --attest needs a signing key at $ATTEST_KEY (RB_ATTEST_KEY): see docs/attest.md" >&2
    return 2
  fi
  sha="$(git rev-parse HEAD)"
  wt="$(git rev-parse --path-format=absolute --git-common-dir)/rb-attest/worktree"
  if [[ -e "$wt/.git" ]]; then
    git -C "$wt" checkout -q --force --detach "$sha"
    git -C "$wt" clean -q -f -d -x -e /target
  else
    git worktree add -q --detach "$wt" "$sha"
  fi
  echo "prepush: attesting $sha in $wt"
  cd "$wt"
  plan="$(changed_files | plan_steps "$mode")"
  run_plan "$plan" || rc=$?
  checks="$(ran_steps)"
  if [[ -z "$checks" ]]; then
    echo "prepush: no check ran: nothing to attest"
    return "$rc"
  fi
  result=pass
  [[ "$rc" == 0 ]] || result=fail
  att="$(attest_sign "$sha" "$checks" "$result")" || { echo "prepush: signing failed" >&2; return 2; }
  store_attestation "$sha" "$att"
  echo "prepush: attested $result ($checks): refs/attest/$sha"
  if [[ -n "$remote" && "$rc" == 0 ]]; then
    git push -q --no-verify "$remote" "refs/attest/$sha:refs/attest/$sha"
    echo "prepush: published refs/attest/$sha to $remote"
  fi
  return "$rc"
}

main() {
  local mode=normal plan_only=0 attest=0 remote="" arg plan
  while (($# > 0)); do
    arg="$1"
    shift
    case "$arg" in
      --quick | --all)
        [[ "$mode" == normal ]] || { echo "prepush: --quick and --all exclude each other" >&2; return 2; }
        mode="${arg#--}" ;;
      --plan) plan_only=1 ;;
      --attest) attest=1 ;;
      --publish)
        (($# > 0)) || { echo "prepush: --publish needs a remote" >&2; return 2; }
        remote="$1"
        shift ;;
      -h | --help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) echo "prepush: unknown argument: $arg (try --help)" >&2; return 2 ;;
    esac
  done
  # The tests' filter reads it (release_filter).
  MODE="$mode"
  ATTEST="$attest"
  cd "$(git rev-parse --show-toplevel)"
  # A push from a linked worktree runs this hook with GIT_DIR set. Left in place, the tests' `git
  # init`, `commit` and `tag` in scratch directories would write to this repository instead.
  # shellcheck disable=SC2046 # a list of variable names
  unset $(git rev-parse --local-env-vars)
  if [[ -n "$remote" && "$attest" == 0 ]]; then
    echo "prepush: --publish goes with --attest" >&2
    return 2
  fi
  if [[ "$attest" == 1 && "$plan_only" == 0 ]]; then
    attest_head "$mode" "$remote"
    return
  fi
  plan="$(changed_files | plan_steps "$mode")"
  if [[ "$plan_only" == 1 ]]; then
    [[ -n "$plan" ]] && echo "$plan"
    return 0
  fi
  run_plan "$plan"
}

# Sourced by scripts/prepush.test.sh for its functions; run directly, it checks.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
