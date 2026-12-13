#!/usr/bin/env bash
# Compare benchmark throughput/latency with no probes, sync probes, and all probes.
source "$(dirname "$0")/common.sh"

REPEATS=${REPEATS:-3}
[[ $REPEATS =~ ^[0-9]+$ && $REPEATS -ge 3 ]] || die 'REPEATS must be an integer of at least 3.'
[[ $(uname -s) == Linux ]] || die 'This experiment requires a Linux GPU host.'
command -v nvidia-smi >/dev/null || die 'nvidia-smi is unavailable.'
sudo -n true || die 'Passwordless sudo is required.'

run="$ROOT/results/ebpf/$(date +%Y%m%d-%H%M%S)-overhead"
mkdir -p "$run/bench"
exec > >(tee "$run/session.log") 2>&1

k get pods -A -o wide > "$run/pods-before.txt"
check_other_pods() {
  local other_pods
  other_pods=$(k get pods -A -o json | python3 -c '
import json, sys
system = {"kube-system", "kube-public", "kube-node-lease", "nvidia-device-plugin"}
items = json.load(sys.stdin)["items"]
print("\n".join("{}/{}".format(p["metadata"]["namespace"], p["metadata"]["name"])
                for p in items if p["metadata"]["namespace"] not in system))
')
  [[ -z $other_pods ]] || die "Non-system Pods are present; stop and inspect before running: $other_pods"
}
check_other_pods
if pgrep -a nvidia-cuda-mps > "$run/mps-before.txt"; then
  die "An NVIDIA MPS process is active; stop and inspect $run/mps-before.txt."
fi

trace_active() {
  if pgrep -a bpftrace > "$run/bpftrace-check.txt"; then
    die "A bpftrace process is active before the test; inspect $run/bpftrace-check.txt."
  fi
}

cleanup() {
  local code=$?
  trap - EXIT
  k delete pods -n gpu-lab -l app=gpu-bench --wait=true >/dev/null 2>&1 || true
  if (( code != 0 )); then
    bash "$ROOT/scripts/03-mode.sh" exclusive || echo 'ERROR: could not restore exclusive mode.' >&2
  fi
  if pgrep -a bpftrace > "$run/bpftrace-after.txt"; then
    echo "ERROR: bpftrace remains active; inspect $run/bpftrace-after.txt." >&2
  fi
  exit "$code"
}
trap cleanup EXIT

printf 'scenario,probe_mode,repeat,csv_path\n' > "$run/runs.csv"
scenarios=(exclusive-b1 exclusive-b32 time-slicing-4-b1 time-slicing-4-b32)

for scenario in "${scenarios[@]}"; do
  case "$scenario" in
    exclusive-*) mode=exclusive; n=1; batch=${scenario##*-b} ;;
    time-slicing-*) mode=time-slicing; n=4; batch=${scenario##*-b} ;;
  esac
  k get pods -A -o wide > "$run/pods-before-${scenario}.txt"
  check_other_pods
  trace_active
  bash "$ROOT/scripts/03-mode.sh" "$mode"
  for ((repeat=1; repeat<=REPEATS; repeat++)); do
    for probe_mode in none sync all; do
      csv="$run/bench/${scenario}-${probe_mode}-r${repeat}.csv"
      echo "=== $scenario, $probe_mode probes, repeat $repeat/$REPEATS"
      if [[ $probe_mode == none ]]; then
        EBPF=0 OUT="$csv" BATCH_SIZE="$batch" \
          bash "$ROOT/scripts/09-run-workload.sh" resnet18-infer "$n"
      else
        EBPF=1 EBPF_SCOPE="$probe_mode" OUT="$csv" BATCH_SIZE="$batch" \
          bash "$ROOT/scripts/09-run-workload.sh" resnet18-infer "$n"
      fi
      printf '%s,%s,%s,%s\n' "$scenario" "$probe_mode" "$repeat" "$csv" >> "$run/runs.csv"
      [[ -s $csv ]] || die "Benchmark CSV missing: $csv"
      trace_active
    done
  done
done

python3 "$ROOT/scripts/ebpf_process.py" overhead "$run/runs.csv" "$run/overhead.csv"
bash "$ROOT/scripts/03-mode.sh" exclusive
echo "Overhead measurements and summary saved in $run"
