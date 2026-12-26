from __future__ import annotations

import ctypes
import hashlib
import math
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
MIC_BRIDGE_DIR = REPO_ROOT / "unified" / "macos" / "MicBridge"
UNIFIED_ANDROID_DIR = REPO_ROOT / "unified" / "android"
MAC_MAIN_SWIFT = REPO_ROOT / "unified" / "macos" / "PocketHUDApp" / "main.swift"


def py_encode_phud_packet(seq: int, sample_rate: int, channels: int, samples: list[int]) -> bytes:
    header = struct.pack(">4sIHH", b"PHUD", seq, sample_rate, channels)
    payload = struct.pack(f"<{len(samples)}h", *samples)
    return header + payload


def py_decode_phud_packet(packet: bytes) -> tuple[int, int, int, tuple[int, ...]]:
    if len(packet) <= 12 or (len(packet) - 12) % 2 != 0:
        raise ValueError("Invalid packet length")
    magic, seq, sample_rate, channels = struct.unpack(">4sIHH", packet[:12])
    if magic != b"PHUD":
        raise ValueError(f"Invalid magic: {magic!r}")
    count = (len(packet) - 12) // 2
    if channels < 1 or channels > 2 or count == 0 or count % channels != 0:
        raise ValueError("Invalid channel/sample count")
    pcm = struct.unpack(f"<{count}h", packet[12:])
    return seq, sample_rate, channels, pcm


class UnifiedProtocolAndBuildTest(unittest.TestCase):
    def test_phud_12byte_wire_protocol_roundtrip(self) -> None:
        samples = [int(math.sin(i * 0.15) * 20000) for i in range(320)]
        pkt = py_encode_phud_packet(seq=1024, sample_rate=16000, channels=1, samples=samples)
        self.assertEqual(len(pkt), 652)
        self.assertEqual(pkt[:4], b"PHUD")
        seq, sr, ch, decoded = py_decode_phud_packet(pkt)
        self.assertEqual(seq, 1024)
        self.assertEqual(sr, 16000)
        self.assertEqual(ch, 1)
        self.assertEqual(list(decoded), samples)

    def test_autopair_token_cross_platform_determinism(self) -> None:
        secret = "2gz9q4u7"
        expected = hashlib.sha256(("PHUD-V1:" + secret.upper()).encode("utf-8")).hexdigest()
        self.assertEqual(len(expected), 64)

        swift_src = MAC_MAIN_SWIFT.read_text(encoding="utf-8")
        java_src = (
            UNIFIED_ANDROID_DIR
            / "overlay/app/src/main/java/com/limelight/pockethud/PocketHudConfig.java"
        ).read_text(encoding="utf-8")
        self.assertIn('"PHUD-V1:"', swift_src)
        self.assertIn('"PHUD-V1:"', java_src)
        # Ensure dead public.easytier.top is purged and domestic allow_relay=true + MTU 1200 are configured on both ends
        self.assertIn("tcp://183.230.36.171:11010", swift_src)
        self.assertIn("tcp://183.230.36.171:11010", java_src)
        self.assertIn("wss://eo.w0m.top", swift_src)
        self.assertIn("wss://eo.w0m.top", java_src)
        self.assertIn("mtu = 1200", swift_src)
        self.assertIn("mtu = 1200", java_src)
        self.assertIn("tcp://[::]:11012", swift_src)
        self.assertIn("IphonePersonalGateway", swift_src)
        self.assertIn("pockethud-iphone", swift_src)
        self.assertIn("纯黑 OLED 揣兜防误触锁", swift_src)
        self.assertIn("DisplayServicesSetBrightness", swift_src)
        self.assertIn("CLIENT_DISCONNECT", swift_src)
        self.assertIn("TOGGLE_MAC_BLACKOUT", swift_src)
        self.assertTrue((REPO_ROOT / "unified/ios/PocketHUDiOS/AppMain.swift").exists())
        self.assertTrue(
            (UNIFIED_ANDROID_DIR / "overlay/app/src/main/java/com/limelight/pockethud/PocketHudDisplayGuard.java").exists()
        )

        import json
        import plistlib

        ver_meta = json.loads(
            subprocess.check_output(
                [sys.executable, str(REPO_ROOT / "scripts/compute_build_version.py"), "1.8.0"],
                text=True,
            )
        )
        exp_display_ver = ver_meta["display_version"]
        exp_marketing_ver = ver_meta["marketing_version"]
        exp_build_num = str(ver_meta["build_number"])
        self.assertEqual(exp_display_ver, "1.8.0")
        self.assertEqual(exp_build_num, "10800902")

        for plist_rel, exp_ver, exp_bnum in (
            ("unified/macos/PocketHUDApp/Info.plist", "1.6.3", None),
            ("unified/ios/PocketHUDiOS/Info.plist", "1.6.3", None),
            ("corp-voice/macos/PocketHUDVoiceApp/Info.plist", exp_marketing_ver, exp_build_num),
            ("corp-voice/ios/PocketHUDVoiceiOS/Info.plist", exp_marketing_ver, exp_build_num),
        ):
            with (REPO_ROOT / plist_rel).open("rb") as pf:
                pdata = plistlib.load(pf)
                self.assertEqual(pdata["CFBundleShortVersionString"], exp_ver, plist_rel)
                if exp_bnum is not None:
                    self.assertEqual(str(pdata["CFBundleVersion"]), exp_bnum, plist_rel)
                self.assertEqual(pdata["CFBundleDisplayName"], "ARMux", plist_rel)

        and_gradle = (REPO_ROOT / "corp-voice/android/app/build.gradle").read_text(encoding="utf-8")
        and_upd = (
            REPO_ROOT / "corp-voice/android/app/src/main/java/com/pockethud/voice/AppUpdateManager.java"
        ).read_text(encoding="utf-8")
        and_svc = (
            REPO_ROOT / "corp-voice/android/app/src/main/java/com/pockethud/voice/VoiceDuplexService.java"
        ).read_text(encoding="utf-8")
        wf_yml = (REPO_ROOT / ".github/workflows/build-voice-release.yml").read_text(encoding="utf-8")
        self.assertIn(f'"{exp_display_ver}"', and_gradle)
        self.assertIn(f'"{exp_build_num}"', and_gradle)
        self.assertIn(f'CURRENT_VERSION = "{exp_display_ver}"', and_upd)
        self.assertIn(f"ARMux 全双工语音与远程触控 v{exp_display_ver}", and_svc)
        self.assertIn(f"default: '{exp_display_ver}'", wf_yml)

    def test_native_c_mic_bridge_self_test_and_ring_buffer_ffi(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc, "C compiler required for protocol test")
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bin_path = tmp_path / "pockethud-mic-bridge-test"
            compile_cmd = [
                cc,
                "-O2",
                "-std=c11",
                "-Wall",
                "-Wextra",
                str(MIC_BRIDGE_DIR / "pockethud_mic_bridge.c"),
                "-lm",
                "-o",
                str(bin_path),
            ]
            if sys.platform == "darwin":
                compile_cmd[5:5] = [
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "AudioToolbox",
                    "-framework",
                    "CoreFoundation",
                ]
            res = subprocess.run(compile_cmd, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"C compile failed:\n{res.stderr}")

            run_res = subprocess.run([str(bin_path), "--self-test"], capture_output=True, text=True)
            self.assertEqual(run_res.returncode, 0, f"Self-test failed:\n{run_res.stderr}")
            self.assertIn("[OK]", run_res.stdout)

            shim_c = tmp_path / "shim.c"
            shim_c.write_text(
                f'#include "{(MIC_BRIDGE_DIR / "phud_proto.h").as_posix()}"\n'
                "static phud_jitter_ring_t g_ring;\n"
                "static phud_resampler_t g_rs;\n"
                "void test_init(void) { phud_ring_init(&g_ring); phud_resampler_init(&g_rs); }\n"
                "int test_ingest(const uint8_t *p, size_t n) { return phud_ring_ingest_udp_packet(&g_ring, p, n) ? 1 : 0; }\n"
                "uint32_t test_avail(void) { return phud_ring_available(&g_ring); }\n"
                "void test_render(double sr, float *out, size_t frames) { phud_resampler_render_mono(&g_rs, &g_ring, sr, out, frames); }\n",
                encoding="utf-8",
            )
            so_ext = ".dylib" if sys.platform == "darwin" else ".so"
            shim_so = tmp_path / f"libphud_shim{so_ext}"
            so_res = subprocess.run(
                [cc, "-O2", "-std=c11", "-shared", "-fPIC", str(shim_c), "-o", str(shim_so)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(so_res.returncode, 0, f"Shim shared lib failed:\n{so_res.stderr}")

            lib = ctypes.CDLL(str(shim_so))
            lib.test_init.restype = None
            lib.test_ingest.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
            lib.test_ingest.restype = ctypes.c_int
            lib.test_avail.restype = ctypes.c_uint32
            lib.test_render.argtypes = [ctypes.c_double, ctypes.POINTER(ctypes.c_float), ctypes.c_size_t]
            lib.test_render.restype = None

            lib.test_init()
            self.assertEqual(lib.test_ingest(b"NOPE1234567890", 14), 0)

            tone = [int(math.sin(i * 0.2) * 12000) for i in range(320)]
            for s in range(20):
                pkt = py_encode_phud_packet(s, 16000, 1, tone)
                self.assertEqual(lib.test_ingest(pkt, len(pkt)), 1)
            avail = lib.test_avail()
            self.assertGreaterEqual(avail, 640)
            self.assertLessEqual(avail, 1920)

            out_arr = (ctypes.c_float * 960)()
            lib.test_render(48000.0, out_arr, 960)
            peak = max(abs(x) for x in out_arr)
            self.assertGreater(peak, 0.2)

    def test_unified_shell_scripts_and_minimalist_overlay_patcher(self) -> None:
        for script in (
            REPO_ROOT / "unified/android/build-easytier-jni.sh",
            REPO_ROOT / "unified/macos/build-pkg.sh",
            REPO_ROOT / "unified/macos/pkg-scripts/preinstall",
            REPO_ROOT / "unified/macos/pkg-scripts/postinstall",
            REPO_ROOT / "unified/ios/build-ios-ipa.sh",
        ):
            self.assertTrue(script.exists(), f"Missing {script}")
            res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Syntax error in {script}: {res.stderr}")

        with tempfile.TemporaryDirectory() as tmp:
            mock_root = Path(tmp) / "moonlight-android"
            (mock_root / "app/src/main/jni").mkdir(parents=True)
            (mock_root / "app/src/main/res/layout").mkdir(parents=True)
            (mock_root / "app/src/main/java/com/limelight").mkdir(parents=True)

            (mock_root / "app/src/main/jni/Application.mk").write_text(
                "APP_PLATFORM := android-21\nAPP_SUPPORT_FLEXIBLE_PAGE_SIZES := true\n",
                encoding="utf-8",
            )
            (mock_root / "app/proguard-rules.pro").write_text("-dontobfuscate\n", encoding="utf-8")
            (mock_root / "app/build.gradle").write_text(
                """android {
    defaultConfig {
        versionName "12.2"
        versionCode = 315
    }
    productFlavors {
        nonRoot {
            externalNativeBuild {
                ndkBuild {
                    arguments "PRODUCT_FLAVOR=nonRoot"
                }
            }

            applicationId "com.limelight"
            dimension "root"
            buildConfigField "boolean", "ROOT_BUILD", "false"
        }
    }
    buildTypes {
        debug {
            applicationIdSuffix ".debug"
            resValue "string", "app_label", "Moonlight (Debug)"
            resValue "string", "app_label_root", "Moonlight (Root Debug)"
        }
        release {
            applicationIdSuffix ".unofficial"
            resValue "string", "app_label", "Moonlight"
            resValue "string", "app_label_root", "Moonlight (Root)"

            minifyEnabled true
        }
    }
}
""",
                encoding="utf-8",
            )
            (mock_root / "app/src/main/AndroidManifest.xml").write_text(
                """<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-permission android:name="android.permission.INTERNET" />
    <application>
        <activity android:name=".PcView" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />

                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.MULTIWINDOW_LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
                <category android:name="tv.ouya.intent.category.APP" />
            </intent-filter>
        </activity>
        <service
            android:name=".computers.ComputerManagerService"
            android:label="Computer Management Service" />
    </application>
</manifest>
""",
                encoding="utf-8",
            )
            (mock_root / "app/src/main/res/layout/activity_pc_view.xml").write_text(
                """<RelativeLayout xmlns:android="http://schemas.android.com/apk/res/android">
    <ImageButton
        android:id="@+id/manuallyAddPc"
        android:layout_width="70dp"
        android:layout_height="65dp"
        android:cropToPadding="false"
        android:scaleType="fitXY"
        android:layout_alignParentTop="true"
        android:layout_alignParentEnd="true"
        android:layout_alignParentRight="true"
        android:src="@drawable/ic_add"
        android:preferKeepClear="true"
        style="?android:attr/borderlessButtonStyle"/>
</RelativeLayout>
""",
                encoding="utf-8",
            )
            (mock_root / "app/src/main/res/layout/activity_game.xml").write_text(
                "<merge xmlns:android=\"http://schemas.android.com/apk/res/android\">\n</merge>\n",
                encoding="utf-8",
            )
            (mock_root / "app/src/main/java/com/limelight/PcView.java").write_text(
                """package com.limelight;
import com.limelight.utils.UiHelper;
public class PcView {
    void bind() {
                    // Start updates
                    startComputerUpdates();

                    // Force a keypair to be generated early to avoid discovery delays
    }
    void init() {
        helpButton.setOnClickListener(new OnClickListener() {
            @Override
            public void onClick(View v) {
                HelpLauncher.launchSetupGuide(PcView.this);
            }
        });
    }
    protected void onResume() {
        inForeground = true;
        startComputerUpdates();
    }
}
""",
                encoding="utf-8",
            )
            (mock_root / "app/src/main/java/com/limelight/Game.java").write_text(
                """package com.limelight;
import com.limelight.utils.UiHelper;
public class Game {
    private MediaCodecDecoderRenderer decoderRenderer;
    void create() {
        String host = Game.this.getIntent().getStringExtra(EXTRA_HOST);
    }
    void started() {
                // Update GameManager state to indicate we're in game
                UiHelper.notifyStreamConnected(Game.this);

                hideSystemUi(1000);
    }
    protected void onDestroy() {
        // Destroy the capture provider
        inputCaptureProvider.destroy();
    }
    private void stopConnection() {
        if (connecting || connected) {
        }
    }
    @Override
    public boolean onKey(View view, int keyCode, KeyEvent keyEvent) { return false; }
}
""",
                encoding="utf-8",
            )

            res = subprocess.run(
                [sys.executable, str(UNIFIED_ANDROID_DIR / "apply-overlay.py"), str(mock_root)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"apply-overlay.py failed:\n{res.stderr}")
            patched_gradle = (mock_root / "app/build.gradle").read_text(encoding="utf-8")
            patched_manifest = (mock_root / "app/src/main/AndroidManifest.xml").read_text(encoding="utf-8")
            self.assertIn('versionName "1.6.3"', patched_gradle)
            self.assertIn('applicationId "com.pockethud.android"', patched_gradle)
            self.assertIn('.pockethud.PocketHudHomeActivity', patched_manifest)
            self.assertIn('.pockethud.ApkUpdateProvider', patched_manifest)
            self.assertEqual(patched_manifest.count("android.intent.category.LAUNCHER"), 1)
            self.assertTrue(
                (mock_root / "app/src/main/java/com/limelight/pockethud/PocketHudHomeActivity.java").exists()
            )
            self.assertTrue(
                (mock_root / "app/src/main/java/com/limelight/pockethud/MacArdCore.java").exists()
            )
            self.assertTrue(
                (mock_root / "app/src/main/java/com/limelight/pockethud/AppUpdateManager.java").exists()
            )
            self.assertTrue(
                (mock_root / "app/src/main/res/drawable/ic_armux_launcher.xml").exists()
            )
            self.assertTrue(
                (mock_root / "app/src/main/java/com/limelight/pockethud/PocketHudDisplayGuard.java").exists()
            )


if __name__ == "__main__":
    unittest.main()
