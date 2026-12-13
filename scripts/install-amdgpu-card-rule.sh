#!/usr/bin/env bash
# 安裝 /dev/dri/amdgpu-card 這個「無冒號、依 PCI 位址綁定」的穩定連結。
#
#   ./install-amdgpu-card-rule.sh            安裝並驗證
#   ./install-amdgpu-card-rule.sh status     只看現況，不動任何東西
#   ./install-amdgpu-card-rule.sh uninstall  移除
#
# 為什麼需要它：AQ_DRM_DEVICES（Hyprland/Aquamarine）與 WLR_DRM_DEVICES（wlroots）
# 的裝置清單以「冒號」分隔且無跳脫語法，所以 by-path 那種含冒號的路徑會被切碎，
# compositor 找不到 GPU 直接 abort（2026-08-31 就是這樣被鎖在登入畫面外）。
# 而 /dev/dri/cardN 的編號由驅動載入順序決定，不保證每次開機一樣。
# 詳見 ../GPU-PASSTHROUGH-POSTMORTEM-20260901.md
#
# 🔴 需要 sudo 密碼（寫 /etc）。除此之外不動 GRUB、不動 dracut、不動 initramfs。
set -euo pipefail

AMD_PCI=0000:c2:00.0
LINK=/dev/dri/amdgpu-card
DEST=/etc/udev/rules.d/99-amdgpu-card.rules
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/99-amdgpu-card.rules"
ENV_LUA="$HOME/.config/hypr/custom/env.lua"

ok()   { printf '\033[32m✅ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m⚠️  %s\033[0m\n' "$*"; }
die()  { printf '\033[31m❌ %s\033[0m\n' "$*" >&2; exit 1; }

# 現況檢查統一交給 gpu-status.sh，避免兩份各說各話
status() {
  local sh="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gpu-status.sh"
  if [ -x "$sh" ]; then
    "$sh"
  else
    warn "找不到 $sh，只印最低限度："
    printf '  規則檔 %s：%s\n' "$DEST" "$([ -f "$DEST" ] && echo 已安裝 || echo 未安裝)"
    printf '  連結 %s：%s\n'  "$LINK" "$([ -e "$LINK" ] && readlink -f "$LINK" || echo 不存在)"
  fi
}

case "${1:-install}" in
  status) status ;;

  uninstall)
    [ -f "$DEST" ] || { warn "本來就沒裝，不用移除"; exit 0; }
    sudo rm -f "$DEST"
    sudo udevadm control --reload
    sudo udevadm trigger -s drm
    sleep 1
    [ -e "$LINK" ] && warn "連結還在，重開機後會消失" || ok "已移除，連結也不見了"
    echo "env.lua 不用改——它有存在性檢查，連結沒了就自動不釘卡。"
    ;;

  install)
    [ -f "$SRC" ] || die "找不到規則來源檔：$SRC"
    [ -d "/sys/bus/pci/devices/$AMD_PCI" ] || die "找不到 AMD 卡 $AMD_PCI，先跑 lspci -nnk 確認位址"

    if [ -f "$DEST" ] && cmp -s "$SRC" "$DEST"; then
      ok "規則已是最新，跳過安裝"
    else
      echo "▶ 安裝規則到 $DEST（需要 sudo 密碼）"
      sudo install -m 644 -o root -g root "$SRC" "$DEST"
      ok "已寫入"
    fi

    echo "▶ 重載 udev 並重新套用到 drm 裝置"
    sudo udevadm control --reload
    sudo udevadm trigger -s drm
    sudo udevadm settle --timeout=10 || true

    # 連結是非同步建立的，給它幾秒
    for _ in 1 2 3 4 5; do [ -e "$LINK" ] && break; sleep 1; done

    if [ ! -e "$LINK" ]; then
      warn "規則裝了但 $LINK 還沒出現。"
      echo "   先別登出。可以試：sudo udevadm trigger -s drm --action=add"
      echo "   還是沒有就跑 $0 uninstall 復原，然後把 udevadm test 的輸出貼給 Claude："
      echo "     udevadm test /sys/class/drm/\$(basename \$(readlink -f /sys/bus/pci/devices/$AMD_PCI/drm/card*))"
      exit 1
    fi

    # 驗證連結真的指到 AMD 那張，不是 nvidia
    target=$(readlink -f "$LINK")
    real_pci=$(basename "$(readlink -f "/sys/class/drm/$(basename "$target")/device")")
    [ "$real_pci" = "$AMD_PCI" ] \
      || die "連結指到 $target（PCI $real_pci），不是 AMD 的 $AMD_PCI。已中止，請跑 $0 uninstall"
    ok "$LINK -> $target（PCI $real_pci，確認是 AMD）"

    # env.lua 的保險絲還在嗎
    if grep -q 'is_file_exists(amd_card)' "$ENV_LUA" 2>/dev/null; then
      ok "env.lua 的保險絲還在"
    else
      warn "env.lua 裡找不到那個 is_file_exists 檢查——被改掉了？現在釘卡沒有安全網。"
    fi

    echo
    status
    echo
    echo "下一步："
    echo "  1. 登出再登入（AQ_DRM_DEVICES 只在 Hyprland 啟動時讀，reload 不會生效）"
    echo "  2. 回來跑 $0 status，確認 Hyprland 已經看不到 nvidia 那張 card"
    echo "  3. 再跑 sudo ./gpu-vfio.sh bind"
    echo
    echo "🔴 萬一登入被彈回去：開機時在 kernel cmdline 加 systemd.unit=multi-user.target，"
    echo "   或直接 Ctrl+Alt+F3（getty@tty3 已開），然後跑 $0 uninstall。"
    ;;

  *) echo "用法: $0 {install|status|uninstall}"; exit 1 ;;
esac
