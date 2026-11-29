param(
    [ValidateSet('B1', 'B2', 'B3')]
    [string]$Mode = 'B1',
    [ValidateSet('normal', 'delay20', 'delay50', 'delay100', 'jitter', 'loss', 'leader-kill')]
    [string[]]$Profiles = @('normal', 'delay20', 'jitter', 'loss', 'leader-kill'),
    [ValidateRange(1, 10)]
    [int]$Runs = 1,
    [ValidateRange(0, 100)]
    [int]$Warmup = 2,
    [ValidateRange(4, 1000)]
    [int]$Samples = 12
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$composeFile = Join-Path $projectRoot 'docker-compose.salc.yml'
$dockerPath = (Get-Command docker -ErrorAction Stop).Source
$resultsDir = Join-Path $projectRoot 'results\salc'
if (-not (Test-Path -LiteralPath $resultsDir)) {
    New-Item -ItemType Directory -Path $resultsDir | Out-Null
}

$runId = [guid]::NewGuid().ToString('N')
$tempRoot = Join-Path $env:TEMP "salc-stage4-$runId"
if (Test-Path -LiteralPath $tempRoot) { throw "Temporary run directory already exists: $tempRoot" }
$controlRoot = Join-Path $tempRoot 'control'
$dataRoot = Join-Path $tempRoot 'raft-data'
$projectName = "salc4$($runId.Substring(0, 8))"
$env:SALC_DATA_ROOT = $dataRoot.Replace('\', '/')
$env:SALC_CONTROL_ROOT = $controlRoot.Replace('\', '/')
$env:SALC_RESULTS_DIR = $resultsDir.Replace('\', '/')
$env:SALC_M2_ROOT = (Join-Path $env:USERPROFILE '.m2\repository').Replace('\', '/')
$env:RAFT_READ_MODE = $Mode

function Invoke-Compose([string[]]$ComposeArguments) {
    & $script:dockerPath compose -p $script:projectName -f $script:composeFile @ComposeArguments
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed: $($ComposeArguments -join ' ')" }
}

function Assert-PortsAvailable {
    foreach ($port in @(19870, 19871, 19872)) {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
        try { $listener.Start() }
        catch { throw "Experiment port $port is already in use; no containers were started." }
        finally { $listener.Stop() }
    }
}

function UtcStamp {
    return [DateTimeOffset]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-StartedCount([int]$NodeId) {
    $lines = & $script:dockerPath compose -p $script:projectName -f $script:composeFile logs --no-color --no-log-prefix "node$NodeId" 2>$null
    return @($lines | Select-String -SimpleMatch "Raft node $NodeId started.").Count
}

function Set-NetemProfile([string]$Profile) {
    $configuration = switch ($Profile) {
        'delay20' { @('delay', '20ms'); break }
        'delay50' { @('delay', '50ms'); break }
        'delay100' { @('delay', '100ms'); break }
        'jitter' { @('delay', '20ms', '5ms', 'distribution', 'normal'); break }
        'loss' { @('loss', '1%'); break }
        default { $null }
    }
    foreach ($node in @('netem0', 'netem1', 'netem2')) {
        if ($null -eq $configuration) {
            & $script:dockerPath compose -p $script:projectName -f $script:composeFile exec -T $node tc qdisc del dev eth0 root 2>$null | Out-Null
        } else {
            Invoke-Compose -ComposeArguments (@('exec', '-T', '--user', '0', $node, 'tc', 'qdisc', 'replace', 'dev', 'eth0', 'root', 'netem') + $configuration) | Out-Null
        }
    }
}

function Start-BenchmarkRun([string]$Workload, [string]$Condition, [int]$RunNumber) {
    $tag = "$Mode-$Workload-$Condition-run$RunNumber-$runId"
    $controlName = $tag.Replace('_', '-').ToLowerInvariant()
    $controlDir = Join-Path $controlRoot $controlName
    New-Item -ItemType Directory -Path $controlDir | Out-Null
    $containerName = "$projectName-bench-$controlName"
    $argsText = "$Mode $Workload $Condition $RunNumber $Warmup $Samples /control/$controlName"
    $psi = [System.Diagnostics.ProcessStartInfo]::new($script:dockerPath)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($arg in @('compose', '-p', $script:projectName, '-f', $script:composeFile,
            'run', '-T', '--name', $containerName, '--no-deps', 'benchmark', "-Dexec.args=$argsText")) {
        $psi.ArgumentList.Add($arg)
    }
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw 'Could not start the benchmark client container.' }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $killHandled = $false
    $restartHandled = $false
    $logBase = Join-Path $resultsDir ($tag.Replace(' ', '_'))
    try {
        while (-not $process.HasExited) {
            $killRequest = Join-Path $controlDir 'kill-request.txt'
            if ((Test-Path -LiteralPath $killRequest) -and -not $killHandled) {
                $nodeText = (Get-Content -LiteralPath $killRequest -Raw).Trim()
                $nodeId = 0
                if (-not [int]::TryParse($nodeText, [ref]$nodeId) -or $nodeId -lt 0 -or $nodeId -gt 2) {
                    throw "Invalid node id in kill request: $nodeText"
                }
                Invoke-Compose -ComposeArguments @('kill', "node$nodeId") | Out-Null
                [IO.File]::WriteAllText((Join-Path $controlDir 'kill-ack.txt'), (UtcStamp), [Text.UTF8Encoding]::new($false))
                $killHandled = $true
            }
            $restartRequest = Join-Path $controlDir 'restart-request.txt'
            if ((Test-Path -LiteralPath $restartRequest) -and -not $restartHandled) {
                $requestLines = Get-Content -LiteralPath $restartRequest
                $nodeId = 0
                if ($requestLines.Count -lt 4 -or -not [int]::TryParse($requestLines[0], [ref]$nodeId) -or $nodeId -lt 0 -or $nodeId -gt 2) {
                    throw 'Invalid restart request from the benchmark client.'
                }
                $beforeCount = Get-StartedCount $nodeId
                Invoke-Compose -ComposeArguments @('up', '-d', "node$nodeId") | Out-Null
                $deadline = [DateTimeOffset]::UtcNow.AddSeconds(25)
                while ([DateTimeOffset]::UtcNow -lt $deadline) {
                    if ((Get-StartedCount $nodeId) -gt $beforeCount) { break }
                    Start-Sleep -Milliseconds 100
                }
                if ((Get-StartedCount $nodeId) -le $beforeCount) {
                    throw "Node $nodeId did not report startup after restart."
                }
                [IO.File]::WriteAllText((Join-Path $controlDir 'restart-ack.txt'), (UtcStamp), [Text.UTF8Encoding]::new($false))
                $restartHandled = $true
            }
            Start-Sleep -Milliseconds 100
            $process.Refresh()
        }
        $process.WaitForExit()
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        [IO.File]::WriteAllText("$logBase-client.log", $stdout + [Environment]::NewLine + $stderr, [Text.UTF8Encoding]::new($false))
        if ($process.ExitCode -ne 0) { throw "Benchmark failed (exit $($process.ExitCode)); see $logBase-client.log" }
    } finally {
        if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
        & $script:dockerPath rm -f $containerName 2>$null | Out-Null
    }
}

$createdTemp = $false
$builtImage = $false
try {
    Assert-PortsAvailable
    & $dockerPath info --format '{{.ServerVersion}}' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Docker engine is not available.' }
    New-Item -ItemType Directory -Path $controlRoot | Out-Null
    $createdTemp = $true
    foreach ($node in @('node0', 'node1', 'node2')) {
        New-Item -ItemType Directory -Path (Join-Path $dataRoot $node) | Out-Null
    }
    $buildLog = Join-Path $resultsDir "stage4-$runId-docker-build.log"
    & $dockerPath compose -p $projectName -f $composeFile build *> $buildLog
    if ($LASTEXITCODE -ne 0) { throw "Docker image build failed; see $buildLog" }
    $builtImage = $true
    Invoke-Compose -ComposeArguments @('config', '--quiet') | Out-Null
    Invoke-Compose -ComposeArguments @('up', '-d', 'node0', 'node1', 'node2', 'netem0', 'netem1', 'netem2') | Out-Null
    foreach ($node in @('netem0', 'netem1', 'netem2')) {
        Invoke-Compose -ComposeArguments @('exec', '-T', $node, 'tc', '-V') | Out-Null
    }

    foreach ($profile in $Profiles) {
        $networkProfile = if ($profile -eq 'leader-kill') { 'normal' } else { $profile }
        Set-NetemProfile $networkProfile
        $condition = $profile
        foreach ($workload in @('90-10', '50-50')) {
            for ($runNumber = 1; $runNumber -le $Runs; $runNumber++) {
                Start-BenchmarkRun $workload $condition $runNumber
            }
        }
    }
    foreach ($node in @('node0', 'node1', 'node2')) {
        $nodeLog = Join-Path $resultsDir "stage4-$runId-$node.log"
        & $dockerPath compose -p $projectName -f $composeFile logs --no-color --no-log-prefix $node *> $nodeLog
    }
    Write-Output "Stage 4 smoke experiment completed. Results and logs: $resultsDir"
} finally {
    & $dockerPath compose -p $projectName -f $composeFile down --remove-orphans 2>$null | Out-Null
    if ($createdTemp -and (Test-Path -LiteralPath $tempRoot)) {
        $resolvedTemp = (Resolve-Path -LiteralPath $env:TEMP).Path.TrimEnd('\') + '\'
        $resolvedRoot = (Resolve-Path -LiteralPath $tempRoot).Path
        if (($resolvedRoot.StartsWith($resolvedTemp, [StringComparison]::OrdinalIgnoreCase)) -and ((Split-Path -Leaf $resolvedRoot) -eq "salc-stage4-$runId")) {
            Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
        } else {
            throw "Refusing to remove unexpected path: $resolvedRoot"
        }
    }
}
