#!/usr/bin/env bash
# GPU passthrough 現況檢查（唯讀，不需 sudo，什麼都不會動）
#
#   ./gpu-status.sh
#
# 回答一個問題：**現在跑 gpu-vfio.sh bind 會不會成功？**
# 昨晚失敗就是因為 Hyprland 抓著 NVIDIA 那張卡，而那件事在跑之前是看得出來的。
set -uo pipefail

AMD_PCI=0000:c2:00.0
NV_PCI=0000:c1:00.0
NV_AUD=0000:c1:00.1
LINK=/dev/dri/amdgpu-card
RULE=/etc/udev/rules.d/99-amdgpu-card.rules
ENV_LUA="$HOME/.config/hypr/custom/env.lua"

g() { printf '\033[32m%s\033[0m' "$*"; }
y() { printf '\033[33m%s\033[0m' "$*"; }
r() { printf '\033[31m%s\033[0m' "$*"; }
hdr() { printf '\n\033[1m%s\033[0m\n' "$*"; }
# CJK 對齊：wc -L 會算顯示寬度（中文一字算 2），bash 的 %-Ns 只算位元組
row() {
  local label=$1 target=34 w pad
  w=$(printf '%s' "$label" | wc -L)
  pad=$(( target - w )); [ "$pad" -lt 1 ] && pad=1
  printf '  %s%*s' "$label" "$pad" ""
}

drv() { basename "$(readlink -f "/sys/bus/pci/devices/$1/driver" 2>/dev/null)" 2>/dev/null || echo "(none)"; }
card_of() {  # PCI -> cardN
  local c; c=$(ls -d "/sys/bus/pci/devices/$1"/drm/card* 2>/dev/null | head -1)
  [ -n "$c" ] && basename "$c" || echo "-"
}

blockers=0

hdr "顯卡驅動"
for pci in "$NV_PCI" "$NV_AUD" "$AMD_PCI"; do
  [ -d "/sys/bus/pci/devices/$pci" ] || { row "$pci"; r "找不到這個裝置"; echo; continue; }
  d=$(drv "$pci"); o=$(cat "/sys/bus/pci/devices/$pci/driver_override" 2>/dev/null)
  row "$pci  ($(card_of "$pci"))"
  case "$d" in
    vfio-pci) y "driver=$d";;
    "(none)") y "driver=$d";;
    *)        g "driver=$d";;
  esac
  [ -n "$o" ] && [ "$o" != "(null)" ] && printf '  %s' "$(y "override=$o（殘留）")"
  echo
done

hdr "vfio 狀態"
row "vfio 模組"
if lsmod | grep -q '^vfio'; then y "已載入：$(lsmod | grep -c '^vfio') 個"; else g "未載入（乾淨）"; fi; echo

hdr "釘卡設定（把 compositor 綁在 AMD）"
row "udev 規則 $(basename "$RULE")"
[ -f "$RULE" ] && g "已安裝" || { y "未安裝"; }
echo
row "$LINK"
if [ -e "$LINK" ]; then
  t=$(readlink -f "$LINK"); p=$(basename "$(readlink -f "/sys/class/drm/$(basename "$t")/device" 2>/dev/null)")
  if [ "$p" = "$AMD_PCI" ]; then g "-> $t（AMD，正確）"; else r "-> $t（PCI $p，不是 AMD！）"; fi
else
  y "不存在 → env.lua 保險絲生效＝不釘卡"
fi
echo
row "env.lua 保險絲"
if grep -q 'is_file_exists(amd_card)' "$ENV_LUA" 2>/dev/null; then
  g "在"
elif grep -q 'AQ_DRM_DEVICES' "$ENV_LUA" 2>/dev/null; then
  r "不見了，但有設 AQ_DRM_DEVICES＝沒有安全網"
else
  y "沒設 AQ_DRM_DEVICES"
fi
echo
row "AQ_DRM_DEVICES"
# 只看真正會執行的行，跳過註解（註解裡就寫著 by-path 這個反例）
v=$(grep -v '^[[:space:]]*--' "$ENV_LUA" 2>/dev/null | grep 'AQ_DRM_DEVICES' | head -1 | sed 's/^[[:space:]]*//')
if [ -z "$v" ]; then
  y "（未設定）"
elif echo "$v" | grep -q 'by-path'; then
  r "$v"; printf '\n  %s' "$(r '🔴 含冒號會被切碎，這樣會鎖死登入——立刻改掉')"
elif echo "$v" | grep -q 'amd_card'; then
  g "$v"; printf '  %s' "（amd_card = $LINK）"
else
  g "$v"
fi
echo

hdr "誰抓著 NVIDIA"
hypr=$(pgrep -x Hyprland | head -1)
if [ -n "$hypr" ]; then
  fds=$(ls -l "/proc/$hypr/fd" 2>/dev/null | grep -o '/dev/dri/[a-zA-Z0-9]*' | sort -u | tr '\n' ' ')
  nvcard=$(card_of "$NV_PCI")
  row "Hyprland 開著的 DRM"
  if echo "$fds" | grep -qw "/dev/dri/$nvcard"; then r "$fds ← 含 $nvcard（NVIDIA）"; blockers=$((blockers+1))
  else g "$fds"; fi
  echo
else
  row "Hyprland"; y "沒在跑"; echo
fi
row "開著 /dev/nvidia* 的行程"
procs=$(for p in /proc/[0-9]*; do
          if ls -l "$p/fd" 2>/dev/null | grep -q '/dev/nvidia'; then
            printf '%s(%s) ' "$(cat "$p/comm" 2>/dev/null)" "${p#/proc/}"
          fi
        done)
if [ -n "$procs" ]; then r "$procs"; blockers=$((blockers+1)); else g "沒有"; fi
echo

hdr "判定"
if [ "$blockers" -eq 0 ]; then
  printf '  %s\n' "$(g "✅ 沒東西抓著 NVIDIA，現在跑 gpu-vfio.sh bind 應該會過。")"
else
  printf '  %s\n' "$(y "⚠️  有東西抓著 NVIDIA，現在跑 bind 會失敗（nvidia 模組卸不掉）。")"
  if [ ! -e "$LINK" ]; then
    printf '  %s\n' "  → 先跑 ./install-amdgpu-card-rule.sh，然後登出再登入。"
  else
    printf '  %s\n' "  → 連結已在。若還沒登出過，AQ_DRM_DEVICES 尚未生效——登出再登入。"
    printf '  %s\n' "  → 若已登出過還是這樣，關掉上面列出的那些行程（ollama／CUDA／prime-run）。"
  fi
fi
echo
echo "  救援：Ctrl+Alt+F3（getty@tty3）／開機加 systemd.unit=multi-user.target"
echo "  事故報告：~/Documents/openshift-ai-30days/GPU-PASSTHROUGH-POSTMORTEM-20260901.md"
