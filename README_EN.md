<div align="center">

# 🕶️ ARMux

**Turn off your Mac screen, drop your blacked-out phone into your pocket, and code with AI through 80g AR glasses while walking around.**

**[🇨🇳 中文主页 (Chinese README)](./README.md)** · **[📦 Releases & Installers](https://github.com/xinna2001/armux/releases)** · **[📸 iPhone SideStore 404 & Pairing Visual Fix Guide](./docs/sidestore-ios-guide.md)**

<br/>

<img src="./docs/assets/iphone17-spatial-obsidian-ui.png" width="900" alt="ARMux iPhone Pure-Black OLED Trackpad & Same-Spot Pocket Lock" />

</div>

---

## 💬 Why I Built ARMux

Lightweight 80g USB-C AR glasses (XREAL, Rokid, RayNeo, VITURE) give you a crisp 1080p floating monitor right from your phone — **ARMux** (`AR` + `Multiplexer`) turns your Mac into a walk-around spatial workspace:

1. **Full-Bleed 1080p Desktop in Your Glasses**: Plug USB-C AR glasses into your iPhone or Android phone to get a dedicated `1920×1080` landscape Mac desktop.
2. **Pure-Black Pocket Trackpad (`🔒 Pocket` ↔ `🔓 Unlock`)**: Your phone screen drops to pure `#000000` OLED black. Glide with one finger to move the cursor, tap to left-click, long-press to right-click. Tap **`🔒 Pocket`** in the bottom-right corner before slipping the phone into your pocket — **only the phone locks touch input while your AR glasses stay bright and live**.
3. **Full-Duplex AI & System Audio (Bluetooth Earbuds or AR Glasses Speakers)**: Bridges both system media audio and voice mic seamlessly through either Bluetooth earbuds or your USB-C AR glasses' built-in temple speakers, with one-tap **`⌥ Wake AI`**.
4. **0-Brightness Privacy & Lock-Screen Confirmation**: Unlock a locked Mac remotely, drop the physical Mac display to **0 brightness** while connected, and immediately lock the Mac + briefly illuminate the Lock Screen when disconnecting.

---

## ⚡ Quick Start

- **Personal Mac (`v1.6.3` — 60–120fps Hardware Streaming + Cross-Network P2P)**:
  ```bash
  curl -fsSL https://github.com/xinna2001/armux/releases/download/v1.6.3/install-mac.sh | bash
  ```
- **ByteDance Safe Edition (`voice-v1.7.0`)**: Simply turn on Seal (飞连) when connecting ([Download from Releases](https://github.com/xinna2001/armux/releases/tag/voice-v1.7.0)).
- **iPhone `SideStore 0.7.0` Visual Setup & 404 Fix Guide**:  
  👉 **[📸 Open `docs/sidestore-ios-guide.md`](./docs/sidestore-ios-guide.md)**

---

## 🧪 Running Unit Tests

```bash
python3 -m unittest discover -s tests -v
```
