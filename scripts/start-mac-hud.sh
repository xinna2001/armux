#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

echo "============================================================"
echo "  Pocket Mac HUD - 一键拉起 Mac 端全部后台服务"
echo "============================================================"

if [[ "$DRY_RUN" -eq 0 && "$(uname -s)" != "Darwin" ]]; then
  echo "[!] 此脚本仅用于在 macOS 上运行；跨平台验证请加 --dry-run。"
  exit 1
fi

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "  [DRY-RUN] $*"
  else
    "$@"
  fi
}

echo "[1/4] 启动 Tailscale 异地直连服务..."
if [[ "$DRY_RUN" -eq 1 || -d "/Applications/Tailscale.app" ]]; then
  run_cmd open -g -a "Tailscale"
fi

echo "[2/4] 启动 SonoBus 实时麦克风接收端..."
if [[ "$DRY_RUN" -eq 1 || -d "/Applications/SonoBus.app" ]]; then
  run_cmd open -g -a "SonoBus"
fi

echo "[3/4] 启动 Sunshine 整屏低延迟串流服务..."
if [[ "$DRY_RUN" -eq 1 ]]; then
  run_cmd brew services start lizardbyte/homebrew/sunshine
elif pgrep -x "sunshine" >/dev/null 2>&1; then
  echo "  ✓ Sunshine 已在后台运行。"
elif command -v brew >/dev/null 2>&1 && brew services list 2>/dev/null | grep -qi sunshine; then
  brew services start sunshine || true
elif command -v sunshine >/dev/null 2>&1; then
  nohup sunshine >/tmp/pocket-hud-sunshine.log 2>&1 &
  echo "  ✓ 已在后台拉起 sunshine (日志: /tmp/pocket-hud-sunshine.log)。"
else
  echo "  [!] 未找到 sunshine，请先运行: bash scripts/setup-mac.sh"
fi

echo "[4/4] 检测本机连接地址..."
TS_IP=""
if [[ "$DRY_RUN" -eq 1 ]]; then
  TS_IP="100.64.0.1"
elif command -v tailscale >/dev/null 2>&1; then
  TS_IP="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
elif [[ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]]; then
  TS_IP="$(/Applications/Tailscale.app/Contents/MacOS/Tailscale ip -4 2>/dev/null | head -n 1 || true)"
fi

echo ""
echo "✅ Mac 端后台已就绪！"
if [[ -n "$TS_IP" ]]; then
  echo "  • 你的 Mac Tailscale 异地直连 IP: ${TS_IP}"
  echo "  • Sunshine 首次配对后台: https://localhost:47990"
fi
echo "  • 确认音频分家: SonoBus 输出 & Skydive 输入 = [BlackHole 2ch] ｜ 系统输出 & Sunshine = [BlackHole 16ch]"
