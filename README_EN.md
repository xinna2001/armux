# PocketHUD v1.0.0 🕶️💻

**English** | [简体中文](./README.md)

> **One-Sentence Goal**: Install **1 native `.pkg`** on your home Mac and **1 native `.apk`** on your Android phone / XREAL Beam Pro, pair once with a Room Code, and stream your 1080p 60/120fps Mac desktop + full-duplex zero-echo voice to `Skydive` over 5G from anywhere.

---

## 1. Downloads (v1.0.0 Unified Native Builds)

Download from **[GitHub Releases (PocketHUD v1.0.0)](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.0.0)**:

| Platform | Installer | What's Inside |
| :--- | :--- | :--- |
| **macOS (Apple Silicon)** | **[`PocketHUD-1.0.0-macos-arm64.pkg`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.0.0/PocketHUD-1.0.0-macos-arm64.pkg)** | `PocketHUD.app` menu bar control center + bundled `EasyTier v2.6.4` encrypted P2P mesh (`10.144.144.1`) + native CoreAudio `pockethud-mic-bridge` (`UDP 48010` ➔ `BlackHole 2ch`) + `Sunshine.app` + `BlackHole 2ch & 16ch` |
| **Android / Beam Pro** | **[`PocketHUD-1.0.0-android-arm64.apk`](https://github.com/xinna2001/pocket-mac-hud/releases/download/v1.0.0/PocketHUD-1.0.0-android-arm64.apk)** | Standalone signed APK (`com.pockethud.android` on Moonlight `v12.2`) with embedded `EasyTier` JNI `VpnService` (`10.144.144.2`), Room Code pairing (`PHUD-<room>-<secret>`), hardware AEC/NS 16kHz live mic return, and `Skydive` hotkey bar (`Right Option` & double-`Esc`) |

---

## 2. Unified 1-to-1 Full-Duplex Architecture

```text
[Mesh]     PocketHUD Android (10.144.144.2) ⇄ EasyTier Encrypted P2P ⇄ PocketHUD.app Mac (10.144.144.1)
[Eyes]     Home Mac Screen (Sunshine) ────────────────────> PocketHUD Android ➔ XREAL AR Glasses (1080p 60/120fps)
[Ears]     Skydive Voice (macOS Out: BlackHole 16ch) ─────> Sunshine Audio ───> Bluetooth Earbuds (Mac 100% silent)
[Voice]    Earbuds Mic (16kHz Hardware AEC/NS) ──(UDP 48010 PHUD)──> pockethud-mic-bridge ➔ BlackHole 2ch ➔ Skydive
[Hotkeys]  On-Screen Quick Bar / Bluetooth Ring ──────────> Right Option (Wake Skydive) / Esc×2 (Interrupt)
```

---

## 3. Quick Setup (3 Minutes)

1. **Mac**: Double-click `PocketHUD-1.0.0-macos-arm64.pkg`, open **`PocketHUD.app`** in `/Applications`, and copy the generated Room Code (`PHUD-XXXXXX-YYYYYYYY`). Grant **Screen Recording** & **Accessibility** permissions to `Sunshine` and `ChatGPT / Skydive`.
2. **Android / Beam Pro**: Install `PocketHUD-1.0.0-android-arm64.apk`, tap **`🔗 配对 Mac`** in the top bar, enter your Room Code, and approve VPN + Microphone permissions. Your Mac (`10.144.144.1`) appears automatically — complete the one-time 4-digit Sunshine PIN at `https://localhost:47990`.
3. **Go Hands-Free**: Click **`🔊 一键设防回声双声卡`** in `PocketHUD.app` to isolate `BlackHole 2ch` (Mic-In) and `BlackHole 16ch` (Speaker-Out), plug in an HDMI/USB-C dummy plug, and talk naturally to `Skydive` from the street!

---

## 4. Automated Verification

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
