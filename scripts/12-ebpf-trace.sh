#!/usr/bin/env bash
# Trace CUDA driver API calls by cgroup and retain raw bpftrace output.
source "$(dirname "$0")/common.sh"

usage() {
  cat <<'EOF'
Usage:
  bash scripts/12-ebpf-trace.sh --probe
  bash scripts/12-ebpf-trace.sh --start <label> <output-dir> [--require-pods]
  bash scripts/12-ebpf-trace.sh --stop <output-dir> [bench.csv]
  bash scripts/12-ebpf-trace.sh <seconds> <label>

EBPF_SCOPE=sync traces synchronization APIs only; all (default) includes launches and memory APIs.
EOF
}

check_host() {
  [[ $(uname -s) == Linux ]] || die 'This tool requires a native Linux host.'
  command -v bpftrace >/dev/null || die 'bpftrace is unavailable.'
  command -v readlink >/dev/null || die 'readlink is unavailable.'
  sudo -n true || die 'Passwordless sudo is required to run bpftrace.'
  LIBCUDA=$(readlink -f /usr/lib/x86_64-linux-gnu/libcuda.so.1)
  [[ -r $LIBCUDA ]] || die "libcuda.so.1 target is not readable: $LIBCUDA"
  command -v pgrep >/dev/null || die 'pgrep is unavailable.'
}

discover_symbols() {
  local output=$1
  bpftrace -l "uprobe:$LIBCUDA:cu*" > "$output/probes.list" 2> "$output/bpftrace-list.stderr" ||
    die 'bpftrace could not enumerate libcuda uprobe symbols.'
  local scope=${EBPF_SCOPE:-all}
  case "$scope" in
    sync|all) ;;
    *) die 'EBPF_SCOPE must be sync or all.' ;;
  esac

  printf 'function,category,available,enabled\n' > "$output/symbols.csv"
  printf '%s\n' "$scope" > "$output/scope.txt"
  AVAILABLE_FUNCTIONS=()
  local fn category available enabled
  for fn in "${ALL_FUNCTIONS[@]}"; do
    case "$fn" in
      cuCtxSynchronize|cuStreamSynchronize|cuEventSynchronize) category=sync ;;
      cuLaunchKernel|cuLaunchKernel_ptsz|cuLaunchKernelEx) category=launch ;;
      *) category=memory ;;
    esac
    enabled=1
    if [[ $scope == sync && $category != sync ]]; then enabled=0; fi
    available=0
    if grep -Fqx "uprobe:$LIBCUDA:$fn" "$output/probes.list"; then
      available=1
      if (( enabled )); then AVAILABLE_FUNCTIONS+=("$fn"); fi
    fi
    printf '%s,%s,%s,%s\n' "$fn" "$category" "$available" "$enabled" >> "$output/symbols.csv"
  done
  ((${#AVAILABLE_FUNCTIONS[@]} > 0)) || die "No requested CUDA symbols found in $LIBCUDA."
}

collect_cgroups() {
  local output=$1 require_pods=${2:-0}
  local pods pod name index container_id scope_path cgroup_id found=0 seen=0
  printf 'pod_name,pod_index,container_id,cgroup_id,cgroup_path,recorded_at_utc\n' > "$output/cgroups.csv"
  pods=$(k get pods -n gpu-lab -l 'app in (gpu-bench,gpu-smoke)' -o name 2>/dev/null || true)
  while IFS= read -r pod; do
    [[ -n $pod ]] || continue
    seen=$((seen + 1))
    name=${pod#pod/}
    case "$name" in
      gpu-bench-*) index=${name#gpu-bench-} ;;
      gpu-smoke-*) index=${name#gpu-smoke-} ;;
      *) index='' ;;
    esac
    [[ $index =~ ^[0-9]+$ ]] || index=''
    container_id=$(k get "$pod" -n gpu-lab -o 'jsonpath={.status.containerStatuses[0].containerID}' 2>/dev/null || true)
    container_id=${container_id#containerd://}
    [[ -n $container_id ]] || continue
    scope_path=$(find /sys/fs/cgroup -type d -name "cri-containerd-${container_id}.scope" -print -quit 2>/dev/null)
    [[ -n $scope_path ]] || continue
    cgroup_id=$(stat -c %i "$scope_path") || die "Could not stat cgroup for $name."
    printf '%s,%s,%s,%s,%s,%s\n' "$name" "$index" "$container_id" "$cgroup_id" "$scope_path" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$output/cgroups.csv"
    found=$((found + 1))
  done <<< "$pods"
  if (( require_pods && (found == 0 || found != seen) )); then
    return 1
  fi
  echo "$found"
}

write_program() {
  local output=$1 fn
  cat > "$output/trace.bt" <<'EOF'
BEGIN
{
  printf("EBPF_START,%s\n", strftime("%Y-%m-%dT%H:%M:%S%z", nsecs));
}
EOF
  for fn in "${AVAILABLE_FUNCTIONS[@]}"; do
    case "$fn" in
      cuMemAlloc_v2)
        cat >> "$output/trace.bt" <<EOF
uprobe:$LIBCUDA:$fn
{
  @alloc_start_bytes[tid] = arg1;
  @alloc_start_cgroup[tid] = cgroup;
  @alloc_count[cgroup, "$fn"] = count();
  @alloc_requested_bytes[cgroup, "$fn"] = sum(arg1);
}
uretprobe:$LIBCUDA:$fn
{
  if (@alloc_start_bytes[tid]) {
    if (retval == 0) {
      \$cg = @alloc_start_cgroup[tid];
      @alloc_success_count[\$cg, "$fn"] = count();
      @alloc_bytes[\$cg, "$fn"] = sum(@alloc_start_bytes[tid]);
    }
    delete(@alloc_start_bytes[tid]);
    delete(@alloc_start_cgroup[tid]);
  }
}
EOF
        ;;
      cuMemFree_v2)
        cat >> "$output/trace.bt" <<EOF
uprobe:$LIBCUDA:$fn
{
  @free_count[cgroup, "$fn"] = count();
}
EOF
        ;;
      *)
        case "$fn" in
          cuCtxSynchronize|cuStreamSynchronize|cuEventSynchronize)
            cat >> "$output/trace.bt" <<EOF
uprobe:$LIBCUDA:$fn
{
  @start_ns[tid, "$fn"] = nsecs;
  @start_cgroup[tid, "$fn"] = cgroup;
  if (@sync_depth[tid] > 0) {
    @nested_start[tid, "$fn"] = 1;
    @nested_count[cgroup, "$fn"] = count();
  } else {
    @nested_start[tid, "$fn"] = 0;
  }
  @sync_depth[tid] = @sync_depth[tid] + 1;
}
uretprobe:$LIBCUDA:$fn
{
  if (@start_ns[tid, "$fn"]) {
    \$duration = nsecs - @start_ns[tid, "$fn"];
    \$cg = @start_cgroup[tid, "$fn"];
    @call_count[\$cg, "$fn"] = count();
    @sum_ns[\$cg, "$fn"] = sum(\$duration);
    @latency_ns[\$cg, "$fn"] = hist(\$duration);
    if (!@nested_start[tid, "$fn"]) {
      @outer_count[\$cg, "$fn"] = count();
      @outer_sum_ns[\$cg, "$fn"] = sum(\$duration);
    }
    if (@sync_depth[tid] > 1) {
      @sync_depth[tid] = @sync_depth[tid] - 1;
    } else {
      delete(@sync_depth[tid]);
    }
    delete(@start_ns[tid, "$fn"]);
    delete(@start_cgroup[tid, "$fn"]);
    delete(@nested_start[tid, "$fn"]);
  }
}
EOF
            ;;
          *)
            cat >> "$output/trace.bt" <<EOF
uprobe:$LIBCUDA:$fn
{
  @start_ns[tid, "$fn"] = nsecs;
  @start_cgroup[tid, "$fn"] = cgroup;
}
uretprobe:$LIBCUDA:$fn
{
  if (@start_ns[tid, "$fn"]) {
    \$duration = nsecs - @start_ns[tid, "$fn"];
    \$cg = @start_cgroup[tid, "$fn"];
    @call_count[\$cg, "$fn"] = count();
    @sum_ns[\$cg, "$fn"] = sum(\$duration);
    @latency_ns[\$cg, "$fn"] = hist(\$duration);
    delete(@start_ns[tid, "$fn"]);
    delete(@start_cgroup[tid, "$fn"]);
  }
}
EOF
            ;;
        esac
        ;;
    esac
  done
  cat >> "$output/trace.bt" <<'EOF'
interval:s:1
{
  printf("EBPF_INTERVAL,%s\n", strftime("%Y-%m-%dT%H:%M:%S%z", nsecs));
  print(@call_count);
  print(@sum_ns);
  print(@latency_ns);
  print(@outer_count);
  print(@outer_sum_ns);
  print(@nested_count);
  print(@alloc_count);
  print(@alloc_success_count);
  print(@alloc_requested_bytes);
  print(@alloc_bytes);
  print(@free_count);
  clear(@call_count);
  clear(@sum_ns);
  clear(@latency_ns);
  clear(@outer_count);
  clear(@outer_sum_ns);
  clear(@nested_count);
  clear(@alloc_count);
  clear(@alloc_success_count);
  clear(@alloc_requested_bytes);
  clear(@alloc_bytes);
  clear(@free_count);
}
END
{
  printf("EBPF_INTERVAL,%s\n", strftime("%Y-%m-%dT%H:%M:%S%z", nsecs));
  print(@call_count);
  print(@sum_ns);
  print(@latency_ns);
  print(@outer_count);
  print(@outer_sum_ns);
  print(@nested_count);
  print(@alloc_count);
  print(@alloc_success_count);
  print(@alloc_requested_bytes);
  print(@alloc_bytes);
  print(@free_count);
}
EOF
}

start_trace() {
  local label=$1 output=$2 require_pods=${3:-0} count i pid
  mkdir -p "$output"
  check_host
  if pgrep -a bpftrace > "$output/bpftrace-before.txt"; then
    die "Another bpftrace process is active; inspect $output/bpftrace-before.txt."
  fi
  discover_symbols "$output"
  if (( require_pods )); then
    count=0
    for ((i=0;i<60;i++)); do
      count=$(collect_cgroups "$output" 1 || true)
      [[ $count =~ ^[1-9][0-9]*$ ]] && break
      sleep 0.25
    done
    [[ $count =~ ^[1-9][0-9]*$ ]] || die 'No running benchmark Pod cgroups found after 15 seconds.'
  else
    collect_cgroups "$output" 0 >/dev/null
  fi
  write_program "$output"
  printf '%s\n' "$label" > "$output/label.txt"
  local pidfile="$output/bpftrace.pid"
  sudo -n bash -c 'printf "%s\n" "$$" > "$1"; exec bpftrace -q "$2"' _ "$pidfile" "$output/trace.bt" \
    > "$output/trace.raw" 2> "$output/bpftrace.stderr" &
  local launcher_pid=$!
  for ((i=0;i<30;i++)); do
    if [[ -s $pidfile ]]; then
      pid=$(cat "$pidfile")
      if kill -0 "$pid" 2>/dev/null; then
        printf '%s\n' "$launcher_pid" > "$output/launcher.pid"
        printf 'running\n' > "$output/status"
        echo "Tracing $label to $output (scope=${EBPF_SCOPE:-all}, pid=$pid)"
        return 0
      fi
    fi
    if ! kill -0 "$launcher_pid" 2>/dev/null; then
      wait "$launcher_pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
  done
  wait "$launcher_pid" 2>/dev/null || true
  cat "$output/bpftrace.stderr" >&2
  die 'bpftrace failed to start; inspect trace.bt and bpftrace.stderr.'
}

stop_trace() {
  local output=$1 bench_csv=${2:-} pid launcher_pid i state
  [[ -f $output/status ]] || die "Trace state not found in $output."
  state=$(cat "$output/status")
  [[ $state == running ]] || die "Trace is not running (state: $state)."
  pid=$(cat "$output/bpftrace.pid")
  kill -0 "$pid" 2>/dev/null || {
    cat "$output/bpftrace.stderr" >&2
    die "bpftrace PID $pid exited before an orderly stop."
  }
  sudo -n kill -INT "$pid" || die "Could not send SIGINT to bpftrace PID $pid."
  for ((i=0;i<100;i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    die "bpftrace PID $pid did not exit after SIGINT; it was left running for diagnosis."
  fi
  if [[ -s $output/launcher.pid ]]; then
    launcher_pid=$(cat "$output/launcher.pid")
    wait "$launcher_pid" 2>/dev/null || true
  fi
  grep -q '^EBPF_INTERVAL,' "$output/trace.raw" ||
    die "bpftrace produced no interval data; inspect $output/bpftrace.stderr."
  printf 'stopped\n' > "$output/status"
  if [[ -n $bench_csv ]]; then
    python3 "$ROOT/scripts/ebpf_process.py" process "$output" --bench-csv "$bench_csv"
  else
    python3 "$ROOT/scripts/ebpf_process.py" process "$output"
  fi
  if pgrep -a bpftrace > "$output/bpftrace-after-stop.txt"; then
    die "A bpftrace process remains after stopping; inspect $output/bpftrace-after-stop.txt."
  fi
  echo "Stopped tracing; raw and processed outputs are in $output"
}

ALL_FUNCTIONS=(cuCtxSynchronize cuStreamSynchronize cuEventSynchronize cuLaunchKernel cuLaunchKernel_ptsz cuLaunchKernelEx cuMemAlloc_v2 cuMemFree_v2)

case ${1:-} in
  -h|--help)
    usage
    ;;
  --probe)
    [[ $# == 1 ]] || { usage >&2; die 'Unexpected arguments for --probe.'; }
    check_host
    output="$ROOT/results/ebpf/$(date +%Y%m%d-%H%M%S)-symbol-probe"
    mkdir -p "$output"
    discover_symbols "$output"
    cat "$output/symbols.csv"
    echo "Saved symbol inventory in $output"
    ;;
  --start)
    [[ $# -ge 3 ]] || { usage >&2; die 'Missing label or output directory.'; }
    [[ $# == 3 || ( $# == 4 && ${4:-} == --require-pods ) ]] ||
      { usage >&2; die 'Unexpected arguments for --start.'; }
    require_pods=0
    [[ ${4:-} == --require-pods ]] && require_pods=1
    start_trace "$2" "$3" "$require_pods"
    ;;
  --stop)
    [[ $# -ge 2 ]] || { usage >&2; die 'Missing output directory.'; }
    [[ $# -le 3 ]] || { usage >&2; die 'Unexpected arguments for --stop.'; }
    stop_trace "$2" "${3:-}"
    ;;
  *)
    [[ $# -le 2 ]] || { usage >&2; die 'Unexpected arguments for timed trace.'; }
    [[ $# -ge 1 && $1 =~ ^[1-9][0-9]*$ ]] || { usage >&2; die 'Specify a positive duration in seconds and a label.'; }
    seconds=$1
    label=${2:-manual}
    safe_label=${label//[^a-zA-Z0-9_.-]/-}
    output="$ROOT/results/ebpf/$(date +%Y%m%d-%H%M%S)-$safe_label"
    start_trace "$label" "$output"
    stopped=0
    cleanup_trace() {
      local code=$?
      trap - EXIT INT TERM
      if (( stopped == 0 )); then stop_trace "$output" || true; fi
      exit "$code"
    }
    trap cleanup_trace EXIT INT TERM
    sleep "$seconds"
    stop_trace "$output"
    stopped=1
    trap - EXIT INT TERM
    ;;
esac
