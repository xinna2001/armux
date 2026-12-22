#!/usr/bin/env python3
"""
Deterministic overlay & source patcher for PocketHUD Android v1.1.0
on top of official moonlight-stream/moonlight-android (v12.2).
"""

from __future__ import annotations

import shutil
import sys
from pathlib import Path


def replace_once(path: Path, target: str, replacement: str) -> None:
    content = path.read_text(encoding="utf-8")
    count = content.count(target)
    if count != 1:
        raise RuntimeError(
            f"Patch anchor mismatch in {path}: expected 1 occurrence, found {count} for:\n{target}"
        )
    path.write_text(content.replace(target, replacement, 1), encoding="utf-8")


def apply_overlay(moonlight_root: Path, unified_android_dir: Path) -> None:
    overlay_dir = unified_android_dir / "overlay"
    if not overlay_dir.is_dir():
        raise FileNotFoundError(f"Overlay directory missing: {overlay_dir}")

    # 1. Copy overlay files
    for src in overlay_dir.rglob("*"):
        if src.is_file():
            rel = src.relative_to(overlay_dir)
            dst = moonlight_root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)

    # 1b. Share verified Apple ARD Type-30 RFB unlock engine & GitHub Self-Updater into com.limelight.pockethud
    corp_pkg_dir = unified_android_dir.parent.parent / "corp-voice/android/app/src/main/java/com/pockethud/voice"
    rfb_src = corp_pkg_dir / "RfbArdCore.java"
    if rfb_src.is_file():
        ard_dst = moonlight_root / "app/src/main/java/com/limelight/pockethud/MacArdCore.java"
        ard_code = (
            rfb_src.read_text(encoding="utf-8")
            .replace("package com.pockethud.voice;", "package com.limelight.pockethud;", 1)
            .replace("public final class RfbArdCore", "public final class MacArdCore", 1)
        )
        ard_dst.parent.mkdir(parents=True, exist_ok=True)
        ard_dst.write_text(ard_code, encoding="utf-8")

    for shared_cls in ("ApkUpdateProvider.java", "AppUpdateManager.java"):
        cls_src = corp_pkg_dir / shared_cls
        if cls_src.is_file():
            cls_dst = moonlight_root / f"app/src/main/java/com/limelight/pockethud/{shared_cls}"
            cls_dst.parent.mkdir(parents=True, exist_ok=True)
            cls_dst.write_text(
                cls_src.read_text(encoding="utf-8").replace(
                    "package com.pockethud.voice;", "package com.limelight.pockethud;", 1
                ),
                encoding="utf-8",
            )

    # 2. Patch app/src/main/jni/Application.mk -> arm64-v8a & API 24+ (for Bionic getifaddrs)
    app_mk = moonlight_root / "app/src/main/jni/Application.mk"
    replace_once(
        app_mk,
        "APP_PLATFORM := android-21",
        "APP_PLATFORM := android-24\nAPP_ABI := arm64-v8a",
    )

    # 3. Patch app/build.gradle -> com.pockethud.android, PocketHUD v1.1.0, release keystore signing, arm64-v8a
    build_gradle = moonlight_root / "app/build.gradle"
    if "minSdk 21" in build_gradle.read_text(encoding="utf-8"):
        replace_once(build_gradle, "minSdk 21", "minSdk 24")
    replace_once(
        build_gradle,
        """        versionName "12.2"
        versionCode = 315""",
        """        versionName "1.6.2"
        versionCode = 162

        ndk {
            abiFilters 'arm64-v8a'
        }""",
    )
    replace_once(
        build_gradle,
        """        nonRoot {
            externalNativeBuild {
                ndkBuild {
                    arguments "PRODUCT_FLAVOR=nonRoot"
                }
            }

            applicationId "com.limelight"
            dimension "root"
            buildConfigField "boolean", "ROOT_BUILD", "false"
        }""",
        """        nonRoot {
            externalNativeBuild {
                ndkBuild {
                    arguments "PRODUCT_FLAVOR=nonRoot"
                }
            }

            applicationId "com.pockethud.android"
            dimension "root"
            buildConfigField "boolean", "ROOT_BUILD", "false"
        }""",
    )
    replace_once(
        build_gradle,
        """    buildTypes {
        debug {
            applicationIdSuffix ".debug"
            resValue "string", "app_label", "Moonlight (Debug)"
            resValue "string", "app_label_root", "Moonlight (Root Debug)"
        }""",
        """    signingConfigs {
        release {
            if (System.getenv("POCKETHUD_KEYSTORE_PATH") != null) {
                storeFile file(System.getenv("POCKETHUD_KEYSTORE_PATH"))
                storePassword System.getenv("POCKETHUD_KEYSTORE_PASSWORD")
                keyAlias System.getenv("POCKETHUD_KEY_ALIAS")
                keyPassword System.getenv("POCKETHUD_KEY_PASSWORD")
                enableV1Signing true
                enableV2Signing true
                enableV3Signing true
            }
        }
    }

    buildTypes {
        debug {
            applicationIdSuffix ".debug"
            resValue "string", "app_label", "ARMux (Debug)"
            resValue "string", "app_label_root", "ARMux (Root Debug)"
        }""",
    )
    replace_once(
        build_gradle,
        """            applicationIdSuffix ".unofficial"
            resValue "string", "app_label", "Moonlight"
            resValue "string", "app_label_root", "Moonlight (Root)"

            minifyEnabled true""",
        """            resValue "string", "app_label", "ARMux"
            resValue "string", "app_label_root", "ARMux (Root)"
            if (System.getenv("POCKETHUD_KEYSTORE_PATH") != null) {
                signingConfig signingConfigs.release
            }

            minifyEnabled true""",
    )

    # 4. Patch app/proguard-rules.pro -> keep EasyTier JNI and PocketHUD classes
    proguard = moonlight_root / "app/proguard-rules.pro"
    proguard.write_text(
        proguard.read_text(encoding="utf-8")
        + "\n# PocketHUD & EasyTier JNI\n"
        + "-keep class com.easytier.jni.** { *; }\n"
        + "-keep class com.limelight.pockethud.** { *; }\n",
        encoding="utf-8",
    )

    # 5. Patch AndroidManifest.xml:
    #    - Add VPN & Microphone permissions + PocketHudVpnService
    #    - Promote PocketHudHomeActivity as ultra-minimal MAIN/LAUNCHER + pockethud:// deep-link activity
    manifest = moonlight_root / "app/src/main/AndroidManifest.xml"
    manifest_txt = manifest.read_text(encoding="utf-8")
    if 'android:icon="@mipmap/ic_launcher"' in manifest_txt:
        manifest_txt = manifest_txt.replace('android:icon="@mipmap/ic_launcher"', 'android:icon="@drawable/ic_armux_launcher"')
    if 'android:roundIcon="@mipmap/ic_launcher"' in manifest_txt:
        manifest_txt = manifest_txt.replace('android:roundIcon="@mipmap/ic_launcher"', 'android:roundIcon="@drawable/ic_armux_launcher"')
    if 'android:roundIcon="@mipmap/ic_launcher_round"' in manifest_txt:
        manifest_txt = manifest_txt.replace('android:roundIcon="@mipmap/ic_launcher_round"', 'android:roundIcon="@drawable/ic_armux_launcher"')
    manifest.write_text(manifest_txt, encoding="utf-8")

    replace_once(
        manifest,
        '    <uses-permission android:name="android.permission.INTERNET" />',
        """    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
    <uses-permission android:name="android.permission.RECORD_AUDIO" />
    <uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
    <uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />""",
    )
    replace_once(
        manifest,
        """            <intent-filter>
                <action android:name="android.intent.action.MAIN" />

                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.MULTIWINDOW_LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
                <category android:name="tv.ouya.intent.category.APP" />
            </intent-filter>""",
        "",
    )
    replace_once(
        manifest,
        """        <service
            android:name=".computers.ComputerManagerService"
            android:label="Computer Management Service" />""",
        """        <activity
            android:name=".pockethud.PocketHudHomeActivity"
            android:icon="@drawable/ic_armux_launcher"
            android:exported="true"
            android:resizeableActivity="true"
            android:windowSoftInputMode="adjustResize|stateHidden"
            android:configChanges="mcc|mnc|touchscreen|keyboard|keyboardHidden|navigation|screenLayout|fontScale|uiMode|orientation|screenSize|smallestScreenSize|layoutDirection">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.MULTIWINDOW_LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
                <category android:name="tv.ouya.intent.category.APP" />
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.VIEW" />
                <category android:name="android.intent.category.DEFAULT" />
                <category android:name="android.intent.category.BROWSABLE" />
                <data android:scheme="pockethud" />
            </intent-filter>
        </activity>
        <provider
            android:name=".pockethud.ApkUpdateProvider"
            android:authorities="${applicationId}.apkprovider"
            android:exported="false"
            android:grantUriPermissions="true" />
        <service
            android:name=".computers.ComputerManagerService"
            android:label="Computer Management Service" />
        <service
            android:name=".pockethud.PocketHudVpnService"
            android:label="PocketHUD P2P Mesh Service"
            android:permission="android.permission.BIND_VPN_SERVICE"
            android:exported="false">
            <intent-filter>
                <action android:name="android.net.VpnService" />
            </intent-filter>
        </service>""",
    )

    # 6. Patch activity_pc_view.xml -> keep clean return-to-home button in advanced PcView
    pc_layout = moonlight_root / "app/src/main/res/layout/activity_pc_view.xml"
    replace_once(
        pc_layout,
        """    <ImageButton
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
        style="?android:attr/borderlessButtonStyle"/>""",
        """    <Button
        android:id="@+id/pairRoomButton"
        android:layout_width="wrap_content"
        android:layout_height="52dp"
        android:layout_alignParentTop="true"
        android:layout_marginTop="6dp"
        android:layout_marginEnd="6dp"
        android:layout_marginRight="6dp"
        android:layout_toStartOf="@+id/manuallyAddPc"
        android:layout_toLeftOf="@+id/manuallyAddPc"
        android:paddingLeft="14dp"
        android:paddingRight="14dp"
        android:text="🔗 输入连接码"
        android:textSize="13sp"
        android:textAllCaps="false"
        android:textColor="#FFFFFF"
        android:background="#CC0EA5E9"
        android:preferKeepClear="true" />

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
        style="?android:attr/borderlessButtonStyle"/>""",
    )

    # 7. Patch PcView.java -> secondary advanced view compatibility
    pc_view = moonlight_root / "app/src/main/java/com/limelight/PcView.java"
    replace_once(
        pc_view,
        "import com.limelight.utils.UiHelper;",
        "import com.limelight.pockethud.PocketHudTunnelManager;\nimport com.limelight.utils.UiHelper;\nimport android.widget.Button;",
    )
    replace_once(
        pc_view,
        """                    // Start updates
                    startComputerUpdates();

                    // Force a keypair to be generated early to avoid discovery delays""",
        """                    // Start updates
                    startComputerUpdates();

                    PocketHudTunnelManager.ensureTunnelAndRegisterHost(
                            PcView.this, localBinder, new Runnable() {
                                @Override
                                public void run() {
                                    refreshPocketHudButton();
                                }
                            });

                    // Force a keypair to be generated early to avoid discovery delays""",
    )
    replace_once(
        pc_view,
        """        helpButton.setOnClickListener(new OnClickListener() {
            @Override
            public void onClick(View v) {
                HelpLauncher.launchSetupGuide(PcView.this);
            }
        });""",
        """        helpButton.setOnClickListener(new OnClickListener() {
            @Override
            public void onClick(View v) {
                HelpLauncher.launchSetupGuide(PcView.this);
            }
        });

        Button pairRoomButton = findViewById(R.id.pairRoomButton);
        if (pairRoomButton != null) {
            pairRoomButton.setText(PocketHudTunnelManager.getBannerText(PcView.this));
            pairRoomButton.setOnClickListener(new OnClickListener() {
                @Override
                public void onClick(View v) {
                    PocketHudTunnelManager.showPairDialog(
                            PcView.this, managerBinder, new Runnable() {
                                @Override
                                public void run() {
                                    refreshPocketHudButton();
                                }
                            });
                }
            });
        }""",
    )
    replace_once(
        pc_view,
        """        inForeground = true;
        startComputerUpdates();
    }""",
        """        inForeground = true;
        refreshPocketHudButton();
        startComputerUpdates();
    }

    private void refreshPocketHudButton() {
        Button pairRoomButton = findViewById(R.id.pairRoomButton);
        if (pairRoomButton != null) {
            pairRoomButton.setText(PocketHudTunnelManager.getBannerText(this));
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == PocketHudTunnelManager.VPN_PERMISSION_REQUEST_CODE) {
            PocketHudTunnelManager.onVpnPermissionResult(
                    this, resultCode, managerBinder, new Runnable() {
                        @Override
                        public void run() {
                            refreshPocketHudButton();
                        }
                    });
        }
    }""",
    )

    # 8. Patch activity_game.xml -> add Skydive quick action HUD pill (Right Option wake, Double-Esc stop, Mic mute)
    game_layout = moonlight_root / "app/src/main/res/layout/activity_game.xml"
    replace_once(
        game_layout,
        "</merge>",
        """    <LinearLayout
        android:id="@+id/pocketHudBar"
        android:layout_width="wrap_content"
        android:layout_height="wrap_content"
        android:layout_gravity="top|center_horizontal"
        android:layout_marginTop="8dp"
        android:orientation="horizontal"
        android:paddingLeft="8dp"
        android:paddingRight="8dp"
        android:paddingTop="4dp"
        android:paddingBottom="4dp"
        android:background="#990F172A"
        android:preferKeepClear="true"
        android:visibility="gone">

        <TextView
            android:id="@+id/pocketHudMicBtn"
            android:layout_width="wrap_content"
            android:layout_height="wrap_content"
            android:paddingLeft="10dp"
            android:paddingRight="10dp"
            android:paddingTop="4dp"
            android:paddingBottom="4dp"
            android:text="🎙️ 麦 ON"
            android:textColor="#4ADE80"
            android:textSize="12sp"
            android:clickable="true"
            android:focusable="false" />

        <TextView
            android:id="@+id/pocketHudWakeBtn"
            android:layout_width="wrap_content"
            android:layout_height="wrap_content"
            android:paddingLeft="10dp"
            android:paddingRight="10dp"
            android:paddingTop="4dp"
            android:paddingBottom="4dp"
            android:text="⌥ 唤醒 Skydive"
            android:textColor="#38BDF8"
            android:textSize="12sp"
            android:clickable="true"
            android:focusable="false" />

        <TextView
            android:id="@+id/pocketHudEscBtn"
            android:layout_width="wrap_content"
            android:layout_height="wrap_content"
            android:paddingLeft="10dp"
            android:paddingRight="10dp"
            android:paddingTop="4dp"
            android:paddingBottom="4dp"
            android:text="⏹ 双击Esc"
            android:textColor="#F87171"
            android:textSize="12sp"
            android:clickable="true"
            android:focusable="false" />

        <TextView
            android:id="@+id/pocketHudMacDimBtn"
            android:layout_width="wrap_content"
            android:layout_height="wrap_content"
            android:paddingLeft="10dp"
            android:paddingRight="10dp"
            android:paddingTop="4dp"
            android:paddingBottom="4dp"
            android:text="💻 电脑黑屏"
            android:textColor="#CBD5E1"
            android:textSize="12sp"
            android:clickable="true"
            android:focusable="false" />

        <TextView
            android:id="@+id/pocketHudLockBtn"
            android:layout_width="wrap_content"
            android:layout_height="wrap_content"
            android:paddingLeft="10dp"
            android:paddingRight="10dp"
            android:paddingTop="4dp"
            android:paddingBottom="4dp"
            android:text="🛡️ 揣兜锁"
            android:textColor="#FBBF24"
            android:textSize="12sp"
            android:clickable="true"
            android:focusable="false" />
    </LinearLayout>

</merge>""",
    )

    # 9. Patch Game.java -> real-time 16kHz mic return + RECORD_AUDIO permission + Skydive Right Option / Double-Esc
    game_java = moonlight_root / "app/src/main/java/com/limelight/Game.java"
    replace_once(
        game_java,
        "import com.limelight.utils.UiHelper;",
        "import com.limelight.pockethud.PocketHudConfig;\nimport com.limelight.pockethud.PocketHudDisplayGuard;\nimport com.limelight.pockethud.PocketHudMicStreamer;\nimport com.limelight.utils.UiHelper;\nimport android.Manifest;\nimport android.widget.LinearLayout;",
    )
    replace_once(
        game_java,
        "    private MediaCodecDecoderRenderer decoderRenderer;",
        """    private static final int POCKETHUD_MIC_PERM_REQ = 19411;
    private PocketHudMicStreamer pocketHudMicStreamer;
    private PocketHudDisplayGuard pocketHudDisplayGuard;
    private String pocketHudStreamHost;
    private LinearLayout pocketHudBarView;
    private TextView pocketHudMicBtnView;

    private MediaCodecDecoderRenderer decoderRenderer;""",
    )
    replace_once(
        game_java,
        "        String host = Game.this.getIntent().getStringExtra(EXTRA_HOST);",
        """        String host = Game.this.getIntent().getStringExtra(EXTRA_HOST);
        this.pocketHudStreamHost = host;
        this.pocketHudDisplayGuard = new PocketHudDisplayGuard(Game.this, host);
        setupPocketHudOverlayAndPermissions();""",
    )
    replace_once(
        game_java,
        """                // Update GameManager state to indicate we're in game
                UiHelper.notifyStreamConnected(Game.this);

                hideSystemUi(1000);""",
        """                // Update GameManager state to indicate we're in game
                UiHelper.notifyStreamConnected(Game.this);

                startPocketHudMicIfPermitted();
                if (pocketHudDisplayGuard != null) {
                    pocketHudDisplayGuard.onStreamStarted();
                }
                if (pocketHudBarView != null && PocketHudConfig.load(Game.this).hudBarEnabled) {
                    pocketHudBarView.setVisibility(View.VISIBLE);
                }

                hideSystemUi(1000);""",
    )
    replace_once(
        game_java,
        """        // Destroy the capture provider
        inputCaptureProvider.destroy();
    }""",
        """        stopPocketHudMic();

        // Destroy the capture provider
        inputCaptureProvider.destroy();
    }""",
    )
    replace_once(
        game_java,
        """    private void stopConnection() {
        if (connecting || connected) {""",
        """    private void stopConnection() {
        stopPocketHudMic();
        if (connecting || connected) {""",
    )
    replace_once(
        game_java,
        """    @Override
    public boolean onKey(View view, int keyCode, KeyEvent keyEvent) {""",
        """    private void setupPocketHudOverlayAndPermissions() {
        pocketHudBarView = findViewById(R.id.pocketHudBar);
        pocketHudMicBtnView = findViewById(R.id.pocketHudMicBtn);
        TextView wakeBtn = findViewById(R.id.pocketHudWakeBtn);
        TextView escBtn = findViewById(R.id.pocketHudEscBtn);

        if (pocketHudMicBtnView != null) {
            pocketHudMicBtnView.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    if (pocketHudMicStreamer == null || !pocketHudMicStreamer.isRunning()) {
                        startPocketHudMicIfPermitted();
                        return;
                    }
                    boolean nextMute = !pocketHudMicStreamer.isMuted();
                    pocketHudMicStreamer.setMuted(nextMute);
                    pocketHudMicBtnView.setText(nextMute ? "🔇 麦静音" : "🎙️ 麦 ON");
                    pocketHudMicBtnView.setTextColor(nextMute ? 0xFF94A3B8 : 0xFF4ADE80);
                }
            });
        }
        if (wakeBtn != null) {
            wakeBtn.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    sendPocketHudRightOption();
                }
            });
        }
        if (escBtn != null) {
            escBtn.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    sendPocketHudDoubleEsc();
                }
            });
        }
        TextView macDimBtn = findViewById(R.id.pocketHudMacDimBtn);
        if (macDimBtn != null) {
            macDimBtn.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    if (pocketHudDisplayGuard != null) {
                        pocketHudDisplayGuard.toggleRemoteMacBlackout();
                    }
                }
            });
        }
        TextView lockBtn = findViewById(R.id.pocketHudLockBtn);
        if (lockBtn != null) {
            lockBtn.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    if (pocketHudDisplayGuard != null) {
                        pocketHudDisplayGuard.engageTouchLock(new Runnable() {
                            @Override
                            public void run() {
                                sendPocketHudRightOption();
                            }
                        });
                    }
                }
            });
        }

        PocketHudConfig cfg = PocketHudConfig.load(this);
        if (cfg.autoMicEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                suppressPipRefCount++;
                requestPermissions(new String[] { Manifest.permission.RECORD_AUDIO }, POCKETHUD_MIC_PERM_REQ);
            }
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == POCKETHUD_MIC_PERM_REQ) {
            if (suppressPipRefCount > 0) {
                suppressPipRefCount--;
                updatePipAutoEnter();
            }
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED && connected) {
                startPocketHudMicIfPermitted();
            }
        }
    }

    private void startPocketHudMicIfPermitted() {
        PocketHudConfig cfg = PocketHudConfig.load(this);
        if (!cfg.autoMicEnabled || pocketHudStreamHost == null || pocketHudStreamHost.isEmpty()) {
            return;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        if (pocketHudMicStreamer == null) {
            pocketHudMicStreamer = new PocketHudMicStreamer(
                    pocketHudStreamHost, PocketHudConfig.MIC_UDP_PORT);
        }
        pocketHudMicStreamer.start();
        if (pocketHudMicBtnView != null) {
            pocketHudMicBtnView.setText("🎙️ 麦 ON");
            pocketHudMicBtnView.setTextColor(0xFF4ADE80);
        }
    }

    private void stopPocketHudMic() {
        if (pocketHudMicStreamer != null) {
            pocketHudMicStreamer.stop();
            pocketHudMicStreamer = null;
        }
        if (pocketHudDisplayGuard != null) {
            pocketHudDisplayGuard.onStreamStopped();
        }
    }

    public void sendPocketHudRightOption() {
        if (conn == null || keyboardTranslator == null) {
            return;
        }
        final short rightAlt = keyboardTranslator.translate(KeyEvent.KEYCODE_ALT_RIGHT, -1);
        new Thread(new Runnable() {
            @Override
            public void run() {
                conn.sendKeyboardInput(rightAlt, KeyboardPacket.KEY_DOWN, KeyboardPacket.MODIFIER_ALT, (byte) 0);
                try { Thread.sleep(45); } catch (InterruptedException ignored) {}
                conn.sendKeyboardInput(rightAlt, KeyboardPacket.KEY_UP, (byte) 0, (byte) 0);
            }
        }, "PocketHUD-RightOption").start();
    }

    public void sendPocketHudDoubleEsc() {
        if (conn == null || keyboardTranslator == null) {
            return;
        }
        final short esc = keyboardTranslator.translate(KeyEvent.KEYCODE_ESCAPE, -1);
        new Thread(new Runnable() {
            @Override
            public void run() {
                for (int i = 0; i < 2; i++) {
                    conn.sendKeyboardInput(esc, KeyboardPacket.KEY_DOWN, (byte) 0, (byte) 0);
                    try { Thread.sleep(30); } catch (InterruptedException ignored) {}
                    conn.sendKeyboardInput(esc, KeyboardPacket.KEY_UP, (byte) 0, (byte) 0);
                    if (i == 0) {
                        try { Thread.sleep(55); } catch (InterruptedException ignored) {}
                    }
                }
            }
        }, "PocketHUD-DoubleEsc").start();
    }

    @Override
    public boolean onKey(View view, int keyCode, KeyEvent keyEvent) {""",
    )
    print(f"[PocketHUD] Successfully applied Android v1.1.0 unified overlay to {moonlight_root}")


def main() -> int:
    if len(sys.argv) != 2:
        print("Usage: apply-overlay.py <moonlight-android-root>", file=sys.stderr)
        return 1
    moonlight_root = Path(sys.argv[1]).resolve()
    unified_android_dir = Path(__file__).resolve().parent
    apply_overlay(moonlight_root, unified_android_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
