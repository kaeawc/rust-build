# Releasing

A release is started by hand: run the `Release` workflow on `main` (Actions, Release, Run workflow, or
`gh workflow run release.yml`). It tags a commit that is already on `main`, exactly as it is, builds the binaries,
makes the GitHub release, publishes the crate on crates.io, and opens a pull request that moves `main` to the next
version. Nobody runs `cargo publish`, and no crates.io token is stored anywhere. Merging a pull request never
releases anything.

This file, `.github/workflows/release.yml` and `scripts/bump-scope.py` are the same in every tool made from
tinkworks/rust-build. Change them there (`.claude/skills/new-tool/`) and copy them to all the tools with
`releases.py add`, never in one tool alone.

## Who decides

Whoever maintains the tool, a person or an agent, releases without asking once both are true:

- **It is ready.** `ci` is green at the commit that will be released, and someone who didn't write the changes has
  reviewed everything since the last release and found nothing blocking.
- **It has proven its value.** It ran on a real repository, and whoever releases can show what it caught or how
  much time it saved. For a version that is only faster, that is the measured gain, with everything else unchanged.

The owner decides everything else: a crate's first publish, secrets, repository settings and licenses.

## The version

`main` always carries the next version: the one the next release will have. After each release, the bump pull
request raises it to the next patch version. A pull request that breaks something a caller relies on (an answer,
a flag, an exit code) raises the middle number itself, in the same pull request; the bump keeps a version that is
already higher.

## What a release does

1. **It picks C.** C is the newest commit of `main` whose own CI run, the `ci.yml` run of the push that made it,
   passed: the latest attempt of that run, at exactly that commit. A run started by hand doesn't count, and
   neither does a cancelled run (a newer push replaced it). If the tip's run hasn't finished, the release waits
   for it. So `main` may be red at its tip: the release takes the last commit that was green on its own.
   The release refuses a C more than 10 commits or 24 hours behind the tip, unless you give `override` with the
   reason; the repository variables `RELEASE_MAX_COMMITS` and `RELEASE_MAX_HOURS` change the limits. Give
   `require` with a commit's full SHA, such as a security fix, and the release refuses a C that doesn't
   contain it. The release notes list the merges after C that are left out.
2. **It takes the lock.** The lock is the branch `release-in-progress`, on a commit of its own: a child of C,
   with C's files, whose message names the run (`release lock: run <id>`). Creating it fails if it exists, so only
   one release runs at a time. Every later job first checks that its run still holds the lock, and stops if not.
3. **It checks C again, under the lock.** C's version has to be above every tag. If a newer release went out in
   the meantime, the run deletes its lock and stops.
4. **It builds** the three archives, and the crate from its package.
5. **It tags C** `v<version>`, with the App's token, then makes the GitHub release. A tool with an action (a
   `binary.json` and `scripts/pin-binary.sh`) tags C's pinning child instead: C with only `binary.json` changed to
   this version and the archives' checksums, which can't be in the tree they are built from. Whoever pins
   `@v<version>` runs that release's binary.
6. **It publishes the crate** on crates.io. A version that is already there is skipped.
7. **It opens the bump pull request** from the branch `release-bump`, written on `main`'s tip as it is then. It
   moves the version to the higher of `main`'s and the released one's next patch (`Cargo.toml` and `Cargo.lock`),
   moves the README's pins written `<name>@X.Y.Z` to the version just released, and for a tool with an action
   copies the tag's `binary.json`. Its `ci` checks only that the diff moves versions (`scripts/bump-scope.py`), so
   it can merge while `main` is red; anything else in it gets a full CI run.

The lock stays until `main` carries a version above the released one. Merge the bump pull request; the next
dispatch sees that and deletes the lock. A release whose bump changes nothing deletes it at once.

## When a release fails

Each run's summary says what it did. A failure before the tag deletes the lock, and nothing is out. A failure
after the tag keeps the lock, and the next dispatch finishes that release before anything else.

- **"another release took the lock first" or "holds the lock and is in_progress":** a release is running. Wait for
  it, then dispatch again.
- **A failure before the tag** (in `pick`, `build`, `package`, or `release` before its tag step): nothing is
  out and the lock is gone. Fix the cause and dispatch again; re-running that run's jobs stops at once, since it
  no longer holds the lock. Without a tag, the version is free.
- **No green commit within the limits:** fix `main`, or dispatch with `override` and the reason.
- **"isn't above the highest tag":** C's version was released already. The bump pull request of that release
  hasn't merged: merge it, or raise the version on `main`.
- **A failure after the tag** (the GitHub release, crates.io or the bump): the version is out, or partly. Re-run
  the failed jobs of that run (`gh run rerun <run id> --failed`), or dispatch again, which does the same. The tag
  step counts this release's own tag as done, the GitHub release gets its files again, and crates.io skips a
  version it has.
- **The bump pull request conflicts, or `main` moved under it:** re-run that run's `bump` job, or dispatch again,
  which does it while the lock is held. It is written again on the new tip.
- **A runner died, or a run was cancelled:** the next dispatch finds the finished run's lock. Without its tag, it
  deletes the lock and goes on; with it, it re-runs that run's failed jobs and stops.
- **A run older than 30 days can't be re-run.** If it holds the lock with its tag: make the missing parts by hand
  (the GitHub release, `cargo publish` by the owner, the bump), then delete `release-in-progress`.
- **`release-in-progress` isn't a lock this workflow made:** someone pushed that branch. Delete it.
- **A tag on another commit:** tags never move or get deleted. Raise the version on `main` and release that.
- **A bad version is out:** release a fixed one. The owner can `cargo yank` the bad one, which keeps new projects
  from picking it up.

A pull request that changes `release.yml` runs it as a dry run: it builds everything at the pull request and
takes no lock, makes no tag and publishes nothing.

## Setting up a new tool

Once, by the owner:

1. On GitHub, protect `main` the same way as the other tools, and turn on "Automatically delete head branches"
   (Settings, General), so `release-bump` goes when its pull request merges.
2. Install the organization's GitHub App on the repository, with contents and pull requests read and write, and add
   its id and private key as the secrets `GH_APP_ID` and `GH_APP_PRIVATE_KEY`. The release tags and opens the bump
   pull request with its token, because checks don't run on a pull request opened with the workflow's own token.
   Without them, a release fails in its first job, before it takes the lock.
3. Add a tag ruleset for `v*` that refuses moving or deleting a tag, and lets the App create one.
4. Add an environment called `crates-io` that only `main` can use.
5. Optional: the repository variables `RELEASE_MAX_COMMITS` (10) and `RELEASE_MAX_HOURS` (24).
6. Merge the release files with version 0.1.0 and dispatch Release. It makes the GitHub release, and only warns
   about crates.io: trusted publishing can't create a crate.
7. Publish that commit by hand, with a crates.io token that can only publish new crates and expires in a day.
   Revoke it afterwards.
8. In the crate's settings on crates.io, add a trusted publisher: this repository, workflow `release.yml`,
   environment `crates-io`. Then turn on "Require trusted publishing for all new versions", so that a leaked token
   can't publish.
