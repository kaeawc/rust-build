- A tool made from the template releases by dispatch only: the `Release` workflow tags the newest `main` commit
  whose own CI run passed, as it is, even while `main` is red at its tip, holds a lock (`release-in-progress`) so
  one release runs at a time, and opens a pull request that moves `main` to the next version. Merging a version
  change no longer releases anything. A tool needs the App's secrets (`GH_APP_ID`, `GH_APP_PRIVATE_KEY`) and its
  `ci.yml`'s new `scope` job before `releases.py add` copies the new files (the new-tool skill's `RELEASING.md`).
