<div align="center">

# 🕶️ ARMux

**合上电脑屏幕，把手机黑屏塞进裤兜，戴副 80g 的 AR 眼镜边溜达边跟 AI 写代码。**

[![下载最新版 Releases](https://img.shields.io/github/v/release/xinna2001/armux?include_prereleases&label=%F0%9F%93%A6%20%E4%B8%8B%E8%BD%BD%E5%AE%89%E8%A3%85%E5%8C%85%20(Releases)&style=for-the-badge&color=10b981)](https://github.com/xinna2001/armux/releases)
[![个人版 CI](https://img.shields.io/github/actions/workflow/status/xinna2001/armux/build-release.yml?branch=main&label=%E4%B8%AA%E4%BA%BA%E7%89%88%20CI&style=for-the-badge)](https://github.com/xinna2001/armux/actions)
[![字节合规版 CI](https://img.shields.io/github/actions/workflow/status/xinna2001/armux/build-voice-release.yml?branch=main&label=%E5%AD%97%E8%8A%82%E5%90%88%E8%A7%84%E7%89%88%20CI&style=for-the-badge)](https://github.com/xinna2001/armux/actions)

**[📦 去 Releases 下载三端安装包](https://github.com/xinna2001/armux/releases)** · **[📸 iPhone SideStore 登录 404 / 配对避坑图文指南](./docs/sidestore-ios-guide.md)** · **[English](./README_EN.md)**

<br/>

<img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="920" alt="ARMux iPhone 纯黑触控板与同位置揣兜防误触锁实机交互" />

</div>

---

## 💬 为什么要折腾这个东西？

做 `ARMux` 的起因特别简单：**不想每天十几个小时驼着背、僵在椅子上死盯笔记本屏幕了。**

现在一副 70~80 克的 USB-C AR 眼镜（XREAL、Rokid、雷鸟、VITURE 都行）插在手机上就能投出眼前大屏，我就琢磨着把自己日常用 Mac 写代码、盯 Agent 的工作流彻底改造成「能站着、能躺着、能边溜达边干活」的样子：

1. **眼前是 100% 铺满的电脑桌面**：手机插上 AR 眼镜直接输出独立的 `1920×1080` 横屏 Mac 桌面（不是那种左右留大黑边的竖屏手机镜像窄条）。
2. **手机变成一块纯黑不发光的「盲操触控板」**：画面交给眼镜看，手机屏幕自动压成 `#000000` 纯黑省电态。单指滑是动鼠标、轻点是左键、长按是右键；想把手机塞进裤兜走路时，点一下右下角的 **`🔒 揣兜`**，**只有手机屏幕黑屏锁死防误触，头显里的电脑画面依然常亮丝滑**；掏出来在**右下角一模一样的位置**盲点 **`🔓 解锁`** 就能接着滑。
3. **戴着 AirPods 直接动嘴使唤电脑上的 AI**：把手机蓝牙耳机桥接成 Mac 的远程麦克风与耳机（双虚拟声卡硬件级隔离，零回声），按一下 **`⌥ 唤醒 AI`** 就能跟电脑上的 OpenAI Realtime、豆包语音或 Cursor 边走边聊。
4. **人离开电脑也不怕别人看到屏幕**：手机连上的瞬间，桌上的 Mac 物理屏幕自动压成 **0 亮度全黑**（就算原来锁着屏也能远程输密码直接进桌面）；拔掉眼镜或者点断开，Mac **自动恢复亮度并立刻重新锁屏**。

名字叫 **`ARMux`**（`AR` + `Multiplexer`），干的就是这一件事：**一根线插上眼镜，把桌面画面、双向语音和裤兜盲操触控合在一个小工具里。**

---

## 🧭 个人版 vs 字节合规版：我该装哪一个？

> **一句话选型：你自己的私人 Mac 无脑装「个人版」（60~120 帧硬件编码，指哪打哪）；如果你是字节跳动的内部同学、想在公司办公 Mac 上用，请装「字节合规版」。**

为什么同一个仓库里会维护两个版本？实话实说：**因为我自己平时在字节上班也在天天用它。**

- **平时在家连私人电脑（主力推荐 👉 `ARMux 个人版 v1.6.3`）**：  
  没有任何网络和软件限制，所以直接上了最爽的方案 —— 画面走 **`Sunshine + Moonlight` 硬件 GPU H.265 视频流**（1080p **60~120fps**，延迟只有十几毫秒，跟显示器直连几乎没区别），还内置了跨网 P2P 组网，哪怕出门在外用手机 5G 流量也能一键直连家里的 Mac。
- **为什么专门做了一个「字节合规版（`ARMux-Safe / voice-v1.6.3`）」？**  
  公司的办公 Mac 有非常明确的安全合规红线：**不能私自装任何内网穿透 / P2P 组网工具，不能随便装未经许可的第三方推流服务或暴露本地网页端口，个人手机也不能插公司电脑的 USB 口。**  
  为了让字节内部的同学也能干干净净、完全合规地在办公电脑上用起来，我把所有 P2P 和第三方推流组件全部剔除，单独手搓了这个零外部依赖的 **字节合规版**：
  - **网络 100% 走内网白名单**：只允许同办公 Wi-Fi 或公司官方 **飞连 VPN** 内网段通信，0 外网穿透；
  - **零第三方推流进程**：同网段直接连 macOS 系统原生的「屏幕共享（Apple ARD `:5900`）」；遇到跨网段防火墙拦 5900 端口时，点一下按钮自动拉起 **飞书会议共享桌面** 看高刷画面，同时继续用手机纯黑触控板无线控键鼠。

| 对比维度 | 🚀 **ARMux 个人版**（`v1.6.3` · 私人电脑主力推荐） | 🏢 **ARMux 字节合规版**（`voice-v1.6.3` · 字节内部同学专用） |
| :--- | :--- | :--- |
| **适用电脑** | **你自己的私人 Mac**（家里 / 工作室 / 随身个人本） | **字节跳动办公 Mac**（或有同等严苛安全红线的企业办公本） |
| **画面协议与流畅度** | **Sunshine + Moonlight 硬件 H.265**（1080p **60~120fps** 极低延迟）+ ARD 远程破锁屏 | **macOS 原生 ARD VNC**（零额外进程，稍有 VNC 压缩延迟）+ **一键拉起飞书会议高刷投屏** |
| **跨网连接方式** | **内置跨网 P2P 组网**（出门 5G / 异地 Wi-Fi 直接连回家） | **0 穿透组件**（同办公 Wi-Fi 直连，异地配合公司官方 **飞连 VPN**） |
| **iPhone / 安卓图标** | 🔵 **冰川蓝头显图标**（`com.pockethud.personal.ios`） | 🟢 **翡翠绿头显图标**（`com.pockethud.voice.ios`） |
| **双版本同机共存** | ✅ **包名完全独立** —— 同一台手机可以同时装上「蓝图标个人版」+「绿图标字节合规版」，下班回家切蓝图标，上班到工位点绿图标！ | ✅ 与 `SideStore` 加起来刚好 3 个包，苹果免费个人账号也能同机共存！ |
| **前往下载** | **[👉 下载个人版 v1.6.3](https://github.com/xinna2001/armux/releases/tag/v1.6.3)** | **[👉 下载字节合规版 voice-v1.6.3](https://github.com/xinna2001/armux/releases/tag/voice-v1.6.3)** |

---

## ⚡ 三步快速上手（以「个人版」为主线）

### 第 1 步：Mac 端一行命令装好服务端

在你自己的私人 Mac 终端里跑这一行（会自动配好音频驱动、服务和桌面 App）：

```bash
curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.3/install-mac.sh | bash
```

> 💡 **字节内部同学装办公 Mac 请换用字节合规版命令**（同样一行装完，或去 [voice-v1.6.3 Release](https://github.com/xinna2001/armux/releases/tag/voice-v1.6.3) 下载 `.pkg` 安装包双击）：
> ```bash
> curl -fsSL https://github.com/xinna2001/armux/releases/download/voice-v1.6.3/install-safe-mac.sh | bash
> ```
> 装完顺手去 Mac `系统设置 -> 通用 -> 共享` 把 **「屏幕共享」** 打开，这样就算电脑锁着屏也能在手机上远程输密码解锁。

### 第 2 步：手机端装上客户端（iPhone 15~17 USB-C / 支持 DP 视频输出的安卓机）

- **安卓手机**：直接去 **[Releases 页面](https://github.com/xinna2001/armux/releases)** 下载对应的 `.apk`（个人版 `ARMux-1.6.3-android-arm64.apk`，字节合规版 `ARMux-Safe-1.6.3-android-arm64.apk`）安装即可，后续发新版支持 App 内一键更新。
- **iPhone（强烈建议看一眼下面的避坑图文！）**：
  1. 在**家里的私人电脑**上用 **[iloader](https://github.com/nab138/iloader/releases/latest)** 给手机刷一次 **[SideStore](https://github.com/SideStore/SideStore/releases)**（顺手导入 `ARMux-1.6.3-ios-arm64.ipa` / `ARMux-Safe-1.6.3-ios-arm64.ipa`），以后更新和每 7 天续签就**再也不用插电脑了**（字节同学注意：**全程无线连办公 Mac，千万别把私人手机插公司电脑 USB**）。
  2. ⚠️ **2026 年 12 月最新避坑**：苹果刚下架了旧教程里的 `LocalDevVPN`，且 `SideStore 0.7.0` 登录 Apple ID 极易遇到 **`404` 报错** 或 **配对文件未激活** —— 我把刚真机跑通的全套解法整理成了多图少字的红框指南，卡住直接照着点就行：  
     👉 **[📸 点此查看：《iPhone SideStore 免电脑激活、VPN 平替与登录 404 红框图文指南》](./docs/sidestore-ios-guide.md)**

### 第 3 步：连上电脑，插上眼镜，揣进兜里走人

1. 打开手机上的 `ARMux`，填入 Mac 窗口上显示的连接码和锁屏密码（填一次本机自动记住），点 **`🚀 一键连接`**；
2. 把 AR 眼镜插进手机底部 USB-C 口 —— **眼镜秒出满屏电脑画面**（手机顶栏可随时切换 `🖥️ 满屏` / `📐 等比`），桌上 Mac 物理屏幕瞬间变黑；
3. 点右下角 **`🔒 揣兜`** 把手机丢进裤兜，戴着耳机溜达干活；用完拔掉眼镜，电脑自动恢复亮度并锁屏。

---

## 🖐️ 手机纯黑触控板手势小抄（不开语音 AI 也能纯手势控完整台 Mac）

- **单指滑动**：移动电脑鼠标光标（黑屏板下只有指尖一圈极暗微光反馈，OLED 几乎不耗电）
- **单指轻点 / 长按 0.5 秒**：鼠标 **左键单击** / **右键菜单**
- **底部 `⌨️ 键盘`**：直接打中英文、敲终端命令，带 `回车 ⏎`、`退格 ⌫`、`Tab`、`Esc` 和 **上下滚轮翻页**
- **底部 `⌥ 唤醒 AI` / `⏹ 打断`**：唤醒或打断电脑语音助手（如果之前点了 `🔇 静音`，按唤醒会自动帮你开麦，不用切两次）
- **右下角固定同位置 `🔒 揣兜` ↔ `🔓 解锁`**：上锁与解锁按钮严丝合缝在同一坐标，从兜里摸出来不用看屏幕就能盲解；揣兜锁定时双击屏幕中间虚线圆圈也能盲按唤醒 AI

---

## 🧪 本地开发与自测

```bash
python3 -m unittest discover -s tests -v
```

仓库内包含 C11 全双工环形缓冲重采样、自研零依赖 Apple ARD Security Type 30（DH + MD5 + AES-128）锁屏认证、ZRLE / Zlib 帧解码（C11 & Java 双实现）、内网 IPv4/IPv6 白名单门禁及 P2P 协议端到端单测。
