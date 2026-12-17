# Pocket Mac HUD 🕶️💻 (v0.3.0)

**English** | [简体中文](./README.md)

> **One-Sentence Goal**: Stream your home Mac desktop live into lightweight AR glasses so you can walk down the street hands-free, talk naturally to `Skydive`, and watch it drive your Mac in real time.

`v0.3.0` adopts a **Zero-Fork, 100% Official Upstream Open-Source Stack** — no custom APK forks to maintain, automatic upstream updates via Homebrew & official APKs, and **dual-bus `BlackHole 2ch + 16ch` isolation** for zero echo and silent headless operation at home.

- **`main` branch**: Lightweight ready-to-run setup (`Brewfile`, one-command launcher, pre-flight `doctor-mac.sh`, and Google-Play-free Android APK fetcher).
- **[`opensource-stack` branch](https://github.com/xinna2001/pocket-mac-hud/tree/opensource-stack)**: Pins all **7 upstream open-source repositories** directly under `upstreams/` as Git submodules.

---

## 1. Optimal 7-Node Architecture

```text
[Eyes]   Home Mac Full Screen ──(Sunshine ➔ Moonlight)──> XREAL 1 Pro+ (1080p 60/120fps)
[Ears]   Skydive Voice Reply  ──(BlackHole 16ch ➔ Sunshine ➔ Moonlight)──> Bluetooth Earbuds
[Voice]  Earbuds Microphone   ──(SonoBus ➔ BlackHole 2ch)──> Home Mac Skydive Mic Input
[Ring]   $3 Bluetooth Ring    ──(Right Option Wake / Esc×2 Interrupt)──> Native Skydive Hotkeys
```

1. **AR Glasses**: **XREAL 1 Pro+** (X1 native 3DoF + Side View + electrochromic dimming; IPD **57–66mm → M**, **66–75mm → L**).
2. **Pocket Host**:
   - **Phones WITHOUT USB-C DP (e.g., Redmi K80 Ultra)**: Pair your Redmi phone's 5G Hotspot with **XREAL Beam Pro Wi-Fi (8GB + 256GB strongly recommended so Android never kills background `Tailscale` + `SonoBus`)**.
   - **Phones WITH USB-C DP**: Direct single-phone USB-C connection.
3. **Mesh Network**: Official **[Tailscale](https://tailscale.com/)** (fallback: **[EasyTier](https://easytier.cn/)**).
4. **Screen & System Audio**: **[Sunshine](https://github.com/LizardByte/Sunshine)** (Mac) + **[Moonlight](https://moonlight-stream.org/)** (Android/Beam Pro).
5. **15ms Live Microphone Bridge**: **[SonoBus](https://sonobus.net/)** + **Dual [BlackHole](https://existential.audio/blackhole/)** (`BlackHole 2ch` dedicated to Mic-In; `BlackHole 16ch` dedicated to Speaker-Out — zero echo, 100% silent physical Mac speakers).
6. **Voice Screen Agent**: Official **ChatGPT `Skydive`** or open-source **[OpenSkydive](https://github.com/Anil-matcha/open-skydive)** + **$3 HDMI/USB-C Dummy Plug**.

---

## 2. Quick Start (3 Commands)

```bash
git clone https://github.com/xinna2001/pocket-mac-hud.git
cd pocket-mac-hud

# 1. Configure AC anti-sleep & install all official macOS packages from Brewfile
bash scripts/setup-mac.sh

# 2. Download all 3 official Android APKs (Tailscale, Moonlight, SonoBus) to dist/android-apks/
bash scripts/fetch-android-apks.sh

# 3. Launch all Mac background daemons & run 3-second pre-flight health check
bash scripts/start-mac-hud.sh
bash scripts/doctor-mac.sh
```

## 3. Automated Verification

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
