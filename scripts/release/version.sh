#!/usr/bin/env bash
# version.sh: what this release.yml run does, as key=value lines for $GITHUB_OUTPUT. The pinned
# release-plan (scripts/ci/pinned-binary.sh, https://github.com/kaeawc/release-plan) decides `mode`
# and prints why, version, tag and prerelease. This says which event it was and adds what follows
# from the mode: label, sha, epoch, publish, retention.
# Env: EVENT, REF_TYPE, REF_NAME (github.*), BEFORE (push only: the commit main was at before the
# push), HEAD_REF (pull_request only: the PR's branch; the checkout is its merge commit). Needs the
# whole history and every tag.
# Fails, with no mode, when release-plan can't decide: it never guesses a missing fact.
set -euo pipefail
cd "$(dirname "$0")/../.."
plan=$(scripts/ci/pinned-binary.sh kaeawc/release-plan)

# The internal pins, and the manifests below, have the workspace version.
manifests=()
manifests+=(desktop/Cargo.toml) # strip:desktop
"$plan" check ${manifests[@]+"${manifests[@]}"} >&2 || {
  echo "::error::can't release: run scripts/release/set-version.sh to make the versions agree" >&2
  exit 1
}

case "${EVENT:-}/${REF_TYPE:-}" in
  push/tag) event=(tag "$REF_NAME") ;;
  push/branch) event=(push --before "$BEFORE") ;;
  # HEAD^1 is the main GitHub merged the PR into. The event's base.sha can be older, and then other
  # people's changes count as the PR's. The build paths are the files that decide how a release is
  # built; one that no longer exists is an error.
  pull_request/*)
    event=(pr --branch "$HEAD_REF" --base "HEAD^1"
      --build-path .github/workflows/release.yml
      --build-path scripts/release/
      --build-path ci/Dockerfile
      --build-path .dockerignore)
    ;;
  workflow_dispatch/*) event=(manual) ;;
  *) echo "::error::version.sh: no rule for EVENT=${EVENT:-} REF_TYPE=${REF_TYPE:-}" >&2; exit 2 ;;
esac
decision=$("$plan" "${event[@]}")

field() { sed -n "s/^$1=//p" <<<"$decision"; }
version=$(field version)
sha=$(git rev-parse HEAD)
if [[ "$(field mode)" == release ]]; then
  publish=true label=$version retention=7
else
  publish=false label="$version-dev.$(date -u +%Y%m%d).${sha:0:7}" retention=14
fi
cat <<OUT
$decision
label=$label
sha=$sha
epoch=$(git log -1 --format=%ct)
publish=$publish
retention=$retention
OUT
