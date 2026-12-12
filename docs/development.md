# Development

The everyday commands are in the [README](../README.md#the-fast-loop) and
[AGENTS.md](../AGENTS.md#build--validate). This page covers setups beyond one checkout.

## Working in several worktrees

People and coding agents often work several branches at once, one git worktree each. Every
worktree builds into its own `target/`, so disk use and cold builds grow with the number of
worktrees, and parallel `cargo` runs compete for the same cores.

### What one worktree costs

Measured in a fresh worktree, each step adding to the last ([Sizes](benchmarks.md#sizes)):

| After | Root `target/` | Of which `incremental/` | Row |
| --- | --- | --- | --- |
| `cargo c` | 256 MB | 81 MB | [S2](benchmarks.md#sizes) |
| `cargo t` (test binaries built) | 1.19 GB | 470 MB | [S3](benchmarks.md#sizes) |
| `cargo build --release -p rb` | 1.71 GB | 609 MB | [S4](benchmarks.md#sizes) |

The desktop workspace builds into its own `desktop/target/`: 626 MB after
`cd desktop && cargo check --all-targets` ([S5](benchmarks.md#sizes)). A worktree that has run
the root tests, a release build and a desktop check holds 2.33 GB of build output (S4 + S5), none
of it shared with another worktree.

The `dev` profile already keeps this down: `debug = "line-tables-only"` for our crates and no
debuginfo for dependencies (`Cargo.toml`, `[profile.dev]`). Keep those settings when you tune the
profile; full debuginfo would grow every worktree.

### Recommended setup

1. **One worktree per branch, one `target/` per worktree.** Create them with
   `make worktree NAME=<branch>`. It branches from `origin/main` (set `BASE` to change that), puts
   the worktree under `../rust-build.worktrees/` (set `RB_WORKTREES` to change that), and prints
   the hints below that apply to your machine.
2. **Share registry dependencies with sccache.** `make tools`, then
   `export RUSTC_WRAPPER=sccache`. A new worktree then gets most dependencies from the cache
   instead of compiling them. sccache keys on absolute paths and can't cache incremental units, so
   it does not help our own crates; dependencies are most of a cold build anyway. (How much it
   saves is [not yet measured](benchmarks.md#not-yet-measured).)
3. **Reuse a finished worktree instead of creating one.** When a branch is merged,
   `make worktree NAME=<next-branch> REUSE=<finished>` checks the next branch out from `origin/main`
   in the same directory. Its warm `target/` stays, so the next build is incremental instead of
   cold. The worktree keeps its old directory name; it is not moved (see "Baked paths" below).
4. **Run few whole-workspace gates at once.** Each `make ci` or `cargo t` uses every core. Several
   at once overload the host and make test timeouts fire. Serialize them, for example with
   `flock /tmp/rb-gates.lock make ci`, or set `CARGO_BUILD_JOBS` lower in each worktree.
5. **Prune what grows.** `incremental/` is the largest part that a later build can do without:
   `rm -rf target/*/incremental` in a worktree you are not actively editing. On long-lived
   worktrees, `cargo sweep --time 7` (`cargo binstall cargo-sweep`) removes artifacts unused for a
   week, and `cargo clean -p <crate>` drops one crate's.
6. **macOS: keep Spotlight out of build output.** Spotlight indexes every file a build writes. Add
   the worktree directory to System Settings › Spotlight › Search Privacy before running many
   worktrees.

### What not to do

- **No shared `CARGO_TARGET_DIR` across worktrees.** Cargo locks the whole target directory, so
  parallel builds wait on each other. Workspace crates from two worktrees get the same metadata
  hash and overwrite each other. `cargo clean` in one worktree wipes them all.
- **Don't hard-link one `target/` into another.** Cargo rewrites some files in place, so a build
  in one worktree changes the other's.
- **Seeding a new `target/` from another worktree's** (copying or cloning it) only saves work for
  units cargo still considers fresh, and those carry the paths of the checkout that built them;
  see below.

### Baked paths

A binary that captures a path at compile time, with `env!("CARGO_MANIFEST_DIR")`, `file!()` or an
`OUT_DIR` path, keeps pointing at the checkout that built it. When a `target/` is reused in another
directory, a test or tool that cargo considers fresh then reads the other checkout's files: it can
pass on files your branch changed, and CI, which builds from scratch, disagrees.

So code that reads repository files resolves the path at run time:
`std::env::var_os("CARGO_MANIFEST_DIR")`, which cargo and nextest set for test processes and
`cargo run`. Build scripts may use it either way. The e2e test
`no_compile_time_manifest_dir_outside_build_scripts` fails on any `env!("CARGO_MANIFEST_DIR")`
outside a `build.rs`. If you do move a worktree, run `cargo clean -p <crate>` for any crate whose
build output still records a path.

## Where an operation's time goes

A wall time says that an operation is slow, not why. Before optimizing one, split its time into
categories against production-sized state. A lookup that is O(inventory) costs nothing on a
developer machine with five users and dominates in production.

```bash
scripts/profile-op.sh -u 50000 healthz users-page users-deep users-create
scripts/profile-op.sh -u 500000 -t 5 users-deep     # -t: the 5 frames behind each category
```

For each operation the script:

1. Builds a release `rb` with line tables (in `target/profiling`, so your normal release build
   isn't touched).
2. Starts one `rb serve` and seeds it with `-u` users. This is the large-state fixture.
3. Makes 1 warm-up call and `-n` timed calls (default 200) over one keep-alive connection from a
   Python client, and prints the median, the p90 and the load average. The client's own time is in
   these numbers, and the same for every operation. For the server alone, use `rb loadgen` (rows R1–R3).
4. Runs the operation back to back while `perf record` samples the server for `-s` seconds
   (default 2), with DWARF call stacks.
5. Gives each sample the category of the nearest frame, from the leaf up, that has one.

Operations live in `scripts/profile/drive.py`. Categories live in `scripts/profile/categories.tsv`,
one regex on the frame's crate per line, first match wins; add a line when a new crate shows up as
`other`. A frame with no category, such as `memcpy`, passes the sample to its caller, so a copy
counts towards whoever asked for it.

What it can't see:

- perf samples on-CPU time only. Idle threads don't count, and neither do threads blocked on another
  thread. Time spent asleep or waiting for a subprocess doesn't show either: if the median is far
  above the CPU the samples account for, look for waits.
- `users-page` is served from the users cache after its first call (30 s TTL). A tight loop of one
  URL measures the cache. `users-deep` uses a different cursor on every call, so every call misses
  and reaches the store.

It needs Linux, `perf` and `perf_event_paranoid` ≤ 2. On Ubuntu, install `linux-tools-generic`.
On a cloud VM, `/usr/bin/perf` refuses the kernel; the script then uses the versioned binary under
`/usr/lib/linux-tools`. On macOS, `sample <pid> 2` gives the same stacks, but the categorizer reads
`perf script` output only.

### What it found

At 50,000 users, the store's share of a deep page was 26%
([O3](benchmarks.md#where-an-operations-time-goes)). At 500,000 it was 79%, and the page took
0.75 ms ([O5](benchmarks.md#where-an-operations-time-goes)). `MemoryStore::list` scanned from the
first user to the cursor. Ids only ascend, so it now binary-searches for the cursor
([O6, O7](benchmarks.md#where-an-operations-time-goes)). Everywhere else, the kernel's network
syscalls take the largest share, 55–63%, because one request per round trip is mostly I/O. The
routing and middleware stack (axum, tower-http's trace, request-id, timeout and compression
layers) comes next at 12–17%, ahead of hyper itself.
