#!/usr/bin/env bash
# Profiles one capability-table operation against production-sized state, and splits its time into
# categories (own code, HTTP framework, serialization, allocator, kernel…). See docs/profiling.md.
#
#   scripts/profile-op.sh <method> [key=value ...]
#   scripts/profile-op.sh users.list pageSize=20 cursor=<cursor>
#
# 1. Builds `rb` with the `profiling` cargo profile (release + symbols + line tables).
# 2. Starts one `rb serve` with PROFILE_USERS generated users (default 100000) and the users
#    cache off (PROFILE_CACHE_TTL, default 0s), so the store path runs on every call.
# 3. One persistent connection: PROFILE_WARMUP untimed calls (default 1), then PROFILE_CALLS timed
#    ones (default 200), reported as median and p90 with the host's 1-minute load average.
# 4. A tight loop of the operation while the server is sampled for PROFILE_SECS (default 2):
#    `perf record` on Linux, `sample` on macOS (folded with inferno-collapse-sample).
# 5. `rb profile categorize` on the stacks (PROFILE_MAP overrides the built-in category map).
#
# Output lands in PROFILE_OUT (default target/profile/<method>): timing.json, the raw samples and
# categories.md. Needs `perf` (Linux, PERF=… to pick one) or `sample` + `inferno-collapse-sample`
# (macOS: `cargo install inferno`).
set -euo pipefail

if [ $# -lt 1 ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
  [ $# -ge 1 ] && exit 0 || exit 2
fi
method=$1
shift

users=${PROFILE_USERS:-100000}
calls=${PROFILE_CALLS:-200}
warmup=${PROFILE_WARMUP:-1}
secs=${PROFILE_SECS:-2}
ttl=${PROFILE_CACHE_TTL:-0s}
port=${PROFILE_PORT:-18089}
perf=${PERF:-perf}
for v in "$users" "$calls" "$warmup" "$secs" "$port"; do
  case "$v" in '' | *[!0-9]*) echo "profile-op: PROFILE_USERS, _CALLS, _WARMUP, _SECS and _PORT are integers" >&2; exit 2 ;; esac
done

root=$(cd "$(dirname "$0")/.." && pwd)
out=${PROFILE_OUT:-$root/target/profile/$method}
mkdir -p "$out"
url="http://127.0.0.1:$port"

os=$(uname -s)
case "$os" in
  Linux) command -v "$perf" >/dev/null || { echo "profile-op: no \`$perf\` (install linux-tools or set PERF)" >&2; exit 1; } ;;
  Darwin)
    command -v sample >/dev/null || { echo "profile-op: no \`sample\` (Xcode command line tools)" >&2; exit 1; }
    command -v inferno-collapse-sample >/dev/null || { echo "profile-op: no inferno-collapse-sample (cargo install inferno)" >&2; exit 1; }
    ;;
  *) echo "profile-op: sampling is wired for Linux (perf) and macOS (sample), not $os" >&2; exit 1 ;;
esac

echo "profile-op: building rb (profiling profile)" >&2
cargo build --quiet --profile profiling -p rb --manifest-path "$root/Cargo.toml"
rb=$root/target/profiling/rb

pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

"$rb" --log warn serve --addr "127.0.0.1:$port" --seed-users "$users" --users-cache-ttl "$ttl" &
server=$!
pids+=("$server")

# Ready when a call answers; the deadline is by the clock, not a count of polls.
deadline=$(($(date +%s) + 30))
until "$rb" --log error profile call --url "$url" admin.traffic --warmup 0 -n 1 >/dev/null 2>&1; do
  kill -0 "$server" 2>/dev/null || { echo "profile-op: rb serve exited" >&2; exit 1; }
  [ "$(date +%s)" -lt "$deadline" ] || { echo "profile-op: rb serve not ready after 30s" >&2; exit 1; }
  sleep 0.2
done

load() { uptime | sed 's/.*load averages\{0,1\}: *//' | cut -d' ' -f1 | tr -d ','; }

load_before=$(load)
"$rb" --log error profile call --url "$url" "$method" "$@" --warmup "$warmup" -n "$calls" --json >"$out/timing.json"
load_after=$(load)
echo "$method on $users users, 1-min load $load_before → $load_after, $(uname -sm): $(cat "$out/timing.json")" | tee "$out/summary.txt" >&2

# The tight loop outlasts the sampler on both ends.
"$rb" --log error profile call --url "$url" "$method" "$@" --warmup 0 --loop "$((secs + 2))s" --json >"$out/loop.json" &
pids+=("$!")
sleep 1
case "$os" in
  Linux)
    "$perf" record --quiet -F 999 --call-graph dwarf -p "$server" -o "$out/perf.data" -- sleep "$secs" 2>/dev/null
    "$perf" script -i "$out/perf.data" 2>/dev/null >"$out/stacks.txt"
    ;;
  Darwin)
    sample "$server" "$secs" -file "$out/sample.txt" >/dev/null 2>&1
    inferno-collapse-sample "$out/sample.txt" >"$out/stacks.txt"
    ;;
esac
wait "${pids[1]}" || true

map_args=()
[ -n "${PROFILE_MAP:-}" ] && map_args=(--map "$PROFILE_MAP")
"$rb" --log error profile categorize "${map_args[@]+"${map_args[@]}"}" <"$out/stacks.txt" | tee "$out/categories.md"
echo "profile-op: tight loop $(cat "$out/loop.json")" >&2
echo "profile-op: wrote $out" >&2
