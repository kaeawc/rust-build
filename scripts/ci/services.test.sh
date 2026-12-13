#!/usr/bin/env bash
# services.sh against a fake `docker`: start returns while the runs are still going, wait passes
# once both are healthy, and fails by name on a failed run, an unhealthy container or the deadline.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# `docker run` blocks until $tmp/go exists, then exits with $tmp/rc.<name> (default 0).
# `docker inspect` prints $tmp/health.<name> (default healthy).
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
t=$FAKE_DOCKER
case $1 in
  run)
    name=$4
    echo "$*" >"$t/args.$name"
    while [[ ! -e "$t/go" ]]; do sleep 0.05; done
    echo "pulled $name"
    exit "$(cat "$t/rc.$name" 2>/dev/null || echo 0)"
    ;;
  inspect) cat "$t/health.${4}" 2>/dev/null || echo healthy ;;
  logs) echo "log of $2" ;;
esac
EOF
chmod +x "$tmp/bin/docker"
export FAKE_DOCKER=$tmp RUNNER_TEMP=$tmp PATH="$tmp/bin:$PATH"
fail() { echo "FAIL: $*" >&2; exit 1; }
svc() { timeout 30 "$here/services.sh" "$@"; }
reset() { rm -f "$tmp"/go "$tmp"/rc.* "$tmp"/health.* "$tmp"/args.*; }
# Lets the runs finish and waits until both have recorded their exit code.
release() {
  touch "$tmp/go"
  for _ in $(seq 600); do
    [[ -f "$tmp/rb-services/rb-postgres.rc" && -f "$tmp/rb-services/rb-valkey.rc" ]] && return
    sleep 0.05
  done
  fail "runs did not finish"
}

# start returns while both runs are blocked; wait finishes once they are released.
reset
svc start 17 >/dev/null || fail "start did not return"
[[ ! -e "$tmp/go" && ! -e "$tmp/rb-services/rb-postgres.rc" ]] || fail "start waited for a run"
release
out=$(svc wait) || fail "wait: $out"
[[ "$out" == "services.sh: healthy" ]] || fail "wait output: $out"
grep -q -- '-p 5432:5432 .* postgres:17$' "$tmp/args.rb-postgres" || fail "postgres args: $(cat "$tmp/args.rb-postgres")"
grep -q -- '-p 6379:6379 .* valkey/valkey:8$' "$tmp/args.rb-valkey" || fail "valkey args"

# A failed run fails wait at once, with its output, before the deadline.
reset
echo 1 >"$tmp/rc.rb-valkey"
svc start 15 >/dev/null
release
if out=$(SERVICES_WAIT=600 svc wait 2>&1); then fail "wait passed with a failed run"; fi
grep -q 'rb-valkey failed' <<<"$out" || fail "names the failed run: $out"
grep -q 'pulled rb-valkey' <<<"$out" || fail "shows its output: $out"

# Unhealthy fails at once; starting past the deadline names who.
reset
echo unhealthy >"$tmp/health.rb-postgres"
svc start 16 >/dev/null
release
if out=$(SERVICES_WAIT=600 svc wait 2>&1); then fail "wait passed unhealthy"; fi
grep -q 'rb-postgres unhealthy' <<<"$out" || fail "names unhealthy: $out"
reset
echo starting >"$tmp/health.rb-postgres"
svc start 18 >/dev/null
release
if out=$(SERVICES_WAIT=0 svc wait 2>&1); then fail "wait passed while starting"; fi
grep -q 'not healthy after 0s: rb-postgres (starting)$' <<<"$out" || fail "deadline message: $out"

# Usage errors.
rm -rf "$tmp/rb-services"
if svc wait 2>/dev/null; then fail "wait before start"; fi
if svc start 2>/dev/null; then fail "start without a major"; fi
echo "services.sh: ok"
