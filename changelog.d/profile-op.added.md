- Per-operation profiling: `scripts/profile-op.sh <path>` times an operation against
  production-sized state (1 warm-up, then median, p90, N and the host's load) and splits its CPU
  into categories (own code, framework, kernel, allocator, serialization, …) from a `perf`
  capture, with `rb profile split` and the crate-to-category map `scripts/profile/categories.txt`.
  `rb serve --seed-users N` starts with N synthetic users and `--users-cache-ttl 0s` turns the
  page cache off; `rb loadgen --json` reports `p90Ms`. docs/benchmarks.md
  ("Where the time goes") has the worked example.
