#!/usr/bin/env bash
# Postgres and Valkey for CI's `integration` job, started by a step rather than as job services.
# A service container starts before the job's first step, so its image pull and health checks
# delay everything after it, even on a PR that changes no Rust. Started in the background, they
# overlap the toolchain, cache restore and compile instead.
#
#   scripts/ci/services.sh start <postgres-major>   pull and start both; returns at once
#   scripts/ci/services.sh wait                     until both are healthy
#
# Same images, credentials, ports and health checks as the `services:` block this replaced, except
# that Postgres is checked over TCP: the image's first-start setup server listens on the Unix
# socket only, so a TCP answer comes from the real server. Containers: ci-postgres, ci-valkey
# (`start` replaces any left from an earlier run). `wait` fails as soon as a `docker run` fails or
# a container stops or turns unhealthy, else after SERVICES_WAIT seconds (default 120), naming the
# containers that aren't healthy.
set -euo pipefail

dir=${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ci-services
names=(ci-postgres ci-valkey)

# One container: `docker run` (which pulls first), its output and exit code kept for `wait`.
launch() {
  local name=$1 rc=0
  shift
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" "$@" >"$dir/$name.log" 2>&1 || rc=$?
  # Renamed into place: `wait` never reads a half-written code.
  echo "$rc" >"$dir/$name.rc.tmp"
  mv "$dir/$name.rc.tmp" "$dir/$name.rc"
}

start() {
  local major=${1:?usage: services.sh start <postgres-major>}
  rm -rf "$dir"
  mkdir -p "$dir"
  # Backgrounded with every stream redirected, so the step ends now and the runs carry on.
  launch ci-postgres -p 5432:5432 \
    -e POSTGRES_USER=rb -e POSTGRES_PASSWORD=rb -e POSTGRES_DB=rb \
    --health-cmd "pg_isready -U rb -h localhost" --health-interval 2s --health-timeout 5s --health-retries 30 \
    "postgres:$major" </dev/null >/dev/null 2>&1 &
  launch ci-valkey -p 6379:6379 \
    --health-cmd "valkey-cli ping" --health-interval 2s --health-timeout 5s --health-retries 30 \
    valkey/valkey:8 </dev/null >/dev/null 2>&1 &
  echo "services.sh: starting postgres:$major and valkey/valkey:8"
}

status() {
  local name=$1
  if [[ -f "$dir/$name.rc" && "$(cat "$dir/$name.rc")" != 0 ]]; then
    echo failed
  elif [[ -f "$dir/$name.rc" ]]; then
    # A container that stopped before its first health check still reads "starting": go by state.
    local out state health
    out=$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' "$name" 2>/dev/null) || out=missing
    read -r state health <<<"$out"
    case $state in
      running) echo "$health" ;;
      created | missing) echo "$state" ;;
      *) echo stopped ;;
    esac
  else
    echo pulling
  fi
}

wait_healthy() {
  [[ -d "$dir" ]] || { echo "services.sh: wait before start" >&2; exit 1; }
  local limit=${SERVICES_WAIT:-120} name st pending
  [[ "$limit" =~ ^[0-9]+$ ]] || { echo "services.sh: SERVICES_WAIT is whole seconds, not '$limit'" >&2; exit 2; }
  local deadline=$((SECONDS + limit))
  while :; do
    pending=()
    for name in "${names[@]}"; do
      st=$(status "$name")
      case $st in
        healthy) ;;
        failed | unhealthy | stopped)
          echo "services.sh: $name $st" >&2
          cat "$dir/$name.log" >&2
          docker logs "$name" 2>&1 | tail -20 >&2 || true
          exit 1
          ;;
        *) pending+=("$name ($st)") ;;
      esac
    done
    ((${#pending[@]} == 0)) && { echo "services.sh: healthy"; return; }
    if ((SECONDS >= deadline)); then
      echo "services.sh: not healthy after ${limit}s: ${pending[*]}" >&2
      for name in "${names[@]}"; do docker logs "$name" 2>&1 | tail -20 >&2 || true; done
      exit 1
    fi
    sleep 0.5
  done
}

case ${1:-} in
  start) start "${2:-}" ;;
  wait) wait_healthy ;;
  *)
    echo "usage: services.sh start <postgres-major> | wait" >&2
    exit 2
    ;;
esac
