# PocketHUD v1.4.0 🕶️🍎💻

**English** | [简体中文](./README.md)

Ultra-minimalist pocket Mac HUD & zero-echo full-duplex voice suite for **Apple Silicon Mac + iPhone / Android + AR Glasses (XREAL, etc.)**, shipped in two synchronized editions:

1. **Corporate Intranet Safe Edition (`PocketHUD-Voice v1.4.0`, `corp-voice/`)**: One-tap intranet full-duplex voice over **Seal VPN** paired with **macOS Built-in Screen Sharing (`vnc://:5900`)**, automatic Mac `0`-brightness re-clamp upon VNC lock-screen unlock, automatic Mac screen re-lock (`SACLockScreenImmediate`) on disconnect / HMD unplug / network loss, and dual-phone seamless preemption.
2. **Personal Cross-Network Edition (`PocketHUD v1.4.0`, `unified/`)**: 1080p/120fps **Sunshine** desktop streaming + **EasyTier** encrypted mesh (`MTU 1200`) + **BlackHole 2ch/16ch** isolated audio + automatic Mac/phone brightness dim & restore + iPhone/Android native clients.

---

## Downloads (`v1.4.0`)

- **Corporate Safe Edition ([voice-v1.4.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/voice-v1.4.0))**:
  - `PocketHUD-Voice-1.4.0-macos-arm64.pkg`
  - `PocketHUD-Voice-1.4.0-android-arm64.apk`
  - `PocketHUD-Voice-1.4.0-ios-arm64.ipa`
- **Personal Cross-Network Edition ([v1.4.0](https://github.com/xinna2001/pocket-mac-hud/releases/tag/v1.4.0))**:
  - `PocketHUD-1.4.0-macos-arm64.pkg`
  - `PocketHUD-1.4.0-android-arm64.apk`
  - `PocketHUD-1.4.0-ios-arm64.ipa`

---

## Automated Verification

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
