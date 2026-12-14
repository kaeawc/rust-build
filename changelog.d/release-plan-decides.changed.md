- A tool's `Release` workflow asks release-plan 0.4.0 what to do instead of deciding in shell: `lock` about a
  lock another run left, and before a failed job deletes its own; `pick` which commit to release; `bump` main's
  next version; and in `ci.yml`, `scope` whether the bump pull request only moves versions, which replaces
  `scripts/bump-scope.py`. Release tags are annotated with the run that made them (`release: run <id>`). A tool
  needs release-plan 0.4.0 pinned before `releases.py add` copies the new files.
