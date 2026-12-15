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
check rust=false CHANGELOG.md LICENSE-FSL.md
check rust=true CONTRIBUTING.md
check rust=false web/src/main.tsx # strip:web
check rust=false .github/workflows/web.yml # strip:web
check rust=false .github/workflows/audit.yml .github/workflows/new.yml
check rust=true .github/workflows/release.yml
check rust=false scripts/ci/vm.py scripts/ci/vm.test.sh ci/vm/provision.sh
check rust=false scripts/prepush.sh .githooks/pre-push Makefile repo-rules.toml
check rust=true scripts/ci/ci-setup.sh
check rust=true scripts/release/version.sh
check rust=true scripts/ci/vm.py crates/rb-core/src/lib.rs
check rust=false .github/ISSUE_TEMPLATE/bug.yml .github/pull_request_template.md
check rust=false fuzz/fuzz_targets/token_verify.rs .github/workflows/fuzz.yml # strip:fuzz
check rust=true fuzz/Cargo.toml # strip:fuzz
check rust=true .claude/skills/new-tool/files/Cargo.toml
check rust=false .github/workflows/hosts.yml .github/workflows/strip.yml changelog.d/x.fixed.md
check rust=false _typos.toml .shellcheckrc
check rust=false .bazelrc bazel/crate.bzl .github/workflows/bazel.yml docs/bazel.md # strip:bazel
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
check release=false apps/rb/src/main.rs crates/rb-core/src/lib.rs
check release=false docs/ci.md README.md
check release=true scripts/release/publish.sh
check release=true apps/rb/src/main.rs scripts/release/set-version.sh
check release=true .github/workflows/release.yml
check release=false changelog.d/x.fixed.md
check release=false CHANGELOG.md
check release=true Cargo.toml
check release=true crates/rb-core/Cargo.toml
check release=true Cargo.lock
check release=true apps/rb/tests/e2e.rs
check release=true crates/rb-testkit/src/lib.rs
check release=true .github/workflows/ci.yml
check release=true scripts/leak-check.sh
check release=true scripts/ci/changes.sh
check release=true ci/tools.txt
check release=false

# What each event runs, in a throwaway repository whose only Kani crate is `proved`.
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
mkdir -p "$repo/scripts/ci" "$repo/ci" "$repo/crates/proved/src" "$repo/apps/none/src"
cp "$here/changes.sh" "$repo/scripts/ci/"
cp "$here/../../ci/paths.txt" "$repo/ci/"
echo '#[cfg(kani)] mod proofs {}' >"$repo/crates/proved/src/lib.rs"
echo 'fn main() {}' >"$repo/apps/none/src/main.rs"
commit() { git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$1"; }
event() {
  local want=$2 got
  got=$(GITHUB_OUTPUT='' EVENT=$1 "$repo/scripts/ci/changes.sh" | grep -E '^(rust|kani|release)=' | paste -sd' ' -)
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $1 ($3) -> $got, want $want" >&2
    fail=1
  fi
}
git -C "$repo" init -q
commit first
event push "rust=true kani=proved release=true" "a repository's first commit"
echo '// edit' >>"$repo/crates/proved/src/lib.rs"
commit proved
event push "rust=true kani=proved release=true" "the last commit touched a Kani crate"
event pull_request "rust=true kani= release=false" "a PR never runs Kani"
event merge_group "rust=true kani= release=true" "nor does the merge queue"
echo '// edit' >>"$repo/apps/none/src/main.rs"
commit other
event push "rust=true kani= release=true" "the last commit touched no Kani crate"
event repository_dispatch "rust=true kani=proved release=true" "a dispatch runs every harness"
event workflow_dispatch "rust=true kani=proved release=true" "a dispatch runs every harness"
# A rename counts at its old path too: git would otherwise report only where the file went.
mkdir -p "$repo/docs"
echo '#[cfg(kani)] mod more {}' >"$repo/crates/proved/src/more.rs"
commit "a second file with harnesses"
git -C "$repo" mv crates/proved/src/lib.rs docs/moved.md
commit "code moved to docs"
event pull_request "rust=true kani= release=false" "code moved to docs/"
event push "rust=true kani=proved release=true" "code moved out of a Kani crate"
git -C "$repo" mv docs/moved.md docs/again.md
commit "docs moved"
event pull_request "rust=false kani= release=false" "a document moved within docs/"

# An edit to ci.yml, scoped by job block (#249): what a pull request's job of ci.yml runs.
mkdir -p "$repo/.github/workflows"
cat >"$repo/.github/workflows/ci.yml" <<'EOF'
on:
  pull_request:
env:
  A: 1
jobs:
  # Everything that builds nothing.
  static:
    runs-on: ubuntu-latest
    steps:
      - run: scripts/ci/changes.sh
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: scripts/ci/changes.sh
  test:
    runs-on: ubuntu-latest
    steps:
      - run: scripts/ci/changes.sh
  semver:
    needs: static
    runs-on: ubuntu-latest
  ci:
    needs: [static, lint, test, semver]
    runs-on: ubuntu-latest
EOF
commit "a ci.yml"
ref=o/r/.github/workflows/ci.yml@refs/pull/1/merge
# job <job> <workflow ref> <want> <why>: what EVENT=pull_request runs in that job of that workflow.
job() {
  local got
  got=$(GITHUB_OUTPUT='' GITHUB_JOB=$1 GITHUB_WORKFLOW_REF=$2 EVENT=pull_request "$repo/scripts/ci/changes.sh" 2>/dev/null |
    grep -E '^(rust|release)=' | paste -sd' ' -)
  if [[ "$got" != "$3" ]]; then
    echo "FAIL: job $1 of ${2:-no workflow} ($4) -> $got, want $3" >&2
    fail=1
  fi
}
edit() { # <sed script> <message>: commits ci.yml edited
  sed -i.bak "$1" "$repo/.github/workflows/ci.yml" && rm "$repo/.github/workflows/ci.yml.bak"
  commit "$2"
}
edit 's/^  static:$/&\n    timeout-minutes: 5/' "static's block"
job static "$ref" "rust=true release=true" "its own block"
job lint "$ref" "rust=false release=false" "another job's block"
job test "$ref" "rust=true release=true" "test runs the tests that read ci.yml"
job lint "" "rust=true release=true" "not known to be ci.yml"
job lint "o/r/.github/workflows/hosts.yml@refs/pull/1/merge" "rust=true release=true" "another workflow's job of that name"
job "" "$ref" "rust=true release=true" "no job id"
edit 's/^  # Everything that builds nothing.$/  # Everything that builds nothing, in one job./' "a comment above static"
job static "$ref" "rust=true release=true" "the comment above its key"
job lint "$ref" "rust=false release=false" "a comment above another job"
edit 's/^  A: 1$/  A: 2/' "env"
job lint "$ref" "rust=true release=true" "env: every job"
edit 's/^  lint:$/&\n    timeout-minutes: 5/' "lint's block"
job lint "$ref" "rust=true release=true" "its own block"
job static "$ref" "rust=false release=false" "another job's block"
# A path besides ci.yml still counts as ever.
echo '// edit' >>"$repo/apps/none/src/main.rs"
edit 's/^  lint:$/&\n    # x/' "lint's block, and code"
job static "$ref" "rust=true release=false" "code changed too"

# ci_jobs_touched: the jobs that need a touched one; anchors, a block list of needs, a key it can't read.
d=$repo/ci-jobs
mkdir "$d"
cp "$repo/.github/workflows/ci.yml" "$d/old"
touched() { # <sed script> <want> <why>; OLD: the old version (default $d/old)
  local got old=${OLD:-$d/old}
  sed "$1" "$old" >"$d/new"
  got=$("$repo/scripts/ci/changes.sh" --ci-jobs "$old" "$d/new" | paste -sd' ' -)
  if [[ "$got" != "$2" ]]; then
    echo "FAIL: --ci-jobs ($3) -> [$got], want [$2]" >&2
    fail=1
  fi
}
touched '' "" "no edit"
touched 's/^  static:$/&\n    timeout-minutes: 5/' "ci semver static" "semver and ci need static"
touched 's/^  semver:$/&\n    timeout-minutes: 5/' "ci semver" "ci needs semver"
touched 's/^  ci:$/&\n    timeout-minutes: 5/' "ci" "nothing needs ci"
touched 's/^  lint:$/&\n    timeout-minutes: 5/; s/^    needs: static$/    needs:\n      - static/' "ci lint semver" "a block list of needs"
touched 's/^  static:$/&\n    timeout-minutes: \&t 5/' "*" "an anchor, even in one block"
touched 's/^      - run: scripts\/ci\/changes.sh$/      - run: *x/' "*" "an alias"
touched 's/^  static:$/  "static":/' "*" "a quoted job key"
touched 's/^  lint:$/  lint: # the linter/' "ci lint" "a comment after a key"
touched 's/^  test:$/  tests:/' "ci test tests" "a renamed job"
# An anchor or alias alone on its line (#272).
touched 's/^  static:$/&\n    env:\n      \&e\n      B: 1/' "*" "an anchor at a line's start"
touched 's/^  static:$/&\n    timeout-minutes:\n      *t/' "*" "an alias at a line's start"
# A `needs:` it can't read (a flow list over two lines, another indentation) needs every job.
sed 's/^    needs: static$/    needs: [test,\n      static]/' "$d/old" >"$d/old2"
OLD=$d/old2 touched 's/^  lint:$/&\n    timeout-minutes: 5/' "ci lint semver" "a flow list over two lines"
sed 's/^    needs: static$/      needs: static/' "$d/old" >"$d/old2"
OLD=$d/old2 touched 's/^  lint:$/&\n    timeout-minutes: 5/' "ci lint semver" "needs at six spaces"
# A comment ending a job's script, just above the next key, is that job's; one at two spaces is the next's.
touched 's/^  lint:$/        # the end of static'"'"'s script\n&/' "ci semver static" "a deep comment above a key"
touched 's/^  lint:$/  # above lint\n&/' "ci lint" "a comment at two spaces above a key"

# The real ci.yml reads as blocks: no anchors, nothing it can't place, and an edit inside one job's
# block touches that job, and those that need it, only.
real=$here/../../.github/workflows/ci.yml
[[ -z "$("$here/changes.sh" --ci-jobs "$real" "$real")" ]] || { echo "FAIL: ci.yml against itself touches a job" >&2; fail=1; }
cp "$real" "$d/old"
touched 's/^  lint:$/&\n    # x/' "cache-prune ci lint" "the real ci.yml's lint"
touched 's/^  test:$/&\n    # x/' "cache-prune ci test" "the real ci.yml's test"
touched 's/^  static:$/&\n    # x/' "ci semver static" "the real ci.yml's static"
[[ $fail == 0 ]] && echo "changes.sh: ok"
exit $fail
