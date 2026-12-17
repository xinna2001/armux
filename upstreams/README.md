# Upstreams — 核心开源仓库挂载目录

本分支 (`opensource-stack`) 已将全链路用到的 **7 个官方开源项目** 以标准 Git Submodule 挂载于此：

| 子目录 | 官方上游仓库 | 在本方案中的角色 |
| :--- | :--- | :--- |
| `upstreams/sunshine` | `LizardByte/Sunshine` | Mac 端 1080p 60/120fps 整屏与音频串流服务端 |
| `upstreams/moonlight-android` | `moonlight-stream/moonlight-android` | Beam Pro / 安卓手机端超低延迟解码客户端 |
| `upstreams/sonobus` | `sonosaurus/sonobus` | 15ms 级跨网点对点实时麦克风原声回传 |
| `upstreams/blackhole` | `ExistentialAudio/BlackHole` | macOS 双虚拟声卡驱动 (`2ch` 进音 + `16ch` 出音物理隔离) |
| `upstreams/tailscale` | `tailscale/tailscale` | 跨 5G 与家庭宽带的 WireGuard 点对点加密组网 |
| `upstreams/easytier` | `EasyTier/EasyTier` | 国内复杂对称 NAT 环境免服务器组网备选方案 |
| `upstreams/open-skydive` | `Anil-matcha/open-skydive` | OpenAI `Skydive` 的免费开源本地语音控屏替代实现 |

### 一键拉取全部源码到本地
```bash
bash scripts/sync-upstreams.sh
```
