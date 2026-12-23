# 📸 iPhone 装包避坑实录：SideStore 0.7.0 免电脑激活、VPN 下架平替与登录 404 红框图文指南

> **为什么写这篇（2026 年 12 月真机踩坑实测）**  
> 最近在 iPhone 上用 `iloader` + `SideStore 0.7.0` 免电脑安装 `.ipa` 时，刚好撞上三连坑：① 原先教程里的 **`LocalDevVPN` / `StosVPN` 刚从 App Store 下架**；② 明明导了配对文件却一直弹 **`No valid pairing file has been loaded`**；③ 登录 Apple ID 一路报 **`503` / `401` / `-29004` / `HTTP 404`**。  
> 在官方发新版彻底修好前，直接照下面 **4 张实机红框图** 点，全程不用再连电脑，3 分钟就能跑通。

**[⬅️ 返回 ARMux 主页](../README.md)**

---

## 一、代替已下架的 LocalDevVPN（打通本地回环隧道）

`LocalDevVPN` 下架后，直接去 App Store 免费下载开源客户端（只需在**装包或每 7 天续签的那十几秒**打开，平时关着就行，不耗电也不影响正常上网）：
- **国区 App Store 直接免费下**：**[AmneziaWG](https://apps.apple.com/cn/app/amneziawg/id6478942365)**（自带中文，原生支持 WireGuard 配置）
- **外区 App Store 可下**：**WireGuard**（开发者 `WireGuard LLC`）或手头已有的 **Shadowrocket / Stash / Loon**

照下图红框做一次：

<p align="center">
  <img src="./assets/sidestore/01-vpn-wireguard-emproxy.png" width="940" alt="步骤一：导出 WireGuard 配置并开启 EMProxy 本地回环" />
</p>

1. 进 `SideStore -> Settings -> User Customizations`：点 **`Export WireGuard Config`** 存下 `SideStore.conf`，并打开下方 **`EMProxy (WireGuard) Server`** 开关（按提示重启一次 `SideStore`）。
2. 打开 **AmneziaWG / WireGuard** 导入刚存的 `SideStore.conf` 并打开开关；回 `SideStore -> Connection Config` 看到绿色 **`Reachable: Yes`** 即打通。

---

## 二、解决 `No valid pairing file has been loaded`（不用重插电脑！）

只要首次在个人电脑上跑过一次 `iloader`，配对文件其实**已经在你手机沙盒里了**，报错只是因为 `SideStore 0.7.0` 默认没选协议（显示 `None`）：

<p align="center">
  <img src="./assets/sidestore/02-pairing-file-activate.png" width="940" alt="步骤二：长按 Remote Pairing File 激活配对文件" />
</p>

1. 进 `Settings -> Pairing File Management`，**手指按住最底下的 `Remote Pairing File` 长按 1 秒**（别轻点，长按才出隐藏菜单）。
2. 先点 **`Import / Replace File`**（选中手机「文件」`我的 iPhone -> SideStore` 里的 `PairingFile_RemoteRP.plist`，建议顺手在「文件」App 里拷贝备份一份），再长按一次点 **`Set as Preferred`**。
3. **保持本地 VPN 开着，从手机底部上滑把 `SideStore` 彻底划掉重启** —— 重开后看到 `rppairing` 和 `Active + Preferred` 就彻底稳了（若弹 `ambiguous` 提示框直接点 `OK` 忽略）。

---

## 三、解决 Apple ID 登录报 `503` / `401` / `-29004` / `404`（第一步：换对节点 + 先重置）

苹果近期收紧了 `gsa.apple.com` 校验，本机默认 `On-Device Anisette` 会报 `401`，选错节点或顺序颠倒则会弹 `-29004` 或 **`HTTP 404`**：

<p align="center">
  <img src="./assets/sidestore/03-anisette-server-and-reset.png" width="940" alt="步骤三：切换 #5 SideStore (New) 节点并先执行 Reset adi.pb" />
</p>

1. 进 `Settings -> User Customizations` 把 **`On-Device Anisette`** 关掉并重启 `SideStore`。
2. 进 `Settings -> Anisette Servers`：勾选 **`#5 SideStore (New)`**（`https://new.ani.sidestore.io`），再滑到该页最底部把 **`Enable Auto-Rotation`** 关掉。
3. **注意顺序**：回到 `User Customizations`，**先点一次红色的 `Reset adi.pb`** 清空旧机器缓存，然后再点进 **`Anisette Client Configuration`**！

---

## 四、解决登录 `404` 最关键两步：`Raw JSON` 一键粘贴 + 必选本机弹窗验证码

别在 `Interactive` 模式的小框里一行行手改（手机粘贴极易多带换行符触发苹果预检 `404`），也**千万别选短信收验证码**（`SideStore 0.7.0` 调的苹果旧短信接口已下线，点短信必报 `404`！）：

<p align="center">
  <img src="./assets/sidestore/04-login-404-raw-json-and-2fa.png" width="940" alt="步骤四：切 Raw JSON 一键粘贴并选择 Apple Devices 弹窗验证码" />
</p>

1. 在 `Client Config` 页直接点右上角 **`Raw JSON`**，把框里原有内容 **全选清空**，长按复制下面这段干净 JSON 完整粘贴进去：

```json
{
  "clientInfo": "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
  "customXcodeVersion": "27.0 (27A5218g)",
  "userAgent": "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
}
```

2. 点正下方的 **`Save Raw JSON`** 保存，**上滑后台彻底划掉重启 `SideStore`**。
3. 去 `Settings -> Sign in with Apple ID` 登录（优先填 Apple ID 绑定的邮箱账号）：弹出双重认证方式时，**必点 `Apple Devices`（手机屏幕顶部直接弹「允许」出 6 位数字），千万别点 `Text Message` 短信**！
4. 登录成功后，保持 **Wi-Fi + 本地 VPN 开启**，回底部 **`My Apps` -> 左上角 `+` 号** 选中 `ARMux` 的 `.ipa` 即可秒装（后续在 `ARMux` 内点更新横幅即可自动拉起 `SideStore` 免电脑覆盖升级）。
