# A：GPU 共享環境建置與驗收

單機 K3s 上設定 NVIDIA device plugin，可在 exclusive（不共享）、time-slicing、MPS（replicas 4）、MPS 對照組 `mps-r2`（replicas 2）間切換。照本文件即可在任一台原生 Linux GPU 主機重建環境。

## 驗收狀態

主機：原生 Ubuntu 24.04.4、kernel 6.17.0-35、RTX 5070 Ti 16GB、驅動 570.211.01（CUDA 12.8），2026-12-11 驗證。

| 項目 | 結果 | 證據 |
|---|---|---|
| 獨立容器執行 CUDA（`02a`） | 通過 | `CUDA smoke PASS`，`-arch=native` 編出 sm_120 |
| Exclusive，1 Pod | 通過 | 可分配 `nvidia.com/gpu` = 1 |
| Time-slicing，1／2／4 Pods | 通過 | 可分配 4，Pod 執行區間重疊 30 秒以上 |
| MPS，2／4 Pods | 通過 | MPS server log 有 2／4 個 `ACTIVE` client；`nvidia-smi` 顯示各 Pod 程序為 `M+C`（MPS client） |
| MPS 對照組 `mps-r2`，2 Pods | 通過 | 每個 client 50% SM、約 8GB；2 個 Pod 皆為 `M+C` |
| MPS 每個 client 的記憶體上限 | 已確認 | 見〈給 C：模式差異〉 |
| eBPF uprobe 掛 `libcuda.so` 並依 cgroup 區分 | 可行 | 見〈給 D：eBPF 觀測〉 |
| HAMi | 未測 | 屬 C 的工作 |

先前在 WSL2（RTX 4050 Laptop 6GB）驗證過 exclusive 與 time-slicing；WSL 不支援 MPS，結果不能當成 bare metal，見文末附錄。

### 固定版本

| 元件 | 版本 |
|---|---|
| K3s | `v1.32.5+k3s1`（containerd 2.0.5） |
| NVIDIA Container Toolkit | `1.20.2-1`，runtime 設為 legacy 模式 |
| NVIDIA device plugin | `0.17.1`，`nvcr.io/nvidia/k8s-device-plugin@sha256:af31e2b7c7f89834c4e5219860def7ac2e49a207b3d4e8610d5a26772b7738e5` |
| 測試映像 | `docker.io/nvidia/cuda:12.8.1-devel-ubuntu24.04`，index digest `sha256:520292dbb4f755fd360766059e62956e9379485d9e073bbd2f6e3c20c270ed66` |

版本定義在 `versions.env`；改 device plugin 版本時要同步改 `manifests/plugin-helmchart.yaml` 的 `spec.version`。

## 檔案

| 路徑 | 用途 |
|---|---|
| `scripts/01-preflight.sh` | 檢查 Ubuntu、systemd、`nvidia-smi`、sudo |
| `scripts/02-install.sh` | 安裝 Toolkit、K3s，提交 device plugin HelmChart |
| `scripts/02a-container-smoke.sh` | 不經 K8s 排程，直接用 K3s containerd 跑 CUDA 容器 |
| `scripts/03-mode.sh <exclusive\|time-slicing\|mps\|mps-r2>` | 切換共享模式並確認可分配 GPU 數；MPS 模式另確認 daemon 套用的 SM 上限 |
| `scripts/04-smoke.sh <1\|2\|4> [程式名]` | 同時跑 n 個 GPU Pod，程式取自 `cuda/<程式名>.cu`，預設 `smoke` |
| `scripts/05-collect.sh` | 收集版本、節點、Pod、設定與 K3s 日誌到 `validation/<時間>/` |
| `scripts/06-basic-experiment.sh [1 2 4]` | 一鍵跑 time-slicing 各 Pod 數與 exclusive，含每秒 GPU 取樣 |
| `scripts/07-mps-verify.sh <1\|2\|4>` | 跑 MPS 模式並證明 Pod 真的是 MPS client |
| `scripts/08-build-workload.sh`～`11-run-matrix.sh` | B 的 workload 映像與量測腳本，見 [workload/README.md](workload/README.md) |
| `scripts/12-ebpf-trace.sh`、`scripts/ebpf_process.py` | bpftrace CUDA uprobe 與 tidy CSV 後處理，見下方〈給 D〉 |
| `scripts/13-ebpf-overhead.sh` | 比較 no-probe、sync-only、all-probe 的 benchmark overhead |
| `cuda/smoke.cu` | 300 次小 kernel，保留 context 約 30 秒 |
| `cuda/memlimit.cu` | 每次 256 MiB 配置到失敗，量出單一 Pod 可用的 GPU 記憶體 |
| `configs/sharing-configmap.yaml` | 各模式的 device plugin 設定：time-slicing 與 `mps` 為 replicas 4，`mps-r2` 為 replicas 2 |
| `manifests/plugin-helmchart.yaml` | 透過 K3s 內建 Helm controller 安裝 device plugin |

所有結果寫入 `validation/`，該目錄已在 `.gitignore`。

## 1. 前置條件

- 原生 Ubuntu 22.04／24.04 x86_64，PID 1 為 systemd，有 sudo 權限與網路。
- 已裝好 NVIDIA 驅動且 `nvidia-smi` 正常。測試映像為 CUDA 12.8，驅動需 570 以上；RTX 50 系列（Blackwell）也需要 570 以上。沒有驅動時用 `ubuntu-drivers devices` 選擇建議版本安裝後重開機。
- 主機不必裝 CUDA Toolkit、Docker 或 Helm CLI。K3s 用自己的 containerd（`/run/k3s/containerd`），與主機上既有的 Docker 互不影響。
- 主機上不可有其他人手動啟動的 `nvidia-cuda-mps-control` daemon（`pgrep -a nvidia-cuda-mps` 應無輸出），否則會和 device plugin 管理的 MPS daemon 衝突。

## 2. 安裝

```bash
git clone <本 repo> && cd k8s-GPU-project
bash scripts/01-preflight.sh
set -o pipefail
bash scripts/02-install.sh 2>&1 | tee validation/install.txt
```

`02-install.sh` 會：

1. 加入 NVIDIA apt repository，安裝固定版本的 Toolkit。已裝其他版本時會升級或降級成 `versions.env` 指定的版本。
2. 執行 `nvidia-ctk config --set nvidia-container-runtime.mode=legacy`。這是全主機設定，Docker 的 `--runtime=nvidia` 也會使用；`docker run --gpus` 走 hook，一般不受影響。
3. 安裝 K3s（停用 traefik、servicelb，kubeconfig 權限 600）。K3s 會自動偵測 NVIDIA runtime 並建立 `nvidia` RuntimeClass，不要改 `/etc/containerd/config.toml`。
4. 提交 device plugin HelmChart，預設 exclusive。

主機已有 K3s 時腳本會拒絕執行，避免改到現有叢集；先用 `sudo k3s kubectl get nodes` 檢查現況。

確認容器能用 GPU：

```bash
bash scripts/02a-container-smoke.sh   # 預期最後一行 CUDA smoke PASS
```

第一次會下載約 5GB 的 CUDA devel 映像。

## 3. 切換模式與驗收

切換模式前必須先刪除所有 GPU Pod，`03-mode.sh` 會檢查。本專案測試 Pod 用以下指令清除：

```bash
sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-smoke --wait=true
```

### Exclusive

```bash
bash scripts/03-mode.sh exclusive    # GPU allocation count PASS: 1
bash scripts/04-smoke.sh 1
```

exclusive 指 K8s 每張 GPU 只提供一份資源，不是 NVIDIA `EXCLUSIVE_PROCESS` compute mode。

### Time-slicing

```bash
bash scripts/03-mode.sh time-slicing   # GPU allocation count PASS: 4
bash scripts/04-smoke.sh 4
```

4 是排程配額，不是 4 張卡，不保證各得 25% 算力，也沒有記憶體隔離。

### MPS

```bash
bash scripts/03-mode.sh mps            # GPU allocation count PASS: 4
bash scripts/07-mps-verify.sh 4        # MPS client PASS: 4 ACTIVE clients ...
```

只看到 4 個 slot 或 CUDA 成功不能證明有用到 MPS。`07-mps-verify.sh` 在 Pod 執行期間檢查三件事：

1. 主機上 `/run/nvidia/mps/nvidia.com/gpu/log/server.log` 出現 n 行 `Status of client ... is ACTIVE`。
2. 每個 Pod 內有 `CUDA_MPS_PIPE_DIRECTORY=/mps/nvidia.com/gpu/pipe`，由 device plugin 注入，不會出現在 Pod spec。
3. `nvidia-smi` 中有 `nvidia-cuda-mps-server`，且各 Pod 的程序類型為 `M+C`。

`nvidia-cuda-mps-control` 的 `get_client_list` 在容器環境會回傳空白，因為 client 在其他 PID namespace，不能用它判斷。

### MPS 對照組（mps-r2）

```bash
bash scripts/03-mode.sh mps-r2         # MPS limit PASS: 50% SM per client；GPU allocation count PASS: 2
bash scripts/07-mps-verify.sh 2
```

`mps` 的 replicas 4 會把每個 Pod 鎖在 25% SM，跑 1、2 個 Pod 時 MPS 的效能主要受這個上限影響。`mps-r2` 把 replicas 設成 2（每個 Pod 50% SM、約 8GB），用來和 `mps` 比較，區分 MPS 機制本身與上限設定的影響。`mps` 與 `mps-r2` 可直接互相切換，`03-mode.sh` 會重啟 MPS daemon 並從 log 確認新的 SM 上限已套用。

### 一鍵基本實驗

```bash
bash scripts/06-basic-experiment.sh 1 2 4
```

依序跑 time-slicing 1、2、4 Pods 與 exclusive 1 Pod，最後恢復 exclusive。報告在 `validation/pod-scaling-*/result.md`，GPU 每秒取樣在各子目錄的 `gpu-samples.csv`。smoke 只驗證功能，不是效能 benchmark。

## 4. 給 C：模式差異與跑自己的 workload

### 模式差異（2026-12-11 實測）

device plugin 在 MPS 模式啟動 daemon 時，依 replicas 設定每個 client 的上限：

| 模式 | replicas | daemon 設定 |
|---|---:|---|
| `mps` | 4 | `set_default_device_pinned_mem_limit 0 4075M`、`set_default_active_thread_percentage 25` |
| `mps-r2` | 2 | `set_default_device_pinned_mem_limit 0 8151M`、`set_default_active_thread_percentage 50` |

`cuda/memlimit.cu` 實測單一 Pod 能配置的 GPU 記憶體：

| 模式 | `cudaMemGetInfo` free／total | 實際配置上限 |
|---|---|---|
| `mps`（replicas 4） | 4007／15847 MiB | 3840 MiB |
| `mps-r2`（replicas 2） | 8034／15847 MiB | 7936 MiB |
| Time-slicing | 15537／15847 MiB | 15360 MiB |

重現：`bash scripts/03-mode.sh mps && bash scripts/04-smoke.sh 2 memlimit`。

對實驗的影響：

- MPS 下每個 Pod 最多用約 4GB 記憶體、25% SM，即使只跑 1 個 Pod 也一樣。workload 記憶體需求必須低於 4GB；擴展性實驗的 1 Pod 數據在 MPS 下本來就只用 1/4 算力，解讀時要說明。
- Time-slicing 下任一 Pod 都能吃光整張卡的記憶體，隔離性實驗中的「搶資源 Pod」可能讓其他 Pod OOM。
- 上限由 `configs/sharing-configmap.yaml` 的 MPS replicas 決定：記憶體約為總量 ÷ replicas，thread 比例為 100 ÷ replicas。改 replicas 會同時改變可排程的 Pod 數。

### 跑 B 的 workload

Pod 只要加上 `runtimeClassName: nvidia` 與 `nvidia.com/gpu: 1`。每個 Pod 只能申請 1 份（`failRequestsGreaterThanOne`）：

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: workload-1
  namespace: gpu-lab
spec:
  restartPolicy: Never
  runtimeClassName: nvidia
  containers:
    - name: workload
      image: <B 的映像>
      resources:
        limits:
          nvidia.com/gpu: 1
```

注意：

- MPS 同時只允許一個使用者的 server。所有 Pod 應以相同使用者執行（本次測試皆為 root），否則不同使用者的 client 會等前一個 server 結束才開始。
- 換模式前先刪除所有 GPU Pod。
- 映像先拉好（`sudo k3s ctr images pull <映像>`），避免下載時間影響多 Pod 同時啟動。
- 同一時間只有一位組員在這台主機跑實驗，接電源，記錄模式與 Pod 數。

## 5. 給 D：eBPF 觀測

| 項目 | 實測值 |
|---|---|
| `libcuda.so` 路徑 | `/usr/lib/x86_64-linux-gnu/libcuda.so.570.211.01`（換驅動版本會變，用 `readlink -f /usr/lib/x86_64-linux-gnu/libcuda.so.1` 查） |
| 容器內的 `libcuda` | 由 Toolkit bind mount 主機檔案，inode 相同，所以掛在主機路徑的 uprobe 會觸發所有 Pod 的呼叫 |
| cgroup | v2；Pod 容器路徑為 `kubepods.slice/kubepods-<qos>.slice/kubepods-<qos>-pod<uid>.slice/cri-containerd-<容器id>.scope` |
| bpftrace 的 `cgroup` 值 | 等於上述 cgroup 目錄的 inode，可用 `stat -c %i /sys/fs/cgroup/<路徑>` 對應到 Pod |
| 主機工具 | 已有 `bpftrace`；bcc 未安裝（`sudo apt install bpfcc-tools python3-bpfcc`） |

已驗證可行的最小範例，在 time-slicing 2 Pods 下每個容器各得到 300 次 `cuLaunchKernel`（與 `smoke.cu` 迴圈次數相同）與 16384 bytes 的 `cuMemAlloc_v2`：

此版本 bpftrace 不能把 `cgroup_path()` 當 map key，先以 cgroup id 統計再對應路徑。用 `timeout` 結束 bpftrace 會 core dump，改用 `interval` 加 `exit()`。

MPS 模式下 client 程序仍在各自的 Pod cgroup 呼叫 `libcuda`，uprobe 同樣可依 cgroup 區分；實際 kernel 由 `nvidia-cuda-mps-server` 送到 GPU。

### 工具用法

先在目標 Linux GPU 主機確認 `libcuda` 符號；工具會以 `readlink -f` 解析 driver 路徑，只掛實際存在的函式：

```bash
bash scripts/12-ebpf-trace.sh --probe

# 獨立收集 60 秒；scope 可設 sync 或 all（預設 all）
EBPF_SCOPE=all bash scripts/12-ebpf-trace.sh 60 resnet18

# 或在 Pod 執行期間啟停；需於 Pod 結束前 stop，才能保存 cgroup 對應
out="results/ebpf/$(date +%Y%m%d-%H%M%S)-manual"
EBPF_SCOPE=all bash scripts/12-ebpf-trace.sh --start manual "$out" --require-pods
bash scripts/12-ebpf-trace.sh --stop "$out" results/bench.csv

# opt-in 整合；不設 EBPF 時 09 的原有流程不變
EBPF=1 EBPF_SCOPE=all bash scripts/09-run-workload.sh resnet18-infer 2
EBPF=1 bash scripts/11-run-matrix.sh

# overhead 對照（每種 workload 至少 3 次，完整執行需 GPU 主機）
bash scripts/13-ebpf-overhead.sh
```

`12` 會把獨立追蹤輸出放在 `results/ebpf/<時間>-<label>/`；由 `09` 整合執行時，輸出放在對應的 `results/raw/<run>/ebpf/`。原始 `trace.raw`、產生的 `trace.bt`、符號清單、cgroup/Pod 對應表與 bpftrace stderr 會保留。後處理產出：

| CSV | 欄位／用途 |
|---|---|
| `trace.csv` | 每秒、每個 Pod/cgroup/function 的呼叫數、延遲總和、直方圖 p50/p99 估值，以及配置／釋放計數 |
| `summary.csv` | 整段期間每個 Pod/function 的呼叫總數、延遲統計、記憶體計數與 bytes |
| `pod-summary.csv` | 每個 Pod 的同步平均/p50/p99、同步等待總量與比例、launch 次數/速率、配置與釋放統計 |
| `histogram.csv` | 每秒、每 Pod/function 的延遲直方圖 bucket，供重算分位數與繪圖 |

`--stop` 可帶 B 的 CSV；後處理依 `pod_index` 對齊 `started_at`／`finished_at`，並排除 `late_start=1`。逐秒切窗有最多約一秒的邊界解析度。直方圖是 bpftrace 的 log2 bucket，CSV 的 p50/p99 為 bucket 上界估值，不是逐次原始延遲樣本。

`requested_bytes` 是 `cuMemAlloc_v2` 的 `arg1` 加總，包含失敗配置請求；`allocated_bytes` 只計成功返回的請求量。`sync_total_ns` 只加總每個 CPU thread 最外層同步 API 的延遲，避免巢狀同步 API 重複計時；`sync_nested_count` 顯示觀測到的巢狀呼叫數。等待比例是最外層同步時間除以 B 的量測秒數；多 CPU thread 同時等待時可大於 1（CPU thread-seconds / wall-seconds）。

Tidy CSV 含 `probe_scope`；sync-only 未掛的 launch/記憶體欄位留空，不以 0 假裝「有掛但未命中」。`symbols.csv` 記錄每個函式的 `available` 與 `enabled`；搭配 `summary.csv` 的零呼叫列，可區分符號不存在、未掛載與掛載後未命中。

限制：工具只觀測 CPU 端 CUDA Driver API，不代表 GPU kernel 執行時間、GPU 時間片切換或 MPS 實際排程。launch 延遲是 host API 延遲，不能解讀成 kernel 執行時間。需要 `bpftrace`、cgroup v2 與可免密碼執行 bpftrace 的 sudo；Pod 結束後 cgroup 會消失，因此必須在 Pod 存活期間保存 inode 對應。

## 6. 診斷

```bash
k() { sudo k3s kubectl "$@"; }
k get pods -A -o wide
k get events -A --sort-by=.lastTimestamp
k describe helmchart nvdp -n kube-system
plugin=$(k get pods -n nvidia-device-plugin -o name | grep -v mps-control)
k logs -n nvidia-device-plugin "$plugin" -c nvidia-device-plugin-ctr
mps=$(k get pods -n nvidia-device-plugin -o name | grep mps-control-daemon)
k logs -n nvidia-device-plugin "$mps" -c mps-control-daemon-ctr
sudo tail -50 /run/nvidia/mps/nvidia.com/gpu/log/server.log
sudo journalctl -u k3s -n 100 --no-pager
bash scripts/05-collect.sh
```

兩個 DaemonSet 的 selector 相同，`kubectl logs ds/nvdp-mps-control-daemon` 可能挑到錯的 Pod，所以上面用 Pod 名稱。腳本內用 `common.sh` 的 `ds_pod`。

| 現象 | 原因與處理 |
|---|---|
| `Only 0 GPU slots available` | 剛切換模式，新 plugin 尚未向 kubelet 註冊。`03-mode.sh` 已會等待 `Registered device plugin`；手動切換時等幾秒再試 |
| `Insufficient nvidia.com/gpu` | 其他 GPU Pod 佔用配額，或 plugin 未 Ready |
| `ImagePullBackOff` | 查看事件、網路與 registry |
| MPS daemon Pod 不存在 | 節點缺 `nvidia.com/mps.capable=true` 標籤，用 `03-mode.sh mps` 切換會自動加上 |
| MPS 下 `CUDA out of memory` | 每個 client 上限約 4GB，降低 batch size |
| `sudo: a password is required`（自動化執行） | 腳本用 `sudo true` 檢查權限，需能互動輸入密碼或設定 NOPASSWD |
| eBPF CSV 沒有 Pod 名稱 | 檢查 `cgroups.csv` 是否在 Pod 存活時產生、containerd cgroup scope 是否存在；追蹤結束後確認 `pgrep -a bpftrace` 無殘留 |

## 7. 停止與移除

```bash
sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-smoke --wait=true
bash scripts/03-mode.sh exclusive
sudo systemctl stop k3s       # 暫停；sudo systemctl start k3s 恢復
/usr/local/bin/k3s-uninstall.sh   # 完全移除 K3s 與叢集資料
```

`05-collect.sh` 的結果含主機名稱與 IP，分享前自行檢視；不收集 kubeconfig 或 token。

## 附錄：WSL2

2026-12-10 在 WSL2 Ubuntu 26.04、RTX 4050 Laptop 6GB、Windows 驅動 610.91 上以相同腳本驗證 exclusive 與 time-slicing 4 Pods 通過。差異：

- WSL 使用 Windows 驅動，Linux 內不可安裝 `nvidia-driver-*` 或 `cuda-drivers`；`nvidia-smi` 在 `/usr/lib/wsl/lib`，`common.sh` 已加入 PATH。
- 需在 `/etc/wsl.conf` 設定 `[boot] systemd=true` 後 `wsl --terminate <發行版>` 重開。
- `03-mode.sh` 在 WSL 拒絕 MPS。
- WSL 結果要標示為 WSL，不能當成 bare metal baseline。
