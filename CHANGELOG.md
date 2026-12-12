# Changelog

User-visible changes, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format.
Add entries under `## [Unreleased]`; `scripts/release/release.sh X.Y.Z` moves them under the
release's heading.

## [Unreleased]

### Added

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

- Dev builds use 16 codegen units instead of 256: an edit in `rb-core` rebuilds the tests faster,
  and a clean build is faster too ([B8, B9](docs/benchmarks.md#build-loop)).
  `scripts/bench-variants.sh` compares build settings that way: a fresh target dir per variant,
  alternated rounds, medians and the host's load.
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
