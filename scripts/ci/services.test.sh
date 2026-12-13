#!/usr/bin/env bash
# services.sh against a fake `docker`: start returns while the runs are still going, with its
# output captured (a backgrounded run that kept the step's stdout would hold the step open); wait
# passes once both are healthy, and fails by name on a failed run, an unhealthy or stopped
# container, or the deadline.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
# Releasing the fakes first: a blocked `docker run` exits instead of outliving the test.
trap 'touch "$tmp/go"; sleep 0.2; rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# `docker run` blocks until $tmp/go exists (or $tmp is gone), then exits with $tmp/rc.<name>
# (default 0). `docker inspect` prints $tmp/state.<name> (default "running healthy").
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
t=$FAKE_DOCKER
case $1 in
  run)
    name=$4
    echo "$*" >"$t/args.$name"
    while [[ ! -e "$t/go" ]]; do
      [[ -d "$t" ]] || exit 1
      sleep 0.05
    done
    echo "pulled $name"
    exit "$(cat "$t/rc.$name" 2>/dev/null || echo 0)"
    ;;
  inspect) cat "$t/state.${4}" 2>/dev/null || echo running healthy ;;
  rm) echo "$3" >>"$t/removed" ;;
  logs) echo "log of $2" ;;
esac
EOF
chmod +x "$tmp/bin/docker"
export FAKE_DOCKER=$tmp RUNNER_TEMP=$tmp PATH="$tmp/bin:$PATH"
fail() { echo "FAIL: $*" >&2; exit 1; }
svc() { "$here/services.sh" "$@"; }
reset() { rm -f "$tmp"/go "$tmp"/rc.* "$tmp"/state.* "$tmp"/args.* "$tmp"/removed; }
# Lets the runs finish and waits until both have recorded their exit code.
release() {
  touch "$tmp/go"
  for _ in $(seq 600); do
    [[ -f "$tmp/ci-services/ci-postgres.rc" && -f "$tmp/ci-services/ci-valkey.rc" ]] && return
    sleep 0.05
  done
  fail "runs did not finish"
}

# start returns, output captured, while both runs are blocked. Should it wait for them, the
# watchdog releases them after 10 s (a cap, not a measurement) and the check below fails.
reset
(
  for _ in $(seq 200); do
    [[ -e "$tmp/started" || ! -d "$tmp" ]] && exit
    sleep 0.05
  done
  touch "$tmp/watchdog" "$tmp/go"
) &
out=$(svc start 17) || fail "start: $out"
touch "$tmp/started"
[[ ! -e "$tmp/watchdog" ]] || fail "start held the step until the runs finished"
[[ "$out" == "services.sh: starting postgres:17 and valkey/valkey:8" ]] || fail "start output: $out"
release
out=$(svc wait) || fail "wait: $out"
[[ "$out" == "services.sh: healthy" ]] || fail "wait output: $out"
grep -q -- '-p 5432:5432 .* pg_isready -U rb -h localhost .* postgres:17$' "$tmp/args.ci-postgres" ||
  fail "postgres args: $(cat "$tmp/args.ci-postgres")"
grep -q -- '-p 6379:6379 .* valkey/valkey:8$' "$tmp/args.ci-valkey" || fail "valkey args"
# A rerun replaces containers left from an earlier one.
[[ "$(sort "$tmp/removed" | tr '\n' ' ')" == "ci-postgres ci-valkey " ]] || fail "no rm -f before run"

# A failed run fails wait at once, with its output, before the deadline (20 s, a cap).
reset
echo 1 >"$tmp/rc.ci-valkey"
svc start 15 >/dev/null
release
if out=$(SERVICES_WAIT=20 svc wait 2>&1); then fail "wait passed with a failed run"; fi
grep -q 'ci-valkey failed' <<<"$out" || fail "names the failed run: $out"
grep -q 'pulled ci-valkey' <<<"$out" || fail "shows its output: $out"

# Unhealthy, or stopped before its first health check, fails at once.
reset
echo running unhealthy >"$tmp/state.ci-postgres"
svc start 16 >/dev/null
release
if out=$(SERVICES_WAIT=20 svc wait 2>&1); then fail "wait passed unhealthy"; fi
grep -q 'ci-postgres unhealthy' <<<"$out" || fail "names unhealthy: $out"
reset
echo exited starting >"$tmp/state.ci-valkey"
svc start 16 >/dev/null
release
if out=$(SERVICES_WAIT=20 svc wait 2>&1); then fail "wait passed a stopped container"; fi
grep -q 'ci-valkey stopped' <<<"$out" || fail "names stopped: $out"

# Still starting at the deadline: fails, naming who.
reset
echo running starting >"$tmp/state.ci-postgres"
svc start 18 >/dev/null
release
if out=$(SERVICES_WAIT=0 svc wait 2>&1); then fail "wait passed while starting"; fi
grep -q 'not healthy after 0s: ci-postgres (starting)$' <<<"$out" || fail "deadline message: $out"

# Usage errors.
if out=$(SERVICES_WAIT=2m svc wait 2>&1); then fail "wait took SERVICES_WAIT=2m"; fi
grep -q "SERVICES_WAIT is whole seconds, not '2m'" <<<"$out" || fail "SERVICES_WAIT message: $out"
rm -rf "$tmp/ci-services"
if svc wait 2>/dev/null; then fail "wait before start"; fi
if svc start 2>/dev/null; then fail "start without a major"; fi
echo "services.sh: ok"
