# Read semantics and historical benchmark labels

Earlier standalone runs left the Apache Ratis 3.3.1 server at `Read.Option.DEFAULT`. Their `sendReadOnly(...)` calls must therefore be described as reads under `DEFAULT`, rather than ReadIndex linearizable reads. The B1–B3 experiment explicitly configures `Read.Option.LINEARIZABLE`. B1 also disables the leader lease.

The existing `results/read-benchmark-*.csv` files are preserved. Their `mode` values sometimes say `linearizable`, although the server used `DEFAULT`. This affects `read-benchmark-samples.csv`, `read-benchmark-summary.csv`, `read-benchmark-latest-summary.csv`, `read-benchmark-5-run-summary.csv`, and the corresponding `run1` through `run5` samples and summaries. They are historical DEFAULT results and cannot serve as B1 baseline data. The generic CSV column name `mode` itself is accurate.

Use the following terminology when discussing those results:

- `GET` calls `sendReadOnly(...)` while the server uses `Read.Option.DEFAULT`.
- `ReplicaReadGuard` falls back to `sendReadOnly(...)` with the server's configured read option. In the historical runs, that option was `DEFAULT`.
- A linearizable ReadIndex configuration requires `Read.Option.LINEARIZABLE` before server creation. B1 also disables leader leases.
- Historical `ReadBenchmark.java` labels such as `linearizable` should be interpreted as `default_read`. Keep the original CSV files for reproducibility.
- The legacy names `linearizableFallbacks`, `usedLinearizableFallback`, and `linearizableReply` in `ReplicaReadGuard.java` overstate the fallback guarantee under `DEFAULT`. Describe them as read-only fallbacks when presenting those runs.

`RaftClusterSmokeTest` itself uses `sendReadOnly(...)` without claiming linearizability in its test names. The inaccurate terms occurred in older reports, CSV labels, and helper identifiers.

