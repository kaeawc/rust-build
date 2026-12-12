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

## Which crate gates the build

As a workspace grows, one shared crate tends to absorb everything. Its compile then sits on every
build's critical path, and any edit to it rebuilds every dependent. Look before splitting
anything: the crate that gates the build is often not the one you'd guess.

### Measuring

```bash
cargo clean -p <each workspace crate> --profile ci   # what CI's cache restores: deps built, ours not
cargo test --no-run --locked --profile ci --workspace --timings
```

Open `target/cargo-timings/cargo-timing.html`. In the unit graph, find units that **start late
and end last**: everything after them waits. Also find units that **many others wait on**: in the
table, a unit whose end time is the start time of several others. `UNIT_DATA` in the same file has
each unit's start and duration if you'd rather script it.

To compare a change, use the method from #31:

- a fresh `CARGO_TARGET_DIR` per variant;
- a warm-up run before timing incremental builds;
- variants alternated, with medians of at least 3 runs;
- the host's load recorded.

Put the result in [benchmarks.md](benchmarks.md).

### What it shows here

- **Cold:** `rustls` (opt-level 2 in dev) and `ring`'s build script bound the build. No workspace
  crate starts before 12 s ([L8](benchmarks.md#ci-work-locally)).
- **Warm:** with dependencies cached, as in CI, the build closes with the `rb` app's three large
  targets: the bin, its unit tests and `e2e`, about 4 s each, in parallel
  ([L7](benchmarks.md#ci-work-locally)). `rb-core` takes under a second.

So today the bottleneck is the app crate, not `rb-core`.

### Keeping `rb-core` splittable

`rb-core` stays cheap to split only while its top-level modules form a DAG. If `a` names
`crate::b` and `b` names `crate::a`, neither can move to its own crate until the cycle is broken,
and a cycle held together by a few shared types grows quickly. The unit test
`module_graph::top_level_modules_have_no_cycles` in `crates/rb-core/src/lib.rs` fails when one
forms. It reads any `crate::name` text, comments included, so a stale path in a comment counts too. To break a cycle, move the shared types it needs into a small leaf module (later a leaf
crate), so both sides depend on that instead of on each other.

To split a large crate:

1. Find the cycles (strongly connected components) and break them.
2. Move shared types to a leaf.
3. Split the rest into crates that can build in parallel.
