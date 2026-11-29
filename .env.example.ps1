# Copy to .env.local.ps1 and replace every placeholder with local machine settings.
# All three nodes must use the same RAFT_PEERS and RAFT_READ_MODE values.
$env:RAFT_PEERS = 'node0@<NODE0-VPN-IP>:9870,node1@<NODE1-VPN-IP>:9871,node2@<NODE2-VPN-IP>:9872'
$env:RAFT_BIND_HOST = '<THIS-COMPUTER-VPN-IP>'
$env:RAFT_DATA_ROOT = 'C:\RaftData-nodeX'
$env:RAFT_READ_MODE = 'B1'
$env:RAFT_B2_LEASE_RATIO = '0.2'
$env:RAFT_B3_LEASE_RATIO = '0.9'
$env:RAFT_LOG_LEVEL = 'WARN'

# Optional client retry settings; defaults are also applied by the Java client.
$env:RAFT_CLIENT_REQUEST_TIMEOUT_MS = '5000'
$env:RAFT_CLIENT_RETRY_MAX_ATTEMPTS = '8'
$env:RAFT_CLIENT_RETRY_SLEEP_MS = '500'