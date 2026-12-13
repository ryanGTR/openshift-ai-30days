#!/usr/bin/env bash
# NVIDIA dGPU ←→ vfio-pci 切換（Framework Laptop 16 / RTX 5070 Mobile）
#
#   sudo ./gpu-vfio.sh status    看現在綁在哪個 driver
#   sudo ./gpu-vfio.sh bind      交給 vfio-pci（準備 passthrough 給 CRC）
#   sudo ./gpu-vfio.sh unbind    還給 nvidia 驅動
#
# 🔴 不動 GRUB、不動 dracut：任何時候重開機都會回到原本狀態。
# 畫面是 AMD 860M 在推，所以放掉 NVIDIA 不會黑畫面；但 prime-run 會失效。
set -euo pipefail

GPU=0000:c1:00.0     # GB206M [RTX 5070 Max-Q]  10de:2d58
AUD=0000:c1:00.1     # 同卡的音效功能，同一個 IOMMU group，必須一起搬
NV_MODS=(nvidia_wmi_ec_backlight nvidia_drm nvidia_modeset nvidia_uvm nvidia)

drv() { basename "$(readlink -f /sys/bus/pci/devices/$1/driver 2>/dev/null)" 2>/dev/null || echo "(none)"; }

status() {
  for d in "$GPU" "$AUD"; do printf '%s  driver=%s\n' "$d" "$(drv "$d")"; done
  echo "IOMMU group: $(basename "$(readlink -f /sys/bus/pci/devices/$GPU/iommu_group)")"
  echo -n "載入中的 nvidia 模組："; lsmod | grep -c '^nvidia' || true
  lsmod | grep '^nvidia' || echo "  （沒有）"
}

rebind() {  # $1=pci  $2=driver
  local pci=$1 want=$2 cur; cur=$(drv "$pci")
  [ "$cur" = "$want" ] && { echo "－ $pci 已經是 $want"; return; }
  [ "$cur" != "(none)" ] && echo "$pci" > "/sys/bus/pci/devices/$pci/driver/unbind"
  echo "$want" > "/sys/bus/pci/devices/$pci/driver_override"
  echo "$pci" > /sys/bus/pci/drivers_probe
  echo "✅ $pci → $(drv "$pci")"
}

case "${1:-status}" in
  status) status ;;
  bind)
    echo "▶ 卸載 nvidia 模組⋯⋯"
    for m in "${NV_MODS[@]}"; do modprobe -r "$m" 2>/dev/null || true; done
    if lsmod | grep -q '^nvidia '; then
      echo "❌ nvidia 模組卸不掉，有程式正在用 GPU。"
      echo "   先關掉 ollama／CUDA／prime-run 的東西再試："
      echo "     systemctl --user stop ollama 2>/dev/null; fuser -v /dev/nvidia*"
      echo "   真的卸不掉就只能重開機（開機時先別跑 GPU 程式）。"
      exit 1
    fi
    modprobe vfio-pci
    rebind "$GPU" vfio-pci
    rebind "$AUD" vfio-pci
    echo; status ;;
  unbind)
    for d in "$GPU" "$AUD"; do
      echo "" > "/sys/bus/pci/devices/$d/driver_override" 2>/dev/null || true
      [ "$(drv "$d")" != "(none)" ] && echo "$d" > "/sys/bus/pci/devices/$d/driver/unbind" || true
      echo "$d" > /sys/bus/pci/drivers_probe
    done
    modprobe nvidia_drm 2>/dev/null || true
    echo; status ;;
  *) echo "用法: $0 {status|bind|unbind}"; exit 1 ;;
esac
