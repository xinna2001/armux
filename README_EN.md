# 🕶️ ARMux (English Overview)

**Phone + AR Glasses + Mac = Always-On Voice-Controlled Spatial Workstation**

**[中文主页 (Chinese README)](./README.md)** · **[📦 Releases & Installers](https://github.com/xinna2001/armux/releases)**

<p align="center">
  <img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="900" alt="ARMux iPhone 17 Spatial Obsidian Pure-Black Trackpad & Same-Spot Pocket Lock" />
</p>

**ARMux** (`AR` + `Multiplexer`) multiplexes your **Mac desktop video**, **OpenAI / AI full-duplex voice**, and **pure-black OLED pocket trackpad** into lightweight 80g USB-C AR glasses:

1. **🏢 ARMux Safe Edition (`voice-v1.6.3`)**: Zero P2P tunneling binaries and zero local web ports for strict corporate compliance (works over office Wi-Fi or corporate VPN). Dual-mode desktop: built-in **Apple ARD Type-30 lock-screen unlock + VNC desktop** on same LAN, plus **compliant one-tap Feishu Meeting screen-share fallback + `:48020` wireless mouse/keyboard/scroll** when cross-subnet firewalls block `:5900`, alongside **Spatial Obsidian pure `#000000` trackpad with same-spot `🔒/🔓` pocket lock**, **on-demand BlackHole voice with 4-layer auto-restore**, **SideStore one-tap iOS OTA update**, **0-brightness physical Mac blackout**, and **automatic Mac re-lock**.
2. **🚀 ARMux Personal Edition (`v1.6.3`)**: 1080p 60–120fps H.265 `Sunshine + Moonlight` streaming + built-in cross-network `EasyTier` P2P + **Apple ARD remote lock-screen unlocker** + **SideStore / APK built-in GitHub updater** + automatic Mac 0-brightness & remote re-lock.

---

## 🍎 iPhone (iOS) Setup, Gestures & Dual-Edition Coexistence

1. **One-Time Home Setup (`iloader` + `SideStore` + `LocalDevVPN`, Zero Company USB)**:
   - Install **[iloader](https://github.com/nab138/iloader/releases/latest)** on your **personal** Mac/PC (`xattr -cr /Applications/iloader.app` on macOS if Gatekeeper prompts), connect your iPhone once, sign in with your Apple ID, click **`Install SideStore`**, and use **`Import IPA`** to install `ARMux-Safe-1.6.3-ios-arm64.ipa` (and/or `ARMux-1.6.3-ios-arm64.ipa`).
   - Trust your developer certificate in `Settings -> General -> VPN & Device Management`, enable `Developer Mode` in `Settings -> Privacy & Security`, and install free **`LocalDevVPN`** from the App Store. Future updates work **100% on-device** via the in-app **`⬆️ Update with SideStore`** banner (`sidestore://install?url=...`).
2. **Spatial Obsidian Trackpad & Same-Spot Pocket Lock**:
   - **1-finger glide** moves Mac cursor with subtle cyan-emerald ripple; **tap** = left click; **long-press** = right click; **`⌨️ Keyboard`** sends text, `Return`, `Backspace`, `Tab`, `Esc`, and scroll wheel up/down (full Mac control even with zero AI running).
   - Tapping **`⌥ Wake AI`** automatically unmutes the mic if muted. Tapping bottom-right **`🔒 Pocket`** freezes all touch input in your pocket, and tapping **`🔓 Unlock`** at the **exact same bottom-right coordinates** unlocks instantly.
3. **Side-by-Side Coexistence on the Same iPhone**:
   - **Safe Edition (`com.pockethud.voice.ios`)** uses an **Emerald-Green AR visor icon** (`🕶️ ARMux 安全版 v1.6.3`), while **Personal Edition (`com.pockethud.personal.ios`)** uses a **Cyan-Blue AR visor icon** (`🕶️ ARMux 个人版 v1.6.3`).
   - Because their Bundle IDs are distinct and `SideStore` + `Safe` + `Personal` = **3 apps**, **both editions can be installed simultaneously on the same iPhone even with a free Apple ID**!
