param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('status', 'put', 'get', 'delete', 'verify', 'interactive')]
    [string]$Operation,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$Key,

    [Parameter(Mandatory = $false, Position = 2)]
    [string]$Value
)

$localEnv = Join-Path $PSScriptRoot '.env.local.ps1'
if (Test-Path -LiteralPath $localEnv) { . $localEnv }

if ([string]::IsNullOrWhiteSpace($env:RAFT_PEERS)) {
    throw 'Set RAFT_PEERS first, for example by copying .env.example.ps1 to .env.local.ps1 and editing it.'
}
if ($Operation -in @('status', 'interactive') -and ($null -ne $Key -or $null -ne $Value)) {
    throw "$Operation accepts no key or value."
}
if ($Operation -notin @('status', 'interactive') -and [string]::IsNullOrWhiteSpace($Key)) {
    throw "$Operation requires a key."
}
if ($Operation -eq 'put' -and $null -eq $Value) {
    throw 'put requires a value: .\start-client.ps1 put <key> <value>'
}
if ($Operation -eq 'verify' -and [string]::IsNullOrWhiteSpace($Value)) {
    throw 'verify requires the minimum log index printed by a successful PUT.'
}
if ($Operation -notin @('put', 'verify', 'status', 'interactive') -and $null -ne $Value) {
    throw "$Operation accepts only an operation and key."
}

$clientArgs = @($Operation)
if ($Operation -notin @('status', 'interactive')) {
    $clientArgs += $Key
    if ($Operation -in @('put', 'verify')) { $clientArgs += $Value }
}
$quotedArgs = $clientArgs | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }
$execArgs = $quotedArgs -join ' '
mvn exec:java "-Dexec.mainClass=org.example.client.KeyValueClient" "-Dexec.args=$execArgs"
exit $LASTEXITCODE