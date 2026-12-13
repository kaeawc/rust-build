#!/usr/bin/env bash
# Test for verdict.sh: what moves a key, and what lookup prints off a pull request.
# crates/rb-classify/src/verdict.rs drives lookup through the cache's rules on a pull request.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
no() { echo "FAIL: $*" >&2; fail=1; }

g() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
v() { (cd "$tmp/work" && env -u GITHUB_OUTPUT -u TOKEN -u API REMOTE="$tmp/missing.git" "$here/verdict.sh" "$@"); }
commit() { (cd "$tmp/work" && g add -A && g commit -qm "$1"); }

git init -q "$tmp/work"
mkdir -p "$tmp/work/crates/a/src" "$tmp/work/docs"
echo 'fn a() {}' >"$tmp/work/crates/a/src/lib.rs"
echo '# Notes' >"$tmp/work/docs/notes.md"
commit first
k0=$(v key test)
t0=$(v tree)

[[ "$k0" =~ ^[0-9a-f]{64}$ ]] || no "a key is 64 hex digits: $k0"
[[ "$(v key lint)" != "$k0" ]] || no "the job is part of the key"
[[ "$(cd "$tmp/work" && ImageVersion=2 "$here/verdict.sh" key test)" != "$k0" ]] || no "the runner image is part of the key"
[[ "$(cd "$tmp/work" && ImageVersion=2 "$here/verdict.sh" tree)" == "$t0" ]] || no "the runner image is not part of the tree"
echo '# More' >>"$tmp/work/docs/notes.md"
commit docs
[[ "$(v key test)" == "$k0" ]] || no "a document is not an input"
[[ "$(v key test HEAD^)" == "$k0" ]] || no "REV picks the commit"
echo '// x' >>"$tmp/work/crates/a/src/lib.rs"
commit source
k1=$(v key test)
[[ "$k1" != "$k0" ]] || no "a source is an input"
echo 'fn b() {}' >"$tmp/work/crates/a/src/new.rs"
commit "new file"
k2=$(v key test)
[[ "$k2" != "$k1" ]] || no "a new file in the input set moves the key"
chmod +x "$tmp/work/crates/a/src/new.rs"
commit mode
[[ "$(v key test)" != "$k2" ]] || no "a file's mode is part of the key"
v text test | grep -qx "tree $(v tree)" || no "text names the tree"

look() { v lookup test; }
got=$(RUST=false EVENT=pull_request look)
grep -qx run=false <<<"$got" || no "no Rust change: the steps skip"
got=$(RUST=true EVENT=push look)
grep -qx run=true <<<"$got" || no "main always runs"
grep -qxF "::notice title=verdict key::test $(v key test)" <<<"$got" || no "main annotates its key: $got"
got=$(RUST=true EVENT=merge_group look)
grep -qx run=true <<<"$got" || no "the merge queue runs: $got"
if grep -q 'verdict key' <<<"$got"; then no "the merge queue records nothing: $got"; fi
got=$(RUST=true EVENT=pull_request look 2>/dev/null)
grep -qx run=true <<<"$got" || no "an unreachable main is a miss"
if v lookup 2>/dev/null; then no "lookup needs a job"; fi

exit "$fail"
