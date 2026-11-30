# SALC: Leader Leases in Raft

A Parallel and Distributed Computing (PDC) project built with Java 21 and Apache Ratis 3.3.1. Three Raft nodes replicate a key–value store. The project measures how leader leases affect linearizable reads and evaluates **SALC (Stability-Aware Lease Controller)** on recorded traces.

## Three-PC failover test

**Passed on November 30, 2026.** Three Windows PCs ran a Raft cluster over a shared VPN using B1 (linearizable reads with leader leases disabled).

1. The client wrote `lan-demo=blue`. All three replicas returned `blue` when queried with the confirmed log index of 3.
2. The team stopped leader `node0` with Ctrl+C. The two remaining nodes elected `node1`. The logs recorded the change from term 13 to term 14.
3. After the election, the client successfully wrote `lan-failover=green` at log index 14 and read back `green`.

The test confirmed that the cluster could elect a new leader and continue serving reads and writes across physical machines. The follow-up `verify` command lacked the log index, so replication of the post-failover write across all three PCs remains unverified. The latency and throughput figures below come from the separate Docker benchmark.

## Results at a glance

| Mode | Read configuration | Evidence |
| --- | --- | --- |
| B1 | Linearizable reads with leader lease disabled | Docker benchmarks and a three-laptop VPN check |
| B2 | Linearizable reads with a fixed 30 ms lease | Docker benchmarks |
| B3 | Linearizable reads with a fixed 135 ms lease | Docker benchmarks |
| B4 · SALC | Policy selects B2 or B3 using network and election signals | Offline replay |

The benchmark used a 150 ms minimum RPC timeout and lease ratios of 0.20 for B2 and 0.90 for B3. Each node prints its effective configuration in the startup `read settings` line. Set `RAFT_READ_MODE` explicitly for comparisons. Older CSVs captured with Ratis `Read.Option.DEFAULT` belong to a separate experiment. [Read semantics](docs/READ_SEMANTICS_NOTE.md)

### B1–B3 benchmark

We collected **120 valid runs** on one physical laptop running a three-node Docker cluster. The experiment covered two GET/PUT mixes (90/10 and 50/50) and four conditions: normal networking, 10 ms of delay in each direction between nodes, 25 ms in each direction, and abrupt leader termination under normal networking. Each combination had five valid repeats with 50 warm-up requests and 300 measured requests per repeat.

| GET/PUT mix | Condition | B1 GET p95 | B2 GET p95 | B3 GET p95 |
| --- | --- | ---: | ---: | ---: |
| 90/10 | Normal | 12.91 ms | 6.24 ms | 5.22 ms |
| 90/10 | 25 ms each way | 68.15 ms | 72.91 ms | 7.84 ms |
| 50/50 | 25 ms each way | 186.48 ms | 185.13 ms | 7.33 ms |
| 50/50 | Leader termination | 11.03 ms | 7.37 ms | 8.05 ms |

These are selected p95 values pooled across successful GET samples within each combination. B3 had the lowest pooled GET p95 in seven of the eight workload and condition combinations. B2 had the lowest in the 50/50 leader termination condition. The aggregate contains all combinations, including throughput. [Benchmark aggregate](results/salc/aggregate-20261130T103637Z/aggregate.csv) · [Raw runs](results/salc/)

### B4 offline replay

SALC uses smoothed inter-node RTT, late or missing ping signals, and recent leader changes. It selects B3 in the stable state and B2 in the uncertain and recovering states. Separate transition thresholds and a minimum time in each state reduce frequent switching. An observed election can trigger recovery immediately.

The replay processed **120 traces** and produced **36,000 decisions**. Of the 25,536 GET decisions, **24,162 selected B2 (94.6%)** and **1,374 selected B3 (5.4%)**. Estimated delays come from matching samples in the measured B2 or B3 runs. The policy currently runs offline. The cluster uses a fixed lease configuration at startup. [SALC policy and limitations](docs/SALC.md) · [Replay output](results/salc/replay-20261130T110433161804Z/)

## Architecture

- `RaftNode` starts a peer with its own network address and storage directory. Ratis handles voting, replication, and commitment.
- `SimpleStateMachine` applies `PUT` and `DELETE` from the replicated log, answers `GET` queries, and persists snapshots.
- `KeyValueClient` supports `status`, `put`, `get`, `delete`, `verify`, and `interactive`. `verify` queries each replica using the minimum log index supplied by the caller.
- `ReplicaReadGuard` tracks a minimum index for read-your-writes checks. Leader leases are configured separately. [ReplicaReadGuard details](docs/LEASEGUARD.md)

## Build and test

Install Git, JDK 21, and Maven, then run the following in PowerShell.

```powershell
git clone https://github.com/Sa1a4me/SALC_Raft_Project.git
Set-Location SALC_Raft_Project
mvn -version
mvn compile
```

Confirm that Maven reports Java 21. Compile on **each laptop** before starting the nodes. The launch scripts invoke `exec:java` directly, so a fresh checkout needs the compilation step to produce `org.example.Main`.

For a routine code check, run `mvn test` in a PowerShell session with `RAFT_PEERS` and `RAFT_DATA_ROOT` unset. In the November 30, 2026 run, all 10 unit tests passed. Both cluster classes reported `Tests run: 0`, and the file lists and hashes in `results/` and `data/cluster/` matched before and after the run.

## Run on three Windows laptops

Use the same project revision on each laptop. Find its IPv4 address on the shared LAN or VPN using `ipconfig`. Create `.env.local.ps1` next to `pom.xml`. Both launch scripts load it automatically. The example below is for the first laptop.

```powershell
$env:RAFT_PEERS = 'node0@192.168.1.10:19870,node1@192.168.1.11:19871,node2@192.168.1.12:19872'
$env:RAFT_BIND_HOST = '192.168.1.10'
$env:RAFT_DATA_ROOT = Join-Path $env:TEMP 'salc-demo-01-node0'
$env:RAFT_READ_MODE = 'B1'
```

Replace all three example IPs with the actual addresses. Keep `RAFT_PEERS` and `RAFT_READ_MODE` identical across the three machines. Set `RAFT_BIND_HOST` to each laptop's own address and use a fresh temporary data directory outside the repository. Keep that directory when restarting a node within the same session.

| Laptop | Command | TCP port |
| --- | --- | ---: |
| First | `.\start-node.ps1 0` | 19870 |
| Second | `.\start-node.ps1 1` | 19871 |
| Third | `.\start-node.ps1 2` | 19872 |

After startup, check TCP reachability from another laptop with, for example, `Test-NetConnection 192.168.1.11 -Port 19871`. Use the actual IP for each peer. Then open a separate client terminal in the repository directory.

```powershell
.\start-client.ps1 status
.\start-client.ps1 put demo blue
.\start-client.ps1 get demo
```

Expected output includes `Leader: nodeX`, a successful PUT with a `logIndex`, and `blue`. To check failover, stop the current leader with Ctrl+C, leave the two other nodes running, and repeat `status`, `put`, and `get`. Record the new leader and the write's `logIndex`. Restart the stopped node with the same ID and data directory. Run `verify` with the actual index from the new write.

```powershell
$index = Read-Host 'Enter the logIndex from PUT'
.\start-client.ps1 verify demo $index
```

For a single-laptop demonstration, use `127.0.0.1` for all peer addresses and the bind host, keep the three distinct ports, and launch one node per terminal. The Docker benchmark has its own runner. [Docker experiment runner](run-salc-stage4.ps1) · [Windows run guide](docs/RUN_GUIDE.md)

## Remaining questions

- The local B1–B3 replica check covered a confirmed minimum index and an artificially high index. It did not cover concurrent writes with a deliberately lagging replica.
- In one B3 leader termination repeat, all 300 requests completed and both recovery metrics were recorded. A separate post-restart check did not confirm persistence within its time limit.
- An in-cluster B4 would require a safe mechanism to update the lease and a new evaluation of read correctness and performance. The offline replay cannot establish either result. [Full PDC report](docs/PDC_REPORT.md)
