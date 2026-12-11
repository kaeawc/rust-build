# Changelog

User-visible changes, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format.
Add entries under `## [Unreleased]`; `scripts/release/release.sh X.Y.Z` moves them under the
release's heading.

## [Unreleased]

### Changed

- Releases go through a PR: `make release VERSION=X.Y.Z` opens it, and merging it builds,
  publishes and only then tags `vX.Y.Z`. A release that fails partway finishes with "Re-run failed
  jobs".
