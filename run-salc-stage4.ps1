param(
    [ValidateSet('check', 'kill-check', 'probe-check', 'trace-check', 'retry-b3', 'stale-check', 'phase1', 'phase2', 'stop')]
    [string]$Plan = 'check',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$composeFile = Join-Path $projectRoot 'docker-compose.salc.yml'
$dockerPath = (Get-Command docker -ErrorAction Stop).Source
$resultsRoot = Join-Path $projectRoot 'results\salc'
if (-not (Test-Path -LiteralPath $resultsRoot)) {
    New-Item -ItemType Directory -Path $resultsRoot | Out-Null
}
if ($Plan -eq 'stop') {
    $projectNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($containerId in (& $dockerPath ps -aq --filter 'label=com.docker.compose.project')) {
        $name = (& $dockerPath inspect --format '{{ index .Config.Labels "com.docker.compose.project" }}' $containerId).Trim()
        if ($name.StartsWith('salc4b',[StringComparison]::OrdinalIgnoreCase)) { [void]$projectNames.Add($name) }
    }
    if ($projectNames.Count -eq 0) { Write-Output 'No active Stage 4 experiment containers.'; exit 0 }
    foreach ($name in $projectNames) {
        & { $ErrorActionPreference = 'Continue'; & $dockerPath compose -p $name -f $composeFile down --remove-orphans }
        if ($LASTEXITCODE -ne 0) { throw "Could not stop experiment project $name" }
        Write-Output "Stopped $name"
    }
    exit 0
}

$batchId = [guid]::NewGuid().ToString('N')
$sourceCommit = (& git -C $projectRoot rev-parse HEAD).Trim()
$sourceStatus = & git -C $projectRoot status --porcelain
$sourceTreeDirty = ($sourceStatus.Count -gt 0)
if ($LASTEXITCODE -ne 0) { throw 'Could not read the source git commit.' }

$firstRepeat = 1
if ($Plan -eq 'check') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('normal', 'delay25')
    $workloads = @('90-10', '50-50')
    $runs = 1
    $warmup = 50
    $samples = 60
} elseif ($Plan -eq 'kill-check') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('leader-kill')
    $workloads = @('90-10')
    $runs = 1
    $warmup = 50
    $samples = 60
} elseif ($Plan -eq 'probe-check') {
    $modes = @('B1')
    $conditions = @('leader-kill')
    $workloads = @('90-10')
    $runs = 1
    $warmup = 50
    $samples = 60
} elseif ($Plan -eq 'trace-check') {
    $modes = @('B1')
    $conditions = @('normal')
    $workloads = @('90-10')
    $runs = 1
    $warmup = 5
    $samples = 20
} elseif ($Plan -eq 'retry-b3') {
    $modes = @('B3')
    $conditions = @('leader-kill')
    $workloads = @('90-10')
    $firstRepeat = 3
    $runs = 3
    $warmup = 50
    $samples = 300
} elseif ($Plan -eq 'stale-check') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('normal')
    $workloads = @('90-10')
    $runs = 1
    $warmup = 0
    $samples = 10
} elseif ($Plan -eq 'phase1') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('normal', 'delay10', 'delay25')
    $workloads = @('90-10', '50-50')
    $runs = 5
    $warmup = 50
    $samples = 300
} elseif ($Plan -eq 'phase2') {
    $modes = @('B1', 'B2', 'B3')
    $conditions = @('leader-kill')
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
    recoveryProbeRetryPolicy = 'retryForeverWithSleep(100ms)'
}
$batchFolderName = "stage4b-$Plan-$batchId"
$batchFolder = Join-Path $resultsRoot $batchFolderName
New-Item -ItemType Directory -Path $batchFolder | Out-Null
$summaryRows = [System.Collections.Generic.List[object]]::new()
$buildCompleted = $false

function Invoke-Compose([string[]]$Arguments) {
    $output = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath compose -p $script:projectName -f $script:composeFile @Arguments 2>&1 }
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed: $($Arguments -join ' '): $($output -join ' ')" }
    if ($null -eq $output) { return '' }
    return ,$output
}

function Invoke-ComposeExec([string]$Service, [string[]]$Command, [switch]$AllowFailure) {
    $output = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath compose -p $script:projectName -f $script:composeFile exec -T $Service @Command 2>&1 }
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
function Start-RttSeries([hashtable]$Ips) {
    foreach ($sourceId in 0..2) {
        foreach ($targetId in 0..2) {
            if ($targetId -eq $sourceId) { continue }
            $file = "/results/rtt-timeseries-node$sourceId-node$targetId.log"
            $command = "ping -D -n -i 0.2 $($Ips[$targetId]) > $file 2>&1 < /dev/null &"
            Invoke-ComposeExec "netem$sourceId" @('sh', '-c', $command) | Out-Null
        }
    }
}

function Stop-RttSeries {
    foreach ($id in 0..2) {
        Invoke-ComposeExec "netem$id" @('sh', '-c', 'pkill -INT -x ping 2>/dev/null || true') -AllowFailure | Out-Null
    }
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

function Test-RunAlreadyCompleted([string]$RunKey) {
    foreach ($folder in Get-ChildItem -LiteralPath $script:resultsRoot -Directory) {
        $path = Join-Path $folder.FullName 'metadata.json'
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try { $metadata = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { continue }
        if ($metadata.runKey -eq $RunKey -and $metadata.resultStatus -eq 'completed') { return $true }
    }
    return $false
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
    $killHandled = $false; $restartHandled = $false; $termWatchAbort = $false; $lastTermCheck = [DateTimeOffset]::MinValue
    try {
        while (-not $process.HasExited) {
            # The recovery probe finishes as soon as it observes a successful read.
            # Copy its evidence now, before the benchmark's later persistence check.
            if ($Condition -eq 'leader-kill' -and (Test-Path -LiteralPath (Join-Path $ControlPath 'probe-done.txt')) -and
                -not (Test-Path -LiteralPath (Join-Path $RunFolder 'recovery-probe.csv'))) {
                $probeCsv = Join-Path $ControlPath 'probe-result.csv'
                if (Test-Path -LiteralPath $probeCsv) { Copy-Item -LiteralPath $probeCsv -Destination (Join-Path $RunFolder 'recovery-probe.csv') }
            }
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
            if ($Condition -ne 'leader-kill' -and -not $termWatchAbort -and ([DateTimeOffset]::UtcNow - $lastTermCheck).TotalMilliseconds -ge 200) {
                $lastTermCheck = [DateTimeOffset]::UtcNow
                $sampleCandidate = Get-ChildItem -LiteralPath $RunFolder -Filter '*_samples.csv' | Select-Object -First 1
                if ($sampleCandidate) {
                    try {
                        $currentSamples = @(Import-Csv -LiteralPath $sampleCandidate.FullName)
                        if ($currentSamples.Count -gt 0) {
                            $windowStart = [DateTimeOffset]::Parse($currentSamples[0].start_utc).ToUniversalTime()
                            $logLines = [Collections.Generic.List[string]]::new()
                            foreach ($id in 0..2) { $logLines.AddRange([string[]](Invoke-Compose @('logs','--no-color','--no-log-prefix',"node$id"))) }
                            $watchReport = Get-TermReport ([string[]]$logLines) $windowStart ([DateTimeOffset]::UtcNow)
                            if ($watchReport.higherTermObservedDuringCondition) {
                                $reason = 'Raft term changed during the measured request window.'
                                [IO.File]::WriteAllText((Join-Path $ControlPath 'invalid-run.txt'),$reason,[Text.UTF8Encoding]::new($false))
                                & { $ErrorActionPreference = 'Continue'; & $script:dockerPath kill $containerName 2>$null | Out-Null }
                                $termWatchAbort = $true
                            }
                        }
                    } catch { }
                }
            }
            Start-Sleep -Milliseconds 50; $process.Refresh()
        }
        $process.WaitForExit()
        $stdout = $stdoutTask.Result; $stderr = $stderrTask.Result
        [IO.File]::WriteAllText((Join-Path $RunFolder 'client.log'),$stdout+[Environment]::NewLine+$stderr,[Text.UTF8Encoding]::new($false))
        if ($process.ExitCode -ne 0) { throw "Benchmark exited $($process.ExitCode); inspect $RunFolder\client.log" }
    } finally {
        if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose(); & { $ErrorActionPreference = 'Continue'; & $script:dockerPath rm -f $containerName 2>$null | Out-Null }
    }
}

function Start-RecoveryProbe([string]$ControlName, [string]$ControlPath) {
    $probeName = "$script:projectName-probe"
    $dockerArgs = @('compose','-p',$script:projectName,'-f',$script:composeFile,'run','-d','-T','--name',$probeName,'--no-deps','--entrypoint','mvn','probe',
        '-q','compile','exec:java','-Dexec.mainClass=org.example.client.SalcRecoveryProbe',"-Dexec.args=/control/$ControlName")
    [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-start.log'),
        [string[]]@("command: docker $($dockerArgs -join ' ')", 'starting...'), [Text.UTF8Encoding]::new($false))
    $output = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath @dockerArgs 2>&1 }
    $startExitCode = $LASTEXITCODE
    [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-start.log'),
        [string[]]@("command: docker $($dockerArgs -join ' ')", "exit_code: $startExitCode") + [string[]]$output,
        [Text.UTF8Encoding]::new($false))
    if ($startExitCode -ne 0) { throw "Could not start recovery probe (exit $startExitCode). See recovery-probe-start.log." }
    $ready = Join-Path $ControlPath 'probe-ready.txt'; $deadline = [DateTimeOffset]::UtcNow.AddSeconds(150)
    $containerStatus = 'not found'
    while (-not (Test-Path -LiteralPath $ready) -and [DateTimeOffset]::UtcNow -lt $deadline) {
        $statusOutput = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath inspect --format '{{.State.Status}}' $probeName 2>&1 }
        if ($LASTEXITCODE -eq 0) {
            $containerStatus = ($statusOutput -join '').Trim()
            if ($containerStatus -ne 'running') { break }
        } else { $containerStatus = 'not found'; break }
        Start-Sleep -Milliseconds 100
    }
    if (-not (Test-Path -LiteralPath $ready)) {
        $logs = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath logs $probeName 2>&1 }
        $logsExitCode = $LASTEXITCODE
        [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-container.log'),
            [string[]]@("container_status: $containerStatus", "docker_logs_exit_code: $logsExitCode") + [string[]]$logs,
            [Text.UTF8Encoding]::new($false))
        $ps = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath ps -a --no-trunc --filter "name=$probeName" 2>&1 }
        [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-docker-ps.txt'),
            [string[]]$ps, [Text.UTF8Encoding]::new($false))
        $composeLogs = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath compose -p $script:projectName -f $script:composeFile logs --no-color probe 2>&1 }
        [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-compose-logs.txt'),
            [string[]]$composeLogs, [Text.UTF8Encoding]::new($false))
        throw "Recovery probe did not create probe-ready.txt (container status: $containerStatus). Logs saved in $RunFolder."
    }
}

function Complete-RecoveryProbe([string]$ControlPath, [string]$RunFolder) {
    $done = Join-Path $ControlPath 'probe-done.txt'; $deadline = [DateTimeOffset]::UtcNow.AddSeconds(140)
    while (-not (Test-Path -LiteralPath $done) -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
    $log = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath logs "$script:projectName-probe" 2>&1 }
    [IO.File]::WriteAllLines((Join-Path $RunFolder 'recovery-probe-runtime.log'),[string[]]$log,[Text.UTF8Encoding]::new($false))
    if (-not (Test-Path -LiteralPath (Join-Path $ControlPath 'probe-result.csv'))) { throw 'Recovery probe did not record first success.' }
    $destination = Join-Path $RunFolder 'recovery-probe.csv'
    if (-not (Test-Path -LiteralPath $destination)) {
        Copy-Item -LiteralPath (Join-Path $ControlPath 'probe-result.csv') -Destination $destination
    }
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
    $runKey = "$Mode|$Workload|$Condition|repeat=$Repeat|warmup=$Warmup|samples=$Samples|delay=$TargetDelayMs"
    $conditionApplied = $null
    $status = 'failed'
    $beforeRtt = @(); $afterRtt = @(); $settingsLines = @(); $termReport = @{}; $seriesStarted = $false; $invalidReason = $null
    try {
        Assert-PortsAvailable
        $engine = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath info --format '{{.ServerVersion}}' }
        if ($LASTEXITCODE -ne 0) { throw 'Docker engine is not available.' }
        New-Item -ItemType Directory -Path $controlPath | Out-Null
        foreach ($id in 0..2) { New-Item -ItemType Directory -Path (Join-Path $dataRoot "node$id") | Out-Null }
        if (-not $script:buildCompleted) {
            $buildLog = Join-Path $script:resultsRoot "stage4b-$script:batchId-docker-build.log"
            # Docker writes normal BuildKit progress to stderr. With Stop,
            # PowerShell can treat that native stderr stream as a terminating error.
            $savedErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $script:dockerPath compose -p $script:projectName -f $script:composeFile build *> $buildLog
                $buildExitCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $savedErrorActionPreference
            }
            if ($buildExitCode -ne 0) { throw "Docker build failed (exit $buildExitCode); log is $buildLog" }
            $script:buildCompleted = $true
        }
        Invoke-Compose @('config','--quiet') | Out-Null
        Invoke-Compose @('up','-d','node0','node1','node2','netem0','netem1','netem2') | Out-Null
        Wait-ForCluster $Mode $ExpectedLeaseMs
        if ($script:Plan -eq 'stale-check') {
            $checkOutput = Invoke-Compose @('run','--rm','-T','--no-deps','--entrypoint','mvn','probe',
                '-q','compile','exec:java','-Dexec.mainClass=org.example.client.SalcStaleReadCheck')
            $checkPath = Join-Path $runFolder 'stale-read-check.log'
            [IO.File]::WriteAllLines($checkPath,[string[]]$checkOutput,[Text.UTF8Encoding]::new($false))
            if (-not ($checkOutput -match "STALE_READ_CHECK_OK mode=$Mode .*replicas=3 futureFenceRejected=true")) {
                throw "Stale-read check did not confirm all replicas for $Mode; inspect $checkPath"
            }
        }
        $beforePath = Join-Path $runFolder 'network-before.txt'
        $beforeRtt = Capture-NetworkEvidence 'before-condition' $beforePath 0
        if ($TargetDelayMs -gt 0) { Set-InterNodeNetem $TargetDelayMs }
        $conditionApplied = UtcStamp
        $targetRtt = if ($TargetDelayMs -gt 0) { 2 * $TargetDelayMs } else { 0 }
        $afterPath = Join-Path $runFolder 'network-after.txt'
        $afterRtt = Capture-NetworkEvidence 'after-condition' $afterPath $targetRtt
        Start-RttSeries (Get-NodeIpAddresses)
        $seriesStarted = $true
        $settingsLines = foreach ($id in 0..2) {
            $text = (Invoke-Compose @('logs','--no-color','--no-log-prefix',"node$id")) -join "`n"
            ($text -split "`n" | Select-String -Pattern "node$id read settings:" | Select-Object -Last 1).Line
        }
        if ($Condition -eq 'leader-kill') { Start-RecoveryProbe $controlName $controlPath }
        $measureStart = $null
        Invoke-Benchmark $Mode $Workload $Condition $Repeat $Warmup $Samples $runId $runFolder $controlPath $controlName
        $measureEnd = $null
        if ($Condition -eq 'leader-kill') { Complete-RecoveryProbe $controlPath $runFolder }
        $filteredLogs = Get-FilteredNodeLogs $runFolder
        $runEnd = UtcStamp
        $termReport = @{}
        $expectedLines = @($settingsLines | Where-Object { $_ -match "mode=$Mode .*leaseMs=$ExpectedLeaseMs(?:\s|$)" })
        if ($expectedLines.Count -ne 3) { throw "Expected lease settings were not confirmed on all nodes: $($settingsLines -join ' || ')" }
        $summaryFile = Get-ChildItem $runFolder -Filter '*_summary.csv' | Select-Object -First 1
        if (-not $summaryFile) { throw 'Benchmark summary CSV is missing.' }
        $summary = Import-Csv -LiteralPath $summaryFile.FullName | Select-Object -First 1
        $sampleFile = Get-ChildItem $runFolder -Filter '*_samples.csv' | Select-Object -First 1
        if (-not $sampleFile) { throw 'Benchmark samples CSV is missing.' }
        $sampleRows = @(Import-Csv -LiteralPath $sampleFile.FullName)
        if ($sampleRows.Count -gt 0) {
            $measureStart = [DateTimeOffset]::Parse($sampleRows[0].start_utc).ToUniversalTime().ToString('o')
            $measureEnd = [DateTimeOffset]::Parse($sampleRows[-1].end_utc).ToUniversalTime().ToString('o')
            $termReport = Get-TermReport $filteredLogs ([DateTimeOffset]::Parse($measureStart)) ([DateTimeOffset]::Parse($measureEnd))
        }
        $validity = 'valid'
        if ($Condition -ne 'leader-kill' -and $termReport.higherTermObservedDuringCondition) { $validity = 'invalid'; $invalidReason = 'Raft term changed during the measured request window.' }
        $metadata = [ordered]@{
            runId = $runId; runKey = $runKey; plan = $script:Plan; mode = $Mode; workload = $Workload; condition = $Condition; repeat = $Repeat; validity = $validity
            invalidReason = $invalidReason
            warmupRequests = $Warmup; measuredRequests = $Samples; targetDelayOneWayMs = $TargetDelayMs
            expectedInterNodeRttMs = $targetRtt; sourceGitCommit = $script:sourceCommit; sourceWorkingTreeDirty = $script:sourceTreeDirty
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
            $metadata['persistenceCheck'] = $summary.persistence_check
            $metadata['persistenceCheckReason'] = $summary.persistence_check_reason
            if ($null -eq $metadata['clientProbeRecovery'] -or $null -eq $metadata['serverRecovery'].recoveryMs) {
                $validity = 'invalid'
                $invalidReason = 'Required client-probe or server-side recovery evidence is missing.'
                $metadata['validity'] = $validity
                $metadata['invalidReason'] = $invalidReason
            }
        }
        $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $runFolder 'metadata.json') -Encoding utf8
        $summaryRows.Add([pscustomobject]@{ runId=$runId; mode=$Mode; workload=$Workload; condition=$Condition; repeat=$Repeat; meanGetMs=$summary.get_mean_ms; p95GetMs=$summary.get_p95_ms; errors=$summary.error_count; termChanged=$termReport.higherTermObservedDuringCondition; valid=($validity -eq 'valid'); invalidReason=$invalidReason })
        Write-Output "Completed $Mode $Workload $Condition repeat=$Repeat -> $runFolder"
    } catch {
        $errorText = $_.Exception.Message
        [IO.File]::WriteAllText((Join-Path $runFolder 'failure.txt'),$errorText,[Text.UTF8Encoding]::new($false))
        # Keep failure evidence before the per-run temporary volumes are removed.
        foreach ($id in 0..2) {
            $nodeOutput = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath compose -p $script:projectName -f $script:composeFile logs --no-color --timestamps "node$id" 2>&1 }
            [IO.File]::WriteAllLines((Join-Path $runFolder "node$id-full.log"),[string[]]$nodeOutput,[Text.UTF8Encoding]::new($false))
        }
        $probeOutput = & { $ErrorActionPreference = 'Continue'; & $script:dockerPath logs "$script:projectName-probe" 2>&1 }
        [IO.File]::WriteAllLines((Join-Path $runFolder 'recovery-probe-failure.log'),[string[]]$probeOutput,[Text.UTF8Encoding]::new($false))
        foreach ($name in @('probe-result.csv','probe-ready.txt','kill-ack.txt','kill-request.txt','restart-ack.txt')) {
            $source = Join-Path $controlPath $name
            if (Test-Path -LiteralPath $source) {
                Copy-Item -LiteralPath $source -Destination (Join-Path $runFolder "partial-$name") -ErrorAction SilentlyContinue
            }
        }
        $invalidMarker = Join-Path $controlPath 'invalid-run.txt'
        $isTermInvalid = Test-Path -LiteralPath $invalidMarker
        $isRttInvalid = $errorText -match 'Could not parse RTT|measured [0-9.]+ ms; target'
        if ($isTermInvalid -or $isRttInvalid) {
            $invalidReason = if ($isTermInvalid) { (Get-Content -LiteralPath $invalidMarker -Raw).Trim() } else { $errorText }
            try { $filteredLogs = Get-FilteredNodeLogs $runFolder } catch { $filteredLogs = @() }
            $runEnd = UtcStamp
            $failureMeta = [ordered]@{
                runId=$runId; runKey=$runKey; plan=$script:Plan; mode=$Mode; workload=$Workload; condition=$Condition; repeat=$Repeat
                warmupRequests=$Warmup; measuredRequests=$Samples; targetDelayOneWayMs=$TargetDelayMs
                expectedInterNodeRttMs=$(if($TargetDelayMs){2*$TargetDelayMs}else{0}); sourceGitCommit=$script:sourceCommit; sourceWorkingTreeDirty=$script:sourceTreeDirty
                timestampsUtc=[ordered]@{runStart=$runStart;conditionApplied=$conditionApplied;runEnd=$runEnd}
                clientSettings=$script:clientSettings; rttBefore=$beforeRtt; rttAfter=$afterRtt
                resultStatus='completed'; validity='invalid'; invalidReason=$invalidReason
            }
            $failureMeta | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $runFolder 'metadata.json') -Encoding utf8
            $summaryRows.Add([pscustomobject]@{runId=$runId;mode=$Mode;workload=$Workload;condition=$Condition;repeat=$Repeat;valid=$false;invalidReason=$invalidReason;termChanged=$isTermInvalid})
            Write-Output "Invalid $Mode $Workload $Condition repeat=$Repeat -> $runFolder ($invalidReason)"
            return
        }
        $failureMeta = [ordered]@{ runId=$runId; runKey=$runKey; mode=$Mode; workload=$Workload; condition=$Condition; repeat=$Repeat; sourceGitCommit=$script:sourceCommit; sourceWorkingTreeDirty=$script:sourceTreeDirty; resultStatus='failed'; validity='unknown'; failure=$errorText; startedUtc=$runStart; failedUtc=(UtcStamp); targetDelayOneWayMs=$TargetDelayMs; clientSettings=$script:clientSettings }
        $failureMeta | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $runFolder 'metadata.json') -Encoding utf8
        throw
    } finally {
        if ($seriesStarted) { try { Stop-RttSeries } catch { } }
        & { $ErrorActionPreference = 'Continue'; & $script:dockerPath compose -p $script:projectName -f $script:composeFile down --remove-orphans 2>$null | Out-Null }
        & { $ErrorActionPreference = 'Continue'; & $script:dockerPath rm -f "$script:projectName-probe" 2>$null | Out-Null }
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
            for ($repeat = $firstRepeat; $repeat -le $runs; $repeat++) {
                foreach ($mode in $modes) {
                    $runKey = "$mode|$workload|$condition|repeat=$repeat|warmup=$warmup|samples=$samples|delay=$delay"
                    if ($Plan -ne 'probe-check' -and -not $Force -and (Test-RunAlreadyCompleted $runKey)) { Write-Output "Skipping completed $runKey"; continue }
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
