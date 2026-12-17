# Pocket Mac HUD 🕶️💻 (v0.3.0)

[English](./README_EN.md) | **简体中文**

> **一句话目标**：把家里的 Mac 桌面实时投进你眼前的 AR 眼镜里，让你双手插兜走在街上，光靠嘴跟家里的 `Skydive` 实时对话，就能眼睁睁看着它替你操控电脑干完所有活。

你所有的本地代码、软件、浏览器登录态和隐私数据 **100% 留在家里那台 Mac 上**。  
`v0.3.0` 已升级为 **「零自研维护负担 · 100% 全官方开源大版本组合」** —— 不魔改任何客户端源码，所有核心软件直接跟随全球开源主线一键升级，同时通过 **双虚拟声卡物理收放分家** 彻底消灭回声与 AI 自激！

> 📦 **分支说明**：
> - **`main` 主干（当前默认）**：轻量开箱即用版，内置 Mac 一键全装 `Brewfile`、一键后台总开关、出发前 3 秒体检脚本与安卓免谷歌直装 APK 拉包脚本。
> - **[`opensource-stack` 分支](https://github.com/xinna2001/pocket-mac-hud/tree/opensource-stack)**：完整集成底层 **7 大官方开源上游仓库（Git Submodules）** 源码索引与一键拉取脚本。

---

## 一、全链路 7 节点最优架构（0 自研代码 · 全双工无回声）

```text
【眼睛看】 家里 Mac 整屏桌面 ──(Sunshine ➔ Moonlight)──> XREAL 1 Pro+ 眼镜（1080p 60/120帧）
【耳朵听】 Skydive 语音回答  ──(BlackHole 16ch ➔ Sunshine ➔ Moonlight)──> 你的蓝牙耳机
【张嘴说】 你的蓝牙耳机麦克风 ──(SonoBus ➔ BlackHole 2ch)──> 家里 Mac 上 Skydive 的麦克风输入口
【盲按控】 食指蓝牙指环（可选）──(Right Option 唤醒 / 双击 Esc 急停)──> Skydive 原生热键
```

| 节点环节 | 最优选定方案 | 承担职责与避坑要点 |
| :--- | :--- | :--- |
| 1. **眼前显示** | **XREAL 1 Pro+**（近视加配可拆卸内框镜片） | 内置 X1 芯片（原生 `3DoF` 悬停 + 走路 **侧边小窗**）+ 三档电致变色墨镜档，户外看清代码小字。瞳距 **57–66mm 选 M 码**，**66–75mm 选 L 码** |
| 2. **口袋主机** | • **无 DP 手机省钱组合**：`红米 K80 至尊版`（开 5G 热点）+ **`Beam Pro Wi-Fi 版（必选 8G+256G）`**<br>• **旗舰直连**：支持 `USB-C DP` 的旗舰手机 | 红米 K 系列 C 口为 `USB 2.0` 无视频针脚，直插必黑屏！搭配 **Beam Pro 8G+256G 版**（确保后台同时保活 `Tailscale` + `SonoBus` + 前台 `Moonlight` 不杀后台）最稳 |
| 3. **收音与盲按** | **降噪蓝牙耳机** + **¥20 蓝牙翻页小指环（可选）** | 耳机连在 Beam Pro 上实时对话；指环绑定 `Right Option`（唤醒 Skydive）与 `Esc`（双击原生急停），全程不掏手机 |
| 4. **异地组网** | 官方原版 **[Tailscale](https://tailscale.com/)**（备选国产开源 **[EasyTier](https://easytier.cn/)**） | 利用国内 5G 与家宽原生 IPv6 自动点对点加密直连，出门在外秒连家里电脑 |
| 5. **画面与听音** | 官方开源 **[Sunshine](https://github.com/LizardByte/Sunshine)**（Mac）+ **[Moonlight](https://moonlight-stream.org/)**（兜里） | 整屏桌面采集（完美兼容 Skydive 防截屏悬浮气泡）+ 10ms 级超低延迟 |
| 6. **麦克风回传** | 官方开源 **[SonoBus](https://sonobus.net/)** + **[BlackHole 2ch & 16ch](https://existential.audio/blackhole/)** | 15ms 级实时把耳机真声音灌入家里 Mac 麦克风，收放双管物理隔离 **0 回声** |
| 7. **大脑与挂机** | **ChatGPT `Skydive`**（或开源 **[OpenSkydive](https://github.com/Anil-matcha/open-skydive)**）+ **¥15 显卡欺骗器** | 插上欺骗器合盖断电防窥、锁死 `16:9` 满屏；电脑物理喇叭 100% 静音防偷听 |

---

## 二、运行形态透明交底（电脑和手机上分别跑什么？）

因为采用 **「100% 官方正版软件组合、零魔改客户端」** 路线，两端实际运行形态如下：

- **家里电脑端（Mac）**：底层由 **`Tailscale` + `Sunshine` + `SonoBus` + `Skydive`** 配合运行 —— 本仓库已封装好 **1 条总启动命令**（`bash scripts/start-mac-hud.sh`），敲一行即可把所有后台服务同时拉起！
- **随身端（Beam Pro / 手机）**：安装 **3 个免谷歌官方 App**（运行 `bash scripts/fetch-android-apks.sh` 一键下载齐全）：
  1. `Tailscale`（点 Connect 后退后台常驻，管跨网直连）；
  2. `SonoBus`（连上家里 Mac 后退后台常驻，管实时传麦克风）；
  3. `Moonlight`（**唯一留在前台的 App**，插上眼镜全屏显示家里电脑桌面）。

---

## 三、三步极速上手（10 分钟配完，永久免维护）

### 第 1 步：一键装齐家里 Mac 端全部软件
打开家里 Mac 终端运行：
```bash
git clone https://github.com/xinna2001/pocket-mac-hud.git
cd pocket-mac-hud
bash scripts/setup-mac.sh
```
> 该脚本会自动开启 **插电永不休眠**（随时可用 `bash scripts/restore-mac.sh` 恢复），并通过 [`Brewfile`](./Brewfile) 一键安装官方原版 `Tailscale`、`Sunshine`、`SonoBus`、`BlackHole 2ch`、`BlackHole 16ch` 与 `BetterDisplay`。

### 第 2 步：配置「进出音双管隔离」（只设一次，彻底告别回声！）
为什么装两个 `BlackHole`？因为如果进音和出音共用同一根虚拟管道，你会听到自己的回音，且 AI 会听见自己说话导致卡壳。按下面两行分家即可 **100% 零回声 + 家里电脑物理静音防偷听**：

```text
【进音专管：BlackHole 2ch】 街上说话 ➔ SonoBus (输出选 BlackHole 2ch) ➔ Skydive (麦克风输入选 BlackHole 2ch)
【出音专管：BlackHole 16ch】 AI 说话  ➔ 系统声音输出选 BlackHole 16ch ➔ Sunshine (音频源选 BlackHole 16ch) ➔ 耳机
```

### 第 3 步：一键拉取安卓安装包并启动体检
1. 在 Mac 上一键拉取最新安卓免谷歌直装包（自动存入 `dist/android-apks/`，直接传进 Beam Pro / 红米安装）：
   ```bash
   bash scripts/fetch-android-apks.sh
   ```
2. 一键拉起 Mac 全部后台并执行出发前 3 秒体检：
   ```bash
   bash scripts/start-mac-hud.sh
   bash scripts/doctor-mac.sh
   ```

---

## 四、周末真机实测指南（分场景直接测！）

1. **去线下店试眼镜（如北京陶朱新造局体验店）**：
   - 直接带上你的 **MacBook + 蓝牙耳机**，在店里把样机 `XREAL One Pro` 的 Type-C 线插到你自己的 MacBook 上（即插即亮，无需装任何串流软件）；
   - 打开 Mac 上的 `Skydive` 戴耳机直接说话，现场即可 100% 验证 **「悬浮电脑桌面边缘小字清晰度 + 侧边小窗走路防抖 + 语音实时动鼠标干活」**！
2. **测全套无线异地操控（还没买眼镜也能用「Mac + 红米手机」先跑通！）**：
   - 把配好的 Mac 放在家里或桌上连 Wi-Fi，红米手机关掉 Wi-Fi **纯开 5G 流量**；
   - 红米挂上 `Tailscale` + 后台 `SonoBus` + 前台 `Moonlight`，戴上蓝牙耳机直接说话 —— 当场验证跨网延迟、无回声双向通话和 `Skydive` 操控全流程！

---

## 五、附：保留组件与自动化测试

- *可选历史组件*：`companion/` 目录下仍保留 `v0.2.0` 零依赖网页遥控器（`bash scripts/start-companion.sh`），供需要浏览器 `SIGSTOP` 进程冻结面板的极客按需选用。
- 运行仓库全套脚本与服务自检测试：
  ```bash
  python3 -m unittest discover -s tests -v
  ```

## License

[MIT](./LICENSE)
