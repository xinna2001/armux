# Pocket Mac HUD (v0.3.0) — Official Open-Source macOS Stack
# Install all components in one command:
#   brew bundle --file=Brewfile

tap "lizardbyte/homebrew"

# 1. 异地加密点对点直连组网 (Tailscale 官方 GUI 客户端)
cask "tailscale-app"

# 2. 1080p 60/120fps 超低延迟整屏画面与系统音频串流服务端
brew "lizardbyte/homebrew/sunshine"

# 3. 15ms 级跨网点对点实时麦克风原声接收端
cask "sonobus"

# 4. 物理隔离双虚拟声卡（一进一出收放分家，彻底消除回声与 AI 自激）
#    - BlackHole 2ch  【进音专管】: SonoBus 输出 -> BlackHole 2ch -> Skydive 麦克风输入
#    - BlackHole 16ch 【出音专管】: macOS 系统输出 -> BlackHole 16ch -> Sunshine 音频采集 -> 耳机
cask "blackhole-2ch"
cask "blackhole-16ch"

# 5. 合盖无屏 16:9 HiDPI 虚拟显示器分辨率锁定工具
cask "betterdisplay"
