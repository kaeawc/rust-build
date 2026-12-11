#!/usr/bin/env bash
# Creates a git worktree for a new branch under one known directory, so several branches can build
# at once. Each worktree keeps its own target/ (see docs/development.md, "Working in several
# worktrees", for why a shared CARGO_TARGET_DIR is not an option).
#
# Usage: scripts/worktree.sh NAME [BASE]
#   NAME  branch name, also the directory name (slashes become dashes)
#   BASE  commit to branch from (default: origin/main)
# The directory is $RB_WORKTREE_ROOT/<dir>, by default ../<repo>-worktrees/<dir> next to this
# checkout.
set -euo pipefail

usage() {
    echo "usage: scripts/worktree.sh NAME [BASE]   (make worktree NAME=... [BASE=...])" >&2
    exit 2
}

name=${1:-}
base=${2:-origin/main}
[[ -n $name ]] || usage
git check-ref-format --branch "$name" >/dev/null 2>&1 || {
    echo "not a valid branch name: $name" >&2
    exit 2
}

top=$(git rev-parse --show-toplevel)
# The main checkout, also when this runs from inside another worktree.
main=$(cd "$(git rev-parse --git-common-dir)/.." && pwd)
root=${RB_WORKTREE_ROOT:-$(dirname "$main")/$(basename "$main")-worktrees}
dir=$root/${name//\//-}

if [[ -e $dir ]]; then
    echo "$dir already exists; reuse it (docs/development.md) or pick another NAME" >&2
    exit 1
fi
if [[ $base == origin/* ]]; then
    git -C "$top" fetch --quiet origin "${base#origin/}" || echo "warning: fetch of $base failed; using the local ref" >&2
fi

mkdir -p "$root"
git -C "$top" worktree add --quiet -b "$name" "$dir" "$base"

echo "worktree: $dir (branch $name from $base)"
if [[ ${RUSTC_WRAPPER:-} == *sccache* ]]; then
    echo "sccache: on (RUSTC_WRAPPER=$RUSTC_WRAPPER); registry dependencies come from the shared cache"
elif command -v sccache >/dev/null; then
    echo "sccache: installed but off; export RUSTC_WRAPPER=sccache so this worktree's first build reuses compiled dependencies"
else
    echo "sccache: not installed; 'make tools' installs it, then export RUSTC_WRAPPER=sccache to share compiled dependencies across worktrees"
fi
