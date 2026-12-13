#!/usr/bin/env bash
# 在 systemd-boot 選單多加兩個 entry，都從現行 entry「衍生」而來，不用手抄參數。
#
#   sudo ./install-boot-entries.sh            安裝／更新兩個 entry
#   sudo ./install-boot-entries.sh status     只看現況，不動任何東西
#   sudo ./install-boot-entries.sh uninstall  移除這兩個 entry
#
# 加了什麼：
#   arch-vfio.conf  Arch Linux（NVIDIA 交給 vfio）
#                   → 開機就 blacklist 全部 nvidia 模組，dGPU 沒人搶，
#                     gpu-vfio.sh bind 必成。做 CRC GPU passthrough 時選這個。
#   arch-text.conf  Arch Linux（text mode）
#                   → systemd.unit=multi-user.target，不起 SDDM／compositor。
#                     compositor 設定改壞、被鎖在登入畫面外時走這個。
#
# 🔴 需要 sudo（寫 ESP /boot/loader/entries/）。
# 不動 arch.conf、不動 loader.conf 的 default、不動 initramfs——原本怎麼開機還是怎麼開機，
# 這兩個只是選單上多出來的選項。移除＝刪掉那兩個檔，回到原狀。
#
# 相關：../GPU-PASSTHROUGH-RESUME.md、../GPU-PASSTHROUGH-POSTMORTEM-20260901.md
set -euo pipefail

ESP="$(bootctl -p 2>/dev/null || echo /boot)"
ENTRIES="$ESP/loader/entries"
VFIO_CONF="$ENTRIES/arch-vfio.conf"
TEXT_CONF="$ENTRIES/arch-text.conf"

# 開機就把 nvidia 全家擋掉。nvidia_wmi_ec_backlight 也要，否則它會拉住 nvidia。
BLACKLIST='modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm,nvidia_wmi_ec_backlight'

ok()   { printf '\033[32m✅ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m⚠️  %s\033[0m\n' "$*"; }
die()  { printf '\033[31m❌ %s\033[0m\n' "$*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "要 root 才讀得到 $ESP。請跑：sudo $0 ${1:-install}"
}

# 找出要拿來當範本的現行 entry：優先 loader.conf 的 default，其次 arch.conf，
# 再其次「唯一一個非本腳本產生的 entry」。
find_base() {
  local d="" f
  if [ -f "$ESP/loader/loader.conf" ]; then
    d="$(awk '$1=="default"{print $2}' "$ESP/loader/loader.conf" | tail -1)"
  fi
  for f in "$d" arch.conf; do
    [ -n "$f" ] && [ -f "$ENTRIES/$f" ] && { echo "$ENTRIES/$f"; return; }
  done
  # 退而求其次：排除自己產生的那兩個
  f="$(find "$ENTRIES" -maxdepth 1 -name '*.conf' \
        ! -name 'arch-vfio.conf' ! -name 'arch-text.conf' | head -1)"
  [ -n "$f" ] || die "找不到可當範本的 entry（$ENTRIES 是空的？可能是 UKI 開機，本腳本不適用）"
  echo "$f"
}

# 從範本產生新 entry：title 換掉，options 照抄後再套用調整函式
derive() {
  local base="$1" out="$2" title="$3" mutate="$4"
  {
    printf '# 由 install-boot-entries.sh 自動產生（範本：%s）\n' "$(basename "$base")"
    printf '# 手動改這個檔沒意義——重跑腳本會蓋掉。要改請改腳本。\n'
    printf 'title   %s\n' "$title"
    grep -E '^\s*(version|linux|initrd|devicetree|architecture)\b' "$base" || true
    printf 'options %s\n' "$($mutate "$(awk '$1=="options"{$1="";sub(/^ /,"");print}' "$base")")"
  } > "$out.tmp"
  mv "$out.tmp" "$out"
  chmod 644 "$out"
}

mutate_vfio() {
  # nvidia_drm.modeset=1 在模組被 blacklist 後沒有意義，順手拿掉免得看了困惑
  echo "$1" | sed 's/\bnvidia_drm\.modeset=[^ ]*//g; s/\bmodprobe\.blacklist=[^ ]*//g' \
    | tr -s ' ' | sed 's/^ //; s/ $//' \
    | sed "s|\$| $BLACKLIST|"
}

mutate_text() {
  echo "$1" | sed 's/\bsystemd\.unit=[^ ]*//g' | tr -s ' ' | sed 's/^ //; s/ $//' \
    | sed 's|$| systemd.unit=multi-user.target|'
}

status() {
  printf '\n\033[1mESP\033[0m  %s\n' "$ESP"
  if [ "$(id -u)" -ne 0 ]; then
    warn "非 root，看不到 $ENTRIES。請跑：sudo $0 status"
    return
  fi
  printf '\033[1m預設 entry\033[0m  %s\n\n' \
    "$(awk '$1=="default"{print $2}' "$ESP/loader/loader.conf" 2>/dev/null | tail -1 || echo '（未設定）')"
  local f
  for f in "$ENTRIES"/*.conf; do
    [ -e "$f" ] || continue
    printf '\033[1m%s\033[0m\n' "$(basename "$f")"
    printf '  title   %s\n' "$(awk '$1=="title"{$1="";sub(/^ /,"");print}' "$f")"
    printf '  options %s\n' "$(awk '$1=="options"{$1="";sub(/^ /,"");print}' "$f")"
  done
  echo
}

case "${1:-install}" in
  status)
    status
    ;;
  uninstall)
    need_root uninstall
    rm -f "$VFIO_CONF" "$TEXT_CONF"
    ok "已移除 arch-vfio.conf / arch-text.conf（arch.conf 沒動過）"
    status
    ;;
  install)
    need_root install
    BASE="$(find_base)"
    ok "範本 entry：$BASE"
    derive "$BASE" "$VFIO_CONF" 'Arch Linux (NVIDIA → vfio)'  mutate_vfio
    derive "$BASE" "$TEXT_CONF" 'Arch Linux (text mode)'      mutate_text
    ok "已寫入 $VFIO_CONF"
    ok "已寫入 $TEXT_CONF"
    status
    printf '下一步：重開機，在 systemd-boot 選單挑一個。\n'
    printf '  選單沒出現 → 開機時一直按住空白鍵，或 sudo bootctl set-timeout 5\n'
    printf '  這兩個都是「一次性選擇」，不改 default，平常開機行為不變。\n\n'
    ;;
  *)
    die "用法：$0 [install|status|uninstall]"
    ;;
esac
