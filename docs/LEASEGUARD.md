# ReplicaReadGuard and replica reads

## Research question

Can a Raft replica serve a client's reads while preserving read-your-writes when the client supplies the confirmed index of its latest write?

The client's index acts as a bookmark that prevents a replica which has fallen too far behind from answering successfully.

## Algorithm

1. The client writes through `RaftClient.io().send(...)`.
2. After a successful reply, the client stores the returned log index.
3. It directs the next read to a selected replica with `sendStaleRead(message, minIndex, peerId)`.
4. A replica whose committed log has not reached `minIndex` cannot satisfy that read.
5. `ReplicaReadGuard` falls back to Ratis `sendReadOnly(...)` and counts the fallback. With the server's `Read.Option.DEFAULT`, this does not establish ReadIndex linearizability.

The [Ratis server implementation](https://apache.googlesource.com/ratis/%2B/e9c1a2db982b65aca367797ec6876d99c4baf637/ratis-server/src/main/java/org/apache/ratis/server/impl/RaftServerImpl.java) compares the server commit index with `minIndex` for stale reads. The client call was compiled and tested with Ratis 3.3.1.

## Guarantee and limits

A successful stale read with index `i` means the chosen replica has reached commit index `i`. When `i` is the index of the same client's latest confirmed write, this provides read-your-writes for that client. Its bookmark says nothing about later writes by other clients.

ReadIndex linearizable reads require `Read.Option.LINEARIZABLE` before server creation. The earlier standalone configuration used `DEFAULT`. The B1–B3 experiments explicitly configure `LINEARIZABLE`.

This bookmark has no lease duration, clock model, renewal, or revocation. The project does not claim research novelty over published work.

## Checks

`RaftClusterSmokeTest` covers three-node startup, `PUT`, `GET`, `DELETE`, guarded reads, fallback for an artificially unreachable index, snapshots and restart recovery, leader failover, rejection of writes without a majority, node return, and automatic snapshot and log purging after the 64-write threshold.

`ReadBenchmark` saves per-request latency, mean, p50, p95, throughput, and fallback count. Five runs and their aggregate are stored in `results/`.

## Further work

- Test a genuinely lagging replica during concurrent writes.
- Repeat benchmarks across machines under controlled network delay.
- If a timed lease is required, specify clocks, duration, renewal, revocation, leader change, process pauses, and clock skew.
- Tune snapshot and purge thresholds and limit snapshot retention for longer workloads.

