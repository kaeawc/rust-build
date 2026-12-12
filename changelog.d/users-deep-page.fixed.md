- `GET /api/users` with a cursor scanned every in-memory user up to it: a page near the end of
  100,000 users took 0.182 ms median and 60% of the call's CPU. It now binary-searches the cursor:
  0.071 ms (docs/benchmarks.md, P1–P2).
