# Development

## Working in several worktrees

Several branches building at once, by people or coding agents, each need their own `git
worktree`. A worktree is cheap; its build output is not. Every worktree gets its own `target/`
(and `desktop/target/` once you build the desktop app), so disk use and cold builds grow with the
number of worktrees, and N whole-workspace builds at once compete for the same cores.

### What one worktree costs

Measured cold on the shared 4-vCPU cloud VM (`cloud-4`), in [docs/benchmarks.md](benchmarks.md#sizes):

| After | Root `target/` | Row |
| --- | --- | --- |
| `cargo c` | 250 MiB | [S2](benchmarks.md#sizes) |
| `cargo c`, then `cargo t` | 1,149 MiB | [S3](benchmarks.md#sizes) |
| the above, then `cargo build --release -p rb` | 1,651 MiB | [S4](benchmarks.md#sizes) |

`cd desktop && cargo check` adds a separate `desktop/target/` of 606 MiB
([S5](benchmarks.md#sizes)), plus the Rune checkout shared by every worktree
([S1](benchmarks.md#sizes)). 457 MiB of the tested worktree (S3) is `target/debug/incremental`,
which only speeds up the next edit in that worktree.

The `dev` profile's debuginfo settings (`line-tables-only` for our crates, none for
dependencies, in the root `Cargo.toml`) also save disk: with full debuginfo the same `cargo c` +
`cargo t` takes 2,508 MiB, more than twice as much ([S6](benchmarks.md#sizes)). Keep them.

### Recommended setup

1. **One `target/` per worktree.** Don't share a `CARGO_TARGET_DIR` between worktrees that build
   at the same time:
   - cargo locks the whole build directory, so parallel builds wait for each other (per-unit
     locking is nightly-only, `-Zfine-grain-locking`);
   - workspace crates from two worktrees get the same metadata hash and overwrite each other;
   - a path baked in at compile time stays pinned to whichever worktree built first;
   - `cargo clean` in one worktree wipes them all.
2. **Create worktrees with `make worktree NAME=<branch>`** (`scripts/worktree.sh`). It branches
   from `origin/main` (or `BASE=`) into `../<repo>-worktrees/<branch>`, one directory you can
   watch, prune and exclude from indexing, and prints whether sccache is on.
3. **Turn on sccache for dependencies.** `make tools` installs it; `export RUSTC_WRAPPER=sccache`
   in your shell profile. Its cache key includes absolute paths and `CARGO_*` variables and it
   can't cache incremental units, so it helps only with registry dependencies. Those are most of a
   cold build, so they are what a new worktree's first build can share. (The gain is not yet
   measured: [benchmarks](benchmarks.md#not-yet-measured).)
4. **Reuse a finished worktree instead of making a new one.** Its warm `target/` turns the next
   branch's first build into an incremental one:

   ```bash
   cd ../rust-build-worktrees/old-branch
   git fetch origin main && git checkout -B new-branch origin/main
   ```

   `git worktree move` keeps the target as well, but see "Baked paths" below.
5. **Bound what runs at once.** Whole-workspace gates (`cargo lint`, `cargo t`, `make ci`) each
   use every core. Run at most two or three at a time on one machine; more makes all of them
   slower and pushes timeouts. A host-wide semaphore around the gate command does this for agents.
6. **Prune old output.**
   - `rm -rf target/*/incremental` in worktrees you aren't editing: it's the largest part of a
     tested worktree and is rebuilt on the next edit.
   - `cargo sweep --time 7` (`cargo binstall cargo-sweep`) on long-lived worktrees removes
     artifacts not used in a week.
   - `cargo clean -p <crate>` drops one crate's artifacts.
   - `git worktree remove <dir>` deletes a finished worktree together with its `target/`.
7. **macOS: keep Spotlight out of build output.** With many worktrees building, `mds`,
   `mds_stores` and `fseventsd` can take more CPU than the compilers. Add the worktree root (or
   each `target/`) to System Settings → Spotlight → Search Privacy before you run many at once,
   and compare the load average before and after.

### Seeding a new worktree's target

On APFS you can copy a warm worktree's `target/debug/{deps,build,.fingerprint}` into a new
worktree with `cp -c -R -p` (a clone: no disk used until a file changes). Leave out
`incremental/`, and never hard-link: cargo rewrites some files in place. Registry dependencies
stay fresh; workspace crates rebuild because checkout gives their sources new mtimes.

Don't backdate source mtimes to make workspace crates look fresh too. A reused binary keeps every
path it fixed at compile time, so it would read the seed's checkout instead of yours.

### Baked paths

Anything that fixes a path at compile time (`env!("CARGO_MANIFEST_DIR")`, `file!()`, an `OUT_DIR`
path) names the checkout that built it. After a worktree is moved, reused or seeded, cargo can
consider that binary fresh while the path points at another tree, and a test that reads repo files
through it checks the wrong tree and passes when CI (a clean build) fails.

- Tests and tools that read the repository resolve the root when they run:
  `std::env::var_os("CARGO_MANIFEST_DIR")`, which cargo and nextest set for test processes and
  `cargo run`. The `repo_paths_are_resolved_at_run_time` test in `apps/rb/tests/e2e.rs` fails on
  the compile-time form outside build scripts.
- If a moved worktree still fails strangely, `cargo clean -p <crate>` for the crate whose output
  embeds a path.
