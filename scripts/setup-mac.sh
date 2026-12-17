#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DRY_RUN=0
AUTO_YES=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -y|--yes) AUTO_YES=1 ;;
    *)
      echo "用法: bash scripts/setup-mac.sh [--yes] [--dry-run]"
      exit 1
      ;;
  esac
done

echo "============================================================"
echo "  Pocket Mac HUD v0.3.0 - Mac 端全官方开源栈一键安装与配置"
echo "============================================================"

if [[ "$DRY_RUN" -eq 0 && "$(uname -s)" != "Darwin" ]]; then
  echo "[!] 此脚本仅用于在 macOS（留守家里的 Mac）上真实执行；测试请加 --dry-run。"
  exit 1
fi

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "  [DRY-RUN] $*"
  else
    "$@"
  fi
}

echo ""
echo "[1/3] 配置插电状态下永不休眠与断电恢复自启 (pmset)..."
run_cmd sudo pmset -c sleep 0 disksleep 0 displaysleep 0 autorestart 1 womp 1
echo "  ✓ 已设置插电 (AC Power) 永不休眠；拔电用电池时保持系统默认策略。"

echo ""
echo "[2/3] 安装全官方开源软件栈 (Brewfile)..."
echo "  包含: Tailscale / Sunshine / SonoBus / BlackHole 2ch(进音) + 16ch(出音) / BetterDisplay"
if [[ "$DRY_RUN" -eq 1 ]]; then
  run_cmd brew bundle --file="${REPO_DIR}/Brewfile"
elif command -v brew >/dev/null 2>&1; then
  if [[ "$AUTO_YES" -eq 1 ]]; then
    ans="y"
  else
    read -r -p "是否通过 Homebrew 一键安装 Brewfile 中的全部官方组件？[Y/n] " ans
  fi
  if [[ "${ans:-Y}" =~ ^[Yy]$ ]]; then
    brew bundle --file="${REPO_DIR}/Brewfile" || true
    echo "  ✓ 官方开源组件安装流程已执行完毕。"
  else
    echo "  - 已跳过自动安装，可稍后手动运行: brew bundle --file=Brewfile"
  fi
else
  echo "  [!] 未检测到 Homebrew，请先访问 https://brew.sh 安装 Homebrew 后重新运行本脚本。"
fi

echo ""
echo "[3/3] 首次配置必核对的 4 项接线清单（只配一次，永久生效）："
echo "  [ ] 1. 防回声双通道分家（关键！避免听见自己回音或 AI 自激）："
echo "         • 进音专管：打开 SonoBus -> 输出设备选【BlackHole 2ch】；打开 Skydive / 系统麦克风输入 -> 选【BlackHole 2ch】"
echo "         • 出音专管：macOS 系统声音输出 -> 选【BlackHole 16ch】；Sunshine Audio Sink -> 选【BlackHole 16ch】"
echo "  [ ] 2. 系统权限：在「系统设置 -> 隐私与安全性」为 Sunshine 与 Skydive 授予【屏幕录制】与【辅助功能】"
echo "  [ ] 3. 组网配对：登录 Tailscale 记下本机 100.x.x.x 地址，供手机/Beam Pro 端 Moonlight 与 SonoBus 直连"
echo "  [ ] 4. 合盖挂机：插好电源与 HDMI/Type-C 显卡欺骗器（未买欺骗器前保持开盖并将屏幕亮度调至 0 格）"
echo ""
echo "🚀 下一步："
echo "  • 一键启动全部 Mac 后台服务: bash scripts/start-mac-hud.sh"
echo "  • 出门/实测前 3 秒健康体检: bash scripts/doctor-mac.sh"
echo "  • 下载安卓免谷歌直装 APK 包: bash scripts/fetch-android-apks.sh"
