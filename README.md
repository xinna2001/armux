# PocketHUD v1.4.0 🕶️🍎💻

[English](./README_EN.md) | **简体中文**

面向 **Apple Silicon Mac + iPhone / Android + AR 头显（XREAL 等）** 的极简口袋桌面与零回声全双工语音套件，同步提供 **飞连内网极简安全版** 与 **个人跨网高刷版** 双发行线：

---

## 一、`v1.4.0` 极简体验升级

- **一点即连（废弃飞书会议绕路）**：安全版全面改走 **飞连（Seal）+ macOS 系统自带「屏幕共享（VNC `:5900`）」+ `PocketHUD-Voice` 全双工语音**。手机点一次「🚀 一键连接并打开 Mac 桌面」，后台自动接通蓝牙耳机全双工语音并直接拉起手机 VNC（`RealVNC Viewer` 等），即使办公 Mac 处于已息屏锁定状态，手机端输一次本机密码即可直接解锁看原桌面。
- **解锁瞬间重压 0 亮度黑屏**：手机连上及远程输密码解锁唤醒 `WindowServer` 的瞬间，Mac 自动将内置屏幕背光重新压至 `0`（工位物理屏幕保持全黑，外放静音零回声）。
- **断开 / 拔头显 / 断网失联自动回锁 Mac**：手机点「🔒 断开并锁屏」、直接拔下 AR 头显、或网络中断且 `:5900` 无活跃会话时，Mac 自动恢复预设亮度值并立即执行系统锁屏（`SACLockScreenImmediate`），守护工位安全。
- **锁屏不断网保活（`caffeinate -i -s`）**：下班直接按 `Ctrl + Cmd + Q` 锁屏即可，后台保活防止 Mac 1 分钟系统休眠断网，确保飞连与 `:5900` / `:48020` 全天候在线。

---

## 二、双版本矩阵与一键安装（v1.4.0）

### 1. 飞连内网安全版：`PocketHUD-Voice v1.4.0`（`corp-voice/`）
适用办公电脑：配合 **macOS 系统屏幕共享（VNC `:5900`）看头显 + 飞连（Seal）内网纯语音全双工**，零内网穿透、零第三方远控服务端、严格白名单限制内网网段访问。

- **macOS 一键安装**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/voice-v1.4.0/install-voice-mac.sh | bash
  ```
- **Release 下载（[voice-v1.4.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/voice-v1.4.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-Voice-1.4.0-macos-arm64.pkg`
  - **Android 原生极简端**：`PocketHUD-Voice-1.4.0-android-arm64.apk`
  - **iPhone / iOS 原生极简端**：`PocketHUD-Voice-1.4.0-ios-arm64.ipa`（同时内置 `:48443` Safari 免签网页端）

### 2. 个人跨网高刷版：`PocketHUD v1.4.0`（`unified/`）
适用个人电脑：内置 **Sunshine 高刷桌面串流 + EasyTier 跨网直连（MTU 1200）+ BlackHole 2ch/16ch 物理防回声双声卡 + iPhone 专属伴侣网关（`:48444`）**。

- **macOS 一键安装（免 Gatekeeper 拦截）**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.4.0/install-mac.sh | bash
  ```
- **Release 下载（[v1.4.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.4.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-1.4.0-macos-arm64.pkg`
  - **Android / Beam Pro 一体端**：`PocketHUD-1.4.0-android-arm64.apk`
  - **iPhone / iOS 原生伴侣**：`PocketHUD-1.4.0-ios-arm64.ipa`

---

## 三、协议与构建验证

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
