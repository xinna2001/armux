# PocketHUD v1.2.0 🕶️🍎💻

[English](./README_EN.md) | **简体中文**

面向 **Apple Silicon Mac + iPhone 17 / Android + AR 头显（XREAL 等）** 的极简口袋桌面与零回声双工语音套件，同时提供 **个人版** 与 **飞连内网安全版** 双发行线：

---

## 一、双版本矩阵与一键安装（v1.2.0）

### 1. 个人跨网高刷版：`PocketHUD v1.2.0`（`unified/`）
适用个人电脑：内置 **Sunshine 高刷桌面串流 + EasyTier 跨网直连（MTU 1200）+ BlackHole 2ch/16ch 物理防回声双声卡 + iPhone 17 专属伴侣网关（`:48444`）**。

- **macOS 一键安装（免 Gatekeeper 拦截）**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.2.0/install-mac.sh | bash
  ```
- **Release 下载（[v1.2.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.2.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-1.2.0-macos-arm64.pkg`
  - **iPhone 17 / iOS 原生伴侣**：`PocketHUD-1.2.0-ios-arm64.ipa`（支持后台 AirPods `16kHz` 麦克风持续回传 + 免碰电脑秒过 Moonlight 4 位 PIN + `⌥ Right Option` / `双击 Esc` + 纯黑 OLED 揣兜防误触锁；同时内置 Safari 免签网页伴侣 `https://<Mac-IP或10.144.144.1>:48444`）
  - **Android / Beam Pro 一体端**：`PocketHUD-1.2.0-android-arm64.apk`

### 2. 飞连内网安全版：`PocketHUD-Voice v1.2.0`（`corp-voice/`）
适用办公电脑：配合 **飞书视频会议共享桌面看头显 + 飞连（Seal）内网纯语音全双工**，零录屏、零第三方远控、零外网中继，严格白名单限制内网网段访问。

- **macOS 一键安装**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/voice-v1.2.0/install-voice-mac.sh | bash
  ```
- **Release 下载（[voice-v1.2.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/voice-v1.2.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-Voice-1.2.0-macos-arm64.pkg`（内置 `:48443` iPhone Safari 免签全双工语音网关 + `:48020` 原生 TCP 通道 + `BlackHole 2ch/16ch`）
  - **iPhone 17 / iOS 原生全双工端**：`PocketHUD-Voice-1.2.0-ios-arm64.ipa`（后台音频保活 + 纯黑 OLED 揣兜防误触锁）
  - **Android 原生全双工端**：`PocketHUD-Voice-1.2.0-android-arm64.apk`

---

## 二、协议与构建验证

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
