param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('status', 'put', 'get', 'delete')]
    [string]$Operation,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$Key,

    [Parameter(Mandatory = $false, Position = 2)]
    [string]$Value
)

if ([string]::IsNullOrWhiteSpace($env:RAFT_PEERS)) {
    throw 'Set RAFT_PEERS to node0@host:port,node1@host:port,node2@host:port first.'
}
if ($Operation -eq 'status' -and ($null -ne $Key -or $null -ne $Value)) {
    throw 'status accepts no key or value.'
}
if ($Operation -ne 'status' -and [string]::IsNullOrWhiteSpace($Key)) {
    throw "$Operation requires a key."
}
if ($Operation -eq 'put' -and $null -eq $Value) {
    throw 'put requires a value: .\start-client.ps1 put <key> <value>'
}
if ($Operation -notin @('put', 'status') -and $null -ne $Value) {
    throw "$Operation accepts only an operation and key."
}

$clientArgs = @($Operation)
if ($Operation -ne 'status') {
    $clientArgs += $Key
    if ($Operation -eq 'put') {
        $clientArgs += $Value
    }
}
$quotedArgs = $clientArgs | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }
$execArgs = $quotedArgs -join ' '
mvn exec:java "-Dexec.mainClass=org.example.client.KeyValueClient" "-Dexec.args=$execArgs"
exit $LASTEXITCODE
