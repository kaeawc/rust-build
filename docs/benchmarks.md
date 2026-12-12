# Benchmarks

This file is the one source of every number rust-build publishes. Each row gives our value, the
date, the machine and the command that reproduces it. The README and other docs only quote rows
from here, by row id. The rules are in [AGENTS.md](../AGENTS.md#benchmarks-and-public-docs).

Values are medians. A row shows how many runs it took and their range. A number from a shared or
CI machine says so in its machine column.

## Machines

| Id | Machine |
| --- | --- |
| `cloud-4` | Claude Code cloud VM: 4 vCPU Intel Xeon @ 2.10 GHz, 15 GiB RAM, Linux 6.18, rustc 1.99.1. A shared host, not a quiet one: load average was 1.7–4.9 during these runs, and server and load generator share its 4 cores. |
| `gha` | GitHub-hosted `ubuntu-latest` runners, as `.github/workflows/ci.yml` uses them: warm `rust-cache`, `ci` profile. |

## Build loop

What you wait for between saving a file and seeing the result.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| B1 | `cargo c` from an empty `target/` (dependencies already downloaded) | 19.5 s | 3 (18.9–19.9 s) | 2026-12-10 | `cloud-4` | `hyperfine --runs 3 --prepare 'cargo clean -q' 'cargo c -q'` |
| B2 | `cargo c` after a one-line edit in `rb-core` | 0.81 s | 5 (0.79–0.83 s) | 2026-12-10 | `cloud-4` | `hyperfine --runs 5 --warmup 1 --prepare 'echo "// bench $RANDOM" >> crates/rb-core/src/lib.rs' --conclude 'git checkout -q -- crates/rb-core/src/lib.rs' 'cargo c -q'` |
| B3 | `cargo t` (every test, nextest) after a one-line edit in `rb-core` | 2.73 s | 5 (2.45–2.83 s) | 2026-12-10 | `cloud-4` | as B2, timing `'cargo t --no-fail-fast'` |
| B4 | CI wall time, push to `main` (jobs run in parallel) | 52 s | 3 (44–99 s) | 2026-12-10 | `gha` | `gh api "repos/kaeawc/rust-build/actions/runs/<id>"`: `updated_at − run_started_at` for the last 3 green `main` runs of `ci.yml` |
| B5 | CI job times: `fmt` · `deny` · `lint` · `test` · `build` | 14 · 15 · 22 · 32 · 47 s | 3 (fmt 13–16, deny 14–16, lint 20–31, test 24–94, build 42–52 s) | 2026-12-10 | `gha` | `gh api "repos/kaeawc/rust-build/actions/runs/<id>/jobs"`: `completed_at − started_at` per job, same 3 runs as B4 |

## Sizes

| Row | Measure | Value | Runs | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| S1 | Rune git dependency on disk once fetched (rev `7a70745`) | 259 MB (112 MB source, 148 MB git objects) | 1 (a size, not a timing) | 2026-12-10 | `cloud-4` | `cd desktop && cargo fetch && du -sh ~/.cargo/git/checkouts/rune-*/7a70745` |
| S2 | Root `target/` of a fresh worktree after `cargo c` | 256 MB (81 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | `git worktree add <dir> origin/main`, then in `<dir>` `cargo c && du -sb target && du -sbc target/*/incremental` |
| S3 | Root `target/` after S2, then building every test (what `cargo t` adds) | 1.19 GB (470 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | as S2, then `cargo nextest run --no-run` |
| S4 | Root `target/` after S3, then a release `rb` | 1.71 GB (609 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | as S3, then `cargo build --release -p rb` |
| S5 | `desktop/target/` of the same worktree after `cargo check --all-targets` | 626 MB | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | in `<dir>/desktop`: `cargo check --all-targets && du -sb target` |

## Runtime

`rb serve` and `rb loadgen` from one release build (`cargo build --release -p rb`), on the same
host, `GET /healthz`, 32 workers, 10 s per run.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| R1 | HTTP/1.1, plaintext | 82,491 req/s, p99 1.08 ms | 3 (80,171–84,750 req/s; p99 1.01–1.15 ms) | 2026-12-10 | `cloud-4` | `rb serve --addr 127.0.0.1:18080` and `rb loadgen -c 32 -d 10s --json --http1 http://127.0.0.1:18080/healthz` |
| R2 | HTTP/2, plaintext (h2c) | 45,206 req/s, p99 1.58 ms | 3 (45,157–46,017 req/s; p99 1.54–1.63 ms) | 2026-12-10 | `cloud-4` | as R1, with `--h2c` instead of `--http1` |
| R3 | HTTP/2 over TLS (ALPN, self-signed) | 43,541 req/s, p99 1.67 ms | 3 (43,277–44,583 req/s; p99 1.59–1.72 ms) | 2026-12-10 | `cloud-4` | `rb serve --addr 127.0.0.1:18443 --self-signed` and `rb loadgen -c 32 -d 10s --json -k https://127.0.0.1:18443/healthz` |

## Where the time goes

A wall time says an operation is slow, not why. `scripts/profile-op.sh <path>` runs one
long-lived `rb serve` seeded with production-sized state (`--seed-users`, cache off so each call
reaches the store) and one persistent HTTP/1.1 connection. It times 1 warm-up call and then 200
calls, recording the host's load, and samples the server with `perf record` for 2 s while one
client loops the operation. `rb profile split` then assigns each on-CPU sample the category of its
nearest mapped frame ([`scripts/profile/categories.txt`](../scripts/profile/categories.txt)) and
drops parked workers. Shares are of on-CPU samples. Time a thread spends asleep is off-CPU, so it
shows only as the gap between the wall time and the CPU split. Each share below is the median
of 3 runs, so a row's shares need not add up to 100%.

Example: `GET /api/users` one page of 20 from the end of the list, with
`cursor = {"v":1,"d":99980}` (P1, P2) or `{"v":1,"d":80}` (P3).

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| P1 | Last page of 100,000 users, before the fix | median 0.182 ms, p90 0.244 ms (N = 200, load 1.69–1.81); own code 60.3%, framework 19.5%, kernel 13.8%, allocator 4.7%, serialization 1.7%, encode 0.3% | 3 (median 0.179–0.236 ms; own code 59.6–61.0%) | 2026-12-12 | `cloud-4` | `scripts/profile-op.sh '/api/users?pageSize=20&cursor=eyJ2IjoxLCJkIjo5OTk4MH0'` at `4e07d98` |
| P2 | As P1, after `MemoryStore::list` binary-searches the cursor | median 0.071 ms, p90 0.094 ms (N = 200, load 1.52–1.62); framework 40.0%, kernel 30.8%, allocator 13.9%, own code 8.6%, serialization 5.0%, encode 0.3% | 3 (median 0.067–0.076 ms; own code 8.5–10.1%) | 2026-12-12 | `cloud-4` | as P1, with the fix |
| P3 | Last page of 100 users, before the fix: the developer-sized state | median 0.074 ms, p90 0.092 ms (N = 200, load 1.35–1.50); framework 39.8%, kernel 29.1%, allocator 14.2%, own code 9.8%, serialization 5.0%, encode 0.4% | 3 (median 0.058–0.077 ms; own code 9.7–10.0%) | 2026-12-12 | `cloud-4` | `USERS=100 scripts/profile-op.sh '/api/users?pageSize=20&cursor=eyJ2IjoxLCJkIjo4MH0'`, as P1 |

What it showed: with 100 users (P3) the route's own code is 10% of CPU and nothing stands out.
With 100,000 users (P1), 60% of the CPU is own code, and the stacks put it under
`MemoryStore::list`, which scanned every user up to the cursor. That cost is invisible at a
developer's inventory and dominant at a production one. A binary search on the ascending ids
(P2) brings a deep page back to the small-store profile and cuts its median 2.6×.

## Not yet measured

Claims here have no number until a row above backs them.

- **A quiet machine.** Every timing above comes from a shared VM or CI. B1–B3 and R1–R3 on a
  developer laptop, with nothing else running, are still to do.
- **What each build choice buys.** The desktop workspace split, `ring` instead of aws-lc, one
  version per crate, minimal features, the `dev` profile's debuginfo settings, the linkers,
  doctests off and the single `e2e` binary each have a "why" in the README but no before/after
  row.
- **sccache across worktrees.** No cold-vs-shared measurement yet.
- **The desktop test build per worktree.** `cd desktop && cargo test --no-run` doesn't link on
  `cloud-4` (no `libxkbcommon`), so `desktop/target/` after tests has no row beside S5.
- **Against golang-build.** No row compares `rb loadgen` with golang-build's `cmd/loadgen` on the
  same host.
- **macOS profiles.** `scripts/profile-op.sh` drives Linux `perf` only. `sample` support,
  and P1–P3 on a quiet machine, are still to do.
- **Library hot paths.** `rb-core`'s rate limiter, kv store, id generators and stats have no
  microbenchmarks.
- **The tunnel.** No throughput or latency row for raw or multiplexed mode.
