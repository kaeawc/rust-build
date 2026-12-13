#!/usr/bin/env bash
# Test for explain-red-issue.sh, with no network: a fake `gh` that keeps issues in a directory and
# answers the API from saved JSON. Cases: open the issue, one comment per verdict, no issue when the
# workflow is green again or the run was refused, a failed explain job, the red list read from the
# runs (not the issue), two jobs that open an issue at once, and closing when nothing is red.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
no() {
  echo "FAIL: $*" >&2
  : >"$tmp/failed"
}

# gh api <path> [--paginate] [--jq <filter>]: the first line of $FAKE/routes whose glob matches the
# path names the answer. gh issue/label: issues in $FAKE/issues/<n>/{state,body,comments}.
mkdir "$tmp/bin" "$tmp/issues"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$FAKE/calls"
flag() { local f=$1; shift; while (($#)); do if [[ "$1" == "$f" ]]; then echo "$2"; return; fi; shift; done; }
new() {
  local n=$(($(ls "$FAKE/issues" | wc -l) + 10))
  mkdir "$FAKE/issues/$n"
  echo open >"$FAKE/issues/$n/state"
  cat "$1" >"$FAKE/issues/$n/body"
  : >"$FAKE/issues/$n/comments"
  echo "$n"
}
case "$1 ${2:-}" in
  api\ *)
    path=$2 filter=$(flag --jq "$@")
    while read -r glob file; do
      # shellcheck disable=SC2053
      if [[ "$path" == $glob ]]; then
        if [[ -n "$filter" ]]; then exec jq -r "$filter" "$FAKE/$file"; else exec cat "$FAKE/$file"; fi
      fi
    done <"$FAKE/routes"
    if [[ "$path" =~ ^repos/o/r/issues/([0-9]+)/comments ]]; then
      d=$FAKE/issues/${BASH_REMATCH[1]}
      jq -Rs '[split("\u0000")[] | select(. != "") | {body: .}]' "$d/comments" | jq -r "${filter:-.}"
      exit
    fi
    echo "gh: HTTP 404 $path" >&2
    exit 1
    ;;
  "label create") ;;
  "issue list")
    for d in "$FAKE"/issues/*/; do
      if [[ -e "$d/state" && "$(cat "$d/state")" == open ]]; then basename "$d"; fi
    done
    ;;
  "issue create")
    # A job of another workflow opens one just before this one.
    if [[ -e "$FAKE/race" ]]; then rm "$FAKE/race"; echo other >"$FAKE/other"; new "$FAKE/other" >/dev/null; fi
    echo "https://github.com/o/r/issues/$(new "$(flag --body-file "$@")")"
    ;;
  "issue view") cat "$FAKE/issues/$3/body" ;;
  "issue edit") cat "$(flag --body-file "$@")" >"$FAKE/issues/$3/body" ;;
  "issue comment")
    f=$(flag --body-file "$@")
    { if [[ -n "$f" ]]; then cat "$f"; else flag --body "$@"; fi; printf '\0'; } >>"$FAKE/issues/$3/comments"
    ;;
  "issue close")
    echo closed >"$FAKE/issues/$3/state"
    { flag --comment "$@"; printf '\0'; } >>"$FAKE/issues/$3/comments"
    ;;
  *) echo "gh: unexpected $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE=$tmp GH_REPO=o/r EXPLAIN_RED_WORKFLOW=$tmp/explain-red.yml

# The workflows it watches, as explain-red.yml lists them (a trailing comment too).
cat >"$tmp/explain-red.yml" <<'EOF'
on:
  workflow_run:
    workflows:
      - CI
      - Hosts # a comment
    types: [completed]
jobs:
  x:
    steps:
      - Not a workflow
EOF
j=$tmp/json
mkdir "$j"
echo '{"workflows": [{"name": "CI", "id": 7}, {"name": "Hosts", "id": 8}, {"name": "Other", "id": 9}]}' >"$j/workflows"
echo '{"name": "CI", "html_url": "https://github.com/o/r/actions/runs/1"}' >"$j/run-ci"
echo '{"name": "Hosts", "html_url": "https://github.com/o/r/actions/runs/2"}' >"$j/run-hosts"
# Latest finished push runs on main, newest first: a cancelled one doesn't count.
echo '{"workflow_runs": [{"conclusion": "cancelled"}, {"conclusion": "failure"}, {"conclusion": "success"}]}' >"$j/red"
echo '{"workflow_runs": [{"conclusion": "success"}, {"conclusion": "failure"}]}' >"$j/green"
echo '{"workflow_runs": [{"conclusion": "failure"}]}' >"$j/other-red"

# state <CI> <Hosts>: each workflow's runs (red or green); Other is always red and never watched.
state() {
  cat >"$tmp/routes" <<EOF
repos/o/r/actions/workflows?per_page=100 json/workflows
repos/o/r/actions/runs/1 json/run-ci
repos/o/r/actions/runs/2 json/run-hosts
repos/o/r/actions/workflows/7/runs* json/$1
repos/o/r/actions/workflows/8/runs* json/$2
repos/o/r/actions/workflows/9/runs* json/other-red
EOF
}
issue() { "$here/explain-red-issue.sh" "$@" 2>"$tmp/err" || no "exit $?: $*: $(cat "$tmp/err")"; }
has() { grep -qF -- "$2" <<<"$1" || no "$3: no '$2' in:"$'\n'"$1"; }
hasnt() { ! grep -qF -- "$2" <<<"$1" || no "$3: '$2' in:"$'\n'"$1"; }
open_n() {
  for d in "$tmp"/issues/*/; do
    if [[ -e "$d/state" && "$(cat "$d/state")" == open ]]; then basename "$d"; fi
  done | paste -sd' ' -
}
comments() { tr '\0' '\n' <"$tmp/issues/$1/comments" | grep -c "$2" || true; }

printf '%s\n' '## CI is red' 'by @someone' '' '<!-- explain-red verdict: CI culprit abc -->' >"$tmp/r1"
printf '%s\n' '## CI is red again' '' '<!-- explain-red verdict: CI culprit abc -->' >"$tmp/r2"
printf '%s\n' '## CI: new' '' '<!-- explain-red verdict: CI outside def -->' >"$tmp/r3"

# Green again before the report: nothing.
state green green
out=$(issue report 1 "$tmp/r1" success)
has "$out" "CI is not red on main now" "green again"
[[ -z "$(open_n)" ]] || no "green again opened an issue"

# Red: opens the issue, the report as its body, no @mention, the red list from the runs.
state red green
out=$(issue report 1 "$tmp/r1" success)
has "$out" "Opened #10." "open"
body=$(cat "$tmp/issues/10/body")
has "$body" "## CI is red" "body"
hasnt "$body" "by @someone" "mention defused"
has "$body" "Red on main now: CI." "red list"

# The same verdict again: the body changes, no comment. A new verdict: a comment.
issue report 1 "$tmp/r2" success >/dev/null
has "$(cat "$tmp/issues/10/body")" "CI is red again" "body updated"
[[ "$(comments 10 'CI is red again')" == 0 ]] || no "same verdict commented"
issue report 1 "$tmp/r3" success >/dev/null
[[ "$(comments 10 'CI: new')" == 1 ]] || no "new verdict not commented"

# A refused run: nothing posted.
printf '%s\n' '' '**explain-red failed**: refused: run 1 is a pull_request of fork/r:main' >"$tmp/refused"
out=$(issue report 1 "$tmp/refused" failure)
has "$out" "refused" "refused"
hasnt "$(cat "$tmp/issues/10/body")" "refused" "refused not posted"

# Hosts goes red too: the list comes from the runs, not from the issue. A failed explain job and
# no report: the issue still hears of it, with the run's link.
state red red
issue report 2 "$tmp/none" failure https://github.com/o/r/actions/runs/99 >/dev/null
body=$(cat "$tmp/issues/10/body")
has "$body" "explain-red failed**: it wrote no report." "no report"
has "$body" "The explain-red job ended failure: https://github.com/o/r/actions/runs/99" "failed job"
has "$body" "Red on main now: CI,Hosts." "two red"

# CI passes, Hosts is still red: the issue stays open and says so, once.
state green red
out=$(issue close 1)
has "$out" "still red: Hosts" "still red"
has "$(cat "$tmp/issues/10/body")" "Red on main now: Hosts." "list updated"
issue close 1 >/dev/null
[[ "$(comments 10 'Still red')" == 1 ]] || no "still-red said twice"
[[ "$(open_n)" == 10 ]] || no "closed early"

# Hosts passes as well: closed, whatever the issue said.
state green green
out=$(issue close 2)
has "$out" "Closed #10." "close"
[[ -z "$(open_n)" ]] || no "not closed"
has "$(tr '\0' '\n' <"$tmp/issues/10/comments")" "Hosts passed on main (https://github.com/o/r/actions/runs/2): main is green." "close comment"

# Two jobs open an issue at once: the older goes on with this report, the newer is closed.
state red green
: >"$tmp/race"
issue report 1 "$tmp/r1" success >/dev/null
[[ "$(open_n)" == 11 ]] || no "race: open: $(open_n), want 11"
has "$(cat "$tmp/issues/11/body")" "## CI is red" "race: report on the older"
[[ "$(cat "$tmp/issues/12/state")" == closed ]] || no "race: newer not closed"

[[ ! -e "$tmp/failed" ]] || exit 1
echo "explain-red-issue.test.sh: ok"
