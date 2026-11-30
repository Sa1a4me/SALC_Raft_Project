# Offline SALC replay

`salc-replay.py` replays an experimental SALC policy against files already recorded under `results/salc/`. It does not connect to Raft and does not change a server setting.

**This is an offline policy evaluation on recorded traces, not a live adaptive lease controller.** The output is a what-if estimate. It cannot establish Raft safety or predict the behavior of a future live controller.

## Run it

From the project folder, with Python 3.9 or newer:

```powershell
python .\salc-replay.py
```

It scans completed, valid full runs with 300 measured requests and the required RTT series and node logs. Short smoke checks are excluded. If a `runKey` has multiple valid attempts, only the latest valid attempt is used. Invalid/incomplete runs and old failed duplicates are skipped. Results go to a new timestamped folder such as `results/salc/replay-20261129T120000Z/`; each selected run gets a separate `*-salc-replay.csv`. No existing experiment file is changed. To select paths explicitly:

```powershell
python .\salc-replay.py --input .\results\salc --output .\results\salc\replay-manual
```

The script uses Python's standard library only.

## What the replay does

- Parses the timestamped `rtt-timeseries-node*-node*.log` ping records and `observed leader change` lines from `node*.log`.
- Reads request start/end timestamps and latencies from each run's samples CSV. Decisions are evaluated at each request start time.
- Smooths observed inter-node RTT with EWMA (default alpha `0.25`). It estimates missing signals from ICMP sequence-number gaps in the preceding one-second window, counts RTT samples at or above the configured late threshold, and notes leader changes within the recent-election window.
- Uses three policy states with hysteresis and a minimum dwell: `stable` selects B3 (135 ms), while `uncertain` and `recovering` select B2 (30 ms). These are the existing fixed baselines; the policy cannot choose an intermediate lease.
- For GETs, compares each decision with valid B2/B3 GET samples for the same workload and condition. It maps the request's relative position in its trace to the same relative sample position in the matching mode's combined trace, and reports that observed latency as an estimate. PUT rows have no estimated read latency. If no matching valid trace exists, the estimated latency is blank.

Default policy thresholds are exploratory, not calibrated or validated:

| Setting | Default | Use |
| --- | ---: | --- |
| EWMA alpha | 0.25 | Weight of a new RTT observation |
| Stable enter / exit | 10 / 16 ms | Healthy threshold to enter stable; higher threshold to leave it |
| Uncertain enter / recovering threshold | 20 ms | RTT threshold to enter recovering from uncertain |
| Uncertain exit | 14 ms | Maximum EWMA RTT to leave recovering for uncertain |
| Late signal | 25 ms | RTT counted as late |
| Recent election window | 10 s | Election event forces recovering state |
| Minimum dwell | 2 s | Minimum time before a state transition |

The numeric defaults are exposed as command-line options (see `python .\salc-replay.py --help`). Report the options used with any analysis. In `*-salc-replay.csv`, `observed_request_latency_ms` is the actual recorded request, and `estimated_latency_ms_from_matching_mode_trace` is the corresponding measured B2/B3 sample selected for the hypothetical mode. They are different values and must not be presented as a replayed live result.

## Limits

RTT pings are a proxy for network stability; they are not Ratis follower acknowledgements. Leader-change logs do not expose lease validity or identify whether a specific GET used the lease or waited for a quorum. The replay therefore cannot reconstruct actual lease-read ratios, stale reads, a changing Ratis lease, or the exact latency a live policy would have produced. Sparse, missing or clock-skewed traces reduce the value of the estimate. This is a reproducible offline policy sketch only.

## Replay run on the recorded baseline traces

On 2026-11-30, the replay selected 120 latest valid full runs (300 measured requests per `runKey`) and wrote 120 per-run CSV files under `results/salc/replay-20261130T110433161804Z/`. It produced 36,000 request-time decisions; 25,536 were GET decisions, and all had a matching B2/B3 latency estimate.

Across these decisions, the policy selected B2 for 24,162 GETs and B3 for 1,374 GETs. States were stable 2,063 times, uncertain 16,550 times, and recovering 17,387 times. These are pooled offline policy decisions over B1/B2/B3 source traces, not a set of measured B4 requests. The B2/B3 latency column contains matched observed baseline samples used as estimates; it is not measured SALC performance.
