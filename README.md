# PocketHUD v1.0.0 🕶️💻

[English](./README_EN.md) | **简体中文**

> **一句话目标**：电脑只装 **1 个安装包**（`PocketHUD.pkg`），手机 / Beam Pro 只装 **1 个 App**（`PocketHUD.apk`），输入一次房间码，出门在外戴上 AR 眼镜与蓝牙耳机即可跨 5G 实时看家里 Mac 桌面、实时张嘴指挥 `Skydive` 干活。

---

## 一、直接下载安装（v1.0.0 原生双端合一版）

前往 **[GitHub Releases (PocketHUD v1.0.0)](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.0.0)** 下载对应安装包：

| 平台 | 安装包 | 内置能力说明 |
| :--- | :--- | :--- |
| **macOS (Apple Silicon)** | **[`PocketHUD-1.0.0-macos-arm64.pkg`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.0.0/PocketHUD-1.0.0-macos-arm64.pkg)** | 双击一键安装 `PocketHUD.app` 状态栏中枢 + 内置 `EasyTier v2.6.4` 异地直连引擎（`10.144.144.1`）+ 原生 CoreAudio 实时麦克风桥接器 `pockethud-mic-bridge`（`UDP 48010` ➔ `BlackHole 2ch`）+ `Sunshine.app` + `BlackHole 2ch & 16ch` 双虚拟声卡 |
| **Android / Beam Pro** | **[`PocketHUD-1.0.0-android-arm64.apk`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.0.0/PocketHUD-1.0.0-android-arm64.apk)** | 独立签名正式包（`com.pockethud.android`，基于 Moonlight `v12.2`），内置 `EasyTier` JNI 免配置加密组网（`10.144.144.2`）、一键房间码配对、硬件级回声消除 `16kHz` 实时蓝牙麦克风回传、以及 `Skydive` 唤醒/急停悬浮栏 |

---

## 二、1 对 1 全双工零回声架构

无需再手动分别安装和切换 Tailscale、SonoBus、Moonlight 三个软件，双端合体后全自动协同：

```text
【异地组网】 PocketHUD (Android VPN 10.144.144.2) ⇄ EasyTier P2P 加密直连 ⇄ PocketHUD.app (Mac 10.144.144.1)
【眼睛看】   Mac 整屏桌面 (Sunshine) ──────────────────────> PocketHUD (Android) ➔ XREAL 眼镜 (1080p 60/120fps)
【耳朵听】   Skydive 语音 (macOS 输出: BlackHole 16ch) ───> Sunshine 音频流 ─────> 手机蓝牙耳机（Mac 喇叭 100% 静音）
【张嘴说】   手机蓝牙耳机麦克风 (16kHz 硬件 AEC/NS) ──(UDP 48010 PHUD 帧)──> pockethud-mic-bridge ➔ BlackHole 2ch ➔ Skydive
【快捷控】   串流顶部快捷栏 / 蓝牙指环 ────────────────────> ⌥ Right Option（唤醒 Skydive）/ 双击 Esc（急停）
```

---

## 三、3 分钟极速配对步骤

1. **家里 Mac 一键安装**：
   - 双击安装 `PocketHUD-1.0.0-macos-arm64.pkg`（安装脚本自动配置插电永不休眠、双虚拟声卡无感加载及 Sunshine 音频隔离）。
   - 在「应用程序」打开 **`PocketHUD.app`**，状态栏出现 `🕶️ PocketHUD` 并弹出控制中心，点击 **「📋 一键复制房间码」**（格式如 `PHUD-XXXXXX-YYYYYYYY`）。
   - 首次使用时：在「系统设置 -> 隐私与安全性」为 `Sunshine` 与 `ChatGPT / Skydive` 授予【屏幕录制】与【辅助功能】权限。
2. **手机 / Beam Pro 一键连接**：
   - 安装并打开 **`PocketHUD`**，点击右上角 **「🔗 配对 Mac」**，粘贴刚才的 `PHUD-...` 房间码（同局域网也可直接填局域网 IP），点击「保存并连接」并确认系统 VPN 与麦克风授权。
   - 主界面自动刷出家里的 Mac（首次点击按提示在电脑 `https://localhost:47990` 输入一次 4 位 PIN 码）。
3. **合盖揣兜出街**：
   - 家里 Mac 插上电源与 HDMI/Type-C 显卡欺骗器，在 `PocketHUD` 面板点一下 **「🔊 一键设防回声双声卡」**（电脑外放彻底静音，麦克风自动接管 `BlackHole 2ch`）。
   - 出门打开手机 `PocketHUD` 进入桌面，戴上蓝牙耳机直接开口跟 `Skydive` 对话即可！

---

## 四、目录结构与本地协议自检

- [`unified/android/`](./unified/android/)：Android 合一端源码叠加层（`EasyTierJNI`、`PocketHudVpnService`、`PocketHudMicStreamer` 12 字节 `PHUD` 实时音频流引擎与自动化补丁脚本 `apply-overlay.py`）。
- [`unified/macos/`](./unified/macos/)：macOS 原生 Swift 状态栏应用 `PocketHUD.app`、C11 CoreAudio 零破音重采样桥接器 `pockethud-mic-bridge` 与标准 `.pkg` 打包管线。
- [`scripts/`](./scripts/) & [`Brewfile`](./Brewfile)：保留纯命令行独立开源组件栈脚本与巡检工具。

运行全套协议编解码、环形缓冲与构建脚本单元测试：

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
