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

## CLI cold start

A CLI that an agent or script runs thousands of times pays process start-up on every call. Clap
builds its whole command tree before any command runs, so with many subcommands that can be a large
share of a short command. Measure before cutting it.

### Measuring

1. Compare `--version` against the process floor: `scripts/cli-start.sh` times `/bin/true`,
   `rb --version`, a short command and `rb call` as fresh processes (hyperfine `-N`, so no shell
   start-up is counted), and prints each median with its distance from the floor.
2. Time clap on its own. Without `perf`, paste this at the top of `main` in `apps/rb/src/main.rs`
   for one release build, and don't commit it:

   ```rust
   if let Ok(n) = std::env::var("RB_CLAP_BENCH") {
       let n: u32 = n.parse()?;
       let t = std::time::Instant::now();
       for _ in 0..n {
           std::hint::black_box(Cli::try_parse_from(["rb", "token", "issue", "--sub", "bench"]).ok());
       }
       println!("{:?}", t.elapsed() / n);
       return Ok(());
   }
   ```

   `RB_CLAP_BENCH=1` gives the first parse in a fresh process, which is what each call pays (page
   faults included). A large `n` gives the steady-state cost, which is much lower and not what a
   one-shot process sees.

### Deciding

If clap's first parse is more than about a fifth of a hot command, consider a hand-written fast
path for that command. Otherwise don't.

Today it isn't: clap's first parse is 0.25 ms of `rb token issue`'s 2.06 ms, about 12%
([P4, P2](benchmarks.md#cli-start-up)). The process floor alone is 1.13 ms
([P1](benchmarks.md#cli-start-up)). `rb`'s agent front, `rb mcp`, is one long-lived process, so it
pays start-up once rather than per call.

If a fast path is ever added, keep it from drifting from the clap definition:

- It builds the same `Cli` struct. Anything it doesn't recognize (any flag, a wrong count, a parse
  failure) returns `None` and falls back to `Cli::parse_from`, so help and errors stay clap's.
- A test walks `Cli::command().get_arguments()` for each subcommand the fast path accepts. It
  compares id, long and short names, aliases, `env`, defaults, `num_args`, action and position with
  a table the fast path declares, so an `env =` or default added in clap fails the test rather than
  being ignored.
- A test parses each accepted form both ways and compares every field.
- Add a before/after row from `scripts/cli-start.sh`.
