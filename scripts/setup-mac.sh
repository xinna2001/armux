#!/usr/bin/env bash
set -euo pipefail

echo "=================================================="
echo "  Pocket Mac HUD - Home Mac Always-On Setup"
echo "=================================================="

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[!] 此脚本仅用于在 macOS（留守家里的 Mac）上运行。"
  exit 1
fi

echo ""
echo "[1/3] 配置插电状态下永不休眠与断电恢复自启 (需要管理员密码)..."
sudo pmset -c sleep 0 disksleep 0 displaysleep 0 autorestart 1 womp 1
echo "  ✓ 已设置插电 (AC Power) 永不休眠；拔电用电池时不受影响。"
echo "  💡 提示：MacBook 插着电保持开盖，按键盘把屏幕亮度调到 0 格即可省电黑屏运行！"

echo ""
echo "[2/3] 检查可选效率工具 (Homebrew)..."
if command -v brew >/dev/null 2>&1; then
  read -r -p "是否通过 Homebrew 自动安装 Tailscale 与 BetterDisplay？[y/N] " ans
  if [[ "${ans:-N}" =~ ^[Yy]$ ]]; then
    brew install --cask tailscale betterdisplay || true
    echo "  ✓ Tailscale 与 BetterDisplay 安装流程已完成。"
  else
    echo "  - 已跳过自动安装，可手动下载安装。"
  fi
else
  echo "  - 未检测到 Homebrew，跳过自动安装软件包（可直接前往官网下载安装包）。"
fi

echo ""
echo "[3/3] 最终人工确认清单（请在 macOS 系统设置中核对以下 4 项）："
echo "  [ ] 1. MacBook 已插好充电器并保持开盖（屏幕亮度可调至最低 0 格）"
echo "  [ ] 2. 已安装 Jump Desktop Connect，并在「隐私与安全性」授予【屏幕录制】与【辅助功能】"
echo "  [ ] 3. 「系统设置 -> 声音 -> 输入」已选择【Jump Desktop Microphone】"
echo "  [ ] 4. 已开启 Skydive / OpenSkydive，并在安全居家环境下关闭自动锁屏密码"
echo ""
echo "🎉 配置完成！如需恢复默认电源设置，随时运行: bash scripts/restore-mac.sh"
