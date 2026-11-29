param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet(0, 1, 2)]
    [int]$NodeId
)

$localEnv = Join-Path $PSScriptRoot '.env.local.ps1'
if (Test-Path -LiteralPath $localEnv) { . $localEnv }

if ([string]::IsNullOrWhiteSpace($env:RAFT_PEERS)) {
    throw 'Set RAFT_PEERS to node0@host:port,node1@host:port,node2@host:port first.'
}
if ([string]::IsNullOrWhiteSpace($env:RAFT_BIND_HOST)) {
    throw 'Set RAFT_BIND_HOST to this computer''s local address first.'
}
if ([string]::IsNullOrWhiteSpace($env:RAFT_DATA_ROOT)) {
    throw 'Set RAFT_DATA_ROOT to this computer''s local Raft data directory first.'
}

mvn exec:java "-Dexec.mainClass=org.example.Main" "-Dexec.args=$NodeId"
exit $LASTEXITCODE
