#!/usr/bin/env bash
# The workspace crates' build artifacts, cached per main commit (docs/ci.md "Caches").
# The dependencies' entry is saved once per Cargo.lock, so a PR job that had only that would rebuild
# every workspace crate even when it changed one. This keeps the members' artifacts in a small entry
# of their own.
#
#   workspace-cache.sh pack <dir>      after the build: members' artifacts + the checkout's file list
#   workspace-cache.sh unpack <dir>    after the dependencies' restore: extract, then date the sources
#   workspace-cache.sh trim            before the dependencies are saved: delete all else from target/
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

usage() { echo "usage: workspace-cache.sh pack|unpack <dir> | trim" >&2; exit 2; }
mode=${1-} dir=${2-}
case $mode in
  trim) [[ $# -eq 1 ]] || usage ;;
  *) [[ $# -eq 2 ]] || usage ;;
esac
target=${CARGO_TARGET_DIR:-target}
# Before any artifact: 2000-01-01 UTC.
old=946684800

# Profile directories: target/<profile> and target/<triple>/<profile>, relative to target/. Since
# cargo 1.100 each unit has a directory of its own in one of them, build/<package>/<16 hex>/, with
# its fingerprint/ and its out/ (rlib, rmeta, test or bin executable, build script output); a
# profile directory is one that holds such a fingerprint/. (Up to 1.99 the units were spread over
# .fingerprint/, build/ and deps/, which matches nothing here: an empty list fails pack.)
profiles() {
  (cd "$target" 2>/dev/null && find . -mindepth 5 -maxdepth 6 -type d -name fingerprint) \
    | grep -E '^\./([^/]+/)?[^/]+/build/[^/]+/[0-9a-f]{16}/fingerprint$' \
    | sed -E 's#/build/[^/]+/[0-9a-f]{16}/fingerprint$##' | sort -u || true
}

# The members' unit directories in every profile directory, relative to target/.
members() {
  command -v jq >/dev/null || { echo "workspace-cache: jq is required" >&2; exit 1; }
  # Package names, as cargo names the unit directories: build/rb-core/<hash>.
  local names re
  names=$(cargo metadata --no-deps --format-version 1 --offline | jq -r '.packages[].name' | sort -u) || exit 1
  re=$(paste -sd'|' - <<<"$names")
  profiles | while read -r p; do
    (cd "$target" && find "$p/build" -mindepth 2 -maxdepth 2 -type d 2>/dev/null) \
      | grep -E "/build/($re)/[0-9a-f]{16}\$" || true
  done
}

case $mode in
  pack)
    mkdir -p "$dir"
    rm -f "$dir/files" "$dir/ws.tar"
    list=$(members)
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
  trim)
    # The dependencies' artifacts stay, those of an older lockfile too. Not the members', which
    # the entry would keep as they were on this commit, and nothing that tests, docs or tools wrote.
    [[ -d "$target" ]] || exit 0
    list=$(members)
    [[ -z "$list" ]] || (cd "$target" && tr '\n' '\0' <<<"$list" | xargs -0 rm -rf)
    keep=$(profiles)
    find "$target" -mindepth 1 -maxdepth 2 ! -name CACHEDIR.TAG ! -name .rustc_info.json | while read -r path; do
      rel=./${path#"$target"/}
      # A profile directory, what leads to one, or what is in one (next).
      grep -qE "^$rel(/|\$)" <<<"$keep" || grep -qxF "${rel%/*}" <<<"$keep" || rm -rf "$path"
    done
    while read -r p; do
      [[ -z "$p" ]] || {
        # Only the units: not the uplifted binaries, examples/, incremental/ or the lock files.
        find "$target/$p" -mindepth 1 -maxdepth 1 ! -name build -exec rm -rf {} +
        # A member's package directory, empty now.
        find "$target/$p/build" -mindepth 1 -maxdepth 1 -type d -empty -delete
      }
    done <<<"$keep"
    echo "workspace-cache: trimmed $target to $(du -sh "$target" | cut -f1) of dependencies"
    ;;
  *) usage ;;
esac
