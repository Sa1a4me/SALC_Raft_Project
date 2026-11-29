param(
    [ValidateSet('check', 'full')]
    [string]$Plan = 'check'
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$composeFile = Join-Path $projectRoot 'docker-compose.salc.yml'
$dockerPath = (Get-Command docker -ErrorAction Stop).Source
$resultsRoot = Join-Path $projectRoot 'results\salc'
if (-not (Test-Path -LiteralPath $resultsRoot)) {
    New-Item -ItemType Directory -Path $resultsRoot | Out-Null
}

$batchId = [guid]::NewGuid().ToString('N')
$sourceCommit = (& git -C $projectRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Could not read the source git commit.' }

if ($Plan -eq 'check') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('normal', 'delay25')
    $workloads = @('90-10', '50-50')
    $runs = 1
    $warmup = 50
    $samples = 60
} else {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('normal', 'delay10', 'delay25', 'leader-kill')
    $workloads = @('90-10', '50-50')
    $runs = 5
    $warmup = 50
    $samples = 300
}

$clientSettings = [ordered]@{
    benchmarkRequestTimeoutMs = 5000
    benchmarkRetryMaxAttempts = 8
    benchmarkRetrySleepMs = 500
    recoveryProbeIntervalMs = 100
    recoveryProbeTimeoutMs = 500
    recoveryProbeRetryPolicy = 'noRetry'
}
$batchFolderName = "stage4b-$Plan-$batchId"
$batchFolder = Join-Path $resultsRoot $batchFolderName
New-Item -ItemType Directory -Path $batchFolder | Out-Null
$summaryRows = [System.Collections.Generic.List[object]]::new()
$buildCompleted = $false

function Invoke-Compose([string[]]$Arguments) {
    $output = & $script:dockerPath compose -p $script:projectName -f $script:composeFile @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed: $($Arguments -join ' '): $($output -join ' ')" }
    if ($null -eq $output) { return '' }
    return ,$output
}

function Invoke-ComposeExec([string]$Service, [string[]]$Command, [switch]$AllowFailure) {
    $output = & $script:dockerPath compose -p $script:projectName -f $script:composeFile exec -T $Service @Command 2>&1
    if ($LASTEXITCODE -ne 0 -and -not $AllowFailure) {
        throw "docker compose exec $Service $($Command -join ' ') failed: $($output -join ' ')"
    }
    if ($null -eq $output) { return '' }
    return ,$output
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
    return [DateTimeOffset]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-NodeIpAddresses {
    $addresses = @{}
    foreach ($id in 0..2) {
        $containerId = ((Invoke-Compose @('ps', '-q', "node$id")) -join '').Trim()
        if (-not $containerId) { throw "Could not find node$id container." }
        $ip = (& $script:dockerPath inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $containerId).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $ip) { throw "Could not read node$id container IP." }
        $addresses[$id] = $ip
    }
    return $addresses
}

function Wait-ForCluster([string]$Mode, [int]$ExpectedLeaseMs) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(90)
    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        $allStarted = $true
        $allSettings = $true
        $leaderSeen = $false
        foreach ($id in 0..2) {
            $lines = Invoke-Compose @('logs', '--no-color', '--no-log-prefix', "node$id")
            $joined = $lines -join "`n"
            if ($joined -notmatch "Raft node $id started\.") { $allStarted = $false }
            $setting = @($joined -split "`n" | Select-String -Pattern "node$id read settings:") | Select-Object -Last 1
            if (-not $setting) { $allSettings = $false }
            if ($joined -match 'observed leader change: node[0-2] \(term=') { $leaderSeen = $true }
        }
        if ($allStarted -and $allSettings -and $leaderSeen) {
            foreach ($id in 0..2) {
                $joined = (Invoke-Compose @('logs', '--no-color', '--no-log-prefix', "node$id")) -join "`n"
                $settingsLine = ($joined -split "`n" | Select-String -Pattern "node$id read settings:" | Select-Object -Last 1).Line
                if ($settingsLine -notmatch "mode=$Mode .*leaseMs=$ExpectedLeaseMs(?:\s|$)") {
                    throw "node$id read settings do not match $Mode / leaseMs=${ExpectedLeaseMs}: $settingsLine"
                }
            }
            return
        }
        Start-Sleep -Milliseconds 250
    }
    throw 'Timed out waiting for all three nodes, read-settings lines, and an elected leader.'
}

function Set-InterNodeNetem([int]$DelayMs) {
    $ips = Get-NodeIpAddresses
    foreach ($sourceId in 0..2) {
        $service = "netem$sourceId"
        Invoke-ComposeExec $service @('tc', 'qdisc', 'replace', 'dev', 'eth0', 'root', 'handle', '1:', 'prio', 'bands', '3') | Out-Null
        foreach ($targetId in 0..2) {
            if ($targetId -eq $sourceId) { continue }
            Invoke-ComposeExec $service @('tc', 'filter', 'replace', 'dev', 'eth0', 'protocol', 'ip', 'parent', '1:', 'prio', '1', 'u32', 'match', 'ip', 'dst', "$($ips[$targetId])/32", 'flowid', '1:3') | Out-Null
        }
        Invoke-ComposeExec $service @('tc', 'qdisc', 'replace', 'dev', 'eth0', 'parent', '1:3', 'handle', '30:', 'netem', 'delay', "${DelayMs}ms") | Out-Null
    }
}

function Capture-NetworkEvidence([string]$Phase, [string]$Path, [int]$TargetRttMs) {
    $ips = Get-NodeIpAddresses
    $lines = [System.Collections.Generic.List[string]]::new()
    $measurements = [System.Collections.Generic.List[object]]::new()
    $rttMismatches = [System.Collections.Generic.List[string]]::new()
    $lines.Add("phase=$Phase utc=$(UtcStamp) targetRttMs=$TargetRttMs")
    foreach ($id in 0..2) {
        $service = "netem$id"
        $lines.Add("--- node$id tc qdisc show ---")
        $lines.AddRange([string[]](Invoke-ComposeExec $service @('tc', 'qdisc', 'show', 'dev', 'eth0')))
        $lines.Add("--- node$id tc filter show ---")
        $lines.AddRange([string[]](Invoke-ComposeExec $service @('tc', 'filter', 'show', 'dev', 'eth0')))
    }
    foreach ($sourceId in 0..2) {
        foreach ($targetId in 0..2) {
            if ($targetId -eq $sourceId) { continue }
            $service = "netem$sourceId"
            $targetIp = $ips[$targetId]
            $lines.Add("--- ping node$sourceId -> node$targetId ($targetIp), 20 packets ---")
            $ping = Invoke-ComposeExec $service @('ping', '-n', '-c', '20', '-i', '0.02', '-W', '2', $targetIp)
            $lines.AddRange([string[]]$ping)
            $joined = $ping -join "`n"
            $match = [regex]::Match($joined, ' = [0-9.]+/([0-9.]+)/[0-9.]+/[0-9.]+ ms')
            if (-not $match.Success) {
                [IO.File]::WriteAllLines($Path, $lines, [Text.UTF8Encoding]::new($false))
                throw "Could not parse RTT for node$sourceId -> node$targetId; check evidence at $Path"
            }
            $avg = [double]::Parse($match.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
            $measurements.Add([ordered]@{ source = "node$sourceId"; target = "node$targetId"; targetIp = $targetIp; averageRttMs = $avg })
            if ($TargetRttMs -gt 0) {
                $tolerance = [Math]::Max(5.0, $TargetRttMs * 0.20)
                if ([Math]::Abs($avg - $TargetRttMs) -gt $tolerance) {
                    $rttMismatches.Add("node$sourceId -> node$targetId measured $avg ms; target about $TargetRttMs ms (tolerance +/- $tolerance ms)")
                }
            }
        }
    }
    [IO.File]::WriteAllLines($Path, $lines, [Text.UTF8Encoding]::new($false))
    if ($rttMismatches.Count -gt 0) { throw (($rttMismatches -join '; ') + '. Stopping before benchmark.') }
    return ,$measurements
}
function Get-FilteredNodeLogs([string]$RunFolder) {
    $all = [System.Collections.Generic.List[string]]::new()
    foreach ($id in 0..2) {
        $lines = Invoke-Compose @('logs', '--no-color', '--no-log-prefix', "node$id")
        $filtered = @($lines | Select-String -Pattern 'read settings|observed leader change|role change|term=') | ForEach-Object { $_.Line }
        $path = Join-Path $RunFolder "node$id.log"
        [IO.File]::WriteAllLines($path, [string[]]$filtered, [Text.UTF8Encoding]::new($false))
        $all.AddRange([string[]]$filtered)
    }
    return ,$all
}

function Get-EventTime([string]$Line) {
    $m = [regex]::Match($Line, '^\[(?<time>[^\]]+)\]')
    if (-not $m.Success) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($m.Groups['time'].Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) { return $parsed.ToUniversalTime() }
    return $null
}

function Get-ServerRecovery([string[]]$Lines, [DateTimeOffset]$KillAt, [int]$KilledNode) {
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($line in $Lines) {
        $m = [regex]::Match($line, '^\[[^\]]+\] node(?<observer>[0-2]) observed leader change: (?<leader>node[0-2]|unknown) \(term=(?<term>\d+)\)')
        if (-not $m.Success) { continue }
        $observer = [int]$m.Groups['observer'].Value
        $leader = $m.Groups['leader'].Value
        if ($observer -eq $KilledNode -or $leader -eq 'unknown' -or $leader -eq "node$KilledNode") { continue }
        $at = Get-EventTime $line
        if ($null -ne $at -and $at -ge $KillAt) {
            $candidates.Add([ordered]@{ atUtc = $at; observer = "node$observer"; leader = $leader; term = [int]$m.Groups['term'].Value })
        }
    }
    $first = $candidates | Sort-Object atUtc | Select-Object -First 1
    if (-not $first) { return [ordered]@{ firstObservedLeaderChangeUtc = $null; observer = $null; newLeader = $null; term = $null; recoveryMs = $null } }
    return [ordered]@{ firstObservedLeaderChangeUtc = $first.atUtc.ToString('o'); observer = $first.observer; newLeader = $first.leader; term = $first.term; recoveryMs = [Math]::Round(($first.atUtc - $KillAt).TotalMilliseconds,3) }
}
function Get-TermReport([string[]]$Lines, [DateTimeOffset]$ConditionStart, [DateTimeOffset]$RunEnd) {
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($line in $Lines) {
        $termMatch = [regex]::Match($line, 'term=(\d+)')
        if (-not $termMatch.Success) { continue }
        $termValue = [int]$termMatch.Groups[1].Value
        $time = Get-EventTime $line
        if ($null -eq $time) { continue }
        $events.Add([ordered]@{ atUtc = $time; term = $termValue; line = $line })
    }
    $baseline = @($events | Where-Object { $_.atUtc -lt $ConditionStart } | ForEach-Object term)
    $baselineTerm = if ($baseline.Count) { ($baseline | Measure-Object -Maximum).Maximum } else { $null }
    $during = @($events | Where-Object { $_.atUtc -ge $ConditionStart -and $_.atUtc -le $RunEnd })
    $newTerms = @($during | ForEach-Object term | Sort-Object -Unique)
    $higher = if ($null -ne $baselineTerm) { @($newTerms | Where-Object { $_ -gt $baselineTerm }) } else { @() }
    return [ordered]@{ baselineTerm = $baselineTerm; termsObservedDuringCondition = $newTerms; higherTermObservedDuringCondition = ($higher.Count -gt 0); termChangeCountDuringCondition = $higher.Count }
}

function Invoke-Benchmark([string]$Mode, [string]$Workload, [string]$Condition, [int]$Repeat,
                         [int]$Warmup, [int]$Samples, [string]$RunId, [string]$RunFolder,
                         [string]$ControlPath, [string]$ControlName) {
    $tag = "$Mode-$Workload-$Condition-repeat$Repeat-$RunId"
    $argsText = "$Mode $Workload $Condition $Repeat $Warmup $Samples /control/$ControlName"
    $containerName = "$script:projectName-bench"
    $psi = [Diagnostics.ProcessStartInfo]::new($script:dockerPath)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($arg in @('compose','-p',$script:projectName,'-f',$script:composeFile,'run','-T','--name',$containerName,'--no-deps','benchmark',"-Dexec.args=$argsText")) { $psi.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::new(); $process.StartInfo = $psi
    if (-not $process.Start()) { throw 'Could not start benchmark container.' }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync(); $stderrTask = $process.StandardError.ReadToEndAsync()
    $killHandled = $false; $restartHandled = $false
    try {
        while (-not $process.HasExited) {
            $killRequest = Join-Path $ControlPath 'kill-request.txt'
            if ((Test-Path -LiteralPath $killRequest) -and -not $killHandled) {
                $nodeText = (Get-Content -LiteralPath $killRequest -Raw).Trim(); $nodeId = 0
                if (-not [int]::TryParse($nodeText,[ref]$nodeId) -or $nodeId -lt 0 -or $nodeId -gt 2) { throw "Invalid node id: $nodeText" }
                $nodeContainer = ((Invoke-Compose @('ps','-q',"node$nodeId")) -join '').Trim()
                Invoke-Compose @('kill','--signal','SIGKILL',"node$nodeId") | Out-Null
                $finishedAt = (& $script:dockerPath inspect --format '{{.State.FinishedAt}}' $nodeContainer).Trim()
                if ($LASTEXITCODE -ne 0 -or $finishedAt -match '^0001-') { throw "Docker did not report a finished time for killed node$nodeId." }
                $killUtc = [DateTimeOffset]::Parse($finishedAt).ToUniversalTime().ToString('o')
                [IO.File]::WriteAllText((Join-Path $ControlPath 'kill-ack.txt'),$killUtc,[Text.UTF8Encoding]::new($false))
                $killHandled = $true
            }
            $restartRequest = Join-Path $ControlPath 'restart-request.txt'
            if ((Test-Path -LiteralPath $restartRequest) -and -not $restartHandled) {
                $requestLines = Get-Content -LiteralPath $restartRequest; $nodeId = 0
                if ($requestLines.Count -lt 4 -or -not [int]::TryParse($requestLines[0],[ref]$nodeId) -or $nodeId -lt 0 -or $nodeId -gt 2) { throw 'Invalid restart request.' }
                $before = ((Invoke-Compose @('logs','--no-color','--no-log-prefix',"node$nodeId")) | Select-String -SimpleMatch "Raft node $nodeId started.").Count
                Invoke-Compose @('up','-d',"node$nodeId") | Out-Null
                $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
                do {
                    Start-Sleep -Milliseconds 200
                    $after = ((Invoke-Compose @('logs','--no-color','--no-log-prefix',"node$nodeId")) | Select-String -SimpleMatch "Raft node $nodeId started.").Count
                } while ($after -le $before -and [DateTimeOffset]::UtcNow -lt $deadline)
                if ($after -le $before) { throw "node$nodeId failed to restart." }
                [IO.File]::WriteAllText((Join-Path $ControlPath 'restart-ack.txt'),(UtcStamp),[Text.UTF8Encoding]::new($false))
                $restartHandled = $true
            }
            Start-Sleep -Milliseconds 50; $process.Refresh()
        }
        $process.WaitForExit()
        $stdout = $stdoutTask.Result; $stderr = $stderrTask.Result
        [IO.File]::WriteAllText((Join-Path $RunFolder 'client.log'),$stdout+[Environment]::NewLine+$stderr,[Text.UTF8Encoding]::new($false))
        if ($process.ExitCode -ne 0) { throw "Benchmark exited $($process.ExitCode); inspect $RunFolder\client.log" }
    } finally {
        if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose(); & $script:dockerPath rm -f $containerName 2>$null | Out-Null
    }
}

function Start-RecoveryProbe([string]$ControlName, [string]$ControlPath) {
    $probeName = "$script:projectName-probe"
    $args = @('compose','-p',$script:projectName,'-f',$script:composeFile,'run','-d','-T','--name',$probeName,'--no-deps','--entrypoint','mvn','probe',
        '-q','compile','exec:java','-Dexec.mainClass=org.example.client.SalcRecoveryProbe',"-Dexec.args=/control/$ControlName")
    $output = & $script:dockerPath @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not start recovery probe: $($output -join ' ')" }
    $ready = Join-Path $ControlPath 'probe-ready.txt'; $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
    while (-not (Test-Path -LiteralPath $ready) -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path -LiteralPath $ready)) { throw 'Recovery probe did not start.' }
}

function Complete-RecoveryProbe([string]$ControlPath, [string]$RunFolder) {
    $done = Join-Path $ControlPath 'probe-done.txt'; $deadline = [DateTimeOffset]::UtcNow.AddSeconds(140)
    while (-not (Test-Path -LiteralPath $done) -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
    $log = & $script:dockerPath logs "$script:projectName-probe" 2>&1
    [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe.log'),[string[]]$log,[Text.UTF8Encoding]::new($false))
    if (-not (Test-Path -LiteralPath (Join-Path $ControlPath 'probe-result.csv'))) { throw 'Recovery probe did not record first success.' }
    Copy-Item -LiteralPath (Join-Path $ControlPath 'probe-result.csv') -Destination (Join-Path $RunFolder 'recovery-probe.csv')
}

function Run-One([string]$Mode, [string]$Workload, [string]$Condition, [int]$Repeat,
                 [int]$Warmup, [int]$Samples, [int]$TargetDelayMs, [int]$ExpectedLeaseMs) {
    $runId = [guid]::NewGuid().ToString('N')
    $runFolder = Join-Path $script:resultsRoot $runId
    if (Test-Path -LiteralPath $runFolder) { throw "Run folder already exists: $runFolder" }
    New-Item -ItemType Directory -Path $runFolder | Out-Null
    $tempRoot = Join-Path $env:TEMP "salc-stage4b-$runId"
    $controlRoot = Join-Path $tempRoot 'control'
    $dataRoot = Join-Path $tempRoot 'raft-data'
    $controlName = $runId
    $controlPath = Join-Path $controlRoot $controlName
    $script:projectName = "salc4b$($runId.Substring(0,8))"
    $script:envDataRoot = $dataRoot.Replace('\','/')
    $env:SALC_DATA_ROOT = $script:envDataRoot
    $env:SALC_CONTROL_ROOT = $controlRoot.Replace('\','/')
    $env:SALC_RESULTS_DIR = $runFolder.Replace('\','/')
    $env:SALC_M2_ROOT = (Join-Path $env:USERPROFILE '.m2\repository').Replace('\','/')
    $env:RAFT_READ_MODE = $Mode
    $runStart = UtcStamp
    $conditionApplied = $null
    $status = 'failed'
    $beforeRtt = @(); $afterRtt = @(); $settingsLines = @(); $termReport = @{}
    try {
        Assert-PortsAvailable
        $engine = & $script:dockerPath info --format '{{.ServerVersion}}'
        if ($LASTEXITCODE -ne 0) { throw 'Docker engine is not available.' }
        New-Item -ItemType Directory -Path $controlPath | Out-Null
        foreach ($id in 0..2) { New-Item -ItemType Directory -Path (Join-Path $dataRoot "node$id") | Out-Null }
        if (-not $script:buildCompleted) {
            $buildLog = Join-Path $script:resultsRoot "stage4b-$script:batchId-docker-build.log"
            & $script:dockerPath compose -p $script:projectName -f $script:composeFile build *> $buildLog
            if ($LASTEXITCODE -ne 0) { throw "Docker build failed; log is $buildLog" }
            $script:buildCompleted = $true
        }
        Invoke-Compose @('config','--quiet') | Out-Null
        Invoke-Compose @('up','-d','node0','node1','node2','netem0','netem1','netem2') | Out-Null
        Wait-ForCluster $Mode $ExpectedLeaseMs
        $beforePath = Join-Path $runFolder 'network-before.txt'
        $beforeRtt = Capture-NetworkEvidence 'before-condition' $beforePath 0
        if ($TargetDelayMs -gt 0) { Set-InterNodeNetem $TargetDelayMs }
        $conditionApplied = UtcStamp
        $targetRtt = if ($TargetDelayMs -gt 0) { 2 * $TargetDelayMs } else { 0 }
        $afterPath = Join-Path $runFolder 'network-after.txt'
        $afterRtt = Capture-NetworkEvidence 'after-condition' $afterPath $targetRtt
        $settingsLines = foreach ($id in 0..2) {
            $text = (Invoke-Compose @('logs','--no-color','--no-log-prefix',"node$id")) -join "`n"
            ($text -split "`n" | Select-String -Pattern "node$id read settings:" | Select-Object -Last 1).Line
        }
        if ($Condition -eq 'leader-kill') { Start-RecoveryProbe $controlName $controlPath }
        $measureStart = UtcStamp
        Invoke-Benchmark $Mode $Workload $Condition $Repeat $Warmup $Samples $runId $runFolder $controlPath $controlName
        $measureEnd = UtcStamp
        if ($Condition -eq 'leader-kill') { Complete-RecoveryProbe $controlPath $runFolder }
        $filteredLogs = Get-FilteredNodeLogs $runFolder
        $runEnd = UtcStamp
        $termReport = Get-TermReport $filteredLogs ([DateTimeOffset]::Parse($conditionApplied)) ([DateTimeOffset]::Parse($runEnd))
        $expectedLines = @($settingsLines | Where-Object { $_ -match "mode=$Mode .*leaseMs=$ExpectedLeaseMs(?:\s|$)" })
        if ($expectedLines.Count -ne 3) { throw "Expected lease settings were not confirmed on all nodes: $($settingsLines -join ' || ')" }
        $summaryFile = Get-ChildItem $runFolder -Filter '*_summary.csv' | Select-Object -First 1
        if (-not $summaryFile) { throw 'Benchmark summary CSV is missing.' }
        $summary = Import-Csv -LiteralPath $summaryFile.FullName | Select-Object -First 1
        $metadata = [ordered]@{
            runId = $runId; plan = $script:Plan; mode = $Mode; workload = $Workload; condition = $Condition; repeat = $Repeat
            warmupRequests = $Warmup; measuredRequests = $Samples; targetDelayOneWayMs = $TargetDelayMs
            expectedInterNodeRttMs = $targetRtt; sourceGitCommit = $script:sourceCommit
            timestampsUtc = [ordered]@{ runStart = $runStart; conditionApplied = $conditionApplied; measureStart = $measureStart; measureEnd = $measureEnd; runEnd = $runEnd }
            clientSettings = $script:clientSettings; serverReadSettings = $settingsLines
            rttBefore = $beforeRtt; rttAfter = $afterRtt; termReport = $termReport
            dockerEngineVersion = $engine.Trim(); getMeanMs = $summary.get_mean_ms; getP95Ms = $summary.get_p95_ms
            errorCount = $summary.error_count; throughputReqS = $summary.throughput_req_s; resultStatus = 'completed'
        }
        if ($Condition -eq 'leader-kill') {
            $killAt = [DateTimeOffset]::Parse((Get-Content (Join-Path $controlPath 'kill-ack.txt') -Raw).Trim())
            $killedNode = [int](Get-Content (Join-Path $controlPath 'kill-request.txt') -Raw).Trim()
            $metadata['killTimestampUtc'] = $killAt.ToString('o')
            $metadata['killedNode'] = $killedNode
            $metadata['clientProbeRecovery'] = Import-Csv -LiteralPath (Join-Path $runFolder 'recovery-probe.csv') | Select-Object -First 1
            $metadata['serverRecovery'] = Get-ServerRecovery $filteredLogs $killAt $killedNode
        }
        $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $runFolder 'metadata.json') -Encoding utf8
        $summaryRows.Add([pscustomobject]@{ runId=$runId; mode=$Mode; workload=$Workload; condition=$Condition; repeat=$Repeat; meanGetMs=$summary.get_mean_ms; p95GetMs=$summary.get_p95_ms; errors=$summary.error_count; termChanged=$termReport.higherTermObservedDuringCondition })
        Write-Output "Completed $Mode $Workload $Condition repeat=$Repeat -> $runFolder"
    } catch {
        $errorText = $_.Exception.Message
        [IO.File]::WriteAllText((Join-Path $runFolder 'failure.txt'),$errorText,[Text.UTF8Encoding]::new($false))
        $failureMeta = [ordered]@{ runId=$runId; mode=$Mode; workload=$Workload; condition=$Condition; repeat=$Repeat; sourceGitCommit=$script:sourceCommit; resultStatus='failed'; failure=$errorText; startedUtc=$runStart; failedUtc=(UtcStamp); targetDelayOneWayMs=$TargetDelayMs; clientSettings=$script:clientSettings }
        $failureMeta | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $runFolder 'metadata.json') -Encoding utf8
        throw
    } finally {
        & $script:dockerPath compose -p $script:projectName -f $script:composeFile down --remove-orphans 2>$null | Out-Null
        & $script:dockerPath rm -f "$script:projectName-probe" 2>$null | Out-Null
        if (Test-Path -LiteralPath $tempRoot) {
            $resolvedTemp = (Resolve-Path -LiteralPath $env:TEMP).Path.TrimEnd('\') + '\'
            $resolvedRoot = (Resolve-Path -LiteralPath $tempRoot).Path
            if ($resolvedRoot.StartsWith($resolvedTemp,[StringComparison]::OrdinalIgnoreCase) -and (Split-Path -Leaf $resolvedRoot) -eq "salc-stage4b-$runId") {
                Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
            } else { throw "Refusing to remove unexpected temp path $resolvedRoot" }
        }
    }
}

try {
    foreach ($condition in $conditions) {
        $delay = switch ($condition) { 'delay10' { 10 }; 'delay25' { 25 }; default { 0 } }
        $leaseMap = @{ B1 = 0; B2 = 30; B3 = 135 }
        foreach ($workload in $workloads) {
            for ($repeat = 1; $repeat -le $runs; $repeat++) {
                foreach ($mode in $modes) {
                    Run-One $mode $workload $condition $repeat $warmup $samples $delay $leaseMap[$mode]
                }
            }
        }
    }
    $summaryPath = Join-Path $batchFolder 'summary.csv'
    $summaryRows | Export-Csv -LiteralPath $summaryPath -NoTypeInformation -Encoding utf8
    Write-Output "Stage 4b $Plan completed. Summary: $summaryPath"
} finally {
    $env:SALC_DATA_ROOT = $null; $env:SALC_CONTROL_ROOT = $null; $env:SALC_RESULTS_DIR = $null
    $env:SALC_M2_ROOT = $null; $env:RAFT_READ_MODE = $null
}
