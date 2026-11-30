# SALC Raft project run guide

The project runs three Apache Ratis 3.3.1 nodes that replicate a key-value store. The B1–B3 benchmark uses fixed linearizable read settings. SALC currently evaluates a policy over saved traces. The three-PC B1 functional check and its exact limits are documented in the [README](../README.md#three-pc-failover-test).

## Requirements and checkout

Install Java 21, Maven, and Git. Confirm that `mvn -version` reports Java 21. Clone the project or update an existing checkout after saving your local work:

```powershell
git clone https://github.com/Sa1a4me/SALC_Raft_Project.git
Set-Location SALC_Raft_Project
mvn compile
```

Compile on each computer before starting nodes. The scripts use `exec:java`, which expects compiled classes. In an existing checkout, use `git status` before `git pull` so local edits are handled deliberately.

## Tests

```powershell
mvn test
```

Run this with `RAFT_PEERS` and `RAFT_DATA_ROOT` unset for routine unit checks. The November 30 test recorded ten passing unit tests with cluster tests excluded. Run cluster tests only with their required local ports and fresh temporary storage. Historical test counts in older reports describe earlier revisions.

Maven writes build files to `target/`. `mvn clean` removes that directory.

## One-computer cluster

Open three PowerShell windows in the repository directory. Give them the same peer list, bind address, and data root:

```powershell
$env:RAFT_PEERS='node0@127.0.0.1:9870,node1@127.0.0.1:9871,node2@127.0.0.1:9872'
$env:RAFT_BIND_HOST='127.0.0.1'
$env:RAFT_DATA_ROOT=Join-Path $PWD 'data\manual-local'
$env:RAFT_READ_MODE='B1'
```

Start one node in each window:

```powershell
.\start-node.ps1 0
.\start-node.ps1 1
.\start-node.ps1 2
```

Each node uses a separate `node0`, `node1`, or `node2` subdirectory. Use a new data root for a new cluster, and retain the existing root when intentionally restarting the same cluster. Stop nodes with Ctrl+C.

In a fourth PowerShell window, set the same `RAFT_PEERS` and run:

```powershell
.\start-client.ps1 status
.\start-client.ps1 put demo blue
.\start-client.ps1 get demo
```

The PUT reply includes a log index. Pass that actual index to `verify` to ask each replica for a read at or beyond it:

```powershell
$index = Read-Host 'Enter the logIndex from PUT'
.\start-client.ps1 verify demo $index
```

The client also supports `delete` and `interactive`. A bookmark from one client session must be passed explicitly to a later session.

## Three-computer cluster

Put the same project revision on all three Windows machines. Find the IPv4 address of the adapter connecting them with `ipconfig`. The connection may be a trusted LAN or VPN. Put each machine's settings in `.env.local.ps1` beside `pom.xml`; both launch scripts load it. The example for node0 is:

```powershell
$env:RAFT_PEERS='node0@192.168.1.10:19870,node1@192.168.1.11:19871,node2@192.168.1.12:19872'
$env:RAFT_BIND_HOST='192.168.1.10'
$env:RAFT_DATA_ROOT=Join-Path $env:TEMP 'salc-node0'
$env:RAFT_READ_MODE='B1'
```

Replace the sample addresses. Use an identical `RAFT_PEERS` and read mode on all three machines. Set each `RAFT_BIND_HOST` to that computer's own address and use its own fresh local storage. Launch `.\start-node.ps1 0`, `.\start-node.ps1 1`, and `.\start-node.ps1 2` on their respective machines. A later restart of a node in the same cluster uses its existing data root.

Check each peer port from another machine:

```powershell
Test-NetConnection 192.168.1.11 -Port 19871
```

`TcpTestSucceeded : True` confirms reachability. Check the address, running process, VPN connection, and Windows firewall when it is false. Allow inbound access only on the trusted network profile. See [the network guide](MULTI_LAPTOP.md) for the sample firewall rule.

A separate client terminal needs the same `RAFT_PEERS`. Run `status`, `put`, and `get` as above. To demonstrate failover, stop the reported leader with Ctrl+C while leaving the other two running. Ask for `status` again, write another key, read it, and record the new log index. Restart the stopped node with the same ID and storage. Supply the index to `verify` for a per-replica check. The November 30 VPN check confirmed the first write across all three replicas and a successful write and read after failover. Its second `verify` omitted the index.

## Read modes and experimental results

Set `RAFT_READ_MODE` before starting each node. B1 disables leader leases and uses `Read.Option.LINEARIZABLE`. B2 and B3 also use `LINEARIZABLE`, with fixed 30 ms and 135 ms leases in the recorded setup. Startup logs print the effective settings. Without an explicit mode, standalone startup can retain `Read.Option.DEFAULT`. Do not use the older DEFAULT-read CSV files as B1 evidence. The Docker benchmark is run with [its experiment script](../run-salc-stage4.ps1), and the [report](PDC_REPORT.md) explains the saved results.

## Common problems

- If `mvn` reports the wrong Java version, configure `JAVA_HOME` for JDK 21 and reopen the terminal.
- If `org.example.Main` is missing, run `mvn compile` in that checkout.
- If peers do not elect a leader, check that all three peer lists and group settings match, the ports are reachable, and each node binds to its own interface.
- If a node sees old data in a new experiment, select a new data root. For recovery testing, keep the original root.
- If `verify` cannot confirm a write, pass the log index printed by that write's successful PUT response.

The main source components are `RaftNode`, `SimpleStateMachine`, `KeyValueClient`, and `ReplicaReadGuard`. [SALC](SALC.md) explains the offline replay, and [read semantics](READ_SEMANTICS_NOTE.md) explains historical labels.
