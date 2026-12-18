# PocketHUD v1.1.0 🕶️💻

[English](./README_EN.md) | **简体中文**

> **极简设计**：电脑只装 **1 个包**（`PocketHUD.pkg`），打开就只有 **1 个连接链接/短码**；手机只装 **1 个 App**（`PocketHUD.apk`），打开就只有 **1 个输入框 + 1 个连接按钮** —— 粘贴或输入一次，后台自动完成跨网穿透、Sunshine 免 PIN 认证并**直接全屏进入 Mac 桌面 + 双向零回声语音**（所有高级功能均收敛在右上角 `⚙️` 中）。

---

## 一、直接下载安装（v1.1.0 极简零操作直连版）

前往 **[GitHub Releases (PocketHUD v1.1.0)](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.1.0)** 下载对应安装包：

| 平台 | 安装包 | 内置能力说明 |
| :--- | :--- | :--- |
| **macOS (Apple Silicon)** | **[`PocketHUD-1.1.0-macos-arm64.pkg`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.1.0/PocketHUD-1.1.0-macos-arm64.pkg)** | 极简连接码单卡片界面 + 多路存活国内/Cloudflare 异地直连集群 + 双栈 IPv6/局域网竞速 + 免 PIN 码自动认证引擎 + CoreAudio 实时麦克风桥接器 + `Sunshine.app` + `BlackHole 2ch & 16ch` |
| **Android / Beam Pro** | **[`PocketHUD-1.1.0-android-arm64.apk`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.1.0/PocketHUD-1.1.0-android-arm64.apk)** | 极简启动页（仅 1 个输入框 + 立即连接按钮），支持粘贴 `pockethud://` 链接或手输短码，免输 4 位 PIN 码、免点中间菜单直达全屏 Mac 桌面，内置 16kHz 硬件 AEC 实时蓝牙麦克风回传 |

---

## 二、极简两步使用（零额外配置）

1. **电脑打开 `PocketHUD`**：主界面直接展示专属短码与 **「📋 一键复制连接链接」**（首次打开在「系统设置 -> 隐私与安全性 -> 录屏与系统录音」允许一次 `Sunshine` 即可）。
2. **手机打开 `PocketHUD`**：在唯一输入框里粘贴连接链接（或输入短码），点 **「立即连接」** —— 自动穿透 + 自动免密配对 + 直接全屏进入电脑桌面！

---

## 三、本地协议与构建验证

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
