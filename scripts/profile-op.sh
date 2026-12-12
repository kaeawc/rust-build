#!/usr/bin/env bash
# Per-operation profile: where one operation's wall time goes, against production-sized state.
#
#   scripts/profile-op.sh '/api/users?pageSize=20'            # an rb-server route
#   USERS=100000 CALLS=200 scripts/profile-op.sh '/api/users'  # knobs below
#
# One long-lived `rb serve` seeded with $USERS synthetic users (cache off, so every call reaches
# the store), and one persistent client connection. It prints:
#   1. timing: 1 warm-up call, then $CALLS sequential calls: median, p90, N and the 1-minute load
#      average, so a row says how busy the host was;
#   2. a category table: a $SECONDS_PERF s `perf record` of the server while a single client loops
#      the operation, split by `rb profile split` with scripts/profile/categories.txt.
# Paste both into docs/benchmarks.md ("Where the time goes"), with the date, machine and command.
#
# Linux only (perf). macOS `sample` support is not written yet. Needs `perf` and
# kernel.perf_event_paranoid <= 1 (or root). The build is `--profile profiling` (release + line
# tables) so frames have names.
set -euo pipefail

OP="${1:?usage: scripts/profile-op.sh <path, e.g. /api/users?pageSize=20>}"
USERS="${USERS:-100000}"
CALLS="${CALLS:-200}"
SECONDS_PERF="${SECONDS_PERF:-2}"
PORT="${PORT:-18089}"
PERF="${PERF:-perf}"
OUT="${OUT:-target/profile-op}"

cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Linux ]]; then
	echo "profile-op: needs Linux perf; macOS sample support is not written yet" >&2
	exit 2
fi
command -v "$PERF" >/dev/null || { echo "profile-op: $PERF not found (set PERF=/path/to/perf)" >&2; exit 2; }

cargo build -q --profile profiling -p rb
RB=target/profiling/rb
mkdir -p "$OUT"
URL="http://127.0.0.1:$PORT$OP"

"$RB" --log warn serve --addr "127.0.0.1:$PORT" --seed-users "$USERS" --users-cache-ttl 0s &
SERVER=$!
trap 'kill "$SERVER" 2>/dev/null || true' EXIT
# Ready when it answers (the store is built before the listener binds).
for _ in $(seq 1 200); do
	"$RB" --log error get "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break
	kill -0 "$SERVER" 2>/dev/null || { echo "profile-op: server exited" >&2; exit 1; }
	sleep 0.05
done

# 1. Timing: warm-up, then N calls on one HTTP/1.1 connection.
"$RB" --log error get "$URL" >/dev/null
LOAD="$(cut -d' ' -f1 /proc/loadavg)"
"$RB" --log error loadgen -c 1 --http1 -n "$CALLS" -d 600s --json "$URL" 2>/dev/null >"$OUT/timing.json"
python3 - "$OUT/timing.json" "$LOAD" <<'PY'
import json, sys
t = json.load(open(sys.argv[1]))
print(f"op {t['url']}: median {t['p50Ms']:.3f} ms, p90 {t['p90Ms']:.3f} ms, N={t['total']}, errors={t['errors']}, load {sys.argv[2]}")
PY

# 2. Categories: a tight loop of the operation while perf samples the server.
"$RB" --log error loadgen -c 1 --http1 -d "$((SECONDS_PERF + 2))s" --json "$URL" >/dev/null 2>&1 &
LOOP=$!
sleep 1 # let the loop reach steady state
"$PERF" record -q -F 999 --call-graph dwarf,16384 -p "$SERVER" -o "$OUT/perf.data" -- sleep "$SECONDS_PERF" 2>/dev/null
wait "$LOOP" || true
"$PERF" script --no-inline -i "$OUT/perf.data" 2>/dev/null >"$OUT/perf.txt"
"$RB" profile split --map scripts/profile/categories.txt "$OUT/perf.txt"
echo "(raw: $OUT/perf.txt; timing: $OUT/timing.json)"
