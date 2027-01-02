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

做 `ARMux` 的起因特别简单：**不想每天十几个小时驼着背、僵在工位椅子上死盯笔记本屏幕了。**

现在一副 70~80 克的 USB-C AR 眼镜（XREAL、Rokid、雷鸟、VITURE 都行）插在手机上就能投出眼前大屏，我就琢磨着把自己日常用 Mac 写代码、盯 Agent 的工作流彻底改造成「能站着、能躺着、能边溜达边干活」的样子：

1. **眼前是 100% 铺满的电脑桌面**：手机插上 AR 眼镜直接输出独立的 `1920×1080` 横屏 Mac 桌面（不是那种左右留两大块黑边的竖屏手机镜像窄条）。
2. **手机变成一块纯黑不发光的「盲操触控板」**：画面交给眼镜看，手机屏幕自动压成 `#000000` 纯黑省电态。单指滑是动鼠标、轻点是左键、长按是右键；想把手机塞进裤兜走路时，点一下右下角的 **`🔒 揣兜`**，**只有手机屏幕黑屏锁死防误触，头显里的电脑画面依然常亮丝滑**；掏出来在**右下角一模一样的位置**盲点 **`🔓 解锁`** 就能接着滑。
3. **戴着蓝牙耳机、或者干脆只戴 AR 眼镜都能动嘴使唤 AI**：自动桥接电脑媒体音与双向语音（双虚拟声卡隔离，零回声），戴蓝牙耳机时走耳机，不戴耳机时直接从 USB-C AR 眼镜腿上的扬声器出声、对着麦克风就能回话，按一下 **`⌥ 唤醒 AI`** 边走边聊。
4. **0 亮度防窥 + 断开亮一下锁屏页确认平安**：手机连上的瞬间，桌上的 Mac 物理屏幕自动压成 **0 亮度全黑**（哪怕原来锁着屏也能远程输密码直接进桌面）；点断开的时候，Mac **先黑屏秒锁，紧接着自动恢复亮度点亮一下锁屏界面**，让你一眼确认电脑是正经锁好了、不是死机黑屏了。

名字叫 **`ARMux`**（`AR` + `Multiplexer`），干的就是这一件事：**一根线插上眼镜，把桌面高刷画面、双向音频和裤兜盲操触控合在一个小工具里。**

---

## 🏢 关于「个人版」和「企业安全合规版」（欢迎各路大厂同僚提 PR！）

平时连自己的私人电脑，直接无脑装 **个人版（`v1.6.3`）** 就行——内置了跨网 P2P 穿透和 `60~120fps` 硬件推流，出门在外用 5G 流量也能丝滑连回家里的 Mac。

但问题来了：**个人版里带的穿透工具和第三方推流服务，放到正经公司的办公电脑上基本属于踩安全红线，根本没法用。**  
为了让打工人在公司也能合法合规地保护颈椎，我专门把所有穿透组件和第三方推流全剃干净，单独做了一套纯内网直连的 **企业安全合规版（`ARMux-Safe`）**。

不过实话实说——**因为作者本人目前在字节底层打工 😂，手头只有自己工位这套环境能真机验证，所以目前只搓了 `ARMUX-Safe`（`voice-v1.8.6`，连的时候打开飞连就能直接用，蓝绿双图标包名独立，可以跟个人版装在同一台手机里上下班切换）**。

非常欢迎鹅厂、阿里、美团、快手、华子、外企等各厂打工同僚 **踊跃提 PR，一起补齐你们司的安全合规版适配**，祝大家早日实现工位颈椎自由！🙌

---

## ⚡ 三步快速上手

### 第 1 步：Mac 端一行命令装好服务端

在你自己的私人 Mac 终端里运行（自动配好音频驱动、服务和桌面 App）：

```bash
curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.3/install-mac.sh | bash
```

> 💡 **`ARMUX-Safe-1.8.6`（`voice-v1.8.6`）**：连接时打开飞连即可使用，Mac 端一键安装：
> ```bash
> curl -fsSL https://github.com/xinna2001/armux/releases/download/voice-v1.8.6/install-safe-mac.sh | bash
> ```

### 第 2 步：手机端装上客户端（iPhone 15~17 USB-C / 支持 DP 视频输出的安卓机）

- **安卓手机**：直接去 **[Releases 页面](https://github.com/xinna2001/armux/releases)** 下载对应的 `.apk` 安装即可，后续发新版支持 App 内一键更新。
- **iPhone（建议先看一眼避坑图文指南）**：
  1. 在家里的私人电脑上用 **[iloader](https://github.com/nab138/iloader/releases/latest)** 给手机刷一次 **[SideStore](https://github.com/SideStore/SideStore/releases)** 并导入 `.ipa`，以后覆盖升级和每 7 天续签直接在手机连任意 Wi-Fi 时免电脑完成。
  2. ⚠️ **SideStore 0.7.0 最新避坑**：遇到苹果下架 `LocalDevVPN`、配对文件未激活或登录 Apple ID 报 `404` 时，直接照这份红框截图点就行：  
     👉 **[📸 点此查看：《iPhone SideStore 免电脑激活、VPN 平替与登录 404 红框图文指南》](./docs/sidestore-ios-guide.md)**

### 第 3 步：连上电脑，插上眼镜，揣进兜里走人

1. 打开手机上的 `ARMux`，填入 Mac 窗口上显示的连接码和锁屏密码（填一次本机自动记住），点 **`一键连接`**；
2. 把 AR 眼镜插进手机底部 USB-C 口 —— **眼镜秒出满屏电脑画面**（顶栏可随时切换 `🖥️ 满屏` / `📐 等比`），桌上 Mac 物理屏幕瞬间变黑；
3. 点右下角 **`🔒 揣兜`** 把手机丢进裤兜，边溜达边干活；用完点 **`✕ 断开`**，电脑自动锁屏并点亮锁屏页确认安全锁定。

---

## 🖐️ 手机纯黑触控板手势小抄

- **单指滑动**：移动电脑鼠标光标（纯黑省电画布，60fps 丝滑跟手）
- **单指轻点 / 长按 0.5 秒**：鼠标 **左键单击** / **右键菜单**
- **底部 `⌨️ 键盘`**：输入中英文、终端命令，带 `回车 ⏎`、`退格 ⌫`、`Tab`、`Esc` 和 **上下滚轮翻页**
- **底部 `⌥ 唤醒 AI` / `⏹ 打断`**：一键唤醒纯语音会话或彻底收起语音面板
- **右下角固定同位置 `🔒 揣兜` ↔ `🔓 解锁`**：上锁与解锁按钮严丝合缝在同一坐标，盲操秒解；揣兜锁定时双击屏幕中间虚线圆圈也能盲按唤醒 AI

---

## 🧪 本地开发与自测

```bash
python3 -m unittest discover -s tests -v
```
