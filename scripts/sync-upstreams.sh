#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "============================================================"
echo "  Pocket Mac HUD - 同步拉取全部上游官方开源仓库源码 (Submodules)"
echo "============================================================"

cd "$REPO_DIR"
if [[ ! -f ".gitmodules" ]]; then
  echo "[!] 当前分支未挂载 .gitmodules，请先切换至 opensource-stack 分支："
  echo "    git checkout opensource-stack"
  exit 1
fi

git submodule update --init --depth 1
echo "✓ 已完成全部上游开源仓库浅克隆同步 (位于 upstreams/ 目录)。"
