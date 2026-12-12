#!/usr/bin/env bash
# Creates the release workflow's environments, instead of clicking through Settings: `release`
# and `crates-io`, each deployable only from branch `main` and tags `v*`. Safe to rerun.
#
#   scripts/release/setup-github.sh [owner/repo]
#
# Needs gh with admin on the repository. The HOMEBREW_TAP_TOKEN secret is still added by hand
# (README "Releases"), since this script never handles a secret.
set -euo pipefail
repo=${1:-${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}}

for env in release crates-io; do
  gh api -X PUT "repos/$repo/environments/$env" --silent \
    -F "deployment_branch_policy[protected_branches]=false" \
    -F "deployment_branch_policy[custom_branch_policies]=true"
  have=$(gh api "repos/$repo/environments/$env/deployment-branch-policies" \
    --jq '.branch_policies[] | "\(.type // "branch") \(.name)"')
  for want in "branch main" "tag v*"; do
    if grep -qxF -- "$want" <<<"$have"; then continue; fi
    gh api -X POST "repos/$repo/environments/$env/deployment-branch-policies" --silent \
      -f "type=${want%% *}" -f "name=${want#* }"
  done
  echo "$env: $(gh api "repos/$repo/environments/$env/deployment-branch-policies" \
    --jq '[.branch_policies[] | "\(.type // "branch") \(.name)"] | join(", ")')"
done
