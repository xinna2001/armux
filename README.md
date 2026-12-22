<div align="center">

# 🕶️ ARMux

**手机 + AR 头显 + Mac = 戴在眼前的 AI 随身空间工作站**

把完整 Mac 电脑桌面实时投射进 **80g AR 眼镜**，手机纯黑熄屏揣进兜里，直接戴着蓝牙耳机通过 **OpenAI / 豆包 实时全双工语音** 边走边操控电脑写代码、看终端、改文档。

[![最新发布 Releases](https://img.shields.io/github/v/release/xinna2001/armux?include_prereleases&label=%F0%9F%93%A6%20%E7%82%B9%E6%AD%A4%E4%B8%8B%E8%BD%BD%E6%9C%80%E6%96%B0%E5%AE%89%E8%A3%85%E5%8C%85%20(Releases)&style=for-the-badge&color=10b981)](https://github.com/xinna2001/armux/releases)
[![构建状态](https://img.shields.io/github/actions/workflow/status/xinna2001/armux/build-voice-release.yml?branch=main&label=%E5%AE%89%E5%85%A8%E7%89%88%20CI&style=for-the-badge)](https://github.com/xinna2001/armux/actions)
[![个人版构建](https://img.shields.io/github/actions/workflow/status/xinna2001/armux/build-release.yml?branch=main&label=%E4%B8%AA%E4%BA%BA%E7%89%88%20CI&style=for-the-badge)](https://github.com/xinna2001/armux/actions)

**[📦 立即前往 Releases 下载三端安装包](https://github.com/xinna2001/armux/releases)** · [English README](./README_EN.md)

<br/>

<img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="920" alt="ARMux iPhone 17 纯黑空间触控板与右下角同位置揣兜防误触锁界面预览" />

</div>

---

## ✨ ARMux 是什么？（为什么叫 ARMux）

**`ARMux` = `AR`（增强现实头显）+ `Mux`（Multiplexer 多路合流器）** —— 将原本割裂的 **「电脑高清桌面画面」+「OpenAI 实时双向语音」+「手机纯黑防误触触控」** 三路信号合流进一副轻量化 AR 眼镜里：

```mermaid
flowchart LR
    G["🕶️ AR 头显眼镜\n眼前百寸 16:9 Mac 桌面"] <-->|"USB-C 一线直连\n独立双屏渲染"| P["📱 手机（纯黑揣兜）\nARMux 单软件中枢"]
    E["🎧 AirPods / 蓝牙耳机\n动嘴直接和 AI 对话"] <-->|"16kHz/24kHz\n零回声全双工"| P
    P <-->|"🏢 企业版：飞连内网\n🏠 个人版：自带跨网 P2P"| M["💻 Mac 电脑（0 亮度黑屏）\nOpenAI / Cursor / 终端全速运行"]
```

- **👀 眼前即电脑**：插上 XREAL / Rokid / 雷鸟 / VITURE 等 USB-C 头显，眼镜独立全屏显示你的 Mac 桌面，**手机屏幕自动变成纯黑 OLED 触控板 + 最低亮度揣进裤兜**（苹果 iPhone 与普通 DP 安卓手机原生支持，无需依赖三星 DeX）。
- **🎙️ 动嘴即操控**：内置 `BlackHole 2ch + 16ch` 零回声双声卡桥接，手机蓝牙耳机直接变身电脑上的远程麦克风与耳机，一键 `⌥ Right Option` 唤醒 **OpenAI Realtime / ChatGPT macOS / 豆包语音助手**，走路也能直接动嘴让 AI 写代码、跑测试。
- **🔒 锁屏即破壁，断开即回锁**：支持 **Apple ARD 远程锁屏解锁** —— 电脑处于系统锁屏界面也能远程输密一键进桌面；解锁瞬间自动把现场 Mac 物理屏幕压至 **0 亮度全黑**，拔下头显或点击断开 **自动恢复原亮度并立即重新锁屏**。

---

## 📦 一键下载安装（两套独立版本，按场景选择）

> [!IMPORTANT]
> 所有打包好的 `.pkg`（Mac）、`.apk`（安卓）、`.ipa`（iPhone）安装包均发布在 **[GitHub Releases 页面](https://github.com/xinna2001/armux/releases)**（注：GitHub 右侧栏下方的 `Packages` 是容器镜像区，下载软件请点上方的 **`Releases`** 或下方直达链接）。

| 维度 | 🏢 **ARMux 安全版**（`voice-v1.6.2` · 办公电脑推荐） | 🚀 **ARMux 个人版**（`v1.6.2` · 家里私人电脑推荐） |
| :--- | :--- | :--- |
| **适用电脑** | **公司办公 Mac**（严格遵守企业安全红线，纯净原生无网页端口） | **个人家里 Mac**（无企业网络限制，追求极致丝滑） |
| **跨网方式** | **0 内网穿透组件**（同办公 Wi-Fi 直连，外出配合官方 **飞连 VPN**） | **内置跨网 P2P 组网**（无需飞连，5G 流量随时直连回家） |
| **画面引擎** | **同网段内置 Apple ARD 原生 VNC + 跨飞连一键自动拉起飞书会议投屏** | **Sunshine + Moonlight 硬件 H.265**（1080p **60~120fps** 超高刷）+ **ARD 破锁屏** |
| **头显双屏黑屏** | ✅ iOS `.ipa` 与安卓 `.apk` 原生支持眼镜亮屏、手机纯黑触控板 + 同位置揣兜锁 | ✅ 支持手机自动最低亮度防误触锁 + 头显高刷全屏 |
| **安全与声卡闭环** | ✅ 按需切虚拟声卡与断连四重恢复 · 解锁秒压 **0 亮度** · 断开自动关飞书会议并 **重新锁屏** | ✅ 连接自动压 **0 亮度** · 支持一键 **断开并锁屏** |
| **手机免电脑升级** | ✅ iOS 内置 **`sidestore://` 一键覆盖更新** · 安卓内置 APK 一键升级 | ✅ iOS 内置 **`sidestore://` 一键覆盖更新** · 安卓内置 APK 一键升级 |
| **最新版下载** | **[👉 下载 ARMux 安全版 v1.6.2](https://github.com/xinna2001/armux/releases/tag/voice-v1.6.2)** | **[👉 下载 ARMux 个人版 v1.6.2](https://github.com/xinna2001/armux/releases/tag/v1.6.2)** |

### ⚡ Mac 端一行命令安装

- **安装企业安全版（办公 Mac）**：
  ```bash
  curl -fsSL https://github.com/xinna2001/armux/releases/download/voice-v1.6.2/install-safe-mac.sh | bash
  ```
  *(或从 [voice-v1.6.2 Release](https://github.com/xinna2001/armux/releases/tag/voice-v1.6.2) 下载 `ARMux-Safe-1.6.2-macos-arm64.pkg` 双击安装)*

- **安装个人高刷版（家里私人 Mac）**：
  ```bash
  curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.2/install-mac.sh | bash
  ```

---

## 🚀 极简三步上手（以 ARMux 安全版为例）

1. **电脑开启屏幕共享与辅助功能**：在办公 Mac 打开 `系统设置 -> 通用 -> 共享 -> 屏幕共享`（跨飞连使用飞书自动投屏时勾选一次 `辅助功能 -> ARMux`）。
2. **手机安装纯净原生 `ARMux` 客户端（支持手机端免电脑一键更新）**：
   - **iPhone（推荐 iPhone 15 ~ iPhone 17 USB-C 机型）**：用家里私人电脑装一次 `SideStore` 后导入 `ARMux-Safe-1.6.2-ios-arm64.ipa`（或通过个人开发者 `TestFlight` / `Feather` 纯手机直装；后续发新版直接在 `ARMux` 内点横幅即可唤起 `SideStore` 原地覆盖升级，无需再连电脑）；
   - **安卓手机**：直接安装 `ARMux-Safe-1.6.2-android-arm64.apk`（后续可在 App 内一键下载覆盖升级）。
   - *注：在公司办公 Wi-Fi / 同热点下直连内置 VNC；居家连公司跨飞连遇到 5900 端口受限时，点击卡片上的 **`📹 一键拉起 Mac 飞书会议投屏`** 即可自动共享桌面并保持手机纯黑触控板控制鼠标键盘。*
3. **一键连接，戴上头显开聊**：
   - 填入电脑显示的 **14 位连接码** 和 **Mac 锁屏密码**（本机自动记住，下次打开零输入），点击 **`🚀 一键连接`**；
   - 插上 AR 眼镜 -> **眼前秒出 Mac 桌面、手机变纯黑触控板、耳机接通 AI 语音、工位电脑屏幕瞬间 0 亮度黑屏**；
   - 收工拔掉眼镜或点 **`🔒 断开`** -> **工位电脑自动恢复预设亮度并立即锁屏**！

---

## 🍎 iPhone (iOS) 专属安装、操控与双版本共存指南

> [!TIP]
> **办公合规提醒**：`ARMux` 工作时全程通过无线网络（Wi-Fi / 飞连内网）连接电脑，手机 USB-C 口专门用于直插 AR 眼镜，**永远不需要把个人手机插到公司办公电脑上**。首次为 iPhone 安装 `.ipa` 时，请使用你**家里的私人电脑**操作一次，此后更新与续签均可 **100% 在手机本机无线完成**。

### 1. 首次安装四步走（私人 Mac / Windows + `iloader` + `SideStore`，仅需一次电脑）

1. **准备安装文件（存到家里私人电脑）**：
   - 下载一键刷入器 **[iloader](https://github.com/nab138/iloader/releases/latest)**（私人 Mac 选 `iloader_x.x.x_universal.dmg`，Windows 选 `.exe` 并确保装有苹果官方 iTunes 驱动）；
   - 下载 **[SideStore.ipa](https://github.com/SideStore/SideStore/releases)**（推荐 `0.7.0+` 最新版）以及本仓库 Releases 中的 **`ARMux-Safe-1.6.2-ios-arm64.ipa`**（和/或个人版 **`ARMux-1.6.2-ios-arm64.ipa`**）。
   - *Mac 首次打开小提示*：若提示「无法验证开发者」，在私人 Mac 终端执行 `xattr -cr /Applications/iloader.app` 后即可正常打开。
2. **插线一键刷入 `SideStore` 与 `ARMux`**：
   - 用数据线将 iPhone 连上家里私人电脑，在手机上点击 **「信任此电脑」**；
   - 打开 `iloader` 登录你自己的免费 Apple ID，点击 **`Install SideStore`**（自动装入 `SideStore` 并写入免电脑配对文件）；
   - 趁数据线连着，继续在 `iloader` 点击 **`Import IPA`**，选中 **`ARMux-Safe-1.6.2-ios-arm64.ipa`**（及按需选中 **`ARMux-1.6.2-ios-arm64.ipa`**）直接装入手机桌面。
3. **手机端激活与开启永久免电脑续签**：
   - 打开 iPhone `设置 -> 通用 -> VPN 与设备管理` 信任你的 Apple ID 开发者证书；打开 `设置 -> 隐私与安全性 -> 开发者模式` 并按提示重启；
   - 在苹果 **App Store** 免费安装 **`LocalDevVPN`**（或 `StosVPN`）并打开开关，首次进入 `SideStore` 刷新一次即可拔线收工。
4. **后续版本手机端一键覆盖升级（0 电脑）**：
   - 当 GitHub 发布新版本时，打开 iPhone 上的 `ARMux` 顶部会自动弹出 **`⬆️ 发现新版本 · 点击用 SideStore 一键更新`**，点击即可自动拉起本机 `SideStore` 原地覆盖安装（自动保留已记住的连接码与密码）！

### 2. iPhone 纯黑空间触控板与手势说明（不开语音 AI 也能完整操作 Mac）

- **自动/手动纯黑 OLED 省电触控**：插上 USB-C AR 眼镜自动进入 **眼镜独立 1080p 亮桌面 · 手机纯 `#000000` 像素断电触控板**（未插眼镜时也可点右上角 `🕶️ 黑屏` 手动切换）；
- **完整无线键鼠操控**：
  - **单指滑动**：实时移动电脑鼠标光标（黑屏板下带手指青绿微光涟漪反馈）；
  - **单指轻点 / 长按 0.5 秒**：分别对应鼠标 **左键单击** / **右键菜单**；
  - **底部 `⌨️ 键盘`**：发送中英文文本、终端指令，以及 `回车 ⏎`、`退格 ⌫`、`Tab`、`Esc`、`⬆️/⬇️ 滚轮翻页`；
  - **底部 `⌥ 唤醒 AI` / `⏹ 打断`**：一键触发电脑语音助手（若当前处于 `🔇 静音` 闭麦状态，点唤醒会 **自动解除静音**，绝不冲突）；
  - **右下角同位置 `🔒 揣兜` <-> `🔓 解锁`**：点击右下角 `🔒 揣兜` 立即冻结全屏触控防裤兜误触（揣兜时双击屏幕中央圆圈仍可盲按唤醒 AI）；掏出手机在 **右下角完全相同的位置** 点 `🔓 解锁` 秒回触控板！

### 3. 安全合规版 vs 个人版在 iPhone 上的区别与「双版本同机共存」

| 对比项 | 🏢 **iPhone 安全合规版** | 🚀 **iPhone 个人跨网版** |
| :--- | :--- | :--- |
| **安装包文件名** | `ARMux-Safe-1.6.2-ios-arm64.ipa` | `ARMux-1.6.2-ios-arm64.ipa` |
| **桌面图标配色** | 🟢 **翡翠绿霓虹头显面罩 + 天青声波柱**（墨绿底色） | 🔵 **冰川蓝霓虹头显面罩 + 电光紫声波柱**（深海蓝底色） |
| **桌面显示名 / App 内标题** | 桌面名 `ARMux` · 打开显示 **`🕶️ ARMux 安全版 v1.6.2`** | 桌面名 `ARMux` · 打开显示 **`🕶️ ARMux 个人版 v1.6.2`** |
| **底层包名 (Bundle ID)** | `com.pockethud.voice.ios`（`phudvoice://`） | `com.pockethud.personal.ios`（`pockethud://`） |
| **能否同时装在一台 iPhone？** | ✅ **完全可以同时安装共存！** 两者包名独立互不覆盖，且 `SideStore`（1）+ 安全版（2）+ 个人版（3）刚好满足苹果免费 Apple ID 的 **3 应用同时激活上限**。 | ✅ 白天在公司点 **绿图标** 连办公 Mac，晚上回家或异地 5G 点 **蓝图标** 配合 Moonlight 连私人 Mac！ |

---

## 🧪 本地开发与自动化测试

```bash
python3 -m unittest discover -s tests -v
```

涵盖 C11 全双工环形缓冲重采样、Apple ARD Security Type 30（Diffie-Hellman + MD5 + AES-128-ECB）锁屏认证、ZRLE / Zlib 帧缓冲解码（C11 & Java 双引擎）、内网 IPv4/IPv6 ACL 校验以及双节点 P2P 端到端测试。
