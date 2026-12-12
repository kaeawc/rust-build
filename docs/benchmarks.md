# Benchmarks

This file is the one source of every number rust-build publishes. Each row gives our value, the
date, the machine and the command that reproduces it. The README and other docs only quote rows
from here, by row id. The rules are in [AGENTS.md](../AGENTS.md#benchmarks-and-public-docs).

Values are medians. A row shows how many runs it took and their range. A number from a shared or
CI machine says so in its machine column.

## Machines

| Id | Machine |
| --- | --- |
| `cloud-4` | Claude Code cloud VM: 4 vCPU Intel Xeon @ 2.10 GHz, 15 GiB RAM, Linux 6.18, rustc 1.99.1. A shared host, not a quiet one: load average was 1.7–4.9 during the B and R runs (P rows give their own), and server and load generator share its 4 cores. |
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

## Per-operation profiles

Where one operation's time goes, by category, so the first optimization goes where the time is
([docs/profiling.md](profiling.md)). `scripts/profile-op.sh` runs one `rb serve` from the
`profiling` build with 100,000 generated users and the users cache off (`--seed-users 100000
--users-cache-ttl 0s`). One persistent HTTP/1.1 connection over loopback makes 1 warm-up call,
then 200 timed calls per run. Then `perf record` samples the server for 2 s (999 Hz, DWARF call
graphs) during a tight loop of the same call. Value is the median of the 3 runs' medians and
p90s. The split is each category's median share of the server's on-CPU samples, idle workers
dropped. Shares under 0.2% are left out.

What the bench fakes: the user store is the in-memory one, not Postgres. Client and server share
the host's 4 cores.

| Row | Measure | Value (median · p90) | Runs (range) | Load (1 min) | Category split | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| P1 | `users.list`, last page (20 users after id 99,980), `MemoryStore::list` scanning from the first user (before #30) | 0.548 · 0.804 ms | 3 × 200 calls (median 0.356–0.549, p90 0.494–0.994 ms) | 0.97–0.99 | own code 47.8% · kernel 17.6% · http framework 16.5% · serialization 6.8% · async runtime 6.7% · allocator 5.2% · tracing 0.4% · encode 0.2% | 2026-12-12 | `cloud-4` | `scripts/profile-op.sh users.list pageSize=20 cursor=eyJ2IjoxLCJkIjo5OTk4MH0` |
| P2 | `users.list`, first page, same store as P1 | 0.164 · 0.456 ms | 3 × 200 calls (median 0.127–0.183, p90 0.290–0.578 ms) | 1.12–1.13 | kernel 29.2% · http framework 27.9% · serialization 14.6% · async runtime 11.6% · allocator 11.6% · own code 4.8% · tracing 0.5% · encode 0.4% | 2026-12-12 | `cloud-4` | `scripts/profile-op.sh users.list pageSize=20` |
| P3 | As P1, with `MemoryStore::list` finding the page start by binary search (#30) | 0.188 · 0.338 ms | 3 × 200 calls (median 0.130–0.193, p90 0.237–0.420 ms) | 1.40–1.97 | kernel 30.9% · http framework 27.0% · serialization 12.6% · allocator 11.8% · async runtime 10.6% · own code 4.8% · tracing 0.5% · encode 0.2% | 2026-12-12 | `cloud-4` | as P1 |
| P4 | As P2, with the binary search | 0.133 · 0.200 ms | 3 × 200 calls (median 0.119–0.143, p90 0.188–0.253 ms) | 1.13–1.22 | kernel 31.1% · http framework 27.1% · serialization 13.5% · allocator 11.0% · async runtime 10.5% · own code 5.8% · tracing 0.7% · encode 0.2% | 2026-12-12 | `cloud-4` | as P2 |

P1 against P2 is the profile that found the cost. With 5 users, the default seed, the last page
and the first page look the same. With 100,000 users, own code was 47.8% of the last page and
4.8% of the first: the store walked every user before the cursor. After the fix (P3), own code is
4.8% of the last page too, and the median went from 0.548 to 0.188 ms. P3's runs had a higher
load average than P4's (1.40–1.97 against 1.13–1.22), so P3 against P4 is not a clean comparison.
What is left is the HTTP stack and the kernel's loopback path, which no change to the store
moves.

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
- **Library hot paths.** `rb-core`'s rate limiter, kv store, id generators and stats have no
  microbenchmarks.
- **The tunnel.** No throughput or latency row for raw or multiplexed mode.
- **Profiles against Postgres and on macOS.** P1–P4 use the in-memory store and Linux `perf`. The
  same operation against `PgUserStore`, and the script's macOS path (`sample` and
  `inferno-collapse-sample`), have no row yet.
