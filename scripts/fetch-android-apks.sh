#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${REPO_DIR}/dist/android-apks"
DRY_RUN=0

if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

echo "============================================================"
echo "  Pocket Mac HUD - 一键拉取安卓端 3 个官方免谷歌直装 APK"
echo "  适用设备: XREAL Beam Pro (8G+256G) / 红米 K80 至尊版"
echo "============================================================"

# 1. Resolve latest Tailscale Android universal APK (with verified fallback)
TS_APK_NAME="tailscale-android-universal-1.106.7.apk"
if [[ "$DRY_RUN" -eq 0 ]]; then
  DETECTED_TS="$(curl -fsSL --max-time 8 https://pkgs.tailscale.com/stable/ 2>/dev/null | grep -oE 'tailscale-android-universal-[0-9.]+\.apk' | head -n 1 || true)"
  if [[ -n "$DETECTED_TS" ]]; then
    TS_APK_NAME="$DETECTED_TS"
  fi
fi
TS_URL="https://pkgs.tailscale.com/stable/${TS_APK_NAME}"

# 2. Official Moonlight Android non-root APK
ML_URL="https://github.com/moonlight-stream/moonlight-android/releases/download/v12.2/app-nonRoot-release.apk"

# 3. Official SonoBus Android APK
SB_URL="https://sonobus.net/releases/sonobus-1.7.2b86-android.apk"

mkdir -p "$OUT_DIR"

download_one() {
  local label="$1"
  local url="$2"
  local dest="$3"
  echo ""
  echo "-> 下载 ${label}"
  echo "   源地址: ${url}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "   [DRY-RUN] curl -fL --retry 3 -o \"${dest}\" \"${url}\""
  else
    curl -fL --retry 3 -o "$dest" "$url"
    echo "   ✓ 已保存至: ${dest}"
  fi
}

download_one "1/3 Tailscale (异地组网直连)" "$TS_URL" "${OUT_DIR}/01-Tailscale.apk"
download_one "2/3 Moonlight (1080p 60/120fps 桌面投显)" "$ML_URL" "${OUT_DIR}/02-Moonlight.apk"
download_one "3/3 SonoBus (15ms 实时麦克风回传)" "$SB_URL" "${OUT_DIR}/03-SonoBus.apk"

echo ""
echo "🎉 全部安卓官方原版 APK 已准备就绪: ${OUT_DIR}"
echo "   直接通过数据线 / LocalSend / 飞书文件助手传进 Beam Pro 或红米手机安装即可（无需 Google Play）！"
