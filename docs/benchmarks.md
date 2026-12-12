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
| B6 | Desktop: clean `cargo test --no-run` (dependencies already downloaded), before → after `[profile.test.package."*"] opt-level = 0` | 264.2 s → 75.4 s wall; 966 → 245 CPU-s (user + sys) | 3 each, interleaved (before 260.2–265.6 s, 961–975 CPU-s; after 74.8–78.3 s, 230–245 CPU-s) | 2026-12-12 | `cloud-4` | in `desktop/`, with `libxkbcommon-dev libwayland-dev` installed and `CARGO_INCREMENTAL=0`, per manifest: `cargo clean -q && time cargo test --no-run -q` (bash `time`: real, user + sys) |
| B7 | Desktop: `cargo test` after B6's build (5 headless view and backend tests), before → after | 0.27 s → 0.43 s | 3 each (before 0.26–0.28 s; after 0.42–0.45 s) | 2026-12-12 | `cloud-4` | as B6, then `time cargo test -q` |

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
