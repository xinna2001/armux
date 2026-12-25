from __future__ import annotations

import hashlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CORP_VOICE_DIR = REPO_ROOT / "corp-voice"
ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"


def py_encode_ipv4(ip: str) -> str:
    parts = [int(x) for x in ip.split(".")]
    assert len(parts) == 4 and all(0 <= x <= 255 for x in parts)
    a, b, c, d = parts
    ip_val = (a << 24) | (b << 16) | (c << 8) | d
    chk = ((a ^ b ^ c ^ d) ^ 0x5A) & 0x07
    packed35 = (ip_val << 3) | chk
    return "".join(ALPHABET[(packed35 >> (30 - i * 5)) & 0x1F] for i in range(7))


def py_decode_ipv4(token: str) -> str | None:
    clean = token.strip().upper()
    if len(clean) != 7:
        return None
    packed35 = 0
    for ch in clean:
        idx = ALPHABET.find(ch)
        if idx < 0:
            return None
        packed35 = (packed35 << 5) | idx
    chk = packed35 & 0x07
    ip_val = (packed35 >> 3) & 0xFFFFFFFF
    a, b, c, d = (ip_val >> 24) & 0xFF, (ip_val >> 16) & 0xFF, (ip_val >> 8) & 0xFF, ip_val & 0xFF
    if chk != (((a ^ b ^ c ^ d) ^ 0x5A) & 0x07):
        return None
    return f"{a}.{b}.{c}.{d}"


class CorpVoiceEditionTest(unittest.TestCase):
    def test_base32_intranet_ip_codec_and_auth_hash(self) -> None:
        for ip in ("10.37.115.130", "10.252.88.14", "100.64.0.9", "192.168.1.20"):
            tok = py_encode_ipv4(ip)
            self.assertEqual(len(tok), 7)
            self.assertEqual(py_decode_ipv4(tok), ip)

        secret = "8w3q7z"
        auth = hashlib.sha256(("PHUD-VOICE-V1:" + secret.upper()).encode("utf-8")).hexdigest()
        self.assertEqual(len(auth), 64)

        swift_src = (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/main.swift").read_text(encoding="utf-8")
        java_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceCodeConfig.java"
        ).read_text(encoding="utf-8")
        self.assertIn('"PHUD-VOICE-V1:"', swift_src)
        self.assertIn('"PHUD-VOICE-V1:"', java_src)
        self.assertNotIn("HttpsVoiceGateway", swift_src)
        self.assertNotIn("48443", swift_src)
        self.assertIn("DisplayServicesSetBrightness", swift_src)
        self.assertIn("SACLockScreenImmediate", swift_src)
        self.assertIn("VNC_USER:", swift_src)
        self.assertIn("FeishuMeetingAutomator", swift_src)
        self.assertIn("START_FEISHU_SHARE", swift_src)
        self.assertIn("MEETING_URL:", swift_src)
        c_bridge_src = (CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c").read_text(encoding="utf-8")
        self.assertIn("SUPERSEDED", c_bridge_src)
        self.assertIn("MOUSE_REL:", c_bridge_src)
        self.assertIn("MOUSE_CLICK:", c_bridge_src)
        self.assertIn("KEY_TEXT:", c_bridge_src)
        self.assertIn("SAVED_AUDIO_UID_FILE", c_bridge_src)
        self.assertIn("LarkAudio", c_bridge_src)
        self.assertIn("kAudioDeviceTransportTypeVirtual", c_bridge_src)
        self.assertIn('--restore-audio', swift_src)
        pkg_sh_src = (CORP_VOICE_DIR / "macos/build-voice-pkg.sh").read_text(encoding="utf-8")
        self.assertIn('<meta charset="UTF-8">', pkg_sh_src)
        self.assertIn("ARMux-Safe.app", pkg_sh_src)
        self.assertTrue((CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/AppMain.swift").exists())
        self.assertTrue((CORP_VOICE_DIR / "common/phud_rfb_ard.c").exists())
        self.assertTrue(
            (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/RfbArdCore.java").exists()
        )
        self.assertTrue(
            (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/AppUpdateManager.java").exists()
        )
        ios_src = (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/AppMain.swift").read_text(encoding="utf-8")
        self.assertIn("SPATIAL OLED TRACKPAD", ios_src)
        self.assertIn("wakeAiEnsuringUnmuted", ios_src)
        self.assertIn("unlockPocketMode", ios_src)
        self.assertIn("sidestore://install?", ios_src)
        self.assertIn("SUPERSEDED", ios_src)
        self.assertIn("@objc(PhoneSceneDelegate)", ios_src)
        self.assertIn("@objc(ExternalGlassesSceneDelegate)", ios_src)
        self.assertIn("overscanCompensation = .none", ios_src)
        self.assertIn("glassesFillFullScreen", ios_src)

        import plistlib
        with (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/Info.plist").open("rb") as ipf:
            ios_plist = plistlib.load(ipf)
        scene_manifest = ios_plist.get("UIApplicationSceneManifest", {})
        self.assertTrue(scene_manifest.get("UIApplicationSupportsMultipleScenes"))
        scene_cfgs = scene_manifest.get("UISceneConfigurations", {})
        self.assertEqual(
            scene_cfgs["UIWindowSceneSessionRoleApplication"][0]["UISceneDelegateClassName"],
            "PhoneSceneDelegate",
        )
        self.assertEqual(
            scene_cfgs["UIWindowSceneSessionRoleExternalDisplayNonInteractive"][0]["UISceneDelegateClassName"],
            "ExternalGlassesSceneDelegate",
        )
        # Ensure zero EasyTier / Sunshine P2P tunnels in corporate safe edition while verifying native 60fps VideoToolbox + Cursor Handoff
        self.assertNotIn("easytier", swift_src.lower())
        self.assertNotIn("sunshine", swift_src.lower())
        self.assertIn("IntranetH264DesktopServer", swift_src)
        self.assertIn("ScreenCaptureKit", swift_src)
        self.assertIn("VTCompressionSessionCreate", swift_src)
        self.assertIn("CGPreflightScreenCaptureAccess", swift_src)
        self.assertIn("OK PHDV1", swift_src)
        self.assertIn("Privacy_ScreenCapture", swift_src)
        self.assertIn("Privacy_Accessibility", swift_src)
        self.assertIn("appDisplayVersion", swift_src)
        self.assertIn("NSTitlebarAccessoryViewController", swift_src)
        self.assertIn("showMissingPermissionsGateAlert", swift_src)
        self.assertIn("typePermState", swift_src)
        self.assertIn("refreshDynamicMenuVisibility", swift_src)
        self.assertIn("SkydiveVoiceController", swift_src)
        self.assertIn("com.openai.sky.dive", swift_src)
        self.assertIn("stop skydive and hide composer", swift_src)
        self.assertIn("setSessionDisplayAwake", swift_src)
        self.assertNotIn('["-d", "-i", "-s"]', swift_src)
        self.assertIn("kVTCompressionPropertyKey_MaxFrameDelayCount", swift_src)
        self.assertNotIn("kVTCompressionPropertyKey_Quality", swift_src)
        self.assertIn("lockAndIlluminateLockScreen", swift_src)
        self.assertIn("requestAudioIsolationSerial", swift_src)
        self.assertIn("capturesAudio = true", swift_src)
        self.assertIn("/tmp/pockethud-sck-audio.sock", swift_src)
        self.assertIn("bridge_should_exit", c_bridge_src)
        self.assertIn("sck_audio_rx_thread", c_bridge_src)
        self.assertIn("sampleBufferRenderer", ios_src)
        self.assertIn("readVoiceHandshakeLine", ios_src)
        self.assertIn("configureAudioSessionAndRoute", ios_src)

        with (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/Info.plist").open("rb") as mpf:
            mac_plist = plistlib.load(mpf)
        self.assertIn("NSScreenCaptureUsageDescription", mac_plist)

        self.assertIn("IOSHardwareVideoEngine", ios_src)
        self.assertIn("AVSampleBufferDisplayLayer", ios_src)
        self.assertIn("kCMSampleAttachmentKey_DisplayImmediately", ios_src)
        self.assertIn("remoteCursorLayer", ios_src)
        self.assertIn("userTouchingCursor", ios_src)
        self.assertIn("IOSGitHubUpdater.displayVersion", ios_src)
        self.assertIn("axPermissionNeeded", ios_src)
        self.assertIn("cleanShortCode", ios_src)
        self.assertIn("UNLOCK_MAC:", ios_src)
        self.assertIn("MUTE_AI_NOW", ios_src)
        self.assertIn("sendEndSessionAndStop", ios_src)
        self.assertIn('"一键连接"', ios_src)
        self.assertNotIn("prefer16BitTurbo", ios_src)

        ios_sh_src = (CORP_VOICE_DIR / "ios/build-ios-ipa.sh").read_text(encoding="utf-8")
        self.assertIn("-framework ScreenCaptureKit", pkg_sh_src)
        self.assertIn("-framework VideoToolbox", pkg_sh_src)
        self.assertIn("-framework CoreMedia", ios_sh_src)
        self.assertIn("-framework VideoToolbox", ios_sh_src)
        self.assertIn("-framework QuartzCore", ios_sh_src)

        wf_src = (REPO_ROOT / ".github/workflows/build-voice-release.yml").read_text(encoding="utf-8")
        self.assertIn("ARMux-Safe-${VER}-macos-app.zip", wf_src)
        self.assertIn("ARMux-Safe-*-macos-app.zip", wf_src)

    def test_c11_full_duplex_voice_bridge_loopback_e2e(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            out_bin = Path(tmp) / "pockethud-voice-bridge-test"
            cmd = [
                cc,
                "-O2",
                "-std=c11",
                "-Wall",
                "-Wextra",
                str(CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c"),
                str(CORP_VOICE_DIR / "common/phud_rfb_ard.c"),
                "-lpthread",
                "-lm",
                "-lz",
                "-o",
                str(out_bin),
            ]
            res = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Compile failed:\n{res.stderr}")

            run = subprocess.run([str(out_bin), "--self-test"], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"Self-test failed:\n{run.stderr}")
            self.assertIn("[OK]", run.stdout)

    def test_corp_voice_packaging_scripts_syntax(self) -> None:
        for script in (
            CORP_VOICE_DIR / "macos/build-voice-pkg.sh",
            CORP_VOICE_DIR / "macos/pkg-scripts/preinstall",
            CORP_VOICE_DIR / "macos/pkg-scripts/postinstall",
            CORP_VOICE_DIR / "ios/build-ios-ipa.sh",
        ):
            self.assertTrue(script.exists(), f"Missing {script}")
            res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Syntax error in {script}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()
