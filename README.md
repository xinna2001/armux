# Pocket Mac HUD 🕶️💻

[English](./README_EN.md) | **简体中文**

> **把 Mac 丢在家里 24 小时待命，出门只戴一副 80g 的 AR 眼镜 —— 走到哪里眼前都悬着你家里的本地桌面，张嘴说话让 AI 干活，手指在兜里随时 0.01 秒物理急停。**

你所有的本地代码、软件、浏览器登录态和隐私数据 **100% 留在家里那台 Mac 上**。本仓库同时提供 **两套完整落地方案**（按个人喜好任选其一）：

- **方案一（省心商业版）**：`Tailscale` + **`Jump Desktop`** —— 单 App 搞定画面、虚拟麦克风透传与黑屏触控板，免折腾开箱即用。
- **方案二（全免费极客开源版 · v0.2.0 新增）**：`Tailscale` + 免费开源游戏串流顶流 **`Moonlight + Sunshine`** + 本仓库自研 **`Pocket HUD Companion`（`companion/server.py`）** —— 零软件付费、超低画面延迟，自带 **纯黑 OLED 盲操网页 + 16kHz 语音直传 + macOS 内核级 `SIGSTOP` 进程冻结硬急停**（0.01 秒把 AI 冻在原地，比按 `Esc` 更彻底！）。

---

## 一、全链路架构

```text
[嘴边 AirPods Pro] ──蓝牙──> [兜里的 DP 手机 / Beam Pro] ──USB-C(DP)──> [脸上的 XREAL 1 Pro+]
                                        │  ▲
               (实时语音流 + 物理急停键) │  │ (1080p 60/120fps 画面回传)
                                        ▼  │
            【 方案一: Jump Desktop  |  方案二: Moonlight + 本仓 Companion 】
                                        │  ▲
                                        ▼  │
         [ 24h 留守家里的 Mac：插电防休眠 + 虚拟显示器/欺骗器 + Skydive 语音 Agent ]
```

---

## 二、硬件准备与机型避坑（最关键一步！）

| 组件 | 推荐方案 | 解决什么问题 & 避坑指南 |
| :--- | :--- | :--- |
| **1. AR 眼镜（必需）** | **XREAL 1 Pro+** | 内置 X1 芯片（原生 3DoF 悬停 + 侧边小窗）与电致变色镜片。瞳距 **57–66mm 选 M 码**，**66–75mm 选 L 码** |
| **2. 随身终端（按你现有手机二选一）** | • **手机直连**：iPhone 15/16/17 系列（不含 16e），或华为/vivo/OPPO/荣耀/三星旗舰（C 口须支持 `DP 视频输出`）<br>• **无 DP 手机救场神装**：**XREAL Beam Pro（Wi-Fi 版约 ¥799 / 5G 版）** | **红米 K 系列（如 K80 至尊版）及部分小米标准版必看**：这类机型虽然芯片和电池极强，但底部 C 口为 `USB 2.0` **无视频输出针脚**，直插眼镜会黑屏！<br>👉 **最优解**：买一台 **¥799 的 Beam Pro Wi-Fi 版** 插眼镜揣左兜，红米大电池手机开 **5G 个人热点** 揣右兜 —— 比买插卡版立省上千元，主力手机还能自由扫码接电话，且保留 6.5 寸触控急停屏！ |
| **3. 收音耳机（必需）** | **AirPods Pro**（或任意降噪蓝牙耳机） | 连在随身终端上，街头风噪/地铁嘈杂环境下保障语音识别率 |
| **4. 显卡欺骗器（长期挂机强烈推荐）** | **HDMI / Type-C 虚拟显示器欺骗器（约 ¥15）** | 临时在家开盖试玩可不买；**出门一整天或出差必插** —— 支持合盖防尘防碰不断联、家里物理屏幕 100% 断电防窥、原生输出 `1920×1080 (16:9)` 无刘海满屏 |

---

## 三、第 1 步（公共底座）：改造家里的 Mac（5 分钟）

1. 插好电源（长期外出建议插上网线与虚拟显示器欺骗器）。
2. 打开家里 Mac 终端，克隆本仓库并运行一键防休眠脚本：
   ```bash
   git clone https://github.com/xinna2001/pocket-mac-hud.git
   cd pocket-mac-hud
   bash scripts/setup-mac.sh
   ```
   *(随时可运行 `bash scripts/restore-mac.sh` 恢复系统默认电源策略。)*
3. 在 `系统设置 -> 锁定屏幕` 中关闭居家自动锁屏密码；推荐用免费版 **BetterDisplay** 将输出分辨率固定为 **`1600×900 HiDPI`** 或 `1920×1080`。
4. 在家里 Mac 与随身终端（手机或 Beam Pro）均安装登录免费的 **[Tailscale](https://tailscale.com/)**，拿到家里 Mac 的 `100.x.x.x` 内网直连 IP。
5. 在家里 Mac 安装语音控屏 AI（二选一）：
   - **官方版**：安装 ChatGPT macOS 客户端开启 **Skydive**；
   - **开源免费版**：安装 **[OpenSkydive](https://github.com/Anil-matcha/open-skydive)**（支持直接复用本机 `Claude Code` / `Codex CLI` 或任意 API Key）。

---

## 四、第 2 步（二选一）：打通画面、语音与口袋急停

### 🅰️ 方案一：Jump Desktop 一体化商业方案（最省心）

1. **家里 Mac**：安装免费的 **[Jump Desktop Connect](https://jumpdesktop.com/connect/)**，勾选安装 **Audio & Microphone** 驱动，授予「屏幕录制」与「辅助功能」权限；在 Mac `系统设置 -> 声音 -> 输入` 中选择 **`Jump Desktop Microphone`**。
2. **随身终端（手机 / Beam Pro）**：安装 **Jump Desktop** 登录同一账号，在连接设置中打开 **Microphone**。
3. **配置急停键**：在 Jump Desktop 顶部快捷栏固定 **`[唤醒说话]`（`Right Option`）** 与 **`[物理急停]`（`Esc`）**，插上眼镜即可黑屏揣兜出门。

---

### 🅱️ 方案二：开源 `Moonlight` + 本仓自研 `Pocket HUD Companion`（全免费 · 内核级硬急停）

无需购买商业远控软件，也无需折腾 macOS 虚拟声卡驱动：

1. **高清画面层（免费开源）**：
   - 家里 Mac 安装 **[Sunshine](https://github.com/LizardByte/Sunshine)**；
   - 随身终端（手机或 Beam Pro）安装 **[Moonlight](https://moonlight-stream.org/)**，输入家里 Mac 的 Tailscale IP 配对连接 —— 插上 XREAL 1 Pro+ 即享 1080p 60/120fps 极致低延迟满屏桌面。
2. **启动本仓自研「语音直传 + SIGSTOP 硬急停」伴侣服务**：
   在家里 Mac 终端运行（纯 Python 3 标准库实现，**零第三方依赖**）：
   ```bash
   bash scripts/start-companion.sh
   ```
   终端会自动打印带安全鉴权 Token 的随身控制面板地址：
   `http://<你的Mac-Tailscale-IP>:8787/?token=xxxx`
   *(提示：如需在手机浏览器开启长按原生 16kHz 麦克风录音，在 Mac 终端顺手跑一行 `tailscale serve --bg 8787` 即可自动获得免配置的 HTTPS 安全域名；纯 HTTP 下也可直接调用手机键盘自带语音听写，准确率极高！)*
3. **随身终端打开纯黑盲操面板**：
   - 在手机或 Beam Pro 浏览器打开上述地址（可「添加到主屏幕」全屏运行，配合安卓分屏/小窗与 Moonlight 同开，或单独用手机当遥控器）：
     - **上半屏 55% 超大盲按急停区**：手指伸兜里一按，**0.01 秒向家里 AI 进程树发送 `SIGSTOP` 冻结信号 + 双击 `Esc`**，AI 瞬间冻住一毫米都动不了！耳机同步响起急停提示音 + 机身震动确认；随后可随时点 **「▶️ 恢复运行 (`SIGCONT`)」** 或 **「✖ 彻底终止」**。
     - **支持实体键与蓝牙指环急停**：自动监听 `Escape`、`PageDown`、音量减键与 ¥20 蓝牙翻页指环按键。
     - **下半屏语音派活区**：按住说话直传 16kHz WAV 音频文件给 `openskydive --voice-file`，或点输入框用手机系统语音输入秒发指令。

---

## 五、出门佩戴的两种黄金姿态

直接按 **XREAL 1 Pro+** 镜腿物理按键一秒切换：

| 场景 | 电致变色档位 | 眼镜空间模式（双击 X 键） | 实际体验 |
| :--- | :--- | :--- | :--- |
| **边走路 / 买咖啡边干活** | **最透档** | **侧边小窗（Side View）** | Mac 桌面缩小悬在视野右上角，正前方完全透明看路；动嘴派活，余光盯屏，手在兜里随时待命急停 |
| **坐高铁 / 咖啡馆深度办公** | **最暗墨镜档** | **空间悬停（Anchor 3DoF）** 或 **超宽带鱼屏** | 眼前立起百寸纯黑底高清本地桌面，旁人只看到你戴墨镜休息，彻底防窥 |

---

## 六、开发者自测（验证 Companion 服务）

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
