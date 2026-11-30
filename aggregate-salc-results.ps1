param(
    [string]$ResultsRoot = (Join-Path $PSScriptRoot 'results\salc'),
    [switch]$IncludeSmokeRuns
)

$ErrorActionPreference = 'Stop'
$culture = [Globalization.CultureInfo]::InvariantCulture
$aggregateId = [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssZ')
$output = Join-Path $ResultsRoot "aggregate-$aggregateId"
New-Item -ItemType Directory -Path $output | Out-Null
$runMetrics = [Collections.Generic.List[object]]::new()
$validSamples = [Collections.Generic.List[object]]::new()
$invalidCounts = @{}

function Get-Percentile([double[]]$Values, [double]$Fraction) {
    if ($Values.Count -eq 0) { return $null }
    $ordered = @($Values | Sort-Object)
    $index = [Math]::Max(0, [Math]::Ceiling($Fraction * $ordered.Count) - 1)
    return [Math]::Round($ordered[$index], 3)
}

function Get-Median([double[]]$Values) {
    if ($Values.Count -eq 0) { return $null }
    $ordered = @($Values | Sort-Object)
    $middle = [int][Math]::Floor($ordered.Count / 2)
    if (($ordered.Count % 2) -eq 1) { return [Math]::Round($ordered[$middle], 3) }
    return [Math]::Round(($ordered[$middle - 1] + $ordered[$middle]) / 2, 3)
}

function Format-Number([object]$Value) { if ($null -eq $Value) { return "" }; return ([double]$Value).ToString("0.###",$culture) }
$candidates = [Collections.Generic.List[object]]::new()
foreach ($folder in Get-ChildItem -LiteralPath $ResultsRoot -Directory) {
    $metadataPath = Join-Path $folder.FullName 'metadata.json'
    if (-not (Test-Path -LiteralPath $metadataPath)) { continue }
    try { $meta = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json } catch { continue }
    if (-not $meta.mode -or -not $meta.workload -or -not $meta.condition) { continue }
    $isFullRun = $meta.runKey -match 'warmup=\d+\|samples=300\|'
    if (-not $IncludeSmokeRuns -and $meta.plan -notin @('phase1','phase2','full') -and -not $isFullRun) { continue }
    $runStamp = $meta.timestampsUtc.runEnd
    if (-not $runStamp) { $runStamp = $meta.failedUtc }
    if (-not $runStamp) { $runStamp = $meta.startedUtc }
    if (-not $runStamp) { $runStamp = $folder.LastWriteTimeUtc.ToString('o') }
    $dedupeKey = if ($meta.runKey) { [string]$meta.runKey } else { [string]$meta.runId }
    $candidates.Add([pscustomobject]@{ folder=$folder; meta=$meta; dedupeKey=$dedupeKey; runStamp=$runStamp })
}

# A repeat may have several failed attempts before it completes. Aggregate one
# final valid attempt per runKey; if none is valid, retain the latest attempt
# so failed or invalid planned repeats remain visible in the counts.
$selectedRuns = [Collections.Generic.List[object]]::new()
foreach ($group in ($candidates | Group-Object dedupeKey)) {
    $validAttempts = @($group.Group | Where-Object {
        $_.meta.resultStatus -eq 'completed' -and $_.meta.validity -eq 'valid'
    })
    $pool = if ($validAttempts.Count) { $validAttempts } else { @($group.Group) }
    $selected = $pool | Sort-Object { [DateTimeOffset]::Parse($_.runStamp, $culture).UtcDateTime } | Select-Object -Last 1
    $selectedRuns.Add($selected)
}

foreach ($candidate in $selectedRuns) {
    $folder = $candidate.folder
    $meta = $candidate.meta
    $key = "$($meta.mode)|$($meta.workload)|$($meta.condition)"
    $isInvalid = ($meta.resultStatus -in @('failed','invalid')) -or ($meta.validity -eq 'invalid')
    if (-not $isInvalid -and $meta.condition -ne 'leader-kill' -and $meta.termReport.higherTermObservedDuringCondition) { $isInvalid = $true }
    if ($isInvalid) {
        if (-not $invalidCounts.ContainsKey($key)) { $invalidCounts[$key] = 0 }
        $invalidCounts[$key]++
        $runMetrics.Add([pscustomobject]@{runId=$meta.runId;plan=$meta.plan;mode=$meta.mode;workload=$meta.workload;condition=$meta.condition;repeat=$meta.repeat;valid=$false;invalidReason=$meta.invalidReason;getSamples=0;getMeanMs=$null;getP95Ms=$null;throughputReqS=$null;successfulRequests=0;measuredSeconds=0})
        continue
    }
    if ($meta.resultStatus -ne 'completed') { continue }
    $sampleFile = Get-ChildItem -LiteralPath $folder.FullName -Filter '*_samples.csv' | Select-Object -First 1
    if (-not $sampleFile) {
        if (-not $invalidCounts.ContainsKey($key)) { $invalidCounts[$key] = 0 }
        $invalidCounts[$key]++
        continue
    }
    $rows = @(Import-Csv -LiteralPath $sampleFile.FullName)
    $getRows = @($rows | Where-Object { $_.operation -eq 'GET' -and $_.success -eq 'true' })
    $getValues = @($getRows | ForEach-Object { [double]::Parse($_.latency_ms, $culture) })
    $mean = if ($getValues.Count) { [Math]::Round(($getValues | Measure-Object -Average).Average,3) } else { $null }
    $p95 = Get-Percentile $getValues 0.95
    $timestamps = @($rows | ForEach-Object { [DateTimeOffset]::Parse($_.start_utc).ToUniversalTime() })
    $ends = @($rows | ForEach-Object { [DateTimeOffset]::Parse($_.end_utc).ToUniversalTime() })
    $seconds = if ($timestamps.Count -and $ends.Count) { (($ends | Sort-Object | Select-Object -Last 1) - ($timestamps | Sort-Object | Select-Object -First 1)).TotalSeconds } else { 0 }
    $successCount = @($rows | Where-Object { $_.success -eq 'true' }).Count
    $throughput = if ($seconds -gt 0) { [Math]::Round($successCount / $seconds,3) } else { $null }
    $runMetrics.Add([pscustomobject]@{runId=$meta.runId;plan=$meta.plan;mode=$meta.mode;workload=$meta.workload;condition=$meta.condition;repeat=$meta.repeat;valid=$true;invalidReason='';getSamples=$getValues.Count;getMeanMs=(Format-Number $mean);getP95Ms=(Format-Number $p95);throughputReqS=(Format-Number $throughput);successfulRequests=$successCount;measuredSeconds=(Format-Number $seconds)})
    foreach ($row in $getRows) {
        $validSamples.Add([pscustomobject]@{runId=$meta.runId;plan=$meta.plan;mode=$meta.mode;workload=$meta.workload;condition=$meta.condition;repeat=$meta.repeat;start_utc=$row.start_utc;end_utc=$row.end_utc;latency_ms=$row.latency_ms})
    }
}

$groups = @($runMetrics | Group-Object mode,workload,condition)
$aggregate = [Collections.Generic.List[object]]::new()
foreach ($group in $groups) {
    $allRuns = @($group.Group)
    $runs = @($allRuns | Where-Object { $_.valid })
    $first = $allRuns[0]
    $key = "$($first.mode)|$($first.workload)|$($first.condition)"
    $means = @($runs | Where-Object { $null -ne $_.getMeanMs } | ForEach-Object { [double]::Parse($_.getMeanMs,$culture) })
    $runP95s = @($runs | Where-Object { $null -ne $_.getP95Ms } | ForEach-Object { [double]::Parse($_.getP95Ms,$culture) })
    $throughputs = @($runs | Where-Object { $null -ne $_.throughputReqS } | ForEach-Object { [double]::Parse($_.throughputReqS,$culture) })
    $pooled = @($validSamples | Where-Object { $_.mode -eq $first.mode -and $_.workload -eq $first.workload -and $_.condition -eq $first.condition } | ForEach-Object { [double]::Parse($_.latency_ms,$culture) })
    $totalSuccesses = ($runs | Measure-Object -Property successfulRequests -Sum).Sum
    $totalSeconds = @($runs | ForEach-Object { [double]::Parse($_.measuredSeconds,$culture) } | Measure-Object -Sum).Sum
    $pooledThroughput = if ($totalSeconds -gt 0) { $totalSuccesses / $totalSeconds } else { $null }
    $aggregate.Add([pscustomobject]@{
        mode=$first.mode;workload=$first.workload;condition=$first.condition
        validRuns=$runs.Count;invalidRuns=@($allRuns | Where-Object { -not $_.valid }).Count
        meanOfRunMeansMs=(Format-Number $(if($means.Count){($means|Measure-Object -Average).Average}else{$null}))
        medianRunMeanMs=(Format-Number (Get-Median $means))
        minRunMeanMs=(Format-Number $(if($means.Count){($means|Measure-Object -Minimum).Minimum}else{$null}))
        maxRunMeanMs=(Format-Number $(if($means.Count){($means|Measure-Object -Maximum).Maximum}else{$null}))
        pooledGetP95Ms=(Format-Number (Get-Percentile $pooled 0.95))
        meanPerRunGetP95Ms=(Format-Number $(if($runP95s.Count){($runP95s|Measure-Object -Average).Average}else{$null}))
        meanRunThroughputReqS=(Format-Number $(if($throughputs.Count){($throughputs|Measure-Object -Average).Average}else{$null})); pooledThroughputReqS=(Format-Number $pooledThroughput)
    })
}

$aggregate | Export-Csv -LiteralPath (Join-Path $output 'aggregate.csv') -NoTypeInformation -Encoding utf8
$runMetrics | Export-Csv -LiteralPath (Join-Path $output 'plot-ready-run-metrics.csv') -NoTypeInformation -Encoding utf8
$validSamples | Export-Csv -LiteralPath (Join-Path $output 'plot-ready-get-samples.csv') -NoTypeInformation -Encoding utf8
if ($aggregate.Count -eq 0) {
    [IO.File]::WriteAllText((Join-Path $output 'aggregate.csv'), '"mode","workload","condition","validRuns","invalidRuns","meanOfRunMeansMs","medianRunMeanMs","minRunMeanMs","maxRunMeanMs","pooledGetP95Ms","meanPerRunGetP95Ms","meanRunThroughputReqS","pooledThroughputReqS"' + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $output 'plot-ready-run-metrics.csv'), '"runId","plan","mode","workload","condition","repeat","valid","invalidReason","getSamples","getMeanMs","getP95Ms","throughputReqS","successfulRequests","measuredSeconds"' + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $output 'plot-ready-get-samples.csv'), '"runId","plan","mode","workload","condition","repeat","start_utc","end_utc","latency_ms"' + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $output 'NO_FULL_PLAN_RUNS.txt'), 'No phase1/phase2/full runs were found. Re-run this script after the full plan to get aggregate data.', [Text.UTF8Encoding]::new($false))
}
Write-Output "Aggregate saved to $output"
