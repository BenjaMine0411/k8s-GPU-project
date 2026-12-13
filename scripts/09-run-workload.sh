#!/usr/bin/env bash
# Run n benchmark Pods under the current sharing mode and append one CSV row per Pod.
# Usage: bash scripts/09-run-workload.sh <resnet18-infer|resnet18-train|hog> <1-4> [--hog] [-- extra bench.py flags]
#   --hog  Pod 1 runs the GPU hog instead, covering the others' measured window (isolation test).
# Env: DURATION (30), BATCH_SIZE (32), WARMUP (20), START_DELAY (30), HOG_MEM_MIB (0), OUT (results/bench.csv)
source "$(dirname "$0")/common.sh"
workload=${1:-}
n=${2:-}
[[ $workload =~ ^(resnet18-infer|resnet18-train|hog)$ ]] || die 'Workload must be resnet18-infer, resnet18-train or hog.'
[[ $n =~ ^[1-4]$ ]] || die 'Pod count must be 1-4.'
shift 2
hog=0
if [[ ${1:-} == --hog ]]; then hog=1; shift; fi
[[ ${1:-} == -- ]] && shift
extra=("$@")
(( hog == 0 || n >= 2 )) || die '--hog needs at least 2 Pods.'
DURATION=${DURATION:-30}
BATCH_SIZE=${BATCH_SIZE:-32}
WARMUP=${WARMUP:-20}
START_DELAY=${START_DELAY:-30}
HOG_MEM_MIB=${HOG_MEM_MIB:-0}
OUT=${OUT:-$ROOT/results/bench.csv}
EBPF=${EBPF:-0}
EBPF_SCOPE=${EBPF_SCOPE:-all}
[[ $EBPF == 0 || $EBPF == 1 ]] || die 'EBPF must be 0 or 1.'
if [[ $EBPF == 1 ]]; then
  [[ $EBPF_SCOPE == sync || $EBPF_SCOPE == all ]] || die 'EBPF_SCOPE must be sync or all.'
fi

node=$(k get nodes -o name)
[[ $(echo "$node" | wc -l) == 1 ]] || die 'Single node required.'
mechanism=$(k get "$node" -o 'jsonpath={.metadata.labels.nvidia\.com/device-plugin\.config}')
[[ -n $mechanism ]] || die 'No sharing mode set; run scripts/03-mode.sh first.'
slots=$(k get "$node" -o 'jsonpath={.status.allocatable.nvidia\.com/gpu}')
[[ ${slots:-0} -ge $n ]] || die "Only ${slots:-0} GPU slots in $mechanism mode."
sudo k3s ctr images ls -q | grep -qFx "$WORKLOAD_IMAGE" || die 'Workload image missing; run scripts/08-build-workload.sh.'
k create namespace gpu-lab --dry-run=client -o yaml | k apply -f - >/dev/null
[[ -z $(k get pods -n gpu-lab -l app=gpu-bench -o name) ]] || die 'Previous bench Pods exist: sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-bench'

label="$mechanism-$workload-b$BATCH_SIZE-n$n"
(( hog )) && label+='-hog'
run="$ROOT/results/raw/$(date +%Y%m%d-%H%M%S)-$label"
mkdir -p "$run"
start_at=$(( $(date +%s) + START_DELAY ))
extra_json=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${extra[@]}")

for ((i=1;i<=n;i++)); do
  w=$workload s=$start_at d=$DURATION
  # The hog starts earlier and ends later so it overlaps the whole measured window.
  if (( hog && i == 1 )); then w=hog s=$((start_at - 5)) d=$((DURATION + 10)); fi
cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: gpu-bench-$i
  namespace: gpu-lab
  labels:
    app: gpu-bench
spec:
  restartPolicy: Never
  runtimeClassName: nvidia
  containers:
    - name: bench
      image: $WORKLOAD_IMAGE
      imagePullPolicy: Never
      args: $extra_json
      env:
        - {name: WORKLOAD, value: "$w"}
        - {name: MECHANISM, value: "$mechanism"}
        - {name: N_WORKLOADS, value: "$n"}
        - {name: POD_INDEX, value: "$i"}
        - {name: START_AT, value: "$s"}
        - {name: DURATION, value: "$d"}
        - {name: BATCH_SIZE, value: "$BATCH_SIZE"}
        - {name: WARMUP, value: "$WARMUP"}
        - {name: HOG_MEM_MIB, value: "$HOG_MEM_MIB"}
      resources:
        limits:
          nvidia.com/gpu: 1
EOF
done
echo "Started $n Pod(s): $label, measuring from $(date -d "@$start_at" +%T) for ${DURATION}s"

trace_dir=''
trace_active=0
sampler=''
cleanup() {
  local code=$?
  trap - EXIT
  if [[ -n $sampler ]]; then kill "$sampler" 2>/dev/null || true; fi
  if (( trace_active )); then
    bash "$ROOT/scripts/12-ebpf-trace.sh" --stop "$trace_dir" || echo 'ERROR: eBPF trace cleanup failed.' >&2
  fi
  if [[ $EBPF == 1 && $code != 0 ]]; then
    for ((j=1;j<=n;j++)); do k delete "pod/gpu-bench-$j" -n gpu-lab --wait=true >/dev/null 2>&1 || true; done
  fi
  exit "$code"
}
trap cleanup EXIT
if [[ $EBPF == 1 ]]; then
  trace_dir="$run/ebpf"
  bash "$ROOT/scripts/12-ebpf-trace.sh" --start "$label" "$trace_dir" --require-pods
  trace_active=1
fi

# Whole-GPU samples for context; they cannot be split per Pod.
nvidia-smi --query-gpu=timestamp,utilization.gpu,memory.used,power.draw --format=csv,nounits -lms 1000 > "$run/gpu-samples.csv" &
sampler=$!

timeout=$((START_DELAY + DURATION + 300))
for ((i=1;i<=n;i++)); do
  if ! k wait --for=jsonpath='{.status.phase}'=Succeeded "pod/gpu-bench-$i" -n gpu-lab --timeout="${timeout}s" >/dev/null; then
    for ((j=1;j<=n;j++)); do k logs "gpu-bench-$j" -n gpu-lab > "$run/pod-$j.log" 2>&1 || true; done
    k describe pods -n gpu-lab -l app=gpu-bench > "$run/describe.txt" 2>&1 || true
    if [[ $EBPF == 1 ]]; then
      die "gpu-bench-$i failed or timed out; eBPF cleanup removes Pods after preserving logs in $run."
    else
      die "gpu-bench-$i failed or timed out; Pods kept for diagnosis. Logs in $run"
    fi
  fi
done
kill "$sampler" 2>/dev/null || true
sampler=''

mkdir -p "$(dirname "$OUT")"
rows=0
for ((i=1;i<=n;i++)); do
  k logs "gpu-bench-$i" -n gpu-lab > "$run/pod-$i.log"
  header=$(grep '^RESULT_HEADER,' "$run/pod-$i.log" | tail -1) || die "No RESULT_HEADER in pod-$i.log"
  line=$(grep '^RESULT_CSV,' "$run/pod-$i.log" | tail -1) || die "No RESULT_CSV in pod-$i.log"
  if [[ -s $OUT ]]; then
    [[ $(head -1 "$OUT") == "${header#RESULT_HEADER,}" ]] || die "$OUT has different columns; use a new OUT file."
  else
    echo "${header#RESULT_HEADER,}" > "$OUT"
  fi
  echo "${line#RESULT_CSV,}" >> "$OUT"
  rows=$((rows + 1))
done
if (( trace_active )); then
  bash "$ROOT/scripts/12-ebpf-trace.sh" --stop "$trace_dir" "$OUT"
  trace_active=0
fi
k delete pods -n gpu-lab -l app=gpu-bench --wait=true >/dev/null
grep -h 'WARNING' "$run"/pod-*.log || true
echo "Appended $rows row(s) to $OUT; raw logs in $run"
