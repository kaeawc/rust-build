#!/usr/bin/env bash
# Runs a command (by default the test suite) and fails if it leaves anything behind:
#   - a directory or file in the temp dir whose name starts with `rb-` (rb_testkit::PREFIX) that
#     wasn't there before;
#   - a process still running in the command's session once it has exited (Linux: the command
#     runs under `setsid`, so a process that `process_group(0)` or a dropped `sh` orphaned keeps
#     the session id and is found).
#
#   scripts/leak-check.sh                 # cargo nextest run --workspace
#   scripts/leak-check.sh cargo test -p rb-testkit
#
# Exit status: the command's, if it failed; else 3 on a leak; else 0. Leaked processes are listed
# and then killed, so one check doesn't feed the next. Another process creating `rb-*` entries in
# the same temp dir at the same time (a second worktree's test run) shows up as a leak: run it
# alone. See AGENTS.md, "Tests leave nothing behind".
set -uo pipefail

tmp=${TMPDIR:-/tmp}
tmp=${tmp%/}
(($# > 0)) || set -- cargo nextest run --workspace

list_tmp() { find "$tmp" -mindepth 1 -maxdepth 1 -name 'rb-*' 2>/dev/null | LC_ALL=C sort; }

before=$(mktemp)
after=$(mktemp)
trap 'rm -f "$before" "$after"' EXIT
list_tmp >"$before"

status=0
if [[ $(uname -s) == Linux ]] && command -v setsid >/dev/null; then
  # setsid forks when it is already a group leader, so ask the new session's leader for its id;
  # --wait keeps our exit status the command's.
  sidfile=$(mktemp)
  setsid --wait sh -c 'ps -o sid= -p $$ > "$0"; exec "$@"' "$sidfile" "$@" || status=$?
  sid=$(tr -d ' ' <"$sidfile")
  rm -f "$sidfile"
  [[ -n $sid ]] || { echo "leak-check: couldn't read the session id" >&2; exit 2; }
  # Zombies (already exited, not yet reaped by init) don't count.
  leaked=$(ps -e -o sid=,stat=,pid=,args= | awk -v sid="$sid" '$1 == sid && $2 !~ /^Z/ { $1 = ""; $2 = ""; print }')
else
  echo "leak-check: process check needs Linux and setsid; checking temp dirs only" >&2
  "$@" || status=$?
  leaked=
fi

list_tmp >"$after"
new_tmp=$(LC_ALL=C comm -13 "$before" "$after")

leak=0
if [[ -n $new_tmp ]]; then
  echo "leak-check: left in $tmp:" >&2
  while IFS= read -r line; do echo "  $line" >&2; done <<<"$new_tmp"
  leak=1
fi
if [[ -n $leaked ]]; then
  echo "leak-check: still running in the command's session (now killed):" >&2
  while IFS= read -r line; do echo " $line" >&2; done <<<"$leaked"
  awk '{ print $1 }' <<<"$leaked" | xargs -r kill -KILL 2>/dev/null
  leak=1
fi

if ((status != 0)); then
  exit "$status"
fi
if ((leak)); then
  exit 3
fi
echo "leak-check: nothing left behind" >&2
