# Profiling one operation

A wall time tells you that an operation is slow, not why. This recipe splits one operation's
time into categories (our code, the HTTP framework, serialization, the allocator, the kernel…).
It runs against production-sized state, so the first change goes where the time actually is.
The numbers it produces go in [benchmarks.md](benchmarks.md#per-operation-profiles).

```bash
scripts/profile-op.sh users.list pageSize=20                    # the first page
scripts/profile-op.sh users.list pageSize=20 cursor=<cursor>    # a page deep in the list
```

Any capability-table method works (`rb call` lists them), with its parameters as `key=value`.

## What the script does

1. **Builds `rb` with the `profiling` cargo profile.** That is release code with symbols and line
   tables, so the sampler names every frame, inlined ones included.
2. **Starts one long-lived server with production-sized state.** `rb serve --seed-users N` fills
   the in-memory store with `N` generated users (`PROFILE_USERS`, default 100,000).
   `--users-cache-ttl 0s` turns the users cache off, so every call runs the store path. A lookup
   that is O(inventory) costs nothing with the 5 demo users and shows up here.
3. **Times the operation over one persistent connection.** `rb profile call` makes
   `PROFILE_WARMUP` untimed calls (default 1) on one HTTP/1.1 connection, then `PROFILE_CALLS`
   timed ones (default 200). It reports the median and p90. The script records the host's
   1-minute load average with each run, because a loaded host moves both.
4. **Samples the server during a tight loop of the same call.** `rb profile call --loop` calls
   back to back while the sampler records the server for `PROFILE_SECS` (default 2). The sampler
   is `perf record -F 999 --call-graph dwarf` on Linux and `sample` on macOS.
5. **Splits the stacks into categories.** `rb profile categorize` reads `perf script` output or
   folded stacks and prints a table of each category's share.

Output goes to `target/profile/<method>/`: `summary.txt` (timing and load), `timing.json`,
`stacks.txt`, `categories.md`.

## How samples get a category

The map is [`apps/rb/src/cmd/profile/categories.tsv`](../apps/rb/src/cmd/profile/categories.tsv),
one `pattern<TAB>category` per line. `--map FILE` (or `PROFILE_MAP`) uses another one.

- A pattern is a symbol prefix (`serde_json::`, `malloc`) or `dso:` plus part of a binary's path
  (`dso:[kernel.kallsyms]`). Impl blocks match by their type:
  `<serde_json::Value as Clone>::clone` matches `serde_json::`. When two patterns match one frame,
  the longer one wins.
- Each sample takes the category of the **frame nearest its leaf** that the map names. A `memcpy`
  or a `core::` iterator under `serde_json` counts as serialization. Frames the map doesn't name
  take their caller's category.
- A sample with **any frame mapped to `idle`** is dropped: a parked tokio worker, or a thread
  waiting on another thread's lock. The other thread's samples already count that time, so
  counting the waiting thread too would count it twice.
- Symbols are demangled (legacy and v0), so the map uses plain Rust paths.
- `--unmapped N` lists the leaf symbols that no category claimed. That list is what to add to the
  map next.

## Limits

- **On-CPU only, on Linux.** `perf record` samples threads while they run, so time the request
  spends waiting (a sleep, a socket read, a lock held elsewhere) doesn't appear. macOS `sample`
  records every thread whether it runs or not, so there the `idle` rules do real work.
- **Inlined frames carry no crate path.** `perf` names an inlined function by its bare name
  (`list`, `call_mut<…>`). The categorizer gives it its caller's category, which is the crate it
  was inlined into.
- **The macOS path is not exercised in CI** and has no row in benchmarks.md yet. It needs
  `inferno-collapse-sample` (`cargo install inferno`) to fold `sample` output.
- **Fakes.** The seeded store is the in-memory one. A row says what its bench faked: the store,
  a loopback client on the same cores, or anything else that differs from production.

## Example

Rows P1–P4 in [benchmarks.md](benchmarks.md#per-operation-profiles) are this recipe on
`users.list`. With 100,000 users, own code was 47.8% of the last page and 4.8% of the first.
The store walked every user before the cursor to find the page start. A binary search brought own
code on the last page down to 4.8%.
