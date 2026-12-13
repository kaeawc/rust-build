#!/usr/bin/env bash
# The workspace crates' build artifacts, cached per main commit (docs/ci.md "Caches").
# `Swatinem/rust-cache` restores dependencies only, so a PR job rebuilt every workspace crate
# even when it changed one. This keeps the members' artifacts in a small entry of their own.
#
#   workspace-cache.sh pack <dir>      after the build: members' artifacts + the checkout's file list
#   workspace-cache.sh unpack <dir>    after rust-cache's restore: extract, then date the sources
#
# Cargo rebuilds a path crate when a source file is newer than its artifact, and a checkout dates
# every file now, so restored artifacts alone would always rebuild. unpack dates each tracked file
# whose content is the one the entry was built from (same `git ls-files -s` mode and blob) to an
# old time, and leaves the rest, changed or new, at the checkout's time: newer than any artifact,
# so cargo rebuilds what they feed. Dating everything old would hide a changed file behind an
# artifact built later, and cargo would reuse a stale build without a word.
#
# It extracts nothing (a full workspace build, as without the cache) when a manifest, the lockfile,
# `.cargo/` or rust-toolchain.toml differs from the entry's commit: those change how crates build,
# not only what they compile.
set -euo pipefail
export LC_ALL=C

usage() { echo "usage: workspace-cache.sh pack|unpack <dir>" >&2; exit 2; }
[[ $# -eq 2 ]] || usage
mode=$1 dir=$2
target=${CARGO_TARGET_DIR:-target}
# Before any artifact: 2000-01-01 UTC.
old=946684800

case $mode in
  pack)
    command -v jq >/dev/null || { echo "workspace-cache: jq is required" >&2; exit 1; }
    mkdir -p "$dir"
    rm -f "$dir/files" "$dir/ws.tar"
    # Package names (fingerprint and build dirs) and target names (deps files), hyphens as cargo
    # writes them: `rb-core-<hash>` in .fingerprint, `librb_core-<hash>.rlib` in deps.
    names=$(cargo metadata --no-deps --format-version 1 --offline \
      | jq -r '.packages[] | .name, (.name | gsub("-"; "_")), (.targets[].name | gsub("-"; "_"))' | sort -u)
    re=$(paste -sd'|' <<<"$names")
    # Profile directories: target/<profile> and target/<triple>/<profile>, the ones cargo marks with
    # a .fingerprint directory.
    list=$(cd "$target" 2>/dev/null && find . -mindepth 2 -maxdepth 3 -type d -name .fingerprint \
      | while read -r fp; do
          p=${fp%/.fingerprint}
          find "$p/.fingerprint" "$p/build" "$p/deps" -mindepth 1 -maxdepth 1 2>/dev/null \
            | grep -E "/(\.fingerprint|build)/($re)-[0-9a-f]{16}\$|/deps/(lib)?($re)-[0-9a-f]{16}(\.[a-z]+)?\$" || true
        done)
    if [[ -z "$list" ]]; then
      echo "workspace-cache: no workspace artifacts under $target" >&2
      exit 1
    fi
    # pax keeps sub-second mtimes: truncated, an artifact could look older than a dependency built
    # in the same second, and cargo would rebuild it.
    tar -C "$target" --format=posix -cf "$dir/ws.tar" -T - <<<"$list"
    # The index, less files the worktree has changed: those were built from content no blob names,
    # so unpack sees them as changed.
    git ls-files -s | grep -vFf <(git ls-files -m | sed 's/^/\t/') >"$dir/files" || true
    echo "workspace-cache: packed $(wc -l <<<"$list") entries, $(du -h "$dir/ws.tar" | cut -f1)"
    ;;
  unpack)
    if [[ ! -f "$dir/ws.tar" || ! -f "$dir/files" ]]; then
      echo "workspace-cache: no entry; the workspace builds in full"
      exit 0
    fi
    # The index, and the worktree's own changes on top: a file edited after checkout counts as changed.
    now=$(git ls-files -s)
    edited=$(git ls-files -m)
    # Paths whose mode or content differs, or that exist on one side only.
    changed=$( (comm -3 <(sort "$dir/files") <(sort <<<"$now") | sed 's/^\t//' | cut -f2-; printf '%s\n' "$edited") | grep . | sort -u || true)
    if grep -qE '(^|/)Cargo\.(toml|lock)$|^\.cargo/|^rust-toolchain\.toml$' <<<"$changed"; then
      echo "workspace-cache: a manifest, the lockfile, .cargo/ or the toolchain changed; the workspace builds in full"
      exit 0
    fi
    mkdir -p "$target"
    tar -C "$target" -xf "$dir/ws.tar"
    # Unchanged files to the old date; changed and new ones keep the checkout's.
    comm -23 <(git ls-files | sort) <(printf '%s\n' "$changed" | sort) \
      | tr '\n' '\0' | xargs -0 -r touch -c -h -d "@$old"
    echo "workspace-cache: restored; $(grep -c . <<<"$changed" || true) tracked files differ from the entry's commit"
    ;;
  *) usage ;;
esac
