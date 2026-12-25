from __future__ import annotations

import hashlib
import shutil
import subprocess
import sys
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
        self.assertNotIn("FeishuMeetingAutomator", swift_src)
        self.assertNotIn("START_FEISHU_SHARE", swift_src)
        self.assertIn("KEY_VK:", swift_src)
        self.assertIn("scrollWheelEventIsContinuous", swift_src)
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
        self.assertIn("kVTCompressionPropertyKey_Quality", swift_src)
        self.assertIn("kVTH264EntropyMode_CABAC", swift_src)
        self.assertIn("lockAndIlluminateLockScreen", swift_src)
        self.assertIn("requestAudioIsolationSerial", swift_src)
        self.assertIn("cfg.capturesAudio =", swift_src)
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
        self.assertIn("UNLOCK_MAC_ENC:", ios_src)
        self.assertNotIn('"UNLOCK_MAC:\\(', ios_src)
        self.assertNotIn('set(macPassword, forKey: "saved_mac_pass")', ios_src)
        self.assertIn("IOSMacPasswordVault", ios_src)
        self.assertIn("SavedMacProfile", ios_src)
        self.assertIn('"记住连接码与密码"', ios_src)
        self.assertIn('"清除记录"', ios_src)
        self.assertNotIn("📋 粘贴", ios_src)
        self.assertNotIn("START_FEISHU_SHARE", ios_src)
        self.assertIn("DesktopCornerKeyboardOverlay", ios_src)
        self.assertIn("DesktopCornerKeyboardSpec", ios_src)
        self.assertIn("potentialDoubleTapDrag", ios_src)
        self.assertIn("pinchZoom", ios_src)
        self.assertIn("activateForExistingVideoStream", ios_src)
        self.assertIn("TrackpadGestureOverlayRepresentable", ios_src)
        self.assertIn("HELLO PHV2", ios_src)
        self.assertIn("HELLO PHDV2", ios_src)
        self.assertIn("MUTE_AI_NOW", ios_src)
        self.assertIn("sendEndSessionAndStop", ios_src)
        self.assertIn('"一键连接"', ios_src)
        self.assertNotIn("prefer16BitTurbo", ios_src)

        # Verify v1.7.1 security, audio generation guard, and Android optional-permission fixes
        self.assertIn("g_audio_route_gen", c_bridge_src)
        self.assertIn("g_audio_isolation_desired", c_bridge_src)
        self.assertIn("UNLOCK_MAC_ENC:", c_bridge_src)
        self.assertIn("HELLO PHV2", c_bridge_src)
        self.assertIn("rfb_clear_and_type_password_for_unlock", c_bridge_src)
        self.assertIn("HELLO PHDV2", swift_src)
        self.assertIn("--restore-backlight", swift_src)
        and_main_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceMainActivity.java"
        ).read_text(encoding="utf-8")
        and_upd_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/AppUpdateManager.java"
        ).read_text(encoding="utf-8")
        and_svc_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceDuplexService.java"
        ).read_text(encoding="utf-8")
        self.assertIn("requestedOptionalPermsOnce", and_main_src)
        self.assertNotIn("START_FEISHU_SHARE", and_main_src)
        self.assertIn("SpatialIconView", and_main_src)
        self.assertIn('CURRENT_VERSION = "1.7.3"', and_upd_src)
        self.assertIn("data.jsdelivr.com/v1/package/gh/xinna2001/armux", and_upd_src)
        self.assertIn("R.drawable.ic_stat_armux", and_svc_src)
        self.assertIn("FEISHU_STATE:", and_svc_src)
        self.assertTrue((CORP_VOICE_DIR / "android/app/src/main/res/drawable/ic_launcher_foreground.xml").exists())
        self.assertTrue((CORP_VOICE_DIR / "android/app/src/main/res/drawable/ic_launcher_monochrome.xml").exists())
        self.assertTrue((CORP_VOICE_DIR / "android/app/src/main/res/drawable/ic_stat_armux.xml").exists())
        self.assertIn("AndroidKeyStore", java_src)
        self.assertIn("sealUnlockEnvelope", java_src)

        ios_sh_src = (CORP_VOICE_DIR / "ios/build-ios-ipa.sh").read_text(encoding="utf-8")
        self.assertIn("-framework ScreenCaptureKit", pkg_sh_src)
        self.assertIn("-framework VideoToolbox", pkg_sh_src)
        self.assertIn("-framework CoreMedia", ios_sh_src)
        self.assertIn("-framework VideoToolbox", ios_sh_src)
        self.assertIn("-framework QuartzCore", ios_sh_src)

        wf_src = (REPO_ROOT / ".github/workflows/build-voice-release.yml").read_text(encoding="utf-8")
        self.assertIn("ARMux-Safe-${VER}-macos-app.zip", wf_src)
        self.assertIn("ARMux-Safe-*-macos-app.zip", wf_src)
        self.assertIn('corp-voice/macos/build-voice-pkg.sh "$OUT_PKG" "$OUT_ZIP" "$OUT_IPA"', wf_src)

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
            if sys.platform == "darwin":
                cmd += [
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "AudioToolbox",
                    "-framework",
                    "CoreFoundation",
                    "-framework",
                    "ApplicationServices",
                ]
            res = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Compile failed:\n{res.stderr}")

            run = subprocess.run([str(out_bin), "--self-test"], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"Self-test failed:\n{run.stderr}")
            self.assertIn("[OK]", run.stdout)

    def test_v171_crypto_envelope_and_utf8_rfb_keysym_parity(self) -> None:
        import ctypes
        import hmac

        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            shim_c = tmp_path / "v171_shim.c"
            shim_c.write_text(
                "#define _POSIX_C_SOURCE 200809L\n"
                f'#include "{(CORP_VOICE_DIR / "macos/VoiceBridge/phud_voice_proto.h").as_posix()}"\n'
                f'#include "{(CORP_VOICE_DIR / "common/phud_rfb_ard.c").as_posix()}"\n'
                "void c_auth2(const char *a, const char *n, char *out) { phud_compute_auth2_hex(a, n, out); }\n"
                "void c_srv_smac(const char *a, const char *n, const char *p, char *out) { phud_compute_srv_pub_mac_hex(a, n, p, out); }\n"
                "void c_x25519_pub(const uint8_t *priv, uint8_t *pub) { phud_x25519_public_from_private(pub, priv); }\n"
                "void c_x25519_dh(const uint8_t *priv, const uint8_t *pub, uint8_t *out) { phud_x25519_scalarmult(out, priv, pub); }\n"
                "int c_open_unlock(const char *a, const char *sn, const uint8_t *spriv, const char *after, char *out_pt, size_t cap) {\n"
                "    size_t n = 0;\n"
                "    return phud_unlock_open(a, sn, spriv, after, (uint8_t *)out_pt, cap, &n) ? (int)n : -1;\n"
                "}\n"
                "int c_utf8_keysyms(const char *s, uint32_t *out_ks, int max_ks) {\n"
                "    const unsigned char *p = (const unsigned char *)s;\n"
                "    int cnt = 0;\n"
                "    while (*p && cnt < max_ks) {\n"
                "        uint32_t cp = 0;\n"
                "        p += phud_utf8_decode_one(p, &cp);\n"
                "        uint32_t ks = phud_unicode_to_rfb_keysym(cp);\n"
                "        if (ks != 0) out_ks[cnt++] = ks;\n"
                "    }\n"
                "    return cnt;\n"
                "}\n",
                encoding="utf-8",
            )
            shim_so = tmp_path / "libv171_shim.so"
            res = subprocess.run(
                [cc, "-O2", "-std=c11", "-shared", "-fPIC", str(shim_c), "-lz", "-lpthread", "-o", str(shim_so)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"Shim compile failed:\n{res.stderr}")
            lib = ctypes.CDLL(str(shim_so))

            # 1. Verify cross-language Python (matching Swift CryptoKit Curve25519 & Java X25519) <-> C11 AUTH2 & ECDH UNLOCK_MAC_ENC parity
            secret = "8W3Q7Z"
            auth_hex = hashlib.sha256(f"PHUD-VOICE-V1:{secret}".encode()).hexdigest()
            srv_nonce = "0123456789abcdefedcba98765432100"
            psk = hashlib.sha256(f"PHUD-UNLOCK-KEY-V1:{auth_hex}".encode()).digest()

            py_auth2 = hmac.new(psk, f"AUTH2|{srv_nonce}".encode(), hashlib.sha256).hexdigest()
            c_auth2_buf = ctypes.create_string_buffer(65)
            lib.c_auth2(auth_hex.encode(), srv_nonce.encode(), c_auth2_buf)
            self.assertEqual(c_auth2_buf.value.decode(), py_auth2)

            srv_priv = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
            cli_priv = bytes.fromhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
            srv_pub = ctypes.create_string_buffer(32)
            cli_pub = ctypes.create_string_buffer(32)
            shared_buf = ctypes.create_string_buffer(32)
            lib.c_x25519_pub(srv_priv, srv_pub)
            lib.c_x25519_pub(cli_priv, cli_pub)
            spub_hex = srv_pub.raw.hex()
            py_smac = hmac.new(psk, f"SRVPUB|{srv_nonce}|{spub_hex}".encode(), hashlib.sha256).hexdigest()
            c_smac_buf = ctypes.create_string_buffer(65)
            lib.c_srv_smac(auth_hex.encode(), srv_nonce.encode(), spub_hex.encode(), c_smac_buf)
            self.assertEqual(c_smac_buf.value.decode(), py_smac)
            lib.c_x25519_dh(cli_priv, srv_pub.raw, shared_buf)
            cpub_hex = cli_pub.raw.hex()
            fs_key = hmac.new(psk, shared_buf.raw + f"|{srv_nonce}|{cpub_hex}".encode(), hashlib.sha256).digest()

            pt_bytes = "bytedance\tPass#2026!你好".encode("utf-8")
            ct = bytearray(len(pt_bytes))
            ks = b""
            for i, b in enumerate(pt_bytes):
                if i % 32 == 0:
                    ks = hmac.new(fs_key, f"ENC|{srv_nonce}|{cpub_hex}|{i // 32}".encode(), hashlib.sha256).digest()
                ct[i] = b ^ ks[i % 32]
            cipher_hex = bytes(ct).hex()
            tag_hex = hmac.new(fs_key, f"TAG|{srv_nonce}|{cpub_hex}|{cipher_hex}".encode(), hashlib.sha256).hexdigest()
            after_prefix = f"{cpub_hex}:{cipher_hex}:{tag_hex}"

            out_pt = ctypes.create_string_buffer(228)
            dec_len = lib.c_open_unlock(auth_hex.encode(), srv_nonce.encode(), srv_priv, after_prefix.encode(), out_pt, 228)
            self.assertEqual(dec_len, len(pt_bytes))
            self.assertEqual(out_pt.raw[:dec_len], pt_bytes)

            # 2. Verify UTF-8 Chinese + ASCII + Emoji -> RFB X11 Unicode keysyms ("你好abc🙂")
            ks_arr = (ctypes.c_uint32 * 16)()
            n_ks = lib.c_utf8_keysyms("你好abc🙂".encode("utf-8"), ks_arr, 16)
            self.assertEqual(n_ks, 6)
            self.assertEqual(
                list(ks_arr[:n_ks]),
                [0x01004F60, 0x0100597D, ord("a"), ord("b"), ord("c"), 0x0101F642],
            )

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
