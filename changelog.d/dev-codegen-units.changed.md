- Dev builds use 16 codegen units instead of 256: an edit in `rb-core` rebuilds the tests faster,
  and a clean build is faster too ([B8, B9](docs/benchmarks.md#build-loop)).
  `scripts/bench-variants.sh` compares build settings that way: a fresh target dir per variant,
  alternated rounds, medians and the host's load.
