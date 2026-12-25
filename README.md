<div align="center">

# 🕶️ ARMux

**合上电脑屏幕，把手机黑屏塞进裤兜，戴副 80g 的 AR 眼镜边溜达边跟 AI 写代码。**

[![下载最新版 Releases](https://img.shields.io/github/v/release/xinna2001/armux?include_prereleases&label=%F0%9F%93%A6%20%E4%B8%8B%E8%BD%BD%E5%AE%89%E8%A3%85%E5%8C%85%20(Releases)&style=for-the-badge&color=10b981)](https://github.com/xinna2001/armux/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/xinna2001/armux/build-release.yml?branch=main&label=CI&style=for-the-badge)](https://github.com/xinna2001/armux/actions)

**[📦 去 Releases 下载三端安装包](https://github.com/xinna2001/armux/releases)** · **[📸 iPhone SideStore 登录 404 / 配对避坑图文指南](./docs/sidestore-ios-guide.md)** · **[English](./README_EN.md)**

<br/>

<img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="920" alt="ARMux iPhone 纯黑触控板与同位置揣兜防误触锁实机交互" />

</div>

---

## 💬 为什么要折腾这个东西？

做 `ARMux` 的起因特别简单：**不想每天十几个小时驼着背、僵在椅子上死盯笔记本屏幕了。**

现在一副 70~80 克的 USB-C AR 眼镜（XREAL、Rokid、雷鸟、VITURE 都行）插在手机上就能投出眼前大屏，我就把自己日常用 Mac 写代码、盯 Agent 的工作流改造成了「能站着、能躺着、能边溜达边干活」的样子：

1. **眼前是 100% 铺满的电脑桌面**：手机插上 AR 眼镜直接输出独立的 `1920×1080` 横屏 Mac 桌面（不是左右留大黑边的竖屏手机镜像窄条）。
2. **手机变成一块纯黑不发光的「盲操触控板」**：画面交给眼镜看，手机屏幕自动压成 `#000000` 纯黑省电态。单指滑是动鼠标、轻点是左键、长按是右键；想把手机塞进裤兜走路时，点一下右下角的 **`🔒 揣兜`**，**只有手机屏幕黑屏锁死防误触，头显里的电脑画面依然常亮丝滑**；掏出来在**右下角一模一样的位置**盲点 **`🔓 解锁`** 就能接着滑。
3. **戴着蓝牙耳机或直接用 AR 眼镜动嘴使唤 AI**：自动桥接手机端麦克风与音频输出（双虚拟声卡隔离，零回声），支持佩戴蓝牙耳机或直接用 USB-C AR 头显镜腿扬声器收听电脑声音与语音对话，按一下 **`⌥ 唤醒 AI`** 就能跟电脑上的语音助手边走边聊。
4. **0 亮度隐私防窥与断连即锁屏**：手机连上的瞬间，桌上的 Mac 物理屏幕自动压成 **0 亮度全黑**（就算原来锁着屏也能远程输密码直接进桌面）；点断开或拔掉眼镜，Mac **立即锁屏并自动恢复锁屏页亮度确认状态**。

名字叫 **`ARMux`**（`AR` + `Multiplexer`），干的就是这一件事：**一根线插上眼镜，把桌面高刷画面、双向音频和裤兜盲操触控合在一个小工具里。**

---

## ⚡ 三步快速上手

### 第 1 步：Mac 端一行命令装好服务端

在你自己的私人 Mac 终端里运行（自动配好音频驱动、服务和桌面 App）：

```bash
curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.3/install-mac.sh | bash
```

> 💡 **字节合规版（`voice-v1.7.0`）**：连接时打开飞连即可使用（前往 [Releases](https://github.com/xinna2001/armux/releases/tag/voice-v1.7.0) 下载安装包）。

### 第 2 步：手机端装上客户端（iPhone 15~17 USB-C / 支持 DP 视频输出的安卓机）

- **安卓手机**：直接去 **[Releases 页面](https://github.com/xinna2001/armux/releases)** 下载对应的 `.apk` 安装即可，支持 App 内一键检查更新。
- **iPhone（建议先看避坑图文指南）**：
  1. 在电脑上用 **[iloader](https://github.com/nab138/iloader/releases/latest)** 给手机刷一次 **[SideStore](https://github.com/SideStore/SideStore/releases)** 并导入 `.ipa`，后续覆盖升级和每 7 天续签直接在手机 Wi-Fi 下免电脑完成（个人版蓝图标与合规版绿图标包名独立，可同机共存）。
  2. ⚠️ **SideStore 0.7.0 最新避坑**：遇到苹果下架 `LocalDevVPN`、配对文件未激活或登录 Apple ID 报 `404` 时，直接照这份红框截图点即可：  
     👉 **[📸 点此查看：《iPhone SideStore 免电脑激活、VPN 平替与登录 404 红框图文指南》](./docs/sidestore-ios-guide.md)**

### 第 3 步：连上电脑，插上眼镜，揣进兜里走人

1. 打开手机上的 `ARMux`，填入 Mac 窗口上显示的连接码和锁屏密码（填一次本机自动记住），点 **`一键连接`**；
2. 把 AR 眼镜插进手机底部 USB-C 口 —— **眼镜秒出满屏电脑画面**（顶栏可随时切换 `🖥️ 满屏` / `📐 等比`），桌上 Mac 物理屏幕瞬间变黑；
3. 点右下角 **`🔒 揣兜`** 把手机丢进裤兜，边溜达边干活；用完点 **`✕ 断开`**，电脑自动锁屏并点亮锁屏界面确认安全锁定。

---

## 🖐️ 手机纯黑触控板手势小抄

- **单指滑动**：移动电脑鼠标光标（纯黑省电画布，支持 60fps 丝滑跟随）
- **单指轻点 / 长按 0.5 秒**：鼠标 **左键单击** / **右键菜单**
- **底部 `⌨️ 键盘`**：输入中英文、终端命令，带 `回车 ⏎`、`退格 ⌫`、`Tab`、`Esc` 和 **上下滚轮翻页**
- **底部 `⌥ 唤醒 AI` / `⏹ 打断`**：一键唤醒纯语音会话或彻底收起语音面板
- **右下角固定同位置 `🔒 揣兜` ↔ `🔓 解锁`**：上锁与解锁按钮严丝合缝在同一坐标，盲操秒解；揣兜锁定时双击屏幕中间虚线圆圈也能盲按唤醒 AI

---

## 🧪 本地开发与自测

```bash
python3 -m unittest discover -s tests -v
```
