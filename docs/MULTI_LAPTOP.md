# Running the cluster on three Windows computers

Use the same project revision, Java 21, and Maven on each computer. All three nodes must use the same `RAFT_PEERS` list and distinct local storage. The team completed a B1 functional check over a VPN on November 30, 2026. See [the README](../README.md#three-pc-failover-test) for the observed results. Use the addresses of the network connecting the computers, whether LAN or VPN.

## Find the addresses

Run `ipconfig` on each computer. Record the IPv4 address of the adapter that connects the three machines. Replace the placeholders below with those addresses. Use the same peer list on all machines.

```powershell
$env:RAFT_PEERS='node0@<node0-ip>:9870,node1@<node1-ip>:9871,node2@<node2-ip>:9872'
```

For a fresh run, set each machine's own bind address and a separate local data directory. Open one PowerShell window per node.

| Computer | Bind address | Start command |
| --- | --- | --- |
| node0 | `$env:RAFT_BIND_HOST='<node0-ip>'` | `.\start-node.ps1 0` |
| node1 | `$env:RAFT_BIND_HOST='<node1-ip>'` | `.\start-node.ps1 1` |
| node2 | `$env:RAFT_BIND_HOST='<node2-ip>'` | `.\start-node.ps1 2` |

Set `$env:RAFT_DATA_ROOT='C:\RaftData'` on each machine before starting its node. The same path text refers to a different local directory on each computer. Start with an empty directory for a new cluster. Keep the directory when restarting a node in the same cluster. Do not copy the test journals from `data/`.

The startup output should contain `Raft node <id> started.` followed by leader election information.

## Network and firewall

From each computer, check the ports of the other two nodes. For example:

```powershell
Test-NetConnection -ComputerName <node1-ip> -Port 9871
Test-NetConnection -ComputerName <node2-ip> -Port 9872
```

`TcpTestSucceeded : True` indicates that the port is reachable. If it is false, check the address, whether the node is running, and the Windows network profile.

Inspect the profile with `Get-NetConnectionProfile`. If the trusted network requires an inbound rule, an administrator can create one for that node's port after checking the network settings:

```powershell
New-NetFirewallRule -DisplayName 'Raft node TCP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort <node-port> -Profile Private -RemoteAddress LocalSubnet
```

The sample rule is limited to a private profile and local subnet. The command to remove a manually created rule is `Remove-NetFirewallRule -DisplayName 'Raft node TCP'`.

## Client check

In another PowerShell window, set the same `RAFT_PEERS` and run:

```powershell
.\start-client.ps1 status
.\start-client.ps1 put color blue
.\start-client.ps1 get color
```

`status` prints the known leader, `put` confirms the write, and `get` should print `blue`. Stop each node with Ctrl+C in its own window. For failover, stop the current leader, keep the other two running, and repeat the client commands. Record the new write's log index and pass it to `verify` if checking every replica.

## Checklist

- [ ] Each node has the address of the connecting LAN or VPN adapter.
- [ ] All three peer lists match, and each node binds to its own address and port.
- [ ] Storage is separate on each computer.
- [ ] Peers can reach the other nodes' TCP ports.
- [ ] A leader appears in the logs, and the client can write and read.
- [ ] After Ctrl+C stops the leader, another leader is elected and the client can write and read.

