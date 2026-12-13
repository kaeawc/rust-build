#!/usr/bin/env bash
# Test for verdict.sh: what moves a key, then the cache's rules against a throwaway bare remote.
# crates/rb-classify/src/verdict.rs drives the same rules from its model.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
no() { echo "FAIL: $*" >&2; fail=1; }

g() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
v() { (cd "$tmp/work" && env -u GITHUB_OUTPUT -u TOKEN REMOTE="$tmp/remote.git" "$here/verdict.sh" "$@"); }
commit() { (cd "$tmp/work" && g add -A && g commit -qm "$1"); }

git init -q --bare "$tmp/remote.git"
git init -q "$tmp/work"
mkdir -p "$tmp/work/crates/a/src" "$tmp/work/docs"
echo 'fn a() {}' >"$tmp/work/crates/a/src/lib.rs"
echo '# Notes' >"$tmp/work/docs/notes.md"
commit first
k0=$(v key test)

[[ "$k0" =~ ^[0-9a-f]{64}$ ]] || no "a key is 64 hex digits: $k0"
[[ "$(v key lint)" != "$k0" ]] || no "the job is part of the key"
[[ "$(cd "$tmp/work" && ImageVersion=2 "$here/verdict.sh" key test)" != "$k0" ]] || no "the runner image is part of the key"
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
v text test | grep -qF $'\tcrates/a/src/new.rs' || no "text lists the inputs"
v text test | grep -qF 'docs/notes.md' && no "text lists no document"

sha=$(cd "$tmp/work" && git rev-parse HEAD)
(cd "$tmp/work" && g push -q "$tmp/remote.git" HEAD:refs/heads/main)
k=$(v key test)
look() { v lookup test | sed -n 's/^run=//p'; }
pr_run() {
  local want=$1 why=$2 got
  got=$(EVENT=pull_request RUST=true look)
  [[ "$got" == "$want" ]] || no "pull request run=$got, want $want: $why"
}
rec() { EVENT=${EVENT:-push} REF=${REF:-refs/heads/main} SHA=$sha RUN=${RUN:-true} v record "$k" "$1" >/dev/null; }

pr_run true "nothing recorded"
[[ "$(EVENT=pull_request RUST=false look)" == false ]] || no "no Rust change: the steps skip"
EVENT=pull_request rec success
REF=refs/heads/feature rec success
RUN=false rec success
pr_run true "a pull request, another branch, or a run that didn't execute never record"
rec failure
pr_run true "a failure with no pass before it records nothing"
rec cancelled
rec success
pr_run false "main passed on these inputs"
[[ "$(EVENT=push RUST=true look)" == true ]] || no "main never reads the cache"
[[ "$(EVENT=merge_group RUST=true look)" == true ]] || no "the merge queue never reads the cache"
rec success
pr_run false "a second pass changes nothing"
rec failure
pr_run true "a failure after the pass poisons the key"
rec success
pr_run true "a later pass doesn't clear the poison"
v clear "$k" >/dev/null
pr_run true "clear removes the pass too"
rec success
pr_run false "a pass after a clear serves"
[[ "$(git -C "$tmp/remote.git" rev-parse "refs/ci/verdicts/pass/$k")" == "$sha" ]] || no "the pass points at the commit that ran"
if v record nothex success 2>/dev/null; then no "record refuses a malformed key"; fi
if (cd "$tmp/work" && EVENT=pull_request RUST=true REMOTE="$tmp/missing.git" "$here/verdict.sh" lookup test 2>/dev/null | grep -qx run=true); then :; else
  no "an unreachable store is a miss"
fi
if EVENT=push REF=refs/heads/main SHA=$sha RUN=true REMOTE="$tmp/missing.git" "$here/verdict.sh" record "$k" failure >/dev/null 2>&1; then
  no "record fails when it can't read the store, rather than drop a poison"
fi

exit "$fail"
