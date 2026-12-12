# Changelog

User-visible changes, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format.
Add entries under `## [Unreleased]`; `scripts/release/release.sh X.Y.Z` moves them under the
release's heading.

## [Unreleased]

### Added

- `rb-testkit`: test temp dirs removed on drop (even when the test panics) and child processes
  stopped as a process group, so a test no longer orphans what a fake tool started.
  `scripts/leak-check.sh` runs the suite and fails if it leaves an `rb-*` temp entry or a process
  behind. The e2e release tests no longer leave `*.origin.*` files in the temp dir.
- Data-layer tests run on the in-memory fakes by default and, with `RB_TEST_DATABASE_URL` set,
  on a throwaway database each (`rb_db::testdb`). CI's `integration` job runs them on every
  supported Postgres major (15, 16, 17, 18).
- `docker-compose.yml` at the repository root (Postgres 17, Valkey 8, an OpenTelemetry collector
  and the API), the stack `rb devup` drives; `rb devup env` matches its ports and credentials.
  The README lists every `rb` command.
- `rb mcp`: an MCP server over stdio with one tool per capability-table method. Tool annotations
  come from each method's safety class, and results carry the full JSON as text (plus
  `structuredContent` on protocol revision 2025-06-18).
- `cargo binstall` metadata on `rb`: `cargo binstall --git https://github.com/kaeawc/rust-build rb`
  installs the prebuilt release binary for Linux, macOS or Windows instead of compiling it.
- Table walk (e2e test): every capability-table method is called through HTTP `/api/call`,
  `rb mcp` and `rb call`, and judged against `apps/rb/tests/table-walk/baseline.json`. A new
  method that needs parameters and has no entry in `fixtures.json` fails it as a gap. Each run
  writes `report.json` and `report.md` to `target/tmp/table-walk/<commit>/`.
- Background jobs metrics: with `rb serve --jobs`, `/metrics` reports jobs enqueued, completed,
  failed and discarded by kind, run time by kind, and jobs by state.
- The Postgres job store is tested against the same contract as the in-memory one (concurrent
  claims, uniqueness, retries, rescue, periodic jobs, LISTEN wakeups, transactional enqueue) in
  the CI `integration` job.
- CI `semver` job: once a crate is on crates.io, a PR that breaks its public API fails
  (`cargo semver-checks`). Label the PR `breaking-change` for an intended break.

### Changed

- `rb tunnel`: a stream path whose escape has a sign (`%+F`) is rejected instead of decoded.
- Jobs still running when the shutdown grace period ends are put back as available with that
  attempt refunded, instead of staying `running` until the hourly rescue.
- The desktop app reads the traffic table through the capability table
  (`POST /api/call/admin.traffic`) instead of its own REST route.
- `rb cert` on Windows now prints a warning that it could not restrict access to `key.pem`, where
  it used to skip that step silently.
- `--key` and `--client-key` log a warning when the private key file is readable by group or
  others (like ssh); on hosts without file modes they stay quiet.
- Releases go through a PR: `make release VERSION=X.Y.Z` opens it, and merging it builds,
  publishes and only then tags `vX.Y.Z`. A release that fails partway finishes with "Re-run failed
  jobs".
- The release PR runs the whole release build as a dry run (every target built, packaged and
  smoke-tested from its archive), so a broken target fails before the merge, not after the tag.
  Other PRs that touch only `Cargo.toml` skip the release workflow in seconds.
