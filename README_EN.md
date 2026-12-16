# Pocket Mac HUD 🕶️💻

**English** | [简体中文](./README.md)

> **Leave your Mac at home running 24/7. Walk out with 80g AR glasses — see your local Mac desktop floating in mid-air anywhere on 5G, command it by voice with Skydive, and keep a 0.01s kernel-level `SIGSTOP` kill-switch in your pocket.**

This repository keeps **both** production-ready approaches side-by-side:

- **Option A (Turnkey Commercial)**: `Tailscale` + **`Jump Desktop`** (all-in-one video, virtual mic redirection, and blacked-out pocket trackpad).
- **Option B (100% Free & Open-Source · New in v0.2.0)**: `Tailscale` + **`Moonlight + Sunshine`** + our zero-dependency **`Pocket HUD Companion` (`companion/server.py`)** — delivers direct 16kHz WAV / voice-dictation dispatch to `OpenSkydive` plus a pure-black OLED pocket controller with **kernel-level `SIGSTOP` / `SIGCONT` process freeze**.

---

## 1. Hardware & Smartphone USB-C DP Compatibility

1. **AR Glasses**: **XREAL 1 Pro+** (IPD **57–66mm → Size M**, **66–75mm → Size L**).
2. **Pocket Host (Important!)**:
   - **Direct Phone Connection**: Requires **USB-C DisplayPort Alt Mode** (iPhone 15/16/17 series except 16e; flagship Samsung/Huawei/vivo/OPPO/Honor).
   - **Phones WITHOUT USB-C DP (e.g., Redmi K80 Ultra / Redmi K-series)**: Because Redmi K-series phones use USB 2.0 ports without video pins, plugging glasses directly into the phone will result in a black screen. **Best Budget Fix**: Pair a **Wi-Fi XREAL Beam Pro (~¥799 / $110)** with your Redmi phone's huge battery acting as a **5G Wi-Fi Hotspot**! You save $100+ over the 5G cellular model, keep your main phone completely wire-free, and get Beam Pro's dual USB-C ports + 6.5" touch kill-switch screen.
3. **Earbuds**: **AirPods Pro** for street/wind noise isolation.
4. **HDMI / USB-C Dummy Plug ($3)**: Recommended for multi-day unattended clamshell operation at home.

---

## 2. Quick Start

### Step 1: Home Mac Base Setup
```bash
git clone https://github.com/xinna2001/pocket-mac-hud.git
cd pocket-mac-hud
bash scripts/setup-mac.sh
```
Install **Tailscale** on both Mac and pocket device, and install **ChatGPT Skydive** or **[OpenSkydive](https://github.com/Anil-matcha/open-skydive)** on your home Mac.

### Step 2A: Option A — Jump Desktop
Install **Jump Desktop Connect** on Mac (select `Jump Desktop Microphone` in macOS Sound Input) and **Jump Desktop** on your pocket host with **Microphone** enabled.

### Step 2B: Option B — Open-Source Moonlight + Pocket HUD Companion
1. Stream the desktop at 1080p 60/120fps with **[Sunshine](https://github.com/LizardByte/Sunshine)** (Mac) + **[Moonlight](https://moonlight-stream.org/)** (pocket host).
2. Start the zero-dependency companion server on your home Mac:
   ```bash
   bash scripts/start-companion.sh
   # Optional HTTPS for raw WebAudio mic recording in mobile browsers:
   tailscale serve --bg 8787
   ```
3. Open `http://<mac-tailscale-ip>:8787/?token=...` on your phone / Beam Pro:
   - **Top 55% Giant Kill-Switch**: Sends `SIGSTOP` to freeze the active AI process tree in `<5ms` (plus macOS `Esc×2`), plays an instant confirmation tone in AirPods, and vibrates. Resume anytime with `SIGCONT` or hard-abort.
   - **Bottom 45% Voice Dispatch**: Hold-to-record 16kHz mono PCM WAV directly into `openskydive --voice-file`, or use instant OS keyboard voice dictation.

---

## 3. Run Automated Tests

```bash
python3 -m unittest discover -s tests -v
```

## License

[MIT](./LICENSE)
