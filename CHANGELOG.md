# Changelog

User-visible changes, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format.
Add entries under `## [Unreleased]`; `scripts/release/release.sh X.Y.Z` moves them under the
release's heading.

## [Unreleased]

### Added

- `rb mcp`: an MCP server over stdio with one tool per capability-table method. Tool annotations
  come from each method's safety class, and results carry the full JSON as text (plus
  `structuredContent` on protocol revision 2025-06-18).
- `cargo binstall` metadata on `rb`: `cargo binstall --git https://github.com/kaeawc/rust-build rb`
  installs the prebuilt release binary for Linux, macOS or Windows instead of compiling it.

### Changed

- Releases go through a PR: `make release VERSION=X.Y.Z` opens it, and merging it builds,
  publishes and only then tags `vX.Y.Z`. A release that fails partway finishes with "Re-run failed
  jobs".
