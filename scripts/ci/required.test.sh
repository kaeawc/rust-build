#!/usr/bin/env bash
# Test for required.sh (#249): the real workflows pass, and each way a required check could fail to
# report on a pull request or a merge queue entry is caught, in throwaway workflows. Offline.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
no() {
  echo "FAIL: $*" >&2
  fail=1
}

# The real workflows: the required check is ci.yml's `ci`, and it always reports.
"$here/required.sh" || no "the repository's workflows: see above"
# ... and it does find it: a `ci` that needs other jobs without `if: always()` would fail.
mkdir "$tmp/real"
cp "$here/../../.github/workflows/ci.yml" "$tmp/real/"
sed -i.bak '/^  ci:$/,/^    if: always()$/s/^    if: always()$/    if: success()/' "$tmp/real/ci.yml"
! "$here/required.sh" "$tmp/real" 2>/dev/null || no "ci.yml's ci with if: success() passed"

# case <name> <want: pass|fail> <message part>: required.sh on $tmp/<name>/w.yml, written from stdin.
case_() {
  local name=$1 want=$2 part=${3:-} out rc=0
  mkdir "$tmp/$name"
  cat >"$tmp/$name/w.yml"
  out=$("$here/required.sh" "$tmp/$name" 2>&1) || rc=$?
  if [[ "$want" == pass ]]; then
    ((rc == 0)) || no "$name: want pass, got: $out"
  else
    ((rc != 0)) || no "$name: want a failure, it passed"
    [[ "$out" == *"$part"* ]] || no "$name: no '$part' in: $out"
  fi
}

case_ good pass <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  test:
    if: github.event_name == 'pull_request'
    runs-on: x
  ci:
    if: always()
    needs: [test]
    runs-on: x
EOF
case_ no-needs pass <<'EOF'
on: [pull_request, merge_group]
jobs:
  ci:
    runs-on: x
EOF
case_ not-required pass <<'EOF'
on:
  pull_request:
    paths: [docs/**]
jobs:
  docs:
    runs-on: x
EOF
case_ types-kept pass <<'EOF'
on:
  pull_request:
    types: [opened, synchronize, reopened, labeled]
  merge_group:
    types: [checks_requested]
jobs:
  ci:
    if: ${{ always() }}
    needs: x
    runs-on: x
EOF
case_ no-merge-group fail "doesn't run on merge_group" <<'EOF'
on:
  pull_request:
jobs:
  ci:
    runs-on: x
EOF
case_ inline-no-merge-group fail "doesn't run on merge_group" <<'EOF'
on: pull_request
jobs:
  ci:
    runs-on: x
EOF
case_ paths fail "filters pull_request by paths" <<'EOF'
on:
  pull_request:
    paths:
      - src/**
  merge_group:
jobs:
  ci:
    runs-on: x
EOF
case_ paths-ignore fail "filters merge_group by paths-ignore" <<'EOF'
on:
  pull_request:
  merge_group:
    paths-ignore: [docs/**]
jobs:
  ci:
    runs-on: x
EOF
case_ types fail "types leave out synchronize" <<'EOF'
on:
  pull_request:
    types: [opened, reopened]
  merge_group:
jobs:
  ci:
    runs-on: x
EOF
case_ skipped-by-needs fail "a failed need would skip it" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  test:
    runs-on: x
  ci:
    needs: test
    runs-on: x
EOF
case_ narrowed-always fail "its if: is always() && github.event_name == push" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  ci:
    if: always() && github.event_name == 'push'
    needs: [a]
    runs-on: x
EOF
case_ skipped-by-if fail "can skip it" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  ci:
    if: github.event_name == 'push'
    runs-on: x
EOF
case_ by-name fail "doesn't run on merge_group" <<'EOF'
on:
  pull_request:
jobs:
  verdict:
    name: ci
    runs-on: x
EOF
# Review of #272: keys at another indentation, continue-on-error, a job the verdict doesn't need,
# a needs: it can't read, a job key it can't read.
case_ deeper fail "its if: is success()" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  test:
      runs-on: x
  ci:
      if: success()
      needs: [test]
      runs-on: x
EOF
case_ continue-on-error fail "continue-on-error: true" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  ci:
    continue-on-error: true
    runs-on: x
EOF
case_ missing-need fail "doesn't need lint" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  test:
    runs-on: x
  lint:
    runs-on: x
  ci:
    if: always()
    needs: [test]
    runs-on: x
EOF
case_ unreadable-needs fail "its needs: can't be read" <<'EOF'
on:
  pull_request:
  merge_group:
jobs:
  test:
    runs-on: x
  ci:
    if: always()
    needs:
      - test
    runs-on: x
EOF
case_ flow-job fail "isn't a plain" <<'EOF'
on:
  pull_request:
jobs:
  ci: {runs-on: x, if: "github.event_name == 'push'"}
EOF
# The real ci.yml: `ci` needs every job but cache-prune; dropping one from its needs fails.
mkdir "$tmp/real2"
sed 's/^\(    needs: \[static, .*\), build\]$/\1]/' "$here/../../.github/workflows/ci.yml" >"$tmp/real2/ci.yml"
! cmp -s "$tmp/real2/ci.yml" "$here/../../.github/workflows/ci.yml" || no "the sed didn't drop build from ci's needs"
out=$("$here/required.sh" "$tmp/real2" 2>&1) && no "ci.yml's ci without build passed"
[[ "$out" == *"doesn't need build"* ]] || no "ci without build: $out"

mkdir "$tmp/other-name"
printf 'on:\n  pull_request:\njobs:\n  gate:\n    runs-on: x\n' >"$tmp/other-name/w.yml"
REQUIRED="ci gate" "$here/required.sh" "$tmp/other-name" 2>/dev/null && no "REQUIRED=gate: a gate without merge_group passed"

[[ $fail == 0 ]] && echo "required.sh: ok"
exit $fail
