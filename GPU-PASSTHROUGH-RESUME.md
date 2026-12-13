---
title: CRC GPU passthrough — 斷點續作說明
type: runbook
created: 2026-08-31
updated: 2026-08-31
tags: [crc, gpu, vfio, day13, ironman]
---

# 從這裡接：把 5070 掛進 CRC（補 Day 13 的洞）

> **回到終端機第一件事**：`claude --continue`（接回 2026-08-31 那個 session 的上下文）。
> 這份檔是給「session 沒接回來」時用的——照著走一樣做得完。

## 為什麼要做

Day 13（9/13 發）現在只寫到 **在宿主用 `nvidia-smi --query-compute-apps` 驗過**，
GPU 帶進 OpenShift 那半篇是 ⚠️ 沒做過。做成的話那一格從「沒驗過」升到實測，
而且中文圈幾乎沒人寫過在筆電 CRC 上真的把 GPU 掛進 OpenShift。

參考：<https://developers.redhat.com/articles/2025/11/27/how-enable-nvidia-gpu-acceleration-openshift-local>
（作者自述 testing only、用桌機 4060 Ti，**沒測過筆電雙顯**）

## 本機條件（2026-08-31 實查，比文章那台好）

| 項目 | 值 |
|---|---|
| IOMMU | 已啟用，32 個 group |
| dGPU | `0000:c1:00.0` GB206M RTX 5070 Max-Q `10de:2d58` |
| 同卡音效 | `0000:c1:00.1` `10de:22eb` |
| IOMMU group | **18，只有這兩個裝置**（passthrough 最理想） |
| 顯示由誰推 | AMD 860M `0000:c2:00.0` → NVIDIA 放得掉 |
| CRC | 4.22.7 / 13 vCPU / 40960 MB / 120 GB，libvirt domain 名 `crc` |

## 8/31 卡在哪、已經修了什麼

`sudo gpu-vfio.sh bind` 失敗：`nvidia_drm` refcount=4 卸不掉。
追出來的原因**不是 ollama 也不是 CUDA**：

```
/proc/1267/fd/45 -> /dev/nvidia0     ← pid 1267 = Hyprland
```

**compositor 自己開著 NVIDIA。** 已在 `~/.config/hypr/custom/env.lua` 加上
（備份 `env.lua.bak-20260831`）：

```lua
hl.env("AQ_DRM_DEVICES", "/dev/dri/by-path/pci-0000:c2:00.0-card")
```

把 Hyprland 釘在 AMD。**需登出再登入才生效**（Hyprland 0.55 走 aquamarine，
變數名是 `AQ_DRM_DEVICES` 不是舊的 `WLR_DRM_DEVICES`）。

## 登入後照這個順序

### 1. 確認顯卡真的放掉了
```bash
sudo ~/Documents/openshift-ai-30days/scripts/gpu-vfio.sh status
```
✅ 該看到：`nvidia_drm` 那幾行消失，或 refcount 掉到 0。
❌ 若 refcount 還是 >0：`ls -l /proc/*/fd/* 2>/dev/null | grep /dev/nvidia` 看誰還開著。
　　備案＝重開機時在 systemd-boot 選單按 `e`，行尾加
　　`modprobe.blacklist=nvidia_drm,nvidia_modeset,nvidia_uvm,nvidia`（一次性，下次開機自動恢復）。

### 2. 交給 vfio-pci
```bash
sudo ~/Documents/openshift-ai-30days/scripts/gpu-vfio.sh bind
```
✅ 兩個 function（`c1:00.0` 與 `c1:00.1`）都要顯示 `driver=vfio-pci`。

### 3. 起 CRC
```bash
crc start && eval $(crc oc-env)
```
（只做 GPU 測試不必起 minio／harbor；要接回 MLOps lab 才需要，順序是
　`podman start minio` → `podman pod start pod_harbor` → `crc start`。）

### 4. 把顯卡掛進 VM
```bash
cat > /tmp/gpu-hostdev.xml <<'XML'
<hostdev mode='subsystem' type='pci' managed='yes'>
  <source><address domain='0x0000' bus='0xc1' slot='0x00' function='0x0'/></source>
</hostdev>
XML
virsh -c qemu:///system attach-device crc /tmp/gpu-hostdev.xml --live
```
（`ryan` 已在 `libvirt` 群組，不需 sudo。音效功能通常不必一起掛；
　若 libvirt 抱怨 group 未整組指派，再補一個 function `0x1` 的 hostdev。）

✅ 驗證叢集看得到：
```bash
oc debug node/crc -- chroot /host lspci -nnk | grep -i nvidia
```

### 5. 裝三個 operator（照文章）
Node Feature Discovery → 建 `NodeFeatureDiscovery` 實例
Kernel Module Management
NVIDIA GPU Operator → 建 `ClusterPolicy`（要等好幾分鐘）

```bash
oc get pods -n nvidia-gpu-operator -w
oc describe node crc | grep -i nvidia
```

### 6. 真的算在卡上才算數
```bash
oc apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: cuda-test}
spec:
  restartPolicy: OnFailure
  containers:
  - name: cuda-test
    image: nvidia/cuda:12.2.0-base-ubuntu22.04
    command: ["nvidia-smi"]
    resources: {limits: {nvidia.com/gpu: 1}}
YAML
oc logs -f cuda-test
```

⭐ **驗收判準沿用站 1 那條**：`pod 要到卡 ≠ 模型算在卡上`。
`nvidia-smi` 印得出卡只證明裝置進得去；要證明有在算，得看
`nvidia-smi --query-compute-apps=pid,used_memory --format=csv` 有東西。

## 最可能失敗的一點

**5070 是 Blackwell（GB206）**，NVIDIA GPU Operator 的 driver container 版本夠不夠新
是整條路最可能卡住的地方。若 driver pod CrashLoop，先看
`oc logs -n nvidia-gpu-operator -l app=nvidia-driver-daemonset`，
再對 ClusterPolicy 的 `driver.version` 換版；**換不動就誠實記下來**——
「Blackwell 在 GPU Operator x.y 上跑不起來」本身就是一條值得寫的實測。

## 回滾

| 想回到 | 做什麼 |
|---|---|
| 顯卡還給 host | `sudo gpu-vfio.sh unbind`，或直接重開機（腳本不動開機設定） |
| Hyprland 恢復吃兩張卡 | 刪掉 `custom/env.lua` 最後那行（或還原 `.bak-20260831`），重登入 |
| CRC 回到沒 GPU | `virsh -c qemu:///system detach-device crc /tmp/gpu-hostdev.xml --live` |

## 做完要回頭改的地方

- `~/Documents/ironman-drafts/_posts/2026-09-13-hardware-profiles-and-gpu.md`
  ——把「只在宿主驗過」那段改成實測，並標明是 CRC＋passthrough 不是原生支援
- 改完跑 `cd ~/Documents/ryanGTR.github.io && python3 scripts/make-ithome.py`
- 看板票 **t50**

---

## 2026-09-01 追加：AQ_DRM_DEVICES 只解了一半

登出再登入後 `gpu-status.sh` 仍顯示 Hyprland 抓著 NVIDIA。實查結果：

```
Hyprland (16415): /dev/dri/renderD128 /dev/nvidia0 /dev/nvidiactl
```

注意 **card1 已經沒被開了** —— `AQ_DRM_DEVICES` 有生效，scanout 確實只綁 AMD（card2）。
剩下的 fd 走的是另一條路。

### 根因（實測，非推測）

寫了 `/tmp/eglprobe.c`，只呼叫 `eglQueryDevicesEXT()` 什麼都不畫：

| 環境 | EGL 裝置數 | 開了哪些 |
|---|---|---|
| 預設 | 4 | `/dev/nvidiactl`、`/dev/nvidia0` ×3 |
| `__EGL_VENDOR_LIBRARY_FILENAMES=…/50_mesa.json` | 3 | 無 |

**libglvnd 的 EGL vendor loader 在「列舉裝置」階段就會載入 `10_nvidia.json`**，
開走 `/dev/nvidiactl` + `/dev/nvidia0`。這跟 DRM 後端選哪張卡完全無關，
所以 compositor 明明畫在 AMD 上，`nvidia` 模組照樣卸不掉（refcount 7）。

fd 的形狀（nvidiactl / nvidia0 ×3 / nvidiactl）與 probe 完全一致。

### 對策（已套用）

`~/.config/hypr/custom/env.lua` 追加（備份 `env.lua.bak-20260901-egl`）：

```lua
hl.env("__EGL_VENDOR_LIBRARY_FILENAMES", "/usr/share/glvnd/egl_vendor.d/50_mesa.json")
hl.env("VK_DRIVER_FILES", "/usr/share/vulkan/icd.d/radeon_icd.json")
```

一樣包 `is_file_exists` 保險絲。這組變數的失敗模式是良性的（最壞＝只用 Mesa，
本來就是現況），不像 `AQ_DRM_DEVICES` 填錯會把人鎖在登入畫面外。

副作用：變數會被子行程繼承 → `prime-run` 的 EGL/Vulkan offload 會失效。
已放覆寫版 `~/.local/bin/prime-run`（PATH 優先於 `/usr/bin`），進去先 `unset` 再跑。

### ⚠️ 還沒驗證的一項

`/dev/dri/renderD128`（NVIDIA 的 render node）**不是** EGL vendor loader 開的
——mesa-only 的 probe 沒開它。來源未定（推測是 aquamarine 或 libdrm 的裝置列舉）。
若登出登入後 `nvidia_drm` refcount 仍 >0 且只剩這個 fd，那第二層對策不夠。

### 保證能過的退路（不必再猜）

開機在 systemd-boot 選單按 `e`，行尾加（一次性，下次開機自動恢復）：

```
modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm,nvidia_wmi_ec_backlight
```

nvidia 根本不載入 → 沒人搶得走 → `gpu-vfio.sh bind` 必成。
要做 CRC passthrough 的那幾天就這樣開機，做完正常重開就回來。

### 開機選單：兩個常設 entry

不想每次開機按 `e` 手打參數，改用 `scripts/install-boot-entries.sh`：

```bash
sudo ~/Documents/openshift-ai-30days/scripts/install-boot-entries.sh
```

| entry | 加了什麼 | 什麼時候用 |
|---|---|---|
| `arch-vfio.conf` — Arch Linux (NVIDIA → vfio) | `modprobe.blacklist=nvidia,…`（並拿掉沒意義的 `nvidia_drm.modeset=1`） | 要做 CRC GPU passthrough 的那幾天 |
| `arch-text.conf` — Arch Linux (text mode) | `systemd.unit=multi-user.target` | compositor 設定改壞、被鎖在登入畫面外 |

兩個都是**從現行 entry 衍生**（讀 `loader.conf` 的 default，退而求其次 `arch.conf`），
參數不用手抄，換 kernel／改 root 參數後重跑腳本就跟著更新。
**不動 `arch.conf`、不動 `loader.conf` 的 default、不動 initramfs**——
平常開機行為完全不變，只是選單多兩個選項。`uninstall` 就是刪掉那兩個檔。
