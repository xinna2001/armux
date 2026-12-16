# Pocket Mac HUD 🕶️💻

**English** | [简体中文](./README.md)

> **Leave your Mac at home running 24/7. Walk out with 80g AR glasses — see your local Mac desktop floating in mid-air anywhere on 5G, command it by voice with Skydive, and keep a millisecond hardware kill-switch in your pocket.**

---

## 1. Architecture & Why Each Piece Exists

```text
[AirPods Pro] ──Bluetooth──> [Phone / 5G Pocket Host] ──USB-C(DP)──> [XREAL 1 Pro+ Glasses]
                                      │  ▲
           (Live Mic + Kill-Switch)   │  │ (1080p 60fps Desktop Stream)
                                      ▼  │
                         [ Jump Desktop + Tailscale P2P ]
                                      │  ▲
                                      ▼  │
        [ 24/7 Home Mac: Ethernet + Dummy Plug + Skydive Voice Agent ]
```

- **What is Jump Desktop?** A commercial, one-time-purchase remote desktop app (`Jump Desktop Connect` is free on Mac; `Jump Desktop` runs on your phone/puck). Unlike Moonlight or Sunlogin/ToDesk, it natively redirects your mobile microphone into a virtual macOS microphone (`Jump Desktop Microphone`), outputs true 16:9 full-screen to AR glasses, and turns your phone screen into a blacked-out pocket trackpad.
- **What is USB-C DP Alt Mode?** Lightweight 80g AR glasses have no battery or CPU inside — they act as a pure head-mounted DisplayPort monitor. Your pocket device's USB-C port must carry native DisplayPort video signals (USB 3.x DP Alt Mode), not just charging/USB 2.0 data.
- **Why keep a pocket touch device instead of pure SIM-in-glasses voice?** Voice recognition has a 1.5–3s latency. When an AI agent has live mouse/keyboard control over your real accounts, you need a **millisecond physical kill-switch (`Esc` / instant trackpad takeover)** in your pocket to stop misclicks immediately.

---

## 2. Hardware Trade-offs

| Component | Recommended Choice | What Problem Does It Solve? |
| :--- | :--- | :--- |
| **1. AR Glasses (Required)** | **XREAL 1 Pro+** | Built-in X1 spatial chip (native 3DoF + Side View HUD) & electrochromic dimming. IPD **57–66mm → M**, **66–75mm → L** |
| **2. Pocket 5G Host (Required)** | • **Phone with DP out** (iPhone 15/16/17 series except 16e; flagship Androids)<br>• **Dedicated 5G Puck**: **XREAL Beam Pro (5G)** | Powers the glasses, streams 5G data, and acts as your pocket kill-switch trackpad. *Using a dedicated SIM-equipped Beam Pro 5G frees up your main phone's battery and port* |
| **3. Earbuds (Required)** | **AirPods Pro** | Wind/street noise isolation for high voice recognition accuracy |
| **4. Dummy Plug (Recommended for 24/7 unattended use)** | **HDMI / USB-C Dummy Plug ($3)** | Optional for quick open-lid testing, **highly recommended for multi-day unattended operation**: lets you close the MacBook lid safely, keeps the physical screen 100% dark for privacy, and locks a clean 16:9 (1080p) aspect ratio without notch/black bars |
| **5. Wired Ethernet (Recommended)** | **USB-C Gigabit Ethernet on Home Mac** | Eliminates home Wi-Fi jitter for rock-solid remote streaming |

---

## 3. 3-Step Setup (10 Minutes)

1. **Home Mac**: Plug in power (plus Ethernet & Dummy Plug for unattended clamshell mode), run `bash scripts/setup-mac.sh`, disable auto screen-lock password, set `1600×900 HiDPI` via BetterDisplay, install **Jump Desktop Connect** + **Tailscale**, and set macOS Sound Input to **`Jump Desktop Microphone`**.
2. **Voice Agent on Mac**: Enable **ChatGPT Skydive** or install **[OpenSkydive](https://github.com/Anil-matcha/open-skydive)** with Screen Recording & Accessibility permissions.
3. **Pocket Host & Safety Kill-Switch**: Install **Tailscale** + **Jump Desktop**, enable **Microphone**, and pin **`[Speak]` (`Right Option`)** + **`[Emergency Stop]` (`Esc`)** on the darkened trackpad bar. Plug in **XREAL 1 Pro+** and walk out!

---

## License

[MIT](./LICENSE)
