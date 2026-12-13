# CI

How CI is laid out, what a red main means and how to forward-fix it.

## The model

- **Pull requests** get fast feedback. A PR's newer push cancels its older run. Each Rust job
  decides as its first step whether the PR touched anything Rust can see
  (`scripts/ci/changes.sh`); a docs- or web-only PR skips the steps, and the job still reports
  success, so required checks stay green. The decision is a step, not a separate `changes` job: a
  `needs:` would put a whole job in front of `test`, the critical path. The same step gates the
  formal checks (TLC in `scripts`, loom in `test`) on their own files
  ([verification.md](verification.md#placement)).
- **Left to main**: a pull request gets `fmt`, `scripts`, `lint`, `deny`, `semver` and `test`
  (Linux, default features). These run after the merge instead, and what they catch is fixed forward:
  - `features`: every feature combination
  - `integration`: every supported Postgres major, and Valkey
  - `coverage`
  - `build`: the release binary
  - Kani (in `lint`), for the crates the last commit changed
  - the macOS and Windows tests (`hosts.yml`)
  - the browser tests, and that the generated TypeScript types match (`e2e` in `web.yml`) <!-- strip:web -->

  A change aimed at one of these can ask for it before merging:
  `scripts/ci/dispatch.sh ci integration <branch>`. For Kani that is `ci lint <branch>`, which runs
  every harness (at a commit from before 2026-12-13 it runs none).
- **Bazel**: BuildBuddy can run tests and clippy as a second, optional check ([bazel.md](bazel.md)). <!-- strip:bazel -->
- **Main** is checked after the merge, and runs are **coalesced**. Every push to main joins one
  concurrency group that never cancels a running run. While a run is going, the next push waits;
  a newer push replaces the waiting one. So one run covers every merge since the last finished
  run, CI never falls behind, and no run is wasted on a commit that's already been superseded.
- **The `ci` job** of `ci.yml` is the one check to require. It is red if any job failed or was
  cancelled, or if a dispatch ran no job at all (a misspelled name, or `semver`, which only runs on
  pull requests); green if the rest passed or were skipped. On main it also writes the coalesced
  range to the run summary: which merges this run covers, what the previous verdict was, and, when
  main just turned red, the commands to bisect it.
- **Merge queue**: `ci.yml` also runs on `merge_group`, like a push to main (never cancelled,
  every job but `semver` and Kani). To turn it on in a derived repository: Settings → Rules → Rulesets → the default
  branch → "Require merge queue", and require the `ci` check.

## Main is red: forward-fix

1. Open the red run's summary. It lists the merges since the last finished run and which jobs
   failed.
2. Find the first bad commit by running only the failed job at a commit in that range:

   ```bash
   scripts/ci/dispatch.sh ci test <sha>
   ```

   `scripts/ci/dispatch.sh <workflow> <jobs> [ref]` runs any job of `ci`, `web`, `miri`, `hosts`, `template` or
   `strip` alone, at any branch, tag or commit, without a push. It sends a `repository_dispatch` event, which
   needs only Contents write (what a cloud agent session has); the same inputs (`jobs`, `ref`) are
   on each workflow's "Run workflow" button for `workflow_dispatch`. Dispatched runs get their own
   concurrency group, so they never delay or displace main's run, and they don't save caches.
3. Fix forward on a branch. If the failed job is one that pull requests skip, run it on the branch
   before merging: `scripts/ci/dispatch.sh ci coverage <branch>`.

Job ids: `ci`: `fmt`, `scripts`, `lint`, `features`, `deny`, `test`, `integration`, `coverage`,
`build`. `web`: `web`, `e2e`. `miri`: `miri`. `hosts`: `macos`, `windows`. `template`:
`template`. `strip`: `strip`. Several at once: `fmt,lint`; everything: `all`.

The `Hosts` workflow runs the tests on macOS and Windows (CI runs them on Linux and only lints the
other hosts' `cfg` arms). It isn't part of the `ci` check: a host-only failure is fixed forward.
The `Template` workflow checks that `scripts/template/init.py` still renames the whole tree
([docs/template.md](template.md)); also outside `ci`, also fixed forward.

The `Strip` workflow strips throwaway copies of the template to fewer components
([strip.md](strip.md)): on main, every preset builds, tests and passes `cargo deny`; on a PR, only
the strip and its leftover check run, unless the PR changes the strip tool. Not part of the `ci`
check either.

## Caches

`Swatinem/rust-cache` saves only from main's own runs (pushes, or the schedule for scheduled
workflows; never PRs, dispatches or the merge queue) and never on failure (no
`cache-on-failure`): a cancelled or failed run would otherwise save a half-built entry that every
later run restores. Each job has its own `shared-key`; matrix legs that share one (`integration`)
build with the same `CARGO_*`/`RUST*` environment, so one entry serves them all.

Budget: 8 GB of GitHub's 10 GB per repository (past 10 GB it evicts the least recently used
entries, CI's own included). The daily `Audit` workflow's `cache` job deletes superseded entries,
older copies of a key whose lockfile hash moved on, then fails above the budget with a table of
groups by size (`scripts/ci/cache-budget.sh`). Over budget: drop or narrow the biggest group's
`shared-key` sharing, or save it from fewer jobs.

## Tool versions

Every tool CI installs is pinned in `ci/tools.txt`; `scripts/ci/tools.sh` turns it into
`taiki-e/install-action` and `cargo binstall` arguments, so CI, `make tools` and
`scripts/lint.sh` run the same versions. A tool missing from the file fails the step instead of
installing the latest. Bump by editing the line.

System packages go through `scripts/ci/apt-install.sh <package>...`, never a bare
`apt-get install`: no recommends, no fsync per file, no man-db index rebuild, and a timing line
in the log. On simee the same flags took apt steps from 40–48 s to 7–14 s per job (kaeawc/simee#2647,
a shared CI runner). A large tool with a deep dependency tree is better as a pinned static download
with a SHA-256 check, its version in `ci/tools.txt`.

## Non-Rust lint

`scripts/lint.sh` (`make lint-scripts`, CI job `scripts`): actionlint (with shellcheck over every
`run:` block), shellcheck over `*.sh`, typos in US English (`_typos.toml`), zizmor at medium and
above (offline: the online audits can't read private action repositories), relative links in every
tracked `*.md` (`scripts/ci/links.py`: the file exists and the `#anchor` is a heading there; no
fetching, so a flaky site can't fail a PR), and the scripts' own `*.test.sh`. Locally a missing
tool is skipped; CI passes `--require`. Not adopted: shfmt (a style-only rewrite of every script)
and yamllint (actionlint already parses every workflow).


## Self-hosted runners

The Hosts workflow can run its macOS or Windows tests on the repository's own machines. Set the
repository variable `MACOS_RUNNER_POOL` or `WINDOWS_RUNNER_POOL` to the pool's labels as a JSON
array (`["self-hosted","macOS","ARM64"]`); unset, the job uses the hosted runner. The `route`
job (`scripts/ci/runner.sh`, tested by `runner.test.sh`) picks the runner, and uses the pool only
when all three hold:

- the variable is set;
- `github.repository` is the one in `.github/home-repository`. A fork or a transferred copy keeps
  the workflow and can set the same variable, and its jobs would wait for runners it doesn't have;
- the code is the repository's own: a pull request from a fork stays hosted, so outside code never
  runs on the pool's machines.

A repository variable alone isn't a guard, so the name check stays. When it fails, the run gets
a warning naming the expected and the actual repository instead of quietly moving to hosted runners
(found only on the bill). After a transfer or rename, update `.github/home-repository` with the
rest of [the transfer checklist](template.md#transferring-the-repository). Each route decision
is an annotation on the run: a notice when the pool is used or a fork PR is kept off it.

## Running the dependency tools locally

- `cargo hack --no-dev-deps` rewrites every `Cargo.toml` while it runs and restores the copies it
  took at start when it exits: don't edit manifests while it runs, or the edits are lost.
- `cargo shear --fix` has removed dev-dependencies that tests do use. Run `cargo shear` (report
  only) and fix by hand; run the tests after any manifest change.
