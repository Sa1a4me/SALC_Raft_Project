# PDC report on Raft storage and SALC evaluation

**Status on November 30, 2026.** The project has a three-node Apache Ratis key-value store, measured B1–B3 fixed read modes on a local Docker cluster, and evaluated SALC on recorded traces. Three Windows PCs also completed a functional B1 check over a VPN. The performance measurements below came from Docker on one computer. SALC has not changed lease settings in a live cluster.

## Research question and contribution

Can signals of network stability guide the choice of a short or long leader lease without changing Raft's voting, replication, or commit rules? The project compares fixed modes B1, B2, and B3. Its SALC policy uses recorded signals to estimate when it would choose B2 or B3. This is an offline policy evaluation. The project does not claim scientific novelty relative to published work.

`ReplicaReadGuard` is a separate read-your-writes helper. It sends a minimum confirmed log index to a chosen replica and falls back to `sendReadOnly(...)` when the replica cannot serve the request. It is not a timed lease and does not establish global linearizability for the stale-read path.

## Architecture

- `node0`, `node1`, and `node2` use addresses from `RAFT_PEERS`. `RAFT_BIND_HOST` selects the local interface and `RAFT_DATA_ROOT` selects local storage.
- `PUT` and `DELETE` pass through the Raft log. The B1–B3 experiment sets `Read.Option.LINEARIZABLE`. B1 disables leader leases, while B2 and B3 use fixed 30 ms and 135 ms leases. Standalone startup without `RAFT_READ_MODE` can retain `Read.Option.DEFAULT`.
- The state machine serializes its key-value map into snapshots with an MD5 checksum. Automatic snapshots start at the 64-write threshold. Log purging retains the configured gap and last 16 entries.
- Restart uses the stored Ratis group in recovery mode. Local cluster tests close their nodes after each scenario.

## Verification

A historical `mvn clean test` run on November 21 passed nine tests. Subsequent code changes mean that result must not be treated as a current full-suite result. The repository's local tests cover writes, reads, deletes, read-your-writes, fallback at an artificially unreachable index, snapshots, recovery, leader failure, rejection without a majority, node return, and log compaction. The current Maven test configuration and its environment requirements should be checked before a fresh full-suite claim.

The three-PC B1 check on November 30 used Windows laptops over a VPN. `verify lan-demo 3` returned `blue` from all three replicas. The logs recorded a change from leader `node0` in term 13 to `node1` in term 14 after stopping the original leader with Ctrl+C. The client wrote `lan-failover=green` at index 14 and read back `green`. The later `verify` invocation omitted its index, so that post-failover write was not confirmed on all three replicas by the saved client log. This check established cross-machine connectivity and functional failover for B1.

A short local Docker stale-read check passed for B1–B3. Each replica returned a value at a confirmed minimum index and rejected an artificially higher index. A genuinely lagging replica under concurrent writes remains to be tested.

## B1–B3 measured results

The local Docker experiment contains 120 unique valid runs. It covers two request mixes, 90% GET / 10% PUT and 50% GET / 50% PUT, four conditions, normal, delay10, delay25, and abrupt leader termination, three fixed modes, and five repeats of each combination. Each complete run contains 300 measured requests. Failed earlier attempts remain in the raw folders and are excluded from the [aggregate](../results/salc/aggregate-20261130T103637Z/aggregate.csv).

| GET/PUT mix | Condition | B1 pooled GET p95 | B2 pooled GET p95 | B3 pooled GET p95 |
| --- | --- | ---: | ---: | ---: |
| 90/10 | Normal | 12.914 ms | 6.243 ms | 5.221 ms |
| 90/10 | 25 ms delay each way | 68.152 ms | 72.907 ms | 7.836 ms |

The complete aggregate includes throughput and all 24 combinations. These timings describe the local Docker setup and do not measure the three-PC VPN run.

In B3, 90/10, leader-kill repeat 3, all 300 measured requests completed. Server-observed leader recovery was 246.653 ms and client probe recovery was 425.681 ms. A separate best-effort persistence check did not confirm that the restarted node had rejoined with the persisted value within 20 seconds. The reason remains unresolved.

## SALC offline replay

The [replay](SALC.md) processed 120 recorded traces and produced 36,000 request-time decisions. Of 25,536 GET decisions, 24,162 selected B2 and 1,374 selected B3. These choices used RTT pings and logged election signals. Matched B2/B3 latency samples provide hypothetical estimates, not measured latency of a live B4 controller. The traces do not reveal the actual lease-read ratio.

## Earlier DEFAULT-read benchmark

Older CSV files in `results/read-benchmark-*.csv` measured `sendReadOnly(...)` with `Read.Option.DEFAULT`, although their legacy `mode` labels said `linearizable`. They are preserved as historical data and do not represent B1. Five runs, each with 30 warm-up operations and 200 measured reads per mode, gave the following medians on one Windows laptop.

| Mode | Mean latency | p50 | p95 | Throughput | Fallbacks |
| --- | ---: | ---: | ---: | ---: | ---: |
| `sendReadOnly` (`DEFAULT`) | 1.504 ms | 1.406 ms | 2.391 ms | 664.68 ops/s | 0/1000 |
| ReplicaReadGuard | 1.455 ms | 1.366 ms | 2.414 ms | 687.09 ops/s | 0/1000 |

The guard had an approximately 3.3% lower mean and approximately 1% higher p95 across these five runs. Variation between runs prevents a reliable speedup claim. A later local run on November 21 is stored separately in `results/read-benchmark-latest-summary.csv`. See [the read semantics note](READ_SEMANTICS_NOTE.md).

## Limits and next work

1. Implement and evaluate live B4 only after specifying how the cluster can safely change its read configuration. The current Ratis lease setting is selected at node startup.
2. Investigate the B3 post-restart persistence check failure.
3. Test a genuinely lagging replica under concurrent writes and extend network experiments to jitter and loss.
4. Measure the three-PC cluster if cross-machine performance is part of the final claim. The functional VPN check did not record a comparable latency series.
5. Limit snapshot retention for long-running deployments. A client's bookmark also needs explicit persistence across client sessions.
6. A timed distributed lease would require its own clock, renewal, revocation, process pause, and leader-change specification.

## Project materials

- [README](../README.md) for the current overview and launch commands.
- [Run guide](RUN_GUIDE.md) for local and network setup.
- [ReplicaReadGuard](LEASEGUARD.md) for its algorithm and guarantee.
- [SALC replay](SALC.md) for the offline policy and its limits.
- `results/read-benchmark-5-run-summary.csv` and the per-run CSV files for the earlier DEFAULT-read comparison.

