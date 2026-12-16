#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[!] 此脚本仅用于在 macOS 上运行。"
  exit 1
fi

echo "正在恢复 macOS 插电状态默认休眠设置 (需要管理员密码)..."
sudo pmset -c sleep 1 disksleep 10 displaysleep 10 autorestart 0
echo "✓ 已恢复默认电源休眠策略。"
