#!/usr/bin/env bash
# Scaffolds a throwaway tool from this commit with the new-tool skill and checks what comes out:
# nothing of the template is left, no placeholder is unfilled, every pin resolved. With --build it
# also lints and tests it and runs its CI's repo-rules and lock-rules (a minute, needs the network);
# without, seconds and no build. First, the skill's own tests (releases_test.py).
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
fail() { echo "new-tool: $*" >&2; exit 1; }

python3 "$root/.claude/skills/new-tool/releases_test.py" 2>"$dir/test.log" || { cat "$dir/test.log" >&2; fail "releases_test.py failed"; }

# The scaffold clones `main`: give it this commit under that name.
git clone --quiet --bare "$root" "$dir/template.git"
git -C "$dir/template.git" update-ref refs/heads/main "$(git -C "$root" rev-parse HEAD)"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

"$root/.claude/skills/new-tool/scaffold.py" --repo example/my-tool --about "Answers one question." --from "$dir/template.git" "$dir/my-tool"
cd "$dir/my-tool"
[[ -z "$(git status --porcelain)" ]] || fail "the tree isn't clean: $(git status --porcelain)"
[[ "$(git rev-list --count HEAD)" == 1 ]] || fail "expected one commit"
! git grep -nE '(^|[^$])\{\{' || fail "a placeholder is left"
! git grep -niE 'rust-build|kaeawc|\brb[-_]' | grep -v 'tinkworks/lock-rules\|tinkworks/repo-rules\|tinkworks/ci-setup[@#]\|dependency-name: tinkworks/ci-setup$' || fail "a trace of the template is left"
for t in lock-rules release-plan repo-rules; do grep -q "^$t " ci/tools.txt || fail "ci/tools.txt doesn't pin $t"; done
! git grep -nE 'uses: ' -- .github | grep -vE '@[0-9a-f]{40} # v?[0-9]' || fail "an action isn't pinned"

# The release files fit what was scaffolded, and have their pins.
"$root/.claude/skills/new-tool/releases.py" add "$dir/my-tool" >/dev/null
! grep -nE '(^|[^$])\{\{' RELEASING.md .github/workflows/release.yml .github/workflows/green.yml || fail "a placeholder is left in the release files"
grep -q 'scope --base HEAD^1 --head HEAD' .github/workflows/ci.yml || fail "ci.yml can't judge the release's bump pull request alone"
[[ ! -e scripts/bump-scope.py ]] || fail "scripts/bump-scope.py is left: release-plan scope replaced it"
[[ ! -e scripts/ci-result.sh ]] || fail "scripts/ci-result.sh is left: ci-verdict gate replaced it"
grep -q 'run: ci-verdict gate' .github/workflows/ci.yml || fail "ci.yml's gate isn't ci-verdict"
if command -v actionlint >/dev/null; then actionlint; fi

if [[ "${1:-}" == --build ]]; then
  cargo fmt --check
  cargo clippy --quiet --all-targets -- -D warnings
  cargo test --quiet
  # What CI's policy job runs. A first commit has no parent: lock-rules compares it with itself.
  rules=$(scripts/pinned-binary.sh tinkworks/repo-rules)
  "$rules" check
  lock=$(scripts/pinned-binary.sh tinkworks/lock-rules)
  "$lock" --base HEAD --warn duplicate --warn source
fi
echo "new-tool: ok"
