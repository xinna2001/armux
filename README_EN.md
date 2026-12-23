<div align="center">

# 🕶️ ARMux

**Turn off your Mac screen, drop your blacked-out phone into your pocket, and code with AI through 80g AR glasses while walking around.**

**[🇨🇳 中文主页 (Chinese README)](./README.md)** · **[📦 Releases & Installers](https://github.com/xinna2001/armux/releases)** · **[📸 iPhone SideStore 404 & Pairing Visual Fix Guide](./docs/sidestore-ios-guide.md)**

<br/>

<img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="900" alt="ARMux iPhone Pure-Black OLED Trackpad & Same-Spot Pocket Lock" />

</div>

---

## 💬 Why I Built ARMux

I got tired of hunching over a laptop desk for 12 hours a day. Lightweight 80g USB-C AR glasses (XREAL, Rokid, RayNeo, VITURE) already give you a crisp 1080p floating monitor right from your phone — so I built **ARMux** (`AR` + `Multiplexer`) to turn my Mac into a true walk-around workspace:

1. **Full-Bleed 1080p Desktop in Your Glasses**: Plug USB-C AR glasses into your iPhone or Android phone to get a dedicated `1920×1080` landscape Mac desktop (no tiny portrait phone-mirroring bars).
2. **Pure-Black Pocket Trackpad (`🔒 Pocket` ↔ `🔓 Unlock`)**: Your phone screen drops to pure `#000000` OLED black. Glide with one finger to move the cursor, tap to left-click, long-press to right-click. Tap **`🔒 Pocket`** in the bottom-right corner before slipping the phone into your pocket — **only the phone blacks out and locks touch input while your AR glasses stay bright and live**. Tap the **exact same bottom-right spot** to unlock.
3. **Full-Duplex AI Voice over AirPods**: Bridges your phone's Bluetooth earbuds directly into macOS via echo-free dual virtual audio channels, with one-tap **`⌥ Wake AI`** for OpenAI Realtime, Doubao, or Cursor voice coding.
4. **0-Brightness Privacy & Auto Re-Lock**: Unlock a locked Mac remotely, automatically drop the physical Mac screen to **0 brightness** the instant you connect, and automatically re-lock your Mac the moment you unplug your glasses.

---

## 🧭 Personal Edition vs. ByteDance Safe Edition (`ARMux-Safe`)

- **🚀 ARMux Personal Edition (`v1.6.3` — Recommended for all personal Macs)**:  
  Powered by **`Sunshine + Moonlight` hardware H.265 streaming** (`1080p 60–120fps`, ~15ms latency) + built-in cross-network P2P mesh (connect home over 5G from anywhere) + remote Apple ARD lock-screen unlocker.
- **🏢 Why does the ByteDance Safe Edition (`ARMux-Safe` / `voice-v1.6.3`) exist?**  
  I also use ARMux every day at work inside **ByteDance**, where corporate Macs have strict security boundaries: no third-party P2P tunneling binaries, no unauthorized streaming daemons or open local web servers, and never plugging personal phones into corporate USB ports.  
  So **ByteDance colleagues** can install **`ARMux-Safe`**, which strips out all P2P and third-party streaming components — communicating strictly over office Wi-Fi or official **Seal (飞连) VPN** whitelisted intranet IPs using macOS's built-in Screen Sharing (`ARD :5900`) plus a one-tap **Feishu Meeting screen-share** fallback.
  - Both editions use independent Bundle IDs (`com.pockethud.personal.ios` blue icon + `com.pockethud.voice.ios` green icon) and can **coexist side-by-side on the same iPhone** even on a free Apple ID (`SideStore` + Personal + Safe = 3 apps).

### ⚡ One-Line macOS Install

- **Personal Mac (60–120fps H.265 + Cross-Network P2P)**:
  ```bash
  curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.3/install-mac.sh | bash
  ```
- **ByteDance Corporate Mac (`ARMux-Safe`, 100% Intranet-Compliant)**:
  ```bash
  curl -fsSL https://github.com/xinna2001/armux/releases/download/voice-v1.6.3/install-safe-mac.sh | bash
  ```

### 🍎 iPhone `SideStore 0.7.0` Visual Troubleshooting Guide (Dec 2026)

Hit `No valid pairing file has been loaded`, `LocalDevVPN` missing from the App Store, or **`HTTP 404` when signing into Apple ID** inside `SideStore 0.7.0`? Follow our step-by-step red-box screenshot walkthrough:  
👉 **[📸 Open `docs/sidestore-ios-guide.md`](./docs/sidestore-ios-guide.md)**

---

## 🧪 Running Unit Tests

```bash
python3 -m unittest discover -s tests -v
```
