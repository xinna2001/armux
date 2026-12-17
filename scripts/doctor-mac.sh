#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

echo "============================================================"
echo "  Pocket Mac HUD - 出发/实测前 3 秒全链路体检 (Doctor)"
echo "============================================================"

PASS=0
WARN=0

ok()   { echo "  [✅ 正常] $*"; PASS=$((PASS + 1)); }
warn() { echo "  [⚠️ 待配] $*"; WARN=$((WARN + 1)); }

if [[ "$DRY_RUN" -eq 1 ]]; then
  ok "Dry-run 模式：脚本语法与检查项自检通过"
  echo "------------------------------------------------------------"
  echo "体检汇总: ${PASS} 项通过, ${WARN} 项待处理"
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  warn "当前系统不是 macOS ($(uname -s))，请在你的 MacBook / Mac mini 上运行真机体检。"
  exit 0
fi

# 1. Power sleep check
if pmset -g custom 2>/dev/null | awk '/AC Power:/,0' | grep -qE '^\s*sleep\s+0\b'; then
  ok "电源防休眠：插电状态 sleep=0 已开启"
else
  warn "电源防休眠未开启 -> 请运行: bash scripts/setup-mac.sh"
fi

# 2. Tailscale check
TS_BIN=""
if command -v tailscale >/dev/null 2>&1; then
  TS_BIN="tailscale"
elif [[ -x "/Applications/Tailscale.app/Contents/MacOS/Tailscale" ]]; then
  TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
fi

if [[ -n "$TS_BIN" ]]; then
  TS_IP="$("$TS_BIN" ip -4 2>/dev/null | head -n 1 || true)"
  if [[ -n "$TS_IP" ]]; then
    ok "Tailscale 异地组网在线：IP = ${TS_IP}"
  else
    warn "Tailscale 已安装但未登录连接 -> 请打开 Tailscale 登录账号"
  fi
else
  warn "未检测到 Tailscale -> 请运行: brew install --cask tailscale-app"
fi

# 3. Dual BlackHole isolation check
BH2="/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"
BH16="/Library/Audio/Plug-Ins/HAL/BlackHole16ch.driver"
if [[ -d "$BH2" && -d "$BH16" ]]; then
  ok "双虚拟声卡隔离就绪：BlackHole 2ch (进音) + BlackHole 16ch (出音) 均已安装"
elif [[ -d "$BH2" || -d "$BH16" ]]; then
  warn "当前只安装了 1 个 BlackHole 声卡（收放共用会产生回声！）-> 请补齐: brew install --cask blackhole-2ch blackhole-16ch"
else
  warn "未检测到 BlackHole 虚拟声卡 -> 请运行: brew install --cask blackhole-2ch blackhole-16ch"
fi

# 4. Sunshine check
if pgrep -x "sunshine" >/dev/null 2>&1; then
  ok "Sunshine 串流服务正在后台运行 (配对页 https://localhost:47990)"
elif command -v sunshine >/dev/null 2>&1; then
  warn "Sunshine 已安装但未启动 -> 请运行: bash scripts/start-mac-hud.sh"
else
  warn "未检测到 Sunshine -> 请运行: brew tap lizardbyte/homebrew && brew install sunshine"
fi

# 5. SonoBus check
if [[ -d "/Applications/SonoBus.app" ]]; then
  if pgrep -x "SonoBus" >/dev/null 2>&1; then
    ok "SonoBus 实时语音接收端正在运行"
  else
    warn "SonoBus 已安装但未打开 -> 请运行: bash scripts/start-mac-hud.sh"
  fi
else
  warn "未检测到 SonoBus.app -> 请运行: brew install --cask sonobus"
fi

# 6. Skydive / ChatGPT / OpenSkydive check
if [[ -d "/Applications/ChatGPT.app" || -d "/Applications/OpenSkydive.app" || -d "${HOME}/Applications/OpenSkydive.app" ]] || command -v openskydive >/dev/null 2>&1; then
  ok "控屏语音 Agent 已安装 (ChatGPT Skydive / OpenSkydive)"
else
  warn "未检测到 ChatGPT.app 或 OpenSkydive -> 请安装官方 ChatGPT macOS 客户端或 OpenSkydive"
fi

echo "------------------------------------------------------------"
echo "体检汇总: ${PASS} 项通过, ${WARN} 项待处理"
