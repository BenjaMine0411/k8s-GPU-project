# Final Project：Kubernetes 上的 GPU 共享比較

英文題目：GPU Sharing in Kubernetes: Time-Slicing vs MPS, Observed with eBPF

課程：虛擬化技術與應用（11510CS541200）

組員：5 人（A、B、C、D、E）

硬體：1 台原生 Ubuntu 24.04 主機，RTX 5070 Ti 16GB VRAM，驅動 570（CUDA 12.8），K3s 環境已建好，見 4.1

## 1. 評分方式（取自 eeclass 公告的表單說明）

1. 難度 50%：要有實作和實驗。
2. 完成度 30%。
3. 報告清楚程度與時間控制 20%：每組 10 分鐘。

報告排在 12/8、12/15、12/22 這三週，本組確定 12/22 報告。

## 2. 要做什麼

一張 GPU 常常用不滿，Kubernetes 預設卻一次分配整張卡。本專題在 K8s 上設定兩種讓多個 container 共用一張 GPU 的機制，比較它們的效能和隔離性，再自己寫一個 eBPF 小工具，觀察每個 container 實際怎麼使用 GPU，用來解釋實驗結果。

### 2.1 比較的 GPU 共享機制

| 機制 | 原理 |
|---|---|
| Time-slicing | 多個 container 輪流使用 GPU |
| MPS | 多個 process 共用同一個 GPU context，kernel 可以同時執行 |
| HAMi（能跑才加） | 攔截 CUDA API，限制每個 container 能用的記憶體和算力 |

HAMi 對 5070 Ti 這種新架構的支援還不確定，限一天試裝，不行就只比前兩種，並在報告說明原因。

device plugin 的 MPS 會依 replicas 自動限制每個 Pod：記憶體約為總量 ÷ replicas，SM 為 100% ÷ replicas。replicas = 4 時每個 Pod 最多約 4GB、25% SM，只跑 1 個 Pod 也一樣（A 實測確認）。所以「MPS 對 time-slicing」實際上是「有上限的 MPS」對「沒有上限的 time-slicing」，實驗與報告都要把這點納入，見 2.2。

背景需補充：為什麼不用 MIG（5070 Ti 不支援）與 vGPU，對應課程的 GPU virtualization 單元。

### 2.2 實驗

1. Baseline：同一個 workload 分別在 bare metal、Docker 和 K8s 上跑，看容器化有沒有 overhead。
2. 擴展性：同一張 GPU 同時跑 1、2、4 個 workload，比較兩種機制的 throughput 和 latency。
   - **補：小 batch 的 workload**。ResNet-18 batch 32 單獨跑就把 GPU 用滿，time-slicing 跑 4 個時合計 throughput 只有單一 Pod 的 95%，無法證明「GPU 用不滿、共用有好處」這個動機。要加 batch size 1、8 的 inference（接近線上服務），看共用後合計 throughput 能否上升。（已完成：batch 1 時 MPS 合計最多 +57%，time-slicing 不變，見 `docx/B_exp.md` 3.2）
   - **補：MPS 對照組**。除了 replicas = 4，再跑 replicas = Pod 數（2 個 Pod 用 replicas = 2，上限 50% SM），區分「MPS 機制本身」和「上限設定」造成的效能差異。（已完成：模式 `mps-r2`，同樣 2 個 Pod 合計比 replicas 4 高約 40%，見 `docx/B_exp.md` 3.3）
3. 隔離性：其中一個 container 故意吃滿 GPU，看其他 container 受多少影響。
   - 算力版：Pod 1 跑 `hog`（不停做矩陣乘法），其餘跑 inference。
   - **補：記憶體版**。hog 佔住大量記憶體（`HOG_MEM_MIB`），time-slicing 下其他 Pod 預期會 OOM，MPS 下不會。

Workload 使用 ResNet-18 的 inference 與 training（fp32，資料預先放在 GPU 上，只量 GPU 運算），以免超過 16GB VRAM；MPS 下每個 Pod 的記憶體還要低於上限（replicas 4 約 4GB、replicas 2 約 8GB）。

**補：統計**。正式數據每種情況跑 3 次，報告平均值與標準差。目前的試跑每格只跑一次、10 秒，只能看趨勢。

### 2.3 自己實作的部分：eBPF GPU 觀測工具

1. 用 bcc（Python）或 bpftrace 寫 uprobe，掛在 `libcuda.so` 的 `cuLaunchKernel`、`cuMemAlloc` 等函式上。
2. 依 container（cgroup）統計 kernel launch 次數、GPU 記憶體配置量和呼叫延遲。
3. 在 2.2 的實驗中一起執行，用數據說明兩種機制的差異來源，例如 time-slicing 下等待 GPU 的時間變化。
4. 附帶量測這個工具本身的 overhead。

**補：要量同步等待時間，不能只量 `cuLaunchKernel`**。kernel launch 是非同步的，`cuLaunchKernel` 把工作排進佇列就回傳，GPU 被其他 Pod 佔用時它的延遲幾乎不變。真正變長的是等 GPU 做完的同步呼叫，所以要加掛：

| 函式 | 用途 |
|---|---|
| `cuCtxSynchronize`、`cuStreamSynchronize`、`cuEventSynchronize` | 等待 GPU 的時間；PyTorch 的 `torch.cuda.synchronize()` 會呼叫這類函式 |
| `cuLaunchKernel`、`cuLaunchKernel_ptsz`、`cuLaunchKernelEx` | kernel launch 次數；不同函式庫走不同變體，要一起掛 |
| `cuMemAlloc_v2`、`cuMemFree_v2` | 記憶體配置量 |

A 已驗證可行性：主機上的 `libcuda.so` 與容器內是同一個檔案，uprobe 能依 cgroup 區分 Pod，範例在根目錄 README 第 5 節。

報告要說明限制：eBPF 只看得到 CPU 端的 CUDA API 呼叫，看不到 GPU 內部的時間片切換與 kernel 實際執行時間。

## 3. 對應的課程主題

| 本專題的部分 | 對應課程主題 |
|---|---|
| Time-slicing、MPS、HAMi | GPU virtualization（Virtual Machine 單元） |
| 容器化 workload、bare metal 與 container 比較 | Container（10/20） |
| 在 K8s 上部署與分配 GPU | Orchestration / Kubernetes（10/27、11/3），延續 HW2 Podman & Kubernetes |
| 多個使用者共用 GPU 以提高使用率 | Cloud Computing、Modern Data Center、PaaS |
| eBPF 觀測工具 | eBPF（11/10、11/24、12/1） |

## 4. 分工

每個人負責一個獨立的工作包，只透過「交付物」銜接，不需要等別人做完才能開始。

| 成員 | 工作包 | 交付物 | 需要 GPU 主機嗎 |
|---|---|---|---|
| A | 環境：K8s、NVIDIA device plugin，以及 time-slicing、MPS 的設定 | 安裝步驟文件與設定檔，讓其他人照著做就能重建環境 | 需要 |
| B | Workload 與量測腳本：把 workload 容器化，寫輸出 throughput、latency 的腳本 | workload 映像檔與量測腳本，結果輸出成 CSV | 開發時不用，最後在主機上測 |
| C | 實驗：照 A 的環境、用 B 的腳本執行 2.2 的實驗，並試裝 HAMi | 實驗原始數據（CSV） | 需要 |
| D | eBPF 工具（2.3） | 工具程式碼與 overhead 數據 | 開發時用任一 Linux 環境，掛 `libcuda.so` 時才需要 |
| E | 分析與報告：畫圖腳本、背景知識整理、投影片主軸 | 圖表與投影片 | 不用，先用假資料把畫圖腳本做好 |

銜接方式：

1. B 和 E 第一週先約定 CSV 欄位，例如 `mechanism, n_workloads, workload, throughput, p50_ms, p99_ms`。之後 B、C 輸出這個格式，E 直接讀。
2. A 的安裝文件寫完後，任何一台 GPU 主機都能照著重建環境，C 和 D 就不必依賴 A 本人。

### 4.1 依 GPU 主機數量調整

目前確定只有 1 台主機，照下表「1 台」的做法排時段。上面的分工在不同數量下都能用，只差在實驗怎麼跑：

| 主機數量 | 做法 |
|---|---|
| 1 台 | 其他人用 SSH 遠端連入。跑實驗時同一時間只讓一個人跑，以免數據互相干擾，所以要排時段 |
| 2 台以上 | 每台照 A 的文件裝好環境。C 可以把實驗拆開，例如一台跑 time-slicing、一台跑 MPS；D 在另一台開發 eBPF，不和實驗搶機器。不同型號的 GPU 也可以當成額外的比較維度 |

## 5. 進度與待補項目（2026-12-11 更新）

### 5.1 已完成

| 成員 | 狀態 | 交付物 |
|---|---|---|
| A | 完成 | 根目錄 `README.md`（安裝文件）、`scripts/01`～`07`、`configs/`、`manifests/`；exclusive、time-slicing、`mps`、`mps-r2` 實測通過，見 `docx/A_exp.md` |
| B | 完成 | `workload/`（映像 `gpu-bench:0.1` 與 `bench.py`）、`scripts/08`～`11`；含小 batch 與 MPS 對照組的全部實驗試跑一輪（90 列），見 `docx/B_exp.md` 與 `results/pilot-20261211.csv` |
| C | 未開始 | — |
| D | 工具與離線驗證完成；GPU 實測未量測 | eBPF 追蹤、解析與 overhead 腳本；GPU 實測待補，見 `docx/D_exp.md` |
| E | 投影片架構已建好（`slides/`，Slidev） | 圖表與結果頁待補 |

### 5.2 試跑已得到的發現

1. 容器化幾乎沒有 overhead：bare metal、Docker、K8s 差距不到 1%。
2. GPU 用不滿時只有 MPS 能提高合計 throughput：batch 1 inference，`mps-r2` 2 個 Pod 合計比單一 Pod 多 57%；time-slicing 不論 batch 大小合計都不變，只是平分。
3. GPU 已用滿時（batch 32）共用沒有好處，MPS 因上限反而較低。
4. MPS 的效能主要受上限影響：同樣 2 個 Pod，replicas 2（50% SM）比 replicas 4（25% SM）合計高約 40%；replicas 4 只跑 1 個 Pod 時只有 exclusive 的 36%～53%。
5. 隔離性：MPS 下 hog 被鎖在自己的 SM 上限內，鄰居不受影響；time-slicing 下鄰居下降約 8%。記憶體上限依 replicas 為約 4GB 或 8GB，time-slicing 無上限。

### 5.3 待補項目

| 優先 | 項目 | 負責 | 說明 |
|---|---|---|---|
| 1 | ~~小 batch workload~~ | B | 已完成（12/11），見 2.2 |
| 2 | ~~MPS 對照組~~ | A、B | 已完成（12/11），模式 `mps-r2`，見 2.2 |
| 3 | eBPF 改量同步等待時間（工具完成；GPU 實測未量測） | D | 追蹤、解析及 overhead 工具已交付；實測待補，見 `docx/D_exp.md` |
| 4 | 正式數據 | C | `REPEATS=3 bash scripts/11-run-matrix.sh`，約 2.5 小時；排除 `late_start=1` 的列 |
| 5 | 記憶體版隔離性實驗 | C | 用 `HOG_MEM_MIB` 示範 time-slicing 下的 OOM |
| 6 | HAMi 試裝 | C | 限一天，不行就在報告說明 |
| 7 | 圖表與背景頁 | E | 先用試跑 CSV 寫畫圖腳本；補 MIG、vGPU 背景頁 |

## 6. 時程

原本的時程（以 12/8 為準）已過，以下依 12/22 報告重排：

| 日期 | 目標 |
|---|---|
| 12/11 – 12/13 | ~~B 加小 batch workload，A、B 加 MPS 對照組並試跑~~（12/11 完成）；D 加掛同步函式；C 試裝 HAMi（限一天）；E 用試跑 CSV 寫畫圖腳本 |
| 12/14 – 12/16 | C 跑正式數據與記憶體版隔離性實驗，D 的工具一起收集數據 |
| 12/17 – 12/19 | E 畫圖，結果填入投影片，補背景頁 |
| 12/20 – 12/21 | 彩排，控制在 10 分鐘內 |
| 12/22 | 報告 |

## 7. 參考資料

1. NVIDIA k8s-device-plugin（GPU time-slicing）：https://github.com/NVIDIA/k8s-device-plugin
2. NVIDIA Multi-Process Service：https://docs.nvidia.com/deploy/mps/
3. HAMi：https://github.com/Project-HAMi/HAMi
4. bcc（BPF Compiler Collection）：https://github.com/iovisor/bcc
5. bpftrace：https://github.com/bpftrace/bpftrace
