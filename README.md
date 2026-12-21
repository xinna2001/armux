# PocketHUD v1.3.0 🕶️🍎💻

[English](./README_EN.md) | **简体中文**

面向 **Apple Silicon Mac + iPhone / Android + AR 头显（XREAL 等）** 的极简口袋桌面与零回声全双工语音套件，同步提供 **飞连内网安全版** 与 **个人跨网高刷版** 双发行线：

---

## 一、`v1.3.0` 核心升级

- **连上秒灭屏、断开秒恢复**：手机连上的瞬间自动记录 Mac 当前亮度并将物理背光调至 `0`（不息屏、不阻断飞书/Sunshine 桌面渲染），手机同步调至最低亮度；手机点「断开」或直接拔掉 AR 头显时，双端自动恢复原本亮度。
- **合规免密防屏保守护**：Mac 端默认内置系统原生 `caffeinate -d -i` 防休眠守护（可在 `⚙️ 设置` 开关），插电待命不进屏保、不弹 5 秒密码锁。
- **安全版自动拉起飞书会议并共享桌面**：手机一键连接后，办公 Mac 自动唤醒飞书（`AXManualAccessibility` 无障碍自动发起视频会议 + 自动开启桌面共享），并将 9 位会议链接实时推送给手机自动跳入会议；断开时自动挂断退出会议。
- **安卓 + iPhone 双机无感抢占**：两台手机无需手动退旧机，新手机点连接即自动接管全双工语音通道，旧手机收到 `SUPERSEDED` 自动停止重连。
- **安卓跨应用透明防误触浮窗 & 拔头显自动断开**：切去飞书看投屏时支持全透明 `0.01` 最低亮度防误触锁（不遮挡镜像头显画面，双击唤醒 AI，长按 1.5 秒解锁）；拔下头显自动断开连接。

---

## 二、双版本矩阵与一键安装（v1.3.0）

### 1. 飞连内网安全版：`PocketHUD-Voice v1.3.0`（`corp-voice/`）
适用办公电脑：配合 **飞书视频会议共享桌面看头显 + 飞连（Seal）内网纯语音全双工**，零录屏、零第三方远控、零外网中继，严格白名单限制内网网段访问。

- **macOS 一键安装**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/voice-v1.3.0/install-voice-mac.sh | bash
  ```
- **Release 下载（[voice-v1.3.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/voice-v1.3.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-Voice-1.3.0-macos-arm64.pkg`（内置飞书自动开会投屏 + 自动 0 亮度恢复 + `:48443` iPhone Safari 免签网关 + `:48020` 原生 TCP 全双工 + `BlackHole 2ch/16ch`）
  - **iPhone / iOS 原生全双工端**：`PocketHUD-Voice-1.3.0-ios-arm64.ipa`（后台音频保活 + 自动跳飞书会议 + 纯黑 OLED 揣兜防误触锁 + 拔头显自动断连）
  - **Android 原生全双工端**：`PocketHUD-Voice-1.3.0-android-arm64.apk`（后台全双工 + 自动跳飞书会议 + 跨飞书透明防误触浮窗 + 拔头显自动断连）

### 2. 个人跨网高刷版：`PocketHUD v1.3.0`（`unified/`）
适用个人电脑：内置 **Sunshine 高刷桌面串流 + EasyTier 跨网直连（MTU 1200）+ BlackHole 2ch/16ch 物理防回声双声卡 + iPhone 专属伴侣网关（`:48444`）**。

- **macOS 一键安装（免 Gatekeeper 拦截）**：
  ```bash
  curl -fsSL https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.3.0/install-mac.sh | bash
  ```
- **Release 下载（[v1.3.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.3.0)）**：
  - **macOS (Apple Silicon)**：`PocketHUD-1.3.0-macos-arm64.pkg`
  - **iPhone / iOS 原生伴侣**：`PocketHUD-1.3.0-ios-arm64.ipa`
  - **Android / Beam Pro 一体端**：`PocketHUD-1.3.0-android-arm64.apk`

---

## 三、协议与构建验证

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
