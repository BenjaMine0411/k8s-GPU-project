import csv
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import ebpf_process


class ProcessTraceTests(unittest.TestCase):
    def test_processes_maps_and_windows_to_pod_metrics(self):
        with tempfile.TemporaryDirectory() as temp:
            trace_dir = Path(temp)
            (trace_dir / "trace.raw").write_text(
                "\n".join((
                    "EBPF_INTERVAL,2026-12-13T10:00:01+0000",
                    "@call_count[42, cuCtxSynchronize]: 2",
                    "@sum_ns[42, cuCtxSynchronize]: 40",
                    "@latency_ns[42, cuCtxSynchronize]:",
                    "[16, 32) 2 |@@|",
                    "@outer_count[42, cuCtxSynchronize]: 2",
                    "@outer_sum_ns[42, cuCtxSynchronize]: 40",
                    "@call_count[42, cuLaunchKernel]: 3",
                    "@sum_ns[42, cuLaunchKernel]: 60",
                    "@latency_ns[42, cuLaunchKernel]:",
                    "[16, 32) 3 |@@@|",
                    "@alloc_count[42, cuMemAlloc_v2]: 1",
                    "@alloc_success_count[42, cuMemAlloc_v2]: 1",
                    "@alloc_requested_bytes[42, cuMemAlloc_v2]: 16384",
                    "@alloc_bytes[42, cuMemAlloc_v2]: 16384",
                    "@free_count[42, cuMemFree_v2]: 1",
                    "@call_count[43, cuCtxSynchronize]: 7",
                    "@sum_ns[43, cuCtxSynchronize]: 140",
                    "EBPF_INTERVAL,2026-12-13T10:00:03+0000",
                    "",
                )),
                encoding="utf-8",
            )
            (trace_dir / "symbols.csv").write_text(
                "function,category,available\n"
                "cuCtxSynchronize,sync,1\ncuLaunchKernel,launch,1\n"
                "cuMemAlloc_v2,memory,1\ncuMemFree_v2,memory,1\n",
                encoding="utf-8",
            )
            (trace_dir / "cgroups.csv").write_text(
                "pod_name,pod_index,container_id,cgroup_id,cgroup_path,recorded_at_utc\n"
                "gpu-bench-1,1,abc,42,/sys/fs/cgroup/abc,2026-12-13T10:00:00Z\n"
                "gpu-bench-2,2,def,43,/sys/fs/cgroup/def,2026-12-13T10:00:00Z\n",
                encoding="utf-8",
            )
            bench_csv = trace_dir / "bench.csv"
            bench_csv.write_text(
                "pod_index,started_at,finished_at,measured_s,late_start\n"
                "1,2026-12-13T10:00:00Z,2026-12-13T10:00:02Z,2,0\n"
                "2,2026-12-13T10:00:00Z,2026-12-13T10:00:02Z,2,1\n",
                encoding="utf-8",
            )

            intervals, cgroups = ebpf_process.process_trace(trace_dir, bench_csv)

            self.assertEqual((intervals, cgroups), (2, 1))
            with (trace_dir / "pod-summary.csv").open(newline="", encoding="utf-8") as stream:
                row = next(csv.DictReader(stream))
            self.assertEqual(row["pod_name"], "gpu-bench-1")
            self.assertEqual(row["sync_count"], "2")
            self.assertEqual(row["sync_total_ns"], "40")
            self.assertEqual(row["sync_p50_ns"], "32")
            self.assertEqual(row["launch_count"], "3")
            self.assertEqual(row["alloc_count"], "1")
            self.assertEqual(row["allocated_bytes"], "16384")
            self.assertEqual(row["free_count"], "1")
            with (trace_dir / "trace.csv").open(newline="", encoding="utf-8") as stream:
                trace_rows = list(csv.DictReader(stream))
            self.assertTrue(all(row["cgroup_id"] == "42" for row in trace_rows))

    def test_summarizes_paired_overhead_with_sample_standard_deviation(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            manifest = root / "runs.csv"
            records = []
            for repeat, (baseline, measured) in enumerate(((100, 90), (100, 110), (100, 100)), 1):
                for mode, throughput in (("none", baseline), ("sync", measured)):
                    result = root / f"{mode}-{repeat}.csv"
                    result.write_text(
                        "throughput,p50_ms,p99_ms,batch_size,n_workloads,late_start\n"
                        f"{throughput},1,2,1,1,0\n",
                        encoding="utf-8",
                    )
                    records.append(f"exclusive-b1,{mode},{repeat},{result}\n")
            manifest.write_text(
                "scenario,probe_mode,repeat,csv_path\n" + "".join(records),
                encoding="utf-8",
            )
            output = root / "overhead.csv"

            ebpf_process.summarize_overhead(manifest, output)

            with output.open(newline="", encoding="utf-8") as stream:
                rows = list(csv.DictReader(stream))
            throughput = next(
                row for row in rows
                if row["probe_mode"] == "sync" and row["metric"] == "throughput"
            )
            self.assertEqual(throughput["n"], "3")
            self.assertEqual(throughput["overhead_pct_mean"], "0.0")
            self.assertEqual(throughput["overhead_pct_sd"], "10.0")


if __name__ == "__main__":
    unittest.main()
