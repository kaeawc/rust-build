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
| `m3max-busy` | Apple M3 Max (16 CPUs), 128 GiB RAM, macOS 26.6.2, rustc 1.99.1. A busy machine, not a quiet one: self-hosted CI runners were building on it, so compare the variants in a row with each other, not with other machines. |
| `vm-4` | Lima VM limited to 4 vCPU and 16 GiB RAM on an Apple M3 Max laptop: Ubuntu 24.04 arm64, rustc 1.99.1, lld. Shaped like a GitHub-hosted runner, but with faster cores of another architecture: the same CI-warm `test` command takes 5.10 s here (U10) and about 8.5 s on `gha` (compile plus tests, C5). Three VMs ran at once, and unrelated CI jobs shared the host. |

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
| B8 | `cargo test --workspace --no-run` after a one-line edit in `rb-core`: dev `codegen-units = 16` (now the default) against cargo's default (256 units for our incremental crates, 16 for dependencies) | 1.81 s (cargo's default: 4.04 s) | 15 each, 5 rounds alternated (16: 1.03–4.10 s; default: 1.99–8.78 s); 16 units had the lower median in every round; load 57–66 on 16 CPUs | 2026-12-12 | `m3max-busy` | on `2588060` (before the change): `CARGO_BUILD_JOBS=16 scripts/bench-variants.sh -r 5 -n 3 -p 'echo "// b $RANDOM" >> crates/rb-core/src/lib.rs' -c 'git checkout -q -- crates/rb-core/src/lib.rs' -- 'cargo test --workspace --no-run -q' -- RB_DEFAULT=1 CARGO_PROFILE_DEV_CODEGEN_UNITS=16` (`RB_DEFAULT=1` sets nothing) |
| B9 | Every test binary rebuilt after touching `rb-core` (all features), by linker: rust-lld (the x86_64 Linux default) · mold 2.30 | 3.26 · 3.48 s | 5 each, interleaved (3.07–3.43 · 3.24–4.53 s) | 2026-12-12 | `cloud-4` | `touch crates/rb-core/src/lib.rs && cargo test --workspace --all-features --no-run -q`, mold with `RUSTFLAGS='-C link-arg=-fuse-ld=mold'`, each in its own warm target dir |

## Sizes

| Row | Measure | Value | Runs | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| S1 | Rune git dependency on disk once fetched (rev `7a70745`) | 259 MB (112 MB source, 148 MB git objects) | 1 (a size, not a timing) | 2026-12-10 | `cloud-4` | `cd desktop && cargo fetch && du -sh ~/.cargo/git/checkouts/rune-*/7a70745` |
| S2 | Root `target/` of a fresh worktree after `cargo c` | 256 MB (81 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | `git worktree add <dir> origin/main`, then in `<dir>` `cargo c && du -sb target && du -sbc target/*/incremental` |
| S3 | Root `target/` after S2, then building every test (what `cargo t` adds) | 1.19 GB (470 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | as S2, then `cargo nextest run --no-run` |
| S4 | Root `target/` after S3, then a release `rb` | 1.71 GB (609 MB `incremental/`) | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | as S3, then `cargo build --release -p rb` |
| S5 | `desktop/target/` of the same worktree after `cargo check --all-targets` | 626 MB | 1 (a size, not a timing) | 2026-12-11 | `cloud-4` | in `<dir>/desktop`: `cargo check --all-targets && du -sb target` |
| S6 | Root `target/` of a fresh clone after `scripts/check.sh` in low-disk mode (fmt, clippy, deny, every test built and run; 2 build jobs) | 629 MB (no `incremental/`) | 1 (a size, not a timing) | 2026-12-12 | `cloud-4` | `RB_LOW_DISK=1 RB_LOW_DISK_MEM_KB=4194304 scripts/check.sh && du -sb target` |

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

## One target at a time

How long one named thing takes: one crate, one test, one fast PR check. Dependencies are built and
nothing else is. U1–U9 and U11 come from `tools/ci-spikes/scripts/one-target-bench.sh <group>`, run from a clean
checkout of main at `6b34723`; an edit there is a real function-body change.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| U1 | Type-check one crate after editing a function in it: `rb-core` · `rb` | 0.098 · 0.225 s | 10 each (0.091–0.144 · 0.210–0.320 s) | 2026-12-12 | `vm-4` | `one-target-bench.sh dev` |
| U2 | Type-check the whole workspace after editing a function in `rb-core` · with nothing changed | 0.60 · 0.12 s | 10 each (0.55–0.81 · 0.12–0.80 s) | 2026-12-12 | `vm-4` | as U1 |
| U3 | Compile and run one unit test after editing a function in its crate: `rb-core` · `rb` | 0.32 · 0.45 s | 10 each (0.24–0.63 · 0.39–0.70 s) | 2026-12-12 | `vm-4` | as U1 |
| U4 | Compile and run one e2e test after editing: the test file · the app · `rb-core` | 0.63 · 0.67 · 1.19 s | 10 each (0.51–0.78 · 0.60–0.78 · 1.08–2.30 s) | 2026-12-12 | `vm-4` | as U1 |
| U5 | Clippy, all targets, after editing a function: `rb-core` alone · `rb` alone · workspace after `rb-core` | 0.23 · 0.44 · 1.06 s | 10 each (0.20–0.27 · 0.41–0.54 · 0.90–6.07 s) | 2026-12-12 | `vm-4` | `one-target-bench.sh lint` |
| U6 | A whole fast PR check, all parts at once (rustfmt on the file, `check-unsafe.sh`, clippy on the crate, all the crate's unit tests): `rb-core` changed · `rb` changed | 0.30 · 0.46 s | 10 each (0.29–0.38 · 0.43–0.50 s) | 2026-12-12 | `vm-4` | `one-target-bench.sh pr` |
| U7 | One test under the `ci` profile as it is (incremental off): `rb-core` unit · `rb` unit · e2e after a test edit · e2e after an `rb-core` edit | 1.04 · 0.83 · 1.83 · 3.37 s | 10 each (0.76–1.28 · 0.71–0.92 · 1.67–2.05 · 3.17–4.77 s) | 2026-12-12 | `vm-4` | `one-target-bench.sh ci` |
| U8 | As U7 with incremental on | 0.24 · 0.38 · 0.53 · 1.02 s | 10 each (0.22–0.38 · 0.36–0.38 · 0.48–0.63 · 0.97–1.89 s) | 2026-12-12 | `vm-4` | as U7 (`CARGO_PROFILE_CI_INCREMENTAL=true`) |
| U9 | One test right after a checkout (every source file has a new mtime, contents unchanged), `ci` profile, `rb-core` unit · `rb` unit · e2e: incremental off; on | 0.75 · 2.09 · 3.33 s; 0.21 · 0.66 · 0.86 s | 10 each (0.69–0.92 · 1.92–2.93 · 3.08–3.51; 0.21–0.22 · 0.62–0.79 · 0.81–2.31 s) | 2026-12-12 | `vm-4` | `one-target-bench.sh checkout` |
| U10 | `T` (above) with dependencies built and workspace crates not, to compare this machine with `gha` | 5.10 s | 3 (5.04–5.11 s) | 2026-12-12 | `vm-4` | as L2 |
| U11 | Test build cache, incremental off · on: size (zstd) and time to unpack | 132 MB, 0.44 s · 291 MB, 0.85 s | 10 each (0.44–0.46 · 0.84–1.99 s) | 2026-12-12 | `vm-4` | as U7 |
| U12 | Run one already-built test, no cargo: `rb-core` unit · e2e | 2.2 · 5.1 ms | 20 each (2.1–2.5 · 4.7–5.2 ms) | 2026-12-12 | `m3max-busy` | `hyperfine -N --warmup 1 --runs 20 '<test binary in target/debug/deps> <test path> --exact'` |
| U13 | One e2e test after an `rb-core` edit, in a target directory with about 4,400 files in `deps` · with about 235,000 leftover files | 1.36 · 3.33 s | 7 each (1.29–1.38 · 3.18–3.43 s) | 2026-12-12 | `m3max-busy` | `cargo test -p rb --test e2e <test> -- --exact` with a new `CARGO_TARGET_DIR`, then with a long-used one |
| U14 | Check one crate in a generated 10,000-crate workspace: cargo, nothing to do · rustc called directly, after an edit | 10.05 s · 24.7 ms | 5 · 20 (10.02–10.34 s · 24.4–25.5 ms) | 2026-12-12 | `m3max-busy` | `hyperfine 'cargo check -p k9999'`; the rustc command line from `cargo check -vv` |
| U15 | Build every test binary with nothing changed: `web/dist` missing (a fresh checkout) · present | 850 · 389 ms | 5 each (787–944 · 358–417 ms) | 2026-12-12 | `m3max-busy` | `hyperfine --runs 5 --warmup 1 'cargo nextest run --no-run'`, then again after `mkdir web/dist` |
| U16 | CI's static checks on one large file: actionlint on `ci.yml` · shellcheck on `publish.sh` · rustfmt on `e2e.rs`; `cargo deny check`, whole graph | 105 · 67 · 29 ms; 651 ms | 10 · 10 · 20 · 7 (86–130 · 65–70 · 28–30 · 603–1059 ms) | 2026-12-12 | `m3max-busy` | `hyperfine --warmup 1` on `actionlint .github/workflows/ci.yml`, `shellcheck scripts/release/publish.sh`, `rustfmt --check --edition 2024 apps/rb/tests/e2e.rs` (the toolchain's own binary), `cargo deny --locked check` |

## Where an operation's time goes

`scripts/profile-op.sh` ([how it works](development.md#where-an-operations-time-goes)): one release
`rb serve` (named frames from its symbols; release strips line tables), seeded with `-u` users; per operation, 200 timed calls over one
keep-alive connection from a Python client (the client's time is included, the same for every
operation), then 2 s of `perf record` on the server while the operation runs back to back. Shares
are of on-CPU samples, by the first categorized frame from the leaf; the four largest are listed.
Each row is 3 runs: the value is the median of the run medians (and p90s), the range is the run
medians'.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| O1 | `GET /healthz`, 50,000 users | median 0.106 ms, p90 0.130 ms; kernel 63% · hyper 13% · routing and middleware 12% · async runtime 9% | 3 × 200 calls (0.086–0.108 ms); load 0.5–1.1 | 2026-12-12 | `cloud-4b` | `scripts/profile-op.sh -u 50000 healthz users-page users-deep users-create`, 3 times |
| O2 | `GET /api/users?pageSize=20` (first page, from the users cache), 50,000 users | median 0.100 ms, p90 0.139 ms; kernel 55% · routing and middleware 17% · hyper 14% · async runtime 6% | 3 × 200 calls (0.095–0.108 ms); load 0.5–1.1 | 2026-12-12 | `cloud-4b` | as O1 |
| O3 | A page near the end of 50,000 users (a new cursor per call, so the cache misses), before the store change | median 0.194 ms, p90 0.256 ms; kernel 33% · store 26% · routing and middleware 12% · hyper 11% | 3 × 200 calls (0.154–0.213 ms); load 0.5–1.1 | 2026-12-12 | `cloud-4b` | as O1, with `crates/rb-server/src/store.rs` from `52a4d2d` (main before this change) |
| O4 | `POST /api/users`, 50,000 users | median 0.109 ms, p90 0.143 ms; kernel 61% · routing and middleware 12% · async runtime 11% · hyper 10% | 3 × 200 calls (0.102–0.116 ms); load 0.5–1.1 | 2026-12-12 | `cloud-4b` | as O1 |
| O5 | As O3, 500,000 users, before the store change | median 0.922 ms, p90 1.077 ms; store 80% · kernel 9% · routing and middleware 4% · async runtime 3% | 3 × 200 calls (0.709–0.951 ms); load 1.6–2.4 | 2026-12-12 | `cloud-4b` | `scripts/profile-op.sh -u 500000 users-deep`, 3 times, with `store.rs` as in O3 |
| O6 | As O5, after: `MemoryStore::list` binary-searches for the cursor | median 0.127 ms, p90 0.156 ms; kernel 46% · routing and middleware 16% · hyper 13% · async runtime 6%; store 3% | 3 × 200 calls (0.103–0.128 ms); load 1.4–1.6 | 2026-12-12 | `cloud-4b` | `scripts/profile-op.sh -u 500000 users-deep`, 3 times |
| O7 | As O3, after the store change | median 0.112 ms, p90 0.143 ms; kernel 50% · routing and middleware 15% · hyper 12% · async runtime 8%; store 2% | 3 × 200 calls (0.097–0.124 ms); load 1.3–1.6 | 2026-12-12 | `cloud-4b` | `scripts/profile-op.sh -u 50000 users-deep`, 3 times |

## CLI start-up

One release `rb` (`cargo build --release -p rb`), each command run as a fresh process with no shell
(hyperfine `-N`), 3 rounds of 200 runs after 20 warm-up runs. `/bin/true` is the process floor on
the same host. Load average was 1.1–1.7. See [CLI cold start](development.md#cli-cold-start).

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| P1 | `rb --version`, against `/bin/true` | 1.97 ms (`/bin/true` 1.13 ms) | 600 (1.63–4.76 ms; `/bin/true` 0.88–7.51 ms) | 2026-12-12 | `cloud-4b` | `scripts/cli-start.sh` |
| P2 | `rb token issue --sub bench` (a short synchronous command) | 2.06 ms | 600 (1.64–4.82 ms) | 2026-12-12 | `cloud-4b` | `scripts/cli-start.sh` |
| P3 | `rb call` with no method (builds the capability table, lists it) | 2.71 ms | 600 (2.09–7.55 ms) | 2026-12-12 | `cloud-4b` | `scripts/cli-start.sh` |
| P4 | clap's share of P2: the first `Cli::try_parse_from` in a fresh process | 0.25 ms (repeated in one process: 80 µs, 5 runs of 2,000, 78–102 µs) | 200 (0.21–0.82 ms) | 2026-12-12 | `cloud-4b` | the `RB_CLAP_BENCH` snippet in [development.md](development.md#cli-cold-start), release build, then `for i in $(seq 200); do RB_CLAP_BENCH=1 target/release/rb; done` |

## Formal checks

The examples in [verification.md](verification.md), through `scripts/verify.sh`, timed with bash
`time` (real), 3 runs each, after Kani 0.68.0 and the pinned tla2tools.jar were installed. Load
average 1.1–2.7 during the runs.

| Row | Measure | Value | Runs (range) | Date | Machine | Command |
| --- | --- | --- | --- | --- | --- | --- |
| V1 | TLC, `JobLease.cfg` (safety, 9,894 distinct states), JVM start included | 1.22 s | 3 (1.19–1.22 s) | 2026-12-12 | `cloud-4` | `time scripts/verify.sh tla` |
| V2 | TLC, all three `JobLease` configs, liveness included | 3.39 s | 3 (3.28–3.42 s) | 2026-12-12 | `cloud-4` | `time scripts/verify.sh tla-all` |
| V3 | loom, `rb_core::quota`'s 3 model tests: built · from an empty `target/loom` (crates downloaded) | 0.65 · 9.69 s | 3 each (0.63–1.04 · 9.56–9.78 s) | 2026-12-12 | `cloud-4` | `time scripts/verify.sh loom`; cold with `rm -rf target/loom` first |
| V4 | Kani, `rb-tunnel`'s harness: built · from an empty `target/kani` | 1.57 · 16.9 s | 3 each (1.51–1.69 · 16.6–17.2 s) | 2026-12-12 | `cloud-4` | `time scripts/verify.sh kani rb-tunnel`; cold with `rm -rf target/kani` first |

## Not yet measured

Claims with no number yet are listed in [benchmarks-pending.md](benchmarks-pending.md), a file of
independent bullets that merges without conflicts.
