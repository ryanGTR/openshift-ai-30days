# 事故報告：GPU passthrough 實驗導致無法登入（2026-08-31 ~ 09-01）

## 結論（一句話）

**跟 vfio、跟顯卡都無關。** 是為了做 passthrough 而加的一行環境變數
`AQ_DRM_DEVICES` 用了含冒號的 `by-path` 路徑，而 Aquamarine 的裝置清單**就是用冒號分隔**，
路徑被切成三段垃圾 → 找不到任何 GPU → Hyprland 啟動時丟例外 `abort()` →
SDDM 收到 session 秒死，把你彈回登入畫面。**密碼從頭到尾都是對的。**

## 證據鏈

| 時間 | 事件 | 出處 |
|---|---|---|
| 08-31 21:35:38 | `sudo gpu-vfio.sh bind` | `journalctl` sudo log |
| 08-31 21:37 | 寫入 `custom/env.lua`（同時備份 `env.lua.bak-20260831`） | 檔案 mtime |
| 08-31 21:40:47 | Hyprland session 死掉，`hyprsunset` 一起 core dump | boot -6 |
| 08-31 21:41 / 21:44 / 21:49 | 三次重開機、三次登入，**Hyprland 每次都 SIGABRT** | boot -5 / -4 / -3 |
| 09-01 06:24 | 在 greeter 改選 **Plasma** → 也起不來 | boot -2 |
| 09-01 09:23 | 用 `systemd.unit=multi-user.target` 進 TTY 搶救 | boot -1 cmdline |
| 09-01 09:25 | 把 `env.lua` 換回備份、壞的改名 `.broken-20260901` | 檔案 mtime |
| 09-01 09:53 | 正常開機，Hyprland 起來 | boot 0 |

Hyprland crash report（`~/.cache/hyprland/hyprlandCrashReport2186.txt`）末段是決定性的：

```
drm: Explicit device list /dev/dri/by-path/pci-0000:c2:00.0-card
ERR: drm: Failed to canonicalize path /dev/dri/by-path/pci-0000
ERR: drm: Failed to canonicalize path c2
ERR: drm: Failed to canonicalize path 00.0-card
ERR: drm: Found no gpus to use, cannot continue
CRIT: Cannot open backend: no allocator available
```

三行錯誤就是那個路徑被冒號切成三段的證據。堆疊終點是
`CCompositor::initServer()` 丟出未捕捉的例外 → `std::terminate` → `abort`。

## 「可是我是跑完 bind 才壞的」——順序對，因果不對

這個觀察是對的，`bind` 確實是整串事情的起點。但它壞的方式不是「弄壞了顯卡」，而是**它失敗了**：

1. **21:35:38–21:35:41，bind 只跑了 3 秒就結束**，kernel 全程只有一行
   `nvidia 0000:c1:00.0: Enabling HDA controller`，**從頭到尾沒有任何 vfio-pci 綁定訊息**。
   腳本走的是 `modprobe -r` 失敗那條 `exit 1` 的路——因為當下 Hyprland 正開著 `/dev/nvidia0`。
2. **你自己在 `env.lua` 裡寫的註解就是這件事的自白**：
   「Hyprland 會開 /dev/nvidia0，導致 nvidia 模組卸不掉」。那行 env 是**為了讓 bind 下次能成功**才加的。
3. **21:37:57** 才寫入 `env.lua`（`.bak` 的 mtime）。**21:40:47** 你登出——
   注意那一刻 Hyprland **沒有 core dump**，是正常退出（要讓新 env 生效）。
   **21:40:58** 第一次重新登入 → **第一次 Hyprland SIGABRT**，錯誤就是那三行 canonicalize 失敗。

所以真正的順序是：`bind` 失敗 → 你照它的提示加 env 想讓它成功 → **env 那行才是把門鎖上的東西**。

**三個各自獨立、都指向 env 的證據：**

- `bind` 的效果**活不過重開機**（沒動 GRUB／dracut／modprobe.d，已逐項確認），
  但 crash 在 **21:41、21:44、21:49、06:24 四次重開機後照樣發生**。
- 每一份 crash report 的 log tail 都是同一組 canonicalize 錯誤，**沒有一個字提到 vfio 或 nvidia**。
- 你 09:25 把 `env.lua` 換回備份、**什麼都沒對顯卡做**，09:53 就正常開機了——
  而且此刻 NVIDIA 仍然好好綁在 `nvidia` 驅動上，`driver_override` 是 `(null)`。

**要自己驗的話**（一分鐘，不用重開機）：
```bash
AQ_DRM_DEVICES=/dev/dri/by-path/pci-0000:c2:00.0-card Hyprland
```
在 TTY 跑，會噴一模一樣的三行錯誤；換成 `AQ_DRM_DEVICES=/dev/dri/card2` 就過。
全程 NVIDIA 都綁在 nvidia 驅動上，跟 vfio 完全無關。

## 為什麼「tty 也壞掉」

不是 tty 壞了，是**沒有 tty 可切**：

- `/etc/systemd/logind.conf` 的 `NAutoVTs` 是註解掉的預設值，實際只有 `getty@tty1` 這個 unit；
- SDDM 佔住 VT1、session 開在 VT2，而 SDDM 每次 session 秒死就重啟 greeter 並跳回 VT1，
  你按 Ctrl+Alt+F3 過去也會馬上被搶回來。

你最後用 `systemd.unit=multi-user.target` 開機是**正解**——那才是真正拿得到 console 的方法。

## 現在的狀態（已驗）

- `c1:00.0` → `nvidia`，`c2:00.0` → `amdgpu`，**沒有 vfio 模組載入**
- `driver_override` 兩個 function 都是 `(null)`，**沒有殘留**
- `faillock --user ryan` 空的（這次不是 pam_faillock）
- `env.lua` 已還原成備份版，與 `env.lua.bak-20260831` 逐位元組相同；fcitx5 有在跑
- 沒動過 GRUB / dracut / modprobe.d——腳本註解寫的「重開機即復原」這點是真的

## 已經改好的（2026-09-01，Claude 執行）

問題只在「怎麼指定那張卡」。`AQ_DRM_DEVICES` 以 `:` 分隔清單，**不能塞含冒號的路徑，也沒有跳脫語法**；
而 `/dev/dri/cardN` 的編號由驅動載入順序決定（實測近 12 次開機都是 nvidia=card1、amd=card2，
但那是巧合不是保證）。所以要一個**又穩定、又不含冒號**的名字——udev 可以給。

**1. `~/.config/hypr/custom/env.lua`（已改，含保險絲）**

```lua
local amd_card = "/dev/dri/amdgpu-card"
if is_file_exists(amd_card) then
    hl.env("AQ_DRM_DEVICES", amd_card)
end
```

那個 `if` 是重點：**連結不存在就什麼都不設，退回預設行為**。
udev 規則沒裝、裝壞、或哪天檔案不見了，最壞情況都只是「沒釘到卡」，
不會再有把自己鎖在登入畫面外的事。**不要把它拿掉。**
fcitx5 那五行原樣保留（上次改壞時它們是被一起停掉的副作用）。

已驗：`luac -p` 語法過、`hyprctl reload` 回 `ok`；目前連結還不存在，所以保險絲生效中＝行為與現在完全相同。

**2. udev 規則（檔案已備好，`udevadm verify` 過，但要你自己裝——寫 `/etc` 要密碼）**

檔案在 `~/Documents/openshift-ai-30days/scripts/99-amdgpu-card.rules`：

```
SUBSYSTEM=="drm", KERNEL=="card*", KERNELS=="0000:c2:00.0", SYMLINK+="dri/amdgpu-card"
```

裝它（三行，貼上去就好）：

```bash
sudo install -m 644 -o root -g root \
  ~/Documents/openshift-ai-30days/scripts/99-amdgpu-card.rules \
  /etc/udev/rules.d/99-amdgpu-card.rules
sudo udevadm control --reload && sudo udevadm trigger -s drm
ls -l /dev/dri/amdgpu-card     # 要看到 -> ../card2
```

**只有在第三行真的看到連結之後**，`env.lua` 的釘卡才會生效（下次登入起）。
順序是刻意這樣設計的：先確認連結在，才可能被釘。

**3. 救援 console 已開（`sudo systemctl enable --now getty@tty3`，已 active）**

原本這台**只有 `getty@tty1`**，而 SDDM 佔 VT1、session 一死就搶回去，
所以 Ctrl+Alt+F 切不出去——這才是「tty 也壞掉」的真相。
現在 **Ctrl+Alt+F3 有一個真的 console**，下次再玩壞至少不用重開機進 rescue。
（不要了就 `sudo systemctl disable --now getty@tty3`。）

**4. `scripts/gpu-status.sh`（唯讀檢查，不需 sudo）**

回答一個問題：**現在跑 `bind` 會不會成功？** 印出四段——顯卡驅動與 `driver_override` 殘留／
vfio 是否載入／釘卡設定（規則、連結指向對不對、`env.lua` 保險絲在不在、`AQ_DRM_DEVICES`
是不是又被填成 by-path）／**誰抓著 NVIDIA**，最後給判定。
`install-amdgpu-card-rule.sh status` 直接委派給它，兩邊不會各說各話。

**4. 重做 passthrough 的順序**

1. 裝好 udev 規則，確認 `/dev/dri/amdgpu-card` 在
2. **登出再登入**（env 只在 Hyprland 啟動時讀）
3. 確認 Hyprland 沒開 NVIDIA：`ls -l /proc/$(pgrep -x Hyprland)/fd | grep dri`
   —— 應該只剩 card2／renderD129，看不到 card1
4. 再跑 `sudo ./scripts/gpu-vfio.sh bind`
5. 玩完 `unbind`（或直接重開機，這腳本不動 GRUB/dracut）

## 三個可以寫進 Day 13 的教訓

1. **改「開機唯一路徑」上的設定前，先確認有第二條路能進系統。**
   `NAutoVTs` 沒開、SDDM 又會搶 VT，等於只有一條路；把 `systemd.unit=multi-user.target`
   這招先寫在紙上，比事後慌著查有用。
2. **有備份 ≠ 回得去。** `env.lua.bak-20260831` 21:37 就存了，但要**進得了系統**才用得到——
   中間卡了 12 小時。
3. **「登入彈回去」不等於密碼錯。** 分辨法：看 journal 有沒有
   `Authentication for user "ryan" successful`。有，就是 compositor 死了，不是認證失敗。
   （對照 8/17 那次是 `pam_faillock`，症狀像但層次完全不同。）
