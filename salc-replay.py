#!/usr/bin/env python3
"""Offline SALC policy replay over recorded Stage 4 traces (no network or Raft)."""

from __future__ import annotations

import argparse
import csv
import json
import re
import statistics
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

PING_RE = re.compile(r"^\[(\d+(?:\.\d+)?)\].*icmp_seq=(\d+).*time=([0-9.]+) ms")
LEADER_RE = re.compile(r"^(\[[^]]+\]) .*observed leader change: .*\(term=(\d+)\)")


def parse_time(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def selected_valid_runs(root: Path, workload=None, condition=None, mode=None):
    """Return one latest valid full-size attempt per planned runKey."""
    selected = {}
    for directory in root.iterdir():
        meta_path = directory / "metadata.json"
        if not directory.is_dir() or not meta_path.is_file():
            continue
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            if (meta.get("validity") != "valid" or meta.get("resultStatus") != "completed"
                    or not re.search(r"\|samples=300\|", meta.get("runKey", ""))):
                continue
            if (workload is not None and meta.get("workload") != workload
                    or condition is not None and meta.get("condition") != condition
                    or mode is not None and meta.get("mode") != mode):
                continue
            samples = next(directory.glob("*_samples.csv"), None)
            if samples is None:
                continue
            stamp_text = (meta.get("timestampsUtc") or {}).get("runEnd") or meta.get("startedUtc")
            stamp = parse_time(stamp_text) if stamp_text else datetime.fromtimestamp(
                directory.stat().st_mtime, timezone.utc)
            key = meta.get("runKey") or meta.get("runId") or directory.name
            previous = selected.get(key)
            if previous is None or stamp > previous[0]:
                selected[key] = (stamp, directory, meta, samples)
        except (OSError, ValueError, KeyError, json.JSONDecodeError):
            continue
    return [(item[1], item[2], item[3]) for item in sorted(selected.values(), key=lambda value: value[0])]


def read_rtt(directory: Path):
    streams = {}
    for path in directory.glob("rtt-timeseries-node*-node*.log"):
        source, target = path.stem.removeprefix("rtt-timeseries-").split("-")
        points = []
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            match = PING_RE.search(line)
            if match:
                points.append((datetime.fromtimestamp(float(match[1]), timezone.utc),
                               int(match[2]), float(match[3])))
        if points:
            streams[f"{source}->{target}"] = points
    return streams


def read_elections(directory: Path):
    events = []
    for path in directory.glob("node*.log"):
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            match = LEADER_RE.search(line)
            if match:
                stamp = match[1][1:-1].replace(" Z", "+00:00")
                try:
                    events.append(parse_time(stamp))
                except ValueError:
                    continue
    return sorted(set(events))


def valid_latency_samples(root: Path, workload: str, condition: str, mode: str):
    values = []
    for folder, _meta, sample_file in selected_valid_runs(root, workload, condition, mode):
        try:
            with sample_file.open(newline="", encoding="utf-8-sig") as handle:
                for row in csv.DictReader(handle):
                    if row.get("operation", "").upper() == "GET" and row.get("success", "").lower() == "true":
                        values.append((parse_time(row["start_utc"]), float(row["latency_ms"])))
        except (OSError, ValueError, KeyError, json.JSONDecodeError):
            continue
    return sorted(values)


def nearest_latency(samples, progress: float):
    if not samples:
        return None
    position = min(len(samples) - 1, max(0, round(progress * (len(samples) - 1))))
    return samples[position][1]


@dataclass
class Policy:
    # Exploratory defaults; tune and report these before interpreting results.
    ewma_alpha: float = 0.25
    stable_enter_ms: float = 10.0
    stable_exit_ms: float = 16.0
    uncertain_enter_ms: float = 20.0
    uncertain_exit_ms: float = 14.0
    late_rtt_ms: float = 25.0
    recent_election_seconds: float = 10.0
    minimum_dwell_seconds: float = 2.0
    missed_window_seconds: float = 1.0
    maximum_missed_fraction: float = 0.10


def replay(directory: Path, samples_path: Path, rtt, elections, policy: Policy):
    with samples_path.open(newline="", encoding="utf-8-sig") as handle:
        requests = list(csv.DictReader(handle))
    requests = [r for r in requests if r.get("start_utc") and r.get("latency_ms")]
    requests.sort(key=lambda r: parse_time(r["start_utc"]))
    if not requests:
        return []

    start = parse_time(requests[0]["start_utc"])
    end = max(parse_time(r.get("end_utc", r["start_utc"])) for r in requests)
    meta = json.loads((directory / "metadata.json").read_text(encoding="utf-8"))
    workload, condition = meta.get("workload", ""), meta.get("condition", "")
    baselines = {mode: valid_latency_samples(directory.parent, workload, condition, mode)
                 for mode in ("B2", "B3")}

    state, state_since, ewma, last_rtt_timestamp = "uncertain", start, None, None
    rows = []
    for request in requests:
        now = parse_time(request["start_utc"])
        window_start = now.timestamp() - policy.missed_window_seconds
        latest, missing, late, signal_count = [], 0, 0, 0
        for points in rtt.values():
            window = [p for p in points if window_start <= p[0].timestamp() <= now.timestamp()]
            if not window:
                missing += 1
                signal_count += 1
                continue
            sequence_gaps = sum(max(0, window[i][1] - window[i - 1][1] - 1)
                                for i in range(1, len(window)))
            missing += sequence_gaps
            signal_count += max(1, len(window) - 1 + sequence_gaps)
            late += sum(1 for point in window if point[2] >= policy.late_rtt_ms)
            latest.append(window[-1][2])
        rtt_ms = statistics.mean(latest) if latest else None
        newest_rtt_timestamp = max((p[0] for points in rtt.values()
                                    for p in points if window_start <= p[0].timestamp() <= now.timestamp()),
                                   default=None)
        if rtt_ms is not None and newest_rtt_timestamp != last_rtt_timestamp:
            ewma = rtt_ms if ewma is None else policy.ewma_alpha * rtt_ms + (1-policy.ewma_alpha) * ewma
            last_rtt_timestamp = newest_rtt_timestamp
        missed_fraction = min(1.0, missing / max(1, signal_count))
        recent_election = any(now.timestamp() - e.timestamp() <= policy.recent_election_seconds
                              for e in elections if e <= now)
        can_switch = (now - state_since).total_seconds() >= policy.minimum_dwell_seconds

        if recent_election:
            if state != "recovering":
                state, state_since = "recovering", now
        elif state == "recovering" and can_switch and ewma is not None and ewma <= policy.uncertain_exit_ms \
                and missed_fraction <= policy.maximum_missed_fraction:
            state, state_since = "uncertain", now
        elif state == "stable":
            degraded = (ewma is None or ewma >= policy.stable_exit_ms
                        or missed_fraction > policy.maximum_missed_fraction or late > 0)
            if can_switch and degraded:
                state, state_since = "uncertain", now
        elif state == "uncertain" and can_switch:
            healthy = (ewma is not None and ewma <= policy.stable_enter_ms
                       and missed_fraction == 0 and late == 0)
            severe = (ewma is None or ewma >= policy.uncertain_enter_ms
                      or missed_fraction > policy.maximum_missed_fraction)
            if healthy:
                state, state_since = "stable", now
            elif severe:
                state, state_since = "recovering", now

        mode = "B3" if state == "stable" else "B2"
        progress = (now - start).total_seconds() / max(1e-9, (end - start).total_seconds())
        operation = request.get("operation", "").upper()
        estimated = nearest_latency(baselines[mode], progress) if operation == "GET" else None
        rows.append({
            "timestamp_utc": request["start_utc"], "state": state,
            "chosen_fixed_mode": mode, "clamped_lease_ms": 135 if mode == "B3" else 30,
            "ewma_inter_node_rtt_ms": "" if ewma is None else f"{ewma:.4f}",
            "missed_signal_fraction_1s": f"{missed_fraction:.4f}",
            "late_signal_count_1s": late, "recent_election": str(recent_election).lower(),
            "operation": operation,
            "observed_mode": meta.get("mode", ""), "observed_request_latency_ms": request["latency_ms"],
            "estimated_latency_ms_from_matching_mode_trace": "" if estimated is None else f"{estimated:.4f}",
            "latency_estimate_source": mode if estimated is not None else
                ("not a GET" if operation != "GET" else "no valid matching B2/B3 trace"),
        })
    return rows


def main():
    parser = argparse.ArgumentParser(description="Replay an exploratory SALC policy over saved traces; never contacts a Raft cluster.")
    parser.add_argument("--input", type=Path, default=Path("results/salc"))
    parser.add_argument("--output", type=Path, default=None,
                        help="output directory; by default a new timestamped folder under results/salc")
    parser.add_argument("--alpha", type=float, default=0.25)
    parser.add_argument("--stable-enter-ms", type=float, default=10.0)
    parser.add_argument("--stable-exit-ms", type=float, default=16.0)
    parser.add_argument("--uncertain-enter-ms", type=float, default=20.0)
    parser.add_argument("--uncertain-exit-ms", type=float, default=14.0)
    parser.add_argument("--late-rtt-ms", type=float, default=25.0)
    parser.add_argument("--recent-election-seconds", type=float, default=10.0)
    parser.add_argument("--minimum-dwell-seconds", type=float, default=2.0)
    args = parser.parse_args()
    if not 0 < args.alpha <= 1:
        parser.error("--alpha must be in (0, 1]")
    policy = Policy(args.alpha, args.stable_enter_ms, args.stable_exit_ms,
                    args.uncertain_enter_ms, args.uncertain_exit_ms, args.late_rtt_ms,
                    args.recent_election_seconds, args.minimum_dwell_seconds)
    if not (policy.stable_enter_ms < policy.stable_exit_ms
            and policy.uncertain_exit_ms < policy.uncertain_enter_ms):
        parser.error("exit thresholds must be lower than their corresponding enter thresholds")
    if args.output is None:
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        args.output = args.input / f"replay-{stamp}"
    args.output.mkdir(parents=True, exist_ok=False)
    found = 0
    selected_runs = selected_valid_runs(args.input)
    print(f"Selected {len(selected_runs)} latest valid 300-request run(s), one per runKey.")
    for directory, meta, samples_path in selected_runs:
        try:
            traces = read_rtt(directory)
            if not traces:
                print(f"SKIP {directory.name}: no RTT time series")
                continue
            rows = replay(directory, samples_path, traces, read_elections(directory), policy)
            if not rows:
                print(f"SKIP {directory.name}: no timestamped request samples")
                continue
            output_file = args.output / f"{directory.name}-salc-replay.csv"
            with output_file.open("w", newline="", encoding="utf-8") as handle:
                writer = csv.DictWriter(handle, fieldnames=list(rows[0]))
                writer.writeheader()
                writer.writerows(rows)
            found += 1
            print(f"WROTE {output_file} ({len(rows)} request-time decisions)")
        except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
            print(f"SKIP {directory.name}: {error}")
    print(f"Offline policy evaluation complete: {found} run(s). This is not a live adaptive lease controller.")


if __name__ == "__main__":
    main()
