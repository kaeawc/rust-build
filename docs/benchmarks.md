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
| `gha` | GitHub-hosted `ubuntu-latest` runners (shared machines), as `.github/workflows/ci.yml` uses them: warm `rust-cache`, `ci` profile. |
| `cloud-4b` | Claude Code cloud VM: 4 vCPU Intel Xeon @ 2.30 GHz, 15 GiB RAM, Linux 6.18, rustc 1.99.1 (default linker: rust-lld). A shared host, not a quiet one: load average 0.5–4.0 during these runs. GitHub API calls from it go through an HTTPS proxy. |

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

## CI wall time

Where a pull request's CI time goes, from a week of this repository's runs (2026-12-05 to
2026-12-12: 162 runs of CI, Web, Miri and Release; 843 jobs). Fetch with
`tools/ci-spikes/scripts/fetch-ci.sh <dir> 2026-12-05`, then `stages.py`, `wall.py` and
`logsplit.py <dir>` from the same directory. Stage times come from the job steps (whole seconds)
and, for toolchain, cache restore, compile and test execution, from the job logs (sub-second).
Green runs only; "warm" means `rust-cache` restored a full match. Analysis in
[ci-in-one-second.md](research/ci-in-one-second.md).

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| C1 | PR wall time, `ci.yml`: run created to last job done | 50.5 s | 40 (34–99 s, p90 88 s) | 2026-12-12 | `gha` | `wall.py <dir>` |
| C2 | PR wall time, `web.yml` (the slowest PR workflow) | 75 s | 41 (50–213 s, p90 160 s) | 2026-12-12 | `gha` | `wall.py <dir>` |
| C3 | Floor of a GitHub-hosted job: fastest run-created-to-job-done of any job; job queue time | 5 s fastest; queue 2 s median | 843 jobs (queue p90 5 s) | 2026-12-12 | `gha` | `wall.py <dir>`; queue is `started_at − created_at` per job |
| C4 | PR `test` job, whole job | 32 s | 40 (23–64 s) | 2026-12-12 | `gha` | `stages.py <dir>` |
| C5 | PR `test` job by stage, warm: queue · set up · checkout · toolchain install · cache restore (185 MB) · compile · test execution · cache save · upload and teardown | 2 · 1.5 · 1 · 8.6 · 3.6 · 7.4 · 1.1 · 0 · 1 s | 36–40 (toolchain 6.6–10.8, restore 1.9–8.5, compile 5.3–10.3, tests 0.2–2.3 s) | 2026-12-12 | `gha` | `stages.py <dir>` and `logsplit.py <dir>` |
| C6 | Workspace units the warm PR `test` job recompiles (dependencies come from the cache, workspace crates never do) | 12 of 12 workspace units, 0 dependencies | 36 | 2026-12-12 | `gha` | `logsplit.py <dir>`: `Compiling` lines under the checkout |
| C7 | PR `build` job (the usual critical path): release compile of `rb` | 23.9 s of a 41.5 s job | 36 (16.2–26.4 s) | 2026-12-12 | `gha` | `logsplit.py <dir>` |
| C8 | PR `e2e` job (Web): Playwright browser install step | 23 s of a 71 s job | 41 (up to 166 s) | 2026-12-12 | `gha` | `stages.py <dir>` step table |
| C9 | Push to main, `ci.yml` wall time (how long main's backstop takes to judge a merge, before coalescing) | 52 s | 13 (37–107 s, p90 98 s) | 2026-12-12 | `gha` | `wall.py <dir>` |

## CI work, locally

The PR `test` job's commands on one machine, cold and warm (main at `36342b5`). Script:
`OUT=<dir> tools/ci-spikes/scripts/local-bench.sh` from a clean worktree; summarize with
`python3 -I tools/ci-spikes/scripts/hf.py <dir>/*.json`. `T` below is
`cargo nextest run --locked --cargo-profile ci --profile ci` with `CARGO_INCREMENTAL=0`, as CI runs it.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| L1 | `T` from an empty `target/` (dependencies downloaded) | 34.6 s | 3 (33.6–35.3 s) | 2026-12-12 | `cloud-4b` | `hyperfine --runs 3 --prepare 'cargo clean -q' T` |
| L2 | `T` with dependencies built and workspace crates not ("CI-warm", what `rust-cache` restores) | 10.5 s | 5 (10.0–11.2 s) | 2026-12-12 | `cloud-4b` | as L1 with `--prepare 'cargo clean -q --profile ci -p <each workspace crate>'` |
| L3 | `T` with nothing to rebuild | 3.07 s | 5 (2.99–3.45 s) | 2026-12-12 | `cloud-4b` | `hyperfine --runs 5 --warmup 1 T` |
| L4 | Test execution alone (nextest's `Summary`) | 2.15 s | 5 (2.04–2.42 s) | 2026-12-12 | `cloud-4b` | `T`, five times, `grep 'Summary \['` |
| L5 | Slowest single test (`e2e::version_decides_release_skip_or_dry_run`, which runs release scripts against scratch git repositories) | 1.18 s | 5 (1.06–1.21 s) | 2026-12-12 | `cloud-4b` | `T`, then the largest `time` in `target/nextest/ci/junit.xml` |
| L6 | `T` after a one-line edit: `rb-core` · `rb-tokens` | 9.37 · 7.63 s | 5 each (9.00–10.13 · 7.51–8.86 s) | 2026-12-12 | `cloud-4b` | as B2, timing `T` |
| L7 | CI-warm `cargo test --no-run --timings`: whole build; the `rb` app's bin, bin tests and `e2e` (in parallel, at the end) | 7.3 s; 3.8–4.0 s each | 1 (a breakdown, not a comparison) | 2026-12-12 | `cloud-4b` | `cargo test --no-run --locked --profile ci --workspace --timings` after L2's prepare; read `UNIT_DATA` in `target/cargo-timings/cargo-timing.html` |
| L8 | Cold `cargo test --no-run --timings`: whole build; `rustls` (opt-level 2 in dev); first workspace crate starts at | 30.9 s; 15.4 s; 12.0 s | 1 (a breakdown, not a comparison) | 2026-12-12 | `cloud-4b` | as L7 after `cargo clean` |
| L9 | CI-warm `T` by linker: bfd · lld · mold | 10.78 · 9.40 · 10.05 s | 5 each (10.35–11.41 · 8.96–10.09 · 9.05–10.91 s) | 2026-12-12 | `cloud-4b` | as L2 with `RB_LD=bfd`, `lld`, `mold` through `tools/ci-spikes/scripts/timed-cc` as the linker |
| L10 | Time spent linking in one CI-warm build (15 links, summed): bfd · lld · mold | 6.72 · 1.50 · 1.49 s | 6 each (6.36–7.14 · 1.41–1.72 · 1.26–1.81 s) | 2026-12-12 | `cloud-4b` | L9's runs, `RB_LINKLOG` written by `timed-cc` |
| L11 | Toolchain install from nothing (`rustup toolchain install 1.99.1 --profile minimal -c clippy,rustfmt`) | 10.0 s | 3 (9.7–13.7 s) | 2026-12-12 | `cloud-4b` | `hyperfine --runs 3 --prepare 'rm -rf <home>' 'env RUSTUP_HOME=<home> rustup toolchain install …'` |
| L12 | `cargo fmt --all --check` · `cargo deny --locked check` (advisory DB already fetched) · CI-warm `cargo clippy --all-targets --profile ci` | 0.21 · 0.59 · 2.53 s | 5 · 5 · 3 (0.19–0.22 · 0.52–0.65 · 2.16–2.77 s) | 2026-12-12 | `cloud-4b` | `local-bench.sh` |
| L13 | Always-warm machine (dev profile, incremental on, `cargo nextest run`) after a one-line edit: `rb-core`, all tests · `rb-tokens`, all tests · `rb-tokens`, impacted packages only | 4.58 · 3.91 · 4.08 s | 5 each (4.23–5.26 · 3.56–4.16 · 3.76–4.31 s) | 2026-12-12 | `cloud-4b` | `local-bench.sh`, last block |

## Fast-check spikes

Throwaway prototypes in `tools/ci-spikes` (its own workspace, not built by CI): `cargo build
--release` there, then the commands below from a checkout of main at `36342b5`.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| K1 | `test` job input key from git blob ids (`git ls-tree -r`, 164 inputs of 243 tracked files, SHA-256 over the list): warm · page cache dropped | 3.08 · 14.3 ms | 20 · 5 (2.95–3.50 · 13.7–16.7 ms) | 2026-12-12 | `cloud-4b` | `hyperfine -N ci-key`; cold with `--prepare 'sync; echo 3 > /proc/sys/vm/drop_caches'` |
| K2 | The same key reading and hashing every input file instead: warm · page cache dropped | 4.39 · 24.8 ms | 20 · 5 (4.13–5.67 · 24.5–28.4 ms) | 2026-12-12 | `cloud-4b` | as K1, `ci-key --read-files` |
| K3 | Verify an Ed25519 attestation of `(key, checks, tools, result)` in a fresh process (ring) | 1.27 ms | 50 (1.16–1.90 ms) | 2026-12-12 | `cloud-4b` | `hyperfine -N 'attest verify <pub> <sig> <key> fmt,lint,test <tools>'` |
| K4 | GitHub REST through `gh`: recursive tree of a commit · a commit's check runs · `gh --version` (process floor) | 310 · 338 · 30 ms | 10 each (299–393 · 319–381 · 29–35 ms) | 2026-12-12 | `cloud-4b` | `hyperfine -N 'gh api repos/kaeawc/rust-build/git/trees/<tree>?recursive=1 --silent' …` |
| K5 | Tests that read repository files at run time, and the distinct paths they read | 17 of 119 tests; 162 paths (107 under `crates/`, 32 `apps/`, 10 `scripts/`, 7 `desktop/`, 3 `sql/`, `README.md`, `docs/benchmarks.md`, `Cargo.toml`) | 1 (a census, not a timing) | 2026-12-12 | `cloud-4b` | `OUT=<dir> tools/ci-spikes/scripts/trace-reads.sh` (strace of `T`) |
| K6 | Share of tests a classifier selects, over main's 37 commits and 3 open PRs, median: crate graph only · crate graph, anything else outside a crate = everything · crate graph plus traced run-time reads | 3% · 95% · 82% | 40 changes (a replay, not a timing) | 2026-12-12 | `cloud-4b` | as K5, with every `<parent>..<commit>` of main and `<merge-base>..<head>` of PRs 97, 78, 84 |
| K7 | Changes where the crate-graph-only classifier skips a test that reads a changed file at run time | 17 of 40 | 40 (a replay) | 2026-12-12 | `cloud-4b` | as K6 |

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

Claims with no number yet are listed in [benchmarks-pending.md](benchmarks-pending.md), a file of
independent bullets that merges without conflicts.
