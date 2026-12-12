#!/usr/bin/env bash
# Test for labels.sh against a gh stand-in that serves one page of labels and logs every write.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail=0
no() { echo "FAIL: $*" >&2; fail=1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# Page 1: `bug` matches the file, `blocked` has an old color, `question` isn't in the file.
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"labels?per_page=100&page=1 "*)
    printf 'bug\td73a4a\tSomething doesn'"'"'t work as documented\nblocked\t000000\told\nquestion\tcccccc\tq\n' ;;
  *"labels?per_page=100&page="*) ;;
  *) echo "$*" >>"$LOG" ;;
esac
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" LOG="$tmp/log"

out=$("$here/labels.sh" --dry-run owner/repo)
[[ ! -e "$LOG" ]] || no "--dry-run wrote: $(cat "$LOG")"
grep -qx 'ok bug' <<<"$out" || no "a matching label is left alone: $out"
grep -qx 'update blocked' <<<"$out" || no "a changed label is updated: $out"
grep -qx 'create needs-decision' <<<"$out" || no "a missing label is created: $out"
grep -q question <<<"$out" && no "a label outside the file is never touched: $out"

"$here/labels.sh" owner/repo >/dev/null
grep -q '^api -X PATCH repos/owner/repo/labels/blocked --silent -f color=b60205 ' "$LOG" || no "PATCH: $(cat "$LOG")"
grep -q '^api -X POST repos/owner/repo/labels --silent -f name=no-changelog -f color=ededed ' "$LOG" || no "POST: $(cat "$LOG")"
grep -qE '(labels/|name=)(bug|question)( |$)' "$LOG" && no "only missing or changed labels are written: $(cat "$LOG")"

[[ $fail == 0 ]] && echo "labels.sh: ok"
exit $fail
