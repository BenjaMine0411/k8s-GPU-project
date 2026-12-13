# D eBPF GPU 觀測工具：交付與待測項目

日期：2026-12-13

執行者：D

## 1. 做了什麼

- 新增 `scripts/12-ebpf-trace.sh`，以 bpftrace uprobe/uretprobe 依 cgroup inode 觀測 CUDA Driver API；函式符號先從 `readlink -f` 得到的 `libcuda.so.1` 路徑查詢，只掛存在的符號。
- 支援 `sync` 與 `all` 兩種 probe set。同步與 kernel launch 計次、計延遲及直方圖；`cuMemAlloc_v2` 同時區分配置請求量與成功配置量，`cuMemFree_v2` 計次。
- 同步 API 追蹤巢狀呼叫。`sync_nested_count` 記錄內層呼叫，`sync_total_ns` 只加總每個 thread 最外層同步呼叫，避免把巢狀 API 延遲重複算進等待時間。
- 新增 `scripts/ebpf_process.py`，將 bpftrace 原始輸出整理成每秒、每函式、每 Pod CSV；可用 B CSV 的 `started_at`／`finished_at` 裁切時間窗，排除 `late_start=1`。
- 在 `scripts/09-run-workload.sh` 加入 `EBPF=1` opt-in；未設定時不啟動追蹤。新增 `scripts/13-ebpf-overhead.sh`，預備比較無 probe、sync-only、all-probe。
- 新增 parser 單元測試 `tests/test_ebpf_process.py`。本機只可做程式與 parser 的離線驗證，GPU 實測尚未執行。

## 2. 結果與發現

### 2.1 主機條件與量測狀態

目前開發環境是 Windows/WDDM，`nvidia-smi` 顯示 RTX 3060；不是計畫中的原生 Ubuntu RTX 5070 Ti 主機。Windows shell 無法執行 Linux `bpftrace`、cgroup v2、`readlink`、`uname` 與 K3s/sudo 操作，因此沒有啟動 Pod 或追蹤器。沒有任何 CUDA API、同步等待或 overhead 數據被量測；下表的數據欄位全部待補。

| 驗證項目 | 狀態 | 結果 |
|---|---|---|
| `libcuda` 符號、PyTorch 實際命中的同步/launch 變體 | 尚未量測 | `--probe` 與實際 trace 尚未在 GPU 主機執行 |
| `smoke.cu` 每 Pod launch 計數與配置量 | 尚未量測 | 預期校驗來源是 `cuda/smoke.cu`，實際 CSV 待補 |
| `memlimit.cu` 配置 bytes | 尚未量測 | 實際成功/失敗配置統計待補 |
| ResNet-18 同步次數及 p50 對照 `bench.py` | 尚未量測 | 實際 CSV 待補 |
| Time-slicing、MPS、MPS-r2 超額等待與隔離性 | 尚未量測 | 實際 CSV 待補 |
| eBPF overhead：throughput、p50、p99 | 尚未量測 | 實際 CSV 待補 |

### 2.2 結果解讀方式

- `trace.csv` 以 UTC 秒、Pod 名稱/index、cgroup ID、函式輸出 `count`、`sum_ns` 等欄位，可用 B CSV 時窗裁切。短命 Pod 的 `cgroup_id` → Pod 對應會在 trace 啟動時保存至 `cgroups.csv`。
- `pod-summary.csv` 的 `sync_avg_ns`、`sync_p50_ns`、`sync_p99_ns` 分別是同步 API 的平均與直方圖分位數估值；p50/p99 是 bpftrace log2 bucket 上界，不是逐次原始 latency。
- `sync_total_ns` 以最外層同步呼叫計算，`sync_wait_ratio = sync_total_ns / measured_s`。這表示同步 API 讓 CPU thread 停留的時間比例，不是 GPU kernel 執行時間；多個 CPU thread 同時等待時比例可大於 1。
- 必須先看 `sync_nested_count`。只有確認外層計時沒有漏記或錯誤配對後，才可將同步時間作跨函式/跨 Pod 比較。
- 所有 tidy CSV 都含 `probe_scope`；sync-only 未掛載的 launch/記憶體欄位留空。`symbols.csv` 的 `available`/`enabled` 搭配 `summary.csv` 的零呼叫列，可辨別符號不存在、未掛載與掛載後未命中。
- B 的 `bench.py` 每次迭代都執行 `torch.cuda.synchronize()`，因此 eBPF 同步延遲的 p50 預期與單次 iteration 的 `p50_ms` 高度重疊。工具的增益是不用改 workload 就能分 Pod 觀測、觀察沒有 latency 輸出的 hog Pod，以及拆出等待比例、launch 與記憶體活動；這不是全新的一套 latency 指標。
- 主分析指標應是「超額等待」：相同 workload/pod_index 下，該情境的同步等待比例或同步等待時間減去 exclusive 1 Pod 基準。是否支持 time-slicing 隨 Pod 數增加、MPS 接近基準的假設，需以正式重複數據判斷；目前沒有結果可下結論。

## 3. 正確性驗證：GPU 主機待執行

以下步驟需在專案指定的原生 Linux GPU 主機執行。實驗前先人工查看整個叢集的 Pod；若有其他人的 workload 或手動啟動的 MPS process，停止，不要開始或切換模式。

```bash
sudo k3s kubectl get pods -A
pgrep -a nvidia-cuda-mps
bash scripts/12-ebpf-trace.sh --probe
```

`--probe` 的結果記錄在 `symbols.csv`；此外要以一個不納入正式數據的單 Pod `resnet18-infer` trace 查看實際命中的同步與 launch 變體。`symbols.csv` 裡存在但 `summary.csv` 為零的函式，才可註記為本 workload 未命中；不能只依符號存在與否推斷 runtime 命中。

### smoke 計數

先照 README 預拉 CUDA image。在 time-slicing 模式以 background 執行 smoke，等 Pod container ID/cgroup 可取得後開始追蹤。以下函式也會在失敗時停 trace 並清理測試 Pod；完成後檢查每個 Pod 各 launch 變體的 `count` 總和，以及 `cuMemAlloc_v2` 的成功 `allocated_bytes`：

```bash
set -Eeuo pipefail
bash scripts/03-mode.sh time-slicing
active_out=''
smoke_pid=''
trace_active=0
cleanup() {
  local code=$?
  trap - EXIT
  if (( trace_active )); then bash scripts/12-ebpf-trace.sh --stop "$active_out" || true; fi
  if [[ -n $smoke_pid ]]; then wait "$smoke_pid" 2>/dev/null || true; fi
  sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-smoke --wait=true >/dev/null 2>&1 || true
  bash scripts/03-mode.sh exclusive || true
  exit "$code"
}
trap cleanup EXIT
run_smoke_trace() {
  local prog=$1 n=$2
  active_out="results/ebpf/$(date +%Y%m%d-%H%M%S)-$prog"
  mkdir -p "$active_out"
  bash scripts/04-smoke.sh "$n" "$prog" > "$active_out/smoke.log" 2>&1 &
  smoke_pid=$!
  EBPF_SCOPE=all bash scripts/12-ebpf-trace.sh --start "$prog" "$active_out" --require-pods
  trace_active=1
  wait "$smoke_pid"
  smoke_pid=''
  bash scripts/12-ebpf-trace.sh --stop "$active_out"
  trace_active=0
  sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-smoke --wait=true >/dev/null
}
run_smoke_trace smoke 2
run_smoke_trace memlimit 1
bash scripts/03-mode.sh exclusive
trap - EXIT
```

逐 Pod launch 變體合計應與 `smoke.cu` 的迴圈次數一致，配置成功量應與程式配置的 buffer 大小一致。原始 trace 與整理後 CSV 都留在各自輸出目錄；上述預期值不是本次量測結果。
`memlimit` 的 `summary.csv` `allocated_bytes` 應對照 Pod log 的 `MEMLIMIT allocated`；`requested_bytes` 另包含最後失敗的配置請求，不能拿它直接當成功配置量。

### ResNet-18 與 B CSV

先對齊 B 的 workload 欄位，用新的 CSV 路徑避免混入其他 run：

```bash
EBPF=1 EBPF_SCOPE=all BATCH_SIZE=1 OUT=results/bench-ebpf-b1.csv \
  bash scripts/09-run-workload.sh resnet18-infer 1
```

`09` 會在 Pod 建立後、共同量測開始前啟動 trace，結束後將結果放在該次 `results/raw/<run>/ebpf/`。檢查同步呼叫次數是否接近暖機次數加 iterations，再比較 `pod-summary.csv` 同步 p50 與 B CSV 的 `p50_ms`。差異須保留並解釋，不能調整或捏造數值使其一致。

## 4. 正式實驗與 overhead：GPU 主機待執行

先確認沒有其他 workload Pod/MPS process，再啟動：

```bash
REPEATS=3 EBPF=1 bash scripts/11-run-matrix.sh
bash scripts/13-ebpf-overhead.sh
```

matrix 的覆蓋條件依 `scripts/11-run-matrix.sh` 與 `workload/README.md`：inference batch 1/32、exclusive 1 Pod、time-slicing 1/2/4 Pod、`mps` 1/2/4 Pod、`mps-r2` 2 Pod；hog 隔離性含 time-slicing 與 MPS 的 n=2/4。正式分析排除 `late_start=1`。overhead 腳本涵蓋 exclusive 1 Pod batch 1/32、time-slicing 4 Pod batch 1/32，對照 no-probe、sync-only、all-probe，各組至少三次，輸出平均、樣本標準差與 paired overhead 百分比。

所有未量測項目須保留空白/標示「尚未量測」，並將原始 `trace.raw`、B workload CSV 與後處理 CSV 一併留在 `results/ebpf/` 或該 run 的 `results/raw/`，不可估算補值。

## 5. 問題、解法與限制

- **開發主機不是目標 Linux GPU 主機**：本次只做程式與離線驗證，沒有嘗試用 Windows GPU/WSL 冒充正式環境。GPU 主機上的 bpftrace 語法、符號與計數仍需驗證。
- **不要用 `timeout` 停止 bpftrace**：以 `--stop` 對該 trace PID 送 SIGINT，等待退出並檢查 `pgrep -a bpftrace`；原始輸出在 parser 前保留。
- **cgroup map key 使用 inode**：依既有驗證不使用 `cgroup_path()` map key；在 Pod 存活期間存 cgroup ID 與 Pod 對應。
- **量測範圍**：uprobe 只看到 CPU 端 Driver API；看不到 GPU 內部 kernel 執行時間、時間片切換、MPS server 的 GPU 排程。launch 延遲僅是 API 呼叫時間。
- **時間解析度與分位數**：每秒輸出有約一秒裁切邊界；直方圖分位數是 bucket 上界估值。若需要精確逐次 latency，需另設計並量測高頻輸出成本。
- **失敗配置**：`requested_bytes` 累加 `arg1`，包括失敗請求；`allocated_bytes` 僅計 uretprobe 返回成功的 bytes，並應以 memlimit Pod log 交叉驗證。
- **巢狀同步**：`sync_nested_count` 用於確認同 thread 的同步 API 巢狀；目前沒有 GPU trace 結果，因此巢狀實際是否發生尚未量測。跨函式等待總量使用 outermost sum，避免相加重複時間。

## 6. 給其他組員的交接

| 對象 | 交接內容 |
|---|---|
| C | `EBPF=1` 可直接透傳到 `11-run-matrix.sh`；啟動追蹤會增加 host overhead，注意 `late_start` 並確保同時沒有其他人跑實驗。GPU 機器測完需將 `results/ebpf/` 與對應 `results/raw/` 一起保留。 |
| E | 使用下方 CSV 欄位與圖表建議；實測 CSV 仍待 GPU 主機補上，勿用假值替代。 |
| A/B | B 的 `started_at`／`finished_at` 為 UTC；`pod_index` 對應 Pod 名稱。`sync_nested_count`、`sync_total_ns` 用於報告同步等待而非 kernel 執行時間。 |

## 7. 給 E 的素材清單與圖表建議

以下檔案為工具預期產物；實際數據尚未量測，請在 GPU 主機跑完後再使用。

| CSV 檔 | 主要欄位 | 可用圖表 |
|---|---|---|
| `results/ebpf/<run>/trace.csv` | `timestamp_utc`、`probe_scope`、`pod_name`、`pod_index`、`cgroup_id`、`function`、`count`、`sum_ns`、`p50_ns`、`p99_ns`、`allocated_bytes`、`free_count` | 每秒同步等待與 launch 活動；不同 Pod/cgroup 時序比較 |
| `results/ebpf/<run>/summary.csv` | `probe_scope`、`pod_name`、`pod_index`、`function`、`count`、`avg_ns`、`p50_ns`、`p99_ns`、`nested_count`、配置欄位 | 函式分解、launch variant 命中情形、配置總量 |
| `results/ebpf/<run>/pod-summary.csv` | `probe_scope`、`pod_name`、`pod_index`、`sync_total_ns`、`sync_wait_ratio`、`sync_p50_ns`、`sync_p99_ns`、`launch_rate_per_s`、`allocated_bytes` | **同步等待 vs Pod 數**；以 exclusive 1 Pod 為基準的**超額等待**；hog 與鄰居的隔離性 |
| `results/ebpf/<run>/histogram.csv` | `timestamp_utc`、`probe_scope`、`pod_name`、`pod_index`、`cgroup_id`、`function`、`lower_ns`、`upper_ns`、`count` | 同步 API latency 分布與 p50/p99 bucket 估值 |
| `results/ebpf/<run>/overhead.csv` | `scenario`、`probe_mode`、`metric`、`baseline_mean/sd`、`measured_mean/sd`、`overhead_pct_mean/sd` | **工具 overhead**：throughput、p50、p99 對 probe mode 的比較 |

`trace.raw`、`trace.bt`、`symbols.csv`、`cgroups.csv` 是追溯與除錯資料，不是圖表輸入；`symbols.csv` 和 `cgroups.csv` 應隨圖表數據一併封存，方便確認符號是否存在及 Pod 對應。
