#!/usr/bin/env python3
"""Convert bpftrace map dumps into per-second and per-Pod CSV files."""
import argparse
import csv
import math
import re
import statistics
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path


SYNC_FUNCTIONS = (
    "cuCtxSynchronize",
    "cuStreamSynchronize",
    "cuEventSynchronize",
)
LAUNCH_FUNCTIONS = (
    "cuLaunchKernel",
    "cuLaunchKernel_ptsz",
    "cuLaunchKernelEx",
)
MEMORY_FUNCTIONS = ("cuMemAlloc_v2", "cuMemFree_v2")
ALL_FUNCTIONS = SYNC_FUNCTIONS + LAUNCH_FUNCTIONS + MEMORY_FUNCTIONS
MAP_RE = re.compile(
    r'^@(?P<name>[a-z_]+)\[(?P<cgroup>\d+),\s*'
    r'(?:"(?P<quoted_function>[^"]+)"|(?P<bare_function>[^,\]]+))\]:'
    r'(?:\s*(?P<value>\d+))?$'
)
HIST_RE = re.compile(
    r'^\[\s*(?P<low>[\d.]+[KMG]?)\s*,\s*(?P<high>[\d.]+[KMG]?)\)'
    r'\s+(?P<count>\d+)'
)
INTERVAL_RE = re.compile(r"^EBPF_INTERVAL,(.+)$")


def parse_iso(value):
    value = value.strip()
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    elif re.search(r"[+-]\d{4}$", value):
        value = value[:-5] + value[-5:-2] + ":" + value[-2:]
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def parse_bound(value):
    suffixes = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}
    suffix = value[-1]
    if suffix in suffixes:
        return int(float(value[:-1]) * suffixes[suffix])
    return int(float(value))


def percentile_from_histogram(histogram, q):
    total = sum(bucket[2] for bucket in histogram)
    if not total:
        return ""
    target = max(1, math.ceil(total * q))
    running = 0
    for low, high, count in sorted(histogram):
        running += count
        if running >= target:
            return high
    return max(bucket[1] for bucket in histogram)


def parse_trace(raw_path):
    intervals = []
    current_time = None
    current_map = None
    for line in raw_path.read_text(encoding="utf-8", errors="replace").splitlines():
        marker = INTERVAL_RE.match(line.strip())
        if marker:
            current_time = parse_iso(marker.group(1))
            intervals.append({"timestamp": current_time, "maps": defaultdict(dict), "hist": defaultdict(list)})
            current_map = None
            continue
        if not intervals:
            continue
        match = MAP_RE.match(line.strip())
        if match:
            current_map = match.group("name")
            function = match.group("quoted_function") or match.group("bare_function").strip()
            key = (int(match.group("cgroup")), function)
            value = match.group("value")
            if current_map == "latency_ns":
                intervals[-1]["hist"][key] = []
            elif value is not None:
                intervals[-1]["maps"][current_map][key] = int(value)
            continue
        if current_map == "latency_ns":
            hist_match = HIST_RE.match(line.strip())
            if hist_match:
                intervals[-1]["hist"][key].append((
                    parse_bound(hist_match.group("low")),
                    parse_bound(hist_match.group("high")),
                    int(hist_match.group("count")),
                ))
    if not intervals:
        raise ValueError("No EBPF_INTERVAL records found in trace.raw")
    return intervals


def read_symbols(path):
    functions = []
    available = {}
    if not path.exists():
        return list(ALL_FUNCTIONS), {function: True for function in ALL_FUNCTIONS}
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            enabled = row.get("enabled", "1") == "1"
            is_available = row.get("available", "1") == "1"
            available[row["function"]] = enabled and is_available
            if enabled and is_available:
                functions.append(row["function"])
    return functions, available


def read_cgroups(path):
    mappings = {}
    if not path.exists():
        return mappings
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            mappings[int(row["cgroup_id"])] = row
    return mappings


def read_bench_windows(path, mappings):
    if path is None:
        return {}, set()
    by_index = {}
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            index = row.get("pod_index", "")
            if index:
                if row.get("late_start", "0") == "1":
                    by_index[int(index)] = None
                else:
                    by_index[int(index)] = (
                        parse_iso(row["started_at"]),
                        parse_iso(row["finished_at"]),
                        float(row.get("measured_s") or 0),
                    )
    windows = {}
    excluded = set()
    for cgroup, pod in mappings.items():
        try:
            index = int(pod["pod_index"])
        except (KeyError, ValueError):
            excluded.add(cgroup)
            continue
        if index not in by_index or by_index[index] is None:
            excluded.add(cgroup)
        else:
            windows[cgroup] = by_index[index]
    return windows, excluded


def write_csv(path, columns, rows):
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=columns, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def process_trace(trace_dir, bench_csv=None):
    trace_dir = Path(trace_dir)
    raw_path = trace_dir / "trace.raw"
    if not raw_path.is_file():
        raise FileNotFoundError("trace.raw not found in " + str(trace_dir))
    intervals = parse_trace(raw_path)
    symbols, available = read_symbols(trace_dir / "symbols.csv")
    scope_path = trace_dir / "scope.txt"
    probe_scope = scope_path.read_text(encoding="utf-8").strip() if scope_path.exists() else "unknown"
    mappings = read_cgroups(trace_dir / "cgroups.csv")
    windows, excluded = read_bench_windows(Path(bench_csv), mappings) if bench_csv else ({}, set())
    cgroups = set(mappings)
    for interval in intervals:
        for metric in (
            "call_count", "sum_ns", "outer_count", "outer_sum_ns", "nested_count",
            "alloc_count", "alloc_success_count", "alloc_requested_bytes",
            "alloc_bytes", "free_count",
        ):
            cgroups.update(key[0] for key in interval["maps"].get(metric, {}))
        cgroups.update(key[0] for key in interval["hist"])
    functions = symbols or list(ALL_FUNCTIONS)

    selected = []
    for interval in intervals:
        timestamp = interval["timestamp"]
        for cgroup in sorted(cgroups):
            if cgroup in excluded:
                continue
            window = windows.get(cgroup)
            if window and not (window[0] <= timestamp < window[1]):
                continue
            for function in functions:
                key = (cgroup, function)
                maps = interval["maps"]
                calls = maps.get("call_count", {}).get(key, 0)
                alloc_count = maps.get("alloc_count", {}).get(key, 0)
                free_count = maps.get("free_count", {}).get(key, 0)
                sum_ns = maps.get("sum_ns", {}).get(key, 0)
                outer_count = maps.get("outer_count", {}).get(key, 0)
                outer_sum_ns = maps.get("outer_sum_ns", {}).get(key, 0)
                nested_count = maps.get("nested_count", {}).get(key, 0)
                alloc_success_count = maps.get("alloc_success_count", {}).get(key, 0)
                requested_bytes = maps.get("alloc_requested_bytes", {}).get(key, 0)
                alloc_bytes = maps.get("alloc_bytes", {}).get(key, 0)
                histogram = interval["hist"].get(key, [])
                selected.append({
                    "timestamp": timestamp,
                    "cgroup_id": cgroup,
                    "function": function,
                    "count": calls or alloc_count or free_count,
                    "sum_ns": sum_ns,
                    "avg_ns": round(sum_ns / calls, 3) if calls else "",
                    "p50_ns": percentile_from_histogram(histogram, 0.50),
                    "p99_ns": percentile_from_histogram(histogram, 0.99),
                    "outer_count": outer_count,
                    "outer_sum_ns": outer_sum_ns,
                    "nested_count": nested_count,
                    "alloc_count": alloc_count,
                    "alloc_success_count": alloc_success_count,
                    "requested_bytes": requested_bytes,
                    "allocated_bytes": alloc_bytes,
                    "free_count": free_count,
                })

    trace_rows = []
    for row in selected:
        pod = mappings.get(row["cgroup_id"], {})
        trace_rows.append({
            "timestamp_utc": row["timestamp"].isoformat(timespec="seconds").replace("+00:00", "Z"),
            "probe_scope": probe_scope,
            "pod_name": pod.get("pod_name", ""),
            "pod_index": pod.get("pod_index", ""),
            **{key: row[key] for key in (
                "cgroup_id", "function", "count", "sum_ns", "avg_ns", "p50_ns",
                "p99_ns", "alloc_count", "allocated_bytes", "free_count",
            )},
            "outer_count": row["outer_count"],
            "outer_sum_ns": row["outer_sum_ns"],
            "nested_count": row["nested_count"],
            "alloc_success_count": row["alloc_success_count"],
            "requested_bytes": row["requested_bytes"],
        })

    grouped = defaultdict(lambda: {
        "calls": 0, "sum_ns": 0, "alloc_count": 0, "allocated_bytes": 0,
        "free_count": 0, "alloc_success_count": 0, "requested_bytes": 0,
        "outer_count": 0, "outer_sum_ns": 0,
        "nested_count": 0, "hist": [], "timestamps": set(),
    })
    for interval in intervals:
        timestamp = interval["timestamp"]
        for cgroup in cgroups:
            if cgroup in excluded:
                continue
            window = windows.get(cgroup)
            if window and not (window[0] <= timestamp < window[1]):
                continue
            for function in functions:
                values = grouped[(cgroup, function)]
                maps = interval["maps"]
                key = (cgroup, function)
                calls = maps.get("call_count", {}).get(key, 0)
                alloc_count = maps.get("alloc_count", {}).get(key, 0)
                free_count = maps.get("free_count", {}).get(key, 0)
                values["calls"] += calls or alloc_count or free_count
                values["sum_ns"] += maps.get("sum_ns", {}).get(key, 0)
                values["outer_count"] += maps.get("outer_count", {}).get(key, 0)
                values["outer_sum_ns"] += maps.get("outer_sum_ns", {}).get(key, 0)
                values["nested_count"] += maps.get("nested_count", {}).get(key, 0)
                values["alloc_count"] += alloc_count
                values["alloc_success_count"] += maps.get("alloc_success_count", {}).get(key, 0)
                values["requested_bytes"] += maps.get("alloc_requested_bytes", {}).get(key, 0)
                values["allocated_bytes"] += maps.get("alloc_bytes", {}).get(key, 0)
                values["free_count"] += free_count
                values["hist"].extend(interval["hist"].get(key, []))
                values["timestamps"].add(timestamp)

    function_rows = []
    for (cgroup, function), values in sorted(grouped.items()):
        pod = mappings.get(cgroup, {})
        calls = values["calls"]
        function_rows.append({
            "probe_scope": probe_scope,
            "pod_name": pod.get("pod_name", ""),
            "pod_index": pod.get("pod_index", ""),
            "cgroup_id": cgroup,
            "function": function,
            "count": calls,
            "sum_ns": values["sum_ns"],
            "avg_ns": round(values["sum_ns"] / calls, 3) if calls and function not in MEMORY_FUNCTIONS else "",
            "p50_ns": percentile_from_histogram(values["hist"], 0.50),
            "p99_ns": percentile_from_histogram(values["hist"], 0.99),
            "outer_count": values["outer_count"],
            "outer_sum_ns": values["outer_sum_ns"],
            "nested_count": values["nested_count"],
            "alloc_count": values["alloc_count"],
            "alloc_success_count": values["alloc_success_count"],
            "requested_bytes": values["requested_bytes"],
            "allocated_bytes": values["allocated_bytes"],
            "free_count": values["free_count"],
        })

    pod_rows = []
    grouped_by_cgroup = defaultdict(dict)
    for (cgroup, function), values in grouped.items():
        grouped_by_cgroup[cgroup][function] = values
    for cgroup in sorted(cgroups - excluded):
        pod = mappings.get(cgroup, {})
        by_function = grouped_by_cgroup[cgroup]
        sync = [by_function.get(name, {}) for name in SYNC_FUNCTIONS]
        sync_calls = sum(item.get("calls", 0) for item in sync)
        sync_api_ns = sum(item.get("sum_ns", 0) for item in sync)
        sync_outer_ns = sum(item.get("outer_sum_ns", 0) for item in sync)
        sync_nested = sum(item.get("nested_count", 0) for item in sync)
        sync_hist = [bucket for item in sync for bucket in item.get("hist", [])]
        window = windows.get(cgroup)
        elapsed_s = window[2] if window and window[2] else len({
            timestamp for item in sync for timestamp in item.get("timestamps", set())
        })
        if not elapsed_s:
            elapsed_s = max((len(item.get("timestamps", set())) for item in by_function.values()), default=0)
        launches = sum(by_function.get(name, {}).get("calls", 0) for name in LAUNCH_FUNCTIONS)
        alloc = by_function.get("cuMemAlloc_v2", {})
        free = by_function.get("cuMemFree_v2", {})
        launch_measured = any(available.get(name, False) for name in LAUNCH_FUNCTIONS)
        alloc_measured = available.get("cuMemAlloc_v2", False)
        free_measured = available.get("cuMemFree_v2", False)
        pod_rows.append({
            "probe_scope": probe_scope,
            "pod_name": pod.get("pod_name", ""),
            "pod_index": pod.get("pod_index", ""),
            "cgroup_id": cgroup,
            "elapsed_s": round(elapsed_s, 3),
            "sync_count": sync_calls,
            "sync_avg_ns": round(sync_api_ns / sync_calls, 3) if sync_calls else "",
            "sync_p50_ns": percentile_from_histogram(sync_hist, 0.50),
            "sync_p99_ns": percentile_from_histogram(sync_hist, 0.99),
            "sync_api_sum_ns": sync_api_ns,
            "sync_nested_count": sync_nested,
            "sync_total_ns": sync_outer_ns,
            "sync_wait_ratio": round(sync_outer_ns / (elapsed_s * 1_000_000_000), 6) if elapsed_s else "",
            "launch_count": launches if launch_measured else "",
            "launch_rate_per_s": round(launches / elapsed_s, 3) if elapsed_s and launch_measured else "",
            "alloc_count": alloc.get("alloc_count", 0) if alloc_measured else "",
            "alloc_success_count": alloc.get("alloc_success_count", 0) if alloc_measured else "",
            "alloc_requested_bytes": alloc.get("requested_bytes", 0) if alloc_measured else "",
            "allocated_bytes": alloc.get("allocated_bytes", 0) if alloc_measured else "",
            "free_count": free.get("free_count", 0) if free_measured else "",
        })

    histogram_rows = []
    for interval in intervals:
        timestamp = interval["timestamp"]
        for (cgroup, function), buckets in interval["hist"].items():
            if cgroup in excluded:
                continue
            window = windows.get(cgroup)
            if window and not (window[0] <= timestamp < window[1]):
                continue
            for low, high, count in buckets:
                histogram_rows.append({
                    "timestamp_utc": timestamp.isoformat(timespec="seconds").replace("+00:00", "Z"),
                    "probe_scope": probe_scope,
                    "pod_name": mappings.get(cgroup, {}).get("pod_name", ""),
                    "pod_index": mappings.get(cgroup, {}).get("pod_index", ""),
                    "cgroup_id": cgroup,
                    "function": function,
                    "lower_ns": low,
                    "upper_ns": high,
                    "count": count,
                })

    write_csv(trace_dir / "trace.csv", (
        "timestamp_utc", "probe_scope", "pod_name", "pod_index", "cgroup_id", "function", "count", "sum_ns", "avg_ns",
        "p50_ns", "p99_ns", "outer_count", "outer_sum_ns", "nested_count",
        "alloc_count", "alloc_success_count", "requested_bytes", "allocated_bytes", "free_count",
    ), trace_rows)
    write_csv(trace_dir / "summary.csv", (
        "probe_scope", "pod_name", "pod_index", "cgroup_id", "function", "count", "sum_ns", "avg_ns",
        "p50_ns", "p99_ns", "outer_count", "outer_sum_ns", "nested_count",
        "alloc_count", "alloc_success_count", "requested_bytes", "allocated_bytes", "free_count",
    ), function_rows)
    write_csv(trace_dir / "pod-summary.csv", (
        "probe_scope", "pod_name", "pod_index", "cgroup_id", "elapsed_s", "sync_count", "sync_avg_ns",
        "sync_p50_ns", "sync_p99_ns", "sync_api_sum_ns", "sync_nested_count",
        "sync_total_ns", "sync_wait_ratio", "launch_count", "launch_rate_per_s",
        "alloc_count", "alloc_success_count", "alloc_requested_bytes", "allocated_bytes", "free_count",
    ), pod_rows)
    write_csv(trace_dir / "histogram.csv", (
        "timestamp_utc", "probe_scope", "pod_name", "pod_index", "cgroup_id", "function", "lower_ns", "upper_ns", "count",
    ), histogram_rows)
    return len(intervals), len(cgroups - excluded)


def read_run_manifest(path):
    records = []
    path = Path(path)
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            csv_path = Path(row["csv_path"])
            if not csv_path.is_absolute():
                csv_path = path.parent / csv_path
            with csv_path.open(newline="", encoding="utf-8") as data:
                data_rows = list(csv.DictReader(data))
            if len(data_rows) != 1:
                raise ValueError(f"Expected one benchmark row in {csv_path}, found {len(data_rows)}")
            result = data_rows[0]
            if result.get("late_start") == "1":
                continue
            records.append({
                "scenario": row["scenario"],
                "probe_mode": row["probe_mode"],
                "repeat": int(row["repeat"]),
                "throughput": float(result["throughput"]),
                "p50_ms": float(result["p50_ms"]),
                "p99_ms": float(result["p99_ms"]),
                "batch_size": result.get("batch_size", ""),
                "n_workloads": result.get("n_workloads", ""),
            })
    return records


def summarize_overhead(manifest, output):
    records = read_run_manifest(manifest)
    groups = defaultdict(dict)
    for row in records:
        groups[(row["scenario"], row["repeat"])][row["probe_mode"]] = row
    rows = []
    for scenario in sorted({key[0] for key in groups}):
        for probe_mode in ("none", "sync", "all"):
            pairs = [
                (values["none"], values[probe_mode])
                for (name, _), values in groups.items()
                if name == scenario and "none" in values and probe_mode in values
            ]
            if not pairs:
                continue
            for metric in ("throughput", "p50_ms", "p99_ms"):
                baseline = [pair[0][metric] for pair in pairs]
                measured = [pair[1][metric] for pair in pairs]
                percentages = [
                    (value - base) / base * 100
                    for base, value in zip(baseline, measured) if base
                ]
                rows.append({
                    "scenario": scenario,
                    "probe_mode": probe_mode,
                    "metric": metric,
                    "n": len(pairs),
                    "baseline_mean": round(statistics.mean(baseline), 6),
                    "baseline_sd": round(statistics.stdev(baseline), 6) if len(baseline) > 1 else 0,
                    "measured_mean": round(statistics.mean(measured), 6),
                    "measured_sd": round(statistics.stdev(measured), 6) if len(measured) > 1 else 0,
                    "overhead_pct_mean": round(statistics.mean(percentages), 6),
                    "overhead_pct_sd": round(statistics.stdev(percentages), 6) if len(percentages) > 1 else 0,
                })
    write_csv(Path(output), (
        "scenario", "probe_mode", "metric", "n", "baseline_mean", "baseline_sd",
        "measured_mean", "measured_sd", "overhead_pct_mean", "overhead_pct_sd",
    ), rows)
    print(f"Wrote {len(rows)} overhead rows to {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    process = commands.add_parser("process", help="convert one bpftrace run to tidy CSV")
    process.add_argument("trace_dir")
    process.add_argument("--bench-csv", help="B CSV; late_start rows are excluded and each Pod is windowed")
    overhead = commands.add_parser("overhead", help="summarize the overhead run manifest")
    overhead.add_argument("manifest")
    overhead.add_argument("output")
    args = parser.parse_args()
    try:
        if args.command == "process":
            intervals, cgroups = process_trace(args.trace_dir, args.bench_csv)
            print(f"Processed {intervals} intervals for {cgroups} cgroups in {args.trace_dir}")
        else:
            summarize_overhead(args.manifest, args.output)
    except (OSError, ValueError, KeyError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
