#!/usr/bin/env bash
# Runs the pinned ci-verdict binary (version in ci/tools.txt, sums in ci/tools.sha256), leaving
# the caller's working directory alone.
#
#   scripts/ci/verdict.sh plan [--check NAME]...   # one line of JSON, or NAME=true|false per --check
#   scripts/ci/verdict.sh kani                    # kani=<crates> for the event
#   scripts/ci/verdict.sh <subcommand> [args...]
#
# A pull request's checkout is the merge commit (fetch-depth: 2), so its change is HEAD^1..HEAD.
# Any other event runs every check. A ci-verdict on PATH at the pinned version (the action puts
# one there) is used as it is; otherwise the binary is downloaded into target/tools.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)

version=$(cd "$root" && scripts/ci/tools.sh version ci-verdict)
if command -v ci-verdict >/dev/null && [[ "$(ci-verdict --version 2>/dev/null || true)" == "ci-verdict $version" ]]; then
  bin=$(command -v ci-verdict)
else
  bin=$(cd "$root" && scripts/ci/pinned-binary.sh tinkworks/ci-verdict)
fi

cd "$root"
case "${1:-}" in
  plan)
    shift
    case " $* " in
      *" --paths "* | *" --all "* | *" --base "*) exec "$bin" plan "$@" ;;
    esac
    if [[ "${EVENT:-}" == pull_request ]]; then
      exec "$bin" plan --base HEAD^1 "$@"
    else
      exec "$bin" plan --all "$@"
    fi
    ;;
  kani)
    shift
    case " $* " in
      *" --paths "* | *" --all "* | *" --base "*) exec "$bin" kani "$@" ;;
    esac
    if [[ "${EVENT:-}" == *_dispatch ]]; then
      exec "$bin" kani --all "$@"
    elif [[ "${EVENT:-}" == push ]] && ! git rev-parse -q --verify HEAD^1 >/dev/null; then
      # A repository's first commit has no parent: every tracked file is new.
      exec "$bin" kani --paths <(git ls-files -z) "$@"
    else
      exec "$bin" kani --base HEAD^1 --event "${EVENT:-}" "$@"
    fi
    ;;
  *)
    exec "$bin" "$@"
    ;;
esac
