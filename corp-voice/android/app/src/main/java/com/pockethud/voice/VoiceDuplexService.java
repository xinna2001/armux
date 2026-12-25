package com.pockethud.voice;

import android.annotation.SuppressLint;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.hardware.display.DisplayManager;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.Process;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.provider.Settings;
import android.util.Log;
import android.view.Display;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

public class VoiceDuplexService extends Service {
    private static final String TAG = "PocketHUD-Voice";
    private static final String CHANNEL_ID = "pockethud_voice_channel";
    private static final int NOTIF_ID = 48020;

    public static final String ACTION_START = "com.pockethud.voice.START";
    public static final String ACTION_STOP = "com.pockethud.voice.STOP";
    public static final String ACTION_WAKE_AI = "com.pockethud.voice.WAKE_AI";
    public static final String ACTION_TOGGLE_TOUCH_LOCK = "com.pockethud.voice.TOGGLE_TOUCH_LOCK";

    private static final byte PHV1_TYPE_AUDIO_UP = 0x01;
    private static final byte PHV1_TYPE_AUDIO_DOWN = 0x02;
    private static final byte PHV1_TYPE_CMD_KEY = 0x03;
    private static final byte PHV1_TYPE_PING = 0x04;
    private static final byte PHV1_TYPE_PONG = 0x05;
    private static final byte PHV1_TYPE_META = 0x06;

    private static final int UP_SAMPLE_RATE = 16000;
    private static final int UP_SAMPLES_20MS = 320;
    private static final int DOWN_SAMPLE_RATE = 24000;

    private static volatile boolean serviceRunning = false;
    private static volatile boolean sessionConnected = false;
    private static volatile boolean micMuted = false;
    private static volatile boolean touchGuardActive = false;
    private static volatile String statusText = "未连接";
    private static volatile String activeHost = "";
    private static volatile String activeMacUser = "bytedance";
    private static volatile String activeFeishuMeetingUrl = "";
    private static volatile String activeFeishuStateText = "";
    private static volatile long feishuEventSeq = 0L;
    private static volatile VoiceDuplexService activeInstance = null;

    private final AtomicBoolean workerRunning = new AtomicBoolean(false);
    private final AtomicBoolean supersededByPeer = new AtomicBoolean(false);
    private final Object sendLock = new Object();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private volatile Socket activeSocket = null;
    private volatile OutputStream activeOut = null;
    private volatile String activeServerNonceHex = "";
    private volatile String activeServerEphPubHex = "";
    private Thread sessionThread;

    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;

    private int savedSysBrightness = -1;
    private int savedSysBrightnessMode = -1;
    private boolean didModifySysBrightness = false;
    private View overlayGuardView = null;
    private Runnable longPressUnlockRunnable = null;
    private long lastTapMs = 0L;
    private DisplayManager displayManager = null;
    private int trackedHmdDisplayId = -1;

    private int findPhysicalPresentationDisplayId() {
        if (displayManager == null) return -1;
        Display[] pres = displayManager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION);
        if (pres != null) {
            for (Display d : pres) {
                if (d.getDisplayId() != Display.DEFAULT_DISPLAY) {
                    return d.getDisplayId();
                }
            }
        }
        return -1;
    }

    private final DisplayManager.DisplayListener hmdDisplayListener = new DisplayManager.DisplayListener() {
        @Override
        public void onDisplayAdded(int displayId) {
            if (displayId != Display.DEFAULT_DISPLAY && trackedHmdDisplayId < 0) {
                int pId = findPhysicalPresentationDisplayId();
                if (pId == displayId) {
                    trackedHmdDisplayId = displayId;
                }
            }
        }

        @Override
        public void onDisplayRemoved(int displayId) {
            if (displayId == trackedHmdDisplayId && trackedHmdDisplayId >= 0 && serviceRunning) {
                if (findPhysicalPresentationDisplayId() < 0) {
                    trackedHmdDisplayId = -1;
                    statusText = "检测到头显已拔出，已自动断开并把电脑重新锁屏";
                    gracefulUserStop();
                }
            }
        }

        @Override
        public void onDisplayChanged(int displayId) {}
    };

    public static boolean isServiceRunning() { return serviceRunning; }
    public static boolean isSessionConnected() { return sessionConnected; }
    public static boolean isMicMuted() { return micMuted; }
    public static boolean isTouchGuardActive() { return touchGuardActive; }
    public static String getStatusText() { return statusText; }
    public static String getActiveHost() { return activeHost; }
    public static String getActiveMacUser() { return activeMacUser; }
    public static String getActiveFeishuMeetingUrl() { return activeFeishuMeetingUrl; }
    public static String getActiveFeishuStateText() { return activeFeishuStateText; }
    public static long getFeishuEventSeq() { return feishuEventSeq; }

    public static void setMicMuted(boolean muted) {
        micMuted = muted;
        sendShortcutToMac(muted ? "MUTE_AI_NOW" : "UNMUTE_STANDBY");
    }

    public static boolean sendShortcutToMac(final String cmdName) {
        final VoiceDuplexService inst = activeInstance;
        if (inst == null || !sessionConnected) return false;
        new Thread(new Runnable() {
            @Override
            public void run() {
                inst.writeControlCommand(cmdName);
            }
        }, "PHUD-SendCmd").start();
        return true;
    }

    public static void requestOverlayTouchLock(boolean enable) {
        final VoiceDuplexService inst = activeInstance;
        if (inst == null) return;
        inst.mainHandler.post(new Runnable() {
            @Override
            public void run() {
                if (enable) inst.showTransparentTouchGuard();
                else inst.hideTransparentTouchGuard();
            }
        });
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        activeInstance = this;
        createNotificationChannel();
        displayManager = (DisplayManager) getSystemService(Context.DISPLAY_SERVICE);
        if (displayManager != null) {
            trackedHmdDisplayId = findPhysicalPresentationDisplayId();
            displayManager.registerDisplayListener(hmdDisplayListener, mainHandler);
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : null;
        if (ACTION_STOP.equals(action)) {
            statusText = "已断开（电脑已自动重新锁屏，双端恢复原亮度）";
            gracefulUserStop();
            return START_NOT_STICKY;
        }
        if (ACTION_WAKE_AI.equals(action)) {
            micMuted = false;
            sendShortcutToMac("WAKE_OPTION");
            return START_STICKY;
        }
        if (ACTION_TOGGLE_TOUCH_LOCK.equals(action)) {
            if (touchGuardActive) hideTransparentTouchGuard();
            else showTransparentTouchGuard();
            return START_STICKY;
        }

        VoiceCodeConfig cfg = VoiceCodeConfig.load(this);
        if (!cfg.valid) {
            statusText = "连接码格式有误";
            stopSelf();
            return START_NOT_STICKY;
        }

        startForeground(NOTIF_ID, buildNotification("正在通过飞连内网连接办公 Mac..."));
        acquireLocks();
        startDuplexEngine(cfg);
        return START_STICKY;
    }

    private void gracefulUserStop() {
        VncDesktopController.get().stop();
        new Thread(new Runnable() {
            @Override
            public void run() {
                if (sessionConnected) {
                    writeControlCommand("END_SESSION");
                    try { Thread.sleep(80); } catch (InterruptedException ignored) {}
                }
                stopDuplexEngine();
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        hideTransparentTouchGuard();
                        restoreSystemBrightnessIfModified();
                        stopForeground(true);
                        stopSelf();
                    }
                });
            }
        }, "PHUD-GracefulStop").start();
    }

    @Override
    public void onDestroy() {
        if (displayManager != null) {
            try { displayManager.unregisterDisplayListener(hmdDisplayListener); } catch (Throwable ignored) {}
        }
        hideTransparentTouchGuard();
        restoreSystemBrightnessIfModified();
        stopDuplexEngine();
        releaseLocks();
        if (activeInstance == this) {
            activeInstance = null;
        }
        super.onDestroy();
    }

    private void dimSystemBrightnessIfPermitted() {
        try {
            if (!Settings.System.canWrite(this)) return;
            ContentResolver cr = getContentResolver();
            if (!didModifySysBrightness) {
                savedSysBrightnessMode = Settings.System.getInt(cr, Settings.System.SCREEN_BRIGHTNESS_MODE, Settings.System.SCREEN_BRIGHTNESS_MODE_AUTOMATIC);
                savedSysBrightness = Settings.System.getInt(cr, Settings.System.SCREEN_BRIGHTNESS, 128);
                didModifySysBrightness = true;
            }
            Settings.System.putInt(cr, Settings.System.SCREEN_BRIGHTNESS_MODE, Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL);
            Settings.System.putInt(cr, Settings.System.SCREEN_BRIGHTNESS, 1);
        } catch (Throwable t) {
            Log.w(TAG, "System brightness dim note: " + t);
        }
    }

    private void restoreSystemBrightnessIfModified() {
        if (!didModifySysBrightness) return;
        try {
            if (Settings.System.canWrite(this)) {
                ContentResolver cr = getContentResolver();
                if (savedSysBrightness > 1) {
                    Settings.System.putInt(cr, Settings.System.SCREEN_BRIGHTNESS, savedSysBrightness);
                }
                if (savedSysBrightnessMode >= 0) {
                    Settings.System.putInt(cr, Settings.System.SCREEN_BRIGHTNESS_MODE, savedSysBrightnessMode);
                }
            }
        } catch (Throwable ignored) {}
        didModifySysBrightness = false;
    }

    @SuppressWarnings("deprecation")
    private void showTransparentTouchGuard() {
        if (overlayGuardView != null || !Settings.canDrawOverlays(this)) return;
        try {
            final WindowManager wm = (WindowManager) getSystemService(Context.WINDOW_SERVICE);
            if (wm == null) return;

            int winType = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                    ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                    : WindowManager.LayoutParams.TYPE_PHONE;

            WindowManager.LayoutParams lp = new WindowManager.LayoutParams(
                    WindowManager.LayoutParams.MATCH_PARENT,
                    WindowManager.LayoutParams.MATCH_PARENT,
                    winType,
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                            | WindowManager.LayoutParams.FLAG_FULLSCREEN
                            | WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                    PixelFormat.TRANSLUCENT);
            lp.screenBrightness = 0.01f; // Dims phone hardware backlight to 1% without darkening mirrored AR glasses!
            lp.gravity = Gravity.TOP | Gravity.START;

            FrameLayout guard = new FrameLayout(this);
            // 100% transparent over VNC so mirrored AR glasses stay crisp & bright while phone screen absorbs pocket touches!
            guard.setBackgroundColor(Color.TRANSPARENT);

            TextView hintPill = new TextView(this);
            hintPill.setText("🛡️ 防误触已锁（长按 1.5s 解锁 · 双击唤醒AI）");
            hintPill.setTextSize(10.5f);
            hintPill.setTextColor(0x55FFFFFF);
            hintPill.setPadding(24, 10, 24, 10);
            FrameLayout.LayoutParams hp = new FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT);
            hp.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
            hp.bottomMargin = 36;
            guard.addView(hintPill, hp);

            guard.setOnTouchListener(new View.OnTouchListener() {
                @Override
                public boolean onTouch(View v, MotionEvent ev) {
                    int act = ev.getActionMasked();
                    if (act == MotionEvent.ACTION_DOWN) {
                        longPressUnlockRunnable = new Runnable() {
                            @Override
                            public void run() {
                                vibrateShort();
                                hideTransparentTouchGuard();
                            }
                        };
                        mainHandler.postDelayed(longPressUnlockRunnable, 1450L);
                    } else if (act == MotionEvent.ACTION_UP || act == MotionEvent.ACTION_CANCEL) {
                        if (longPressUnlockRunnable != null) {
                            mainHandler.removeCallbacks(longPressUnlockRunnable);
                            longPressUnlockRunnable = null;
                        }
                        if (act == MotionEvent.ACTION_UP) {
                            long now = System.currentTimeMillis();
                            if (now - lastTapMs < 350L) {
                                vibrateShort();
                                micMuted = false;
                                sendShortcutToMac("WAKE_OPTION");
                                lastTapMs = 0L;
                            } else {
                                lastTapMs = now;
                            }
                        }
                    }
                    return true; // Consume all pocket touches
                }
            });

            wm.addView(guard, lp);
            overlayGuardView = guard;
            touchGuardActive = true;
            updateNotification("🛡️ 透明防误触已锁 · 长按屏幕 1.5s 或点此断开");
        } catch (Throwable t) {
            Log.w(TAG, "Overlay guard warning: " + t);
        }
    }

    private void hideTransparentTouchGuard() {
        if (longPressUnlockRunnable != null) {
            mainHandler.removeCallbacks(longPressUnlockRunnable);
            longPressUnlockRunnable = null;
        }
        if (overlayGuardView != null) {
            try {
                WindowManager wm = (WindowManager) getSystemService(Context.WINDOW_SERVICE);
                if (wm != null) wm.removeView(overlayGuardView);
            } catch (Throwable ignored) {}
            overlayGuardView = null;
        }
        touchGuardActive = false;
        if (sessionConnected) {
            updateNotification("🟢 双工语音在线 · 可点通知栏唤醒或断开");
        }
    }

    private void vibrateShort() {
        try {
            Vibrator vib = (Vibrator) getSystemService(Context.VIBRATOR_SERVICE);
            if (vib == null) return;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vib.vibrate(VibrationEffect.createOneShot(45, VibrationEffect.DEFAULT_AMPLITUDE));
            } else {
                vib.vibrate(45);
            }
        } catch (Throwable ignored) {}
    }

    private void acquireLocks() {
        try {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            if (pm != null && (wakeLock == null || !wakeLock.isHeld())) {
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PocketHUDVoice::DuplexLock");
                wakeLock.acquire();
            }
            WifiManager wm = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm != null && (wifiLock == null || !wifiLock.isHeld())) {
                wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "PocketHUDVoice::WifiLock");
                wifiLock.acquire();
            }
        } catch (Throwable t) {
            Log.w(TAG, "Lock acquire warning: " + t);
        }
    }

    private void releaseLocks() {
        try {
            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        } catch (Throwable ignored) {}
        try {
            if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
        } catch (Throwable ignored) {}
    }

    private synchronized void startDuplexEngine(final VoiceCodeConfig cfg) {
        stopDuplexEngine();
        serviceRunning = true;
        micMuted = false;
        activeMacUser = "bytedance";
        activeFeishuMeetingUrl = "";
        activeFeishuStateText = "";
        supersededByPeer.set(false);
        workerRunning.set(true);
        statusText = "正在连接飞连内网语音桥...";

        sessionThread = new Thread(new Runnable() {
            @Override
            public void run() {
                runSupervisorLoop(cfg);
            }
        }, "PocketHUD-VoiceSupervisor");
        sessionThread.start();
    }

    private synchronized void stopDuplexEngine() {
        workerRunning.set(false);
        serviceRunning = false;
        sessionConnected = false;
        activeHost = "";
        activeFeishuMeetingUrl = "";
        activeFeishuStateText = "";
        closeActiveSocket();
        if (sessionThread != null && sessionThread != Thread.currentThread()) {
            sessionThread.interrupt();
            try { sessionThread.join(700); } catch (InterruptedException ignored) {}
            sessionThread = null;
        }
        restoreNormalAudioRouting();
    }

    private void closeActiveSocket() {
        Socket s = activeSocket;
        activeSocket = null;
        activeOut = null;
        if (s != null) {
            try { s.close(); } catch (Throwable ignored) {}
        }
    }

    private void runSupervisorLoop(VoiceCodeConfig cfg) {
        int attempt = 0;
        boolean autoLaunchedVncOnce = false;

        while (workerRunning.get() && !supersededByPeer.get() && !Thread.currentThread().isInterrupted()) {
            attempt++;
            Set<String> candidates = new LinkedHashSet<>(cfg.candidateHosts);
            List<String> discovered = discoverSameLanHosts(cfg.getDiscoveryTag(), cfg.port);
            candidates.addAll(discovered);

            if (candidates.isEmpty()) {
                statusText = "未找到内网地址：请确认手机已打开飞连 (Seal)";
                try { Thread.sleep(1500); } catch (InterruptedException e) { break; }
                continue;
            }

            Socket connectedSock = null;
            String wonHost = null;

            for (String host : candidates) {
                if (!workerRunning.get()) return;
                statusText = "正在连接 " + host + ":" + cfg.port + " ...";
                Socket s = tryConnectAndAuthenticate(host, cfg.port, cfg.getAuthTokenHex());
                if (s != null) {
                    connectedSock = s;
                    wonHost = host;
                    break;
                }
            }

            if (connectedSock == null) {
                sessionConnected = false;
                statusText = attempt >= 2
                        ? "暂未连上电脑：请确认手机已开启飞连 VPN 且电脑已打开 ARMux"
                        : "正在寻址办公电脑语音桥 (" + attempt + ")...";
                updateNotification(statusText);
                try { Thread.sleep(1200); } catch (InterruptedException e) { break; }
                continue;
            }

            attempt = 0;
            activeSocket = connectedSock;
            activeHost = wonHost;
            sessionConnected = true;
            statusText = "双工语音在线 (" + wonHost + ") · 双端已自动调暗";
            updateNotification("🟢 双工语音在线 · 长按 1.5s 解锁或点此断开");

            final boolean shouldAutoLaunchVnc = !autoLaunchedVncOnce;
            final String vncHost = wonHost;
            final String srvNonce = activeServerNonceHex;
            final String srvPub = activeServerEphPubHex;
            VoiceCodeConfig liveCfg = VoiceCodeConfig.load(VoiceDuplexService.this);
            final String effectivePass = !liveCfg.macPassword.isEmpty() ? liveCfg.macPassword : cfg.macPassword;
            final String effectiveUser = !liveCfg.macUsername.isEmpty() ? liveCfg.macUsername : (cfg.macUsername.isEmpty() ? activeMacUser : cfg.macUsername);
            if (!effectivePass.isEmpty() && !srvNonce.isEmpty() && !srvPub.isEmpty()) {
                String sealedUnlock = VoiceCodeConfig.sealUnlockEnvelope(cfg.getAuthTokenHex(), srvNonce, srvPub, effectiveUser, effectivePass);
                if (!sealedUnlock.isEmpty()) {
                    writeControlCommand(sealedUnlock);
                }
            }
            mainHandler.postDelayed(new Runnable() {
                @Override
                public void run() {
                    if (!sessionConnected) return;
                    VncDesktopController.get().promoteVerifiedVoiceHost(vncHost);
                    if (shouldAutoLaunchVnc && !VncDesktopController.get().isConnected() && !VncDesktopController.get().isConnecting()) {
                        if (!effectivePass.isEmpty()) {
                            List<String> hosts = new ArrayList<>();
                            hosts.add(vncHost);
                            hosts.addAll(liveCfg.candidateHosts);
                            VncDesktopController.get().startWithCandidates(VoiceDuplexService.this, hosts, effectiveUser, effectivePass);
                        }
                    }
                }
            }, effectivePass.isEmpty() ? 0L : 1450L);

            routeAudioToBluetoothHeadset();
            runActiveDuplexStreaming(connectedSock, cfg.getAuthTokenHex(), effectiveUser, effectivePass);
            autoLaunchedVncOnce = true;

            sessionConnected = false;
            closeActiveSocket();

            if (supersededByPeer.get()) {
                statusText = "已在另一台手机接管语音，本机已自动释放";
                workerRunning.set(false);
                serviceRunning = false;
                VncDesktopController.get().stop();
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        hideTransparentTouchGuard();
                        restoreSystemBrightnessIfModified();
                        stopForeground(true);
                        stopSelf();
                    }
                });
                return;
            }

            if (workerRunning.get()) {
                statusText = "网络切换，正在秒级自动重连...";
                updateNotification(statusText);
                try { Thread.sleep(600); } catch (InterruptedException e) { break; }
            }
        }
    }

    private static String readAsciiLine(InputStream is, int maxChars) throws IOException {
        StringBuilder line = new StringBuilder();
        for (int i = 0; i < maxChars; i++) {
            int b = is.read();
            if (b < 0) break;
            if (b == '\n') break;
            if (b != '\r') line.append((char) b);
        }
        return line.toString().trim();
    }

    private Socket tryConnectAndAuthenticate(String host, int port, String authHex) {
        Socket s = new Socket();
        try {
            s.connect(new InetSocketAddress(host, port), 1400);
            s.setTcpNoDelay(true);
            try { s.setTrafficClass(0x10); } catch (Throwable ignored) {}
            s.setSoTimeout(4000);

            OutputStream os = s.getOutputStream();
            InputStream is = s.getInputStream();

            os.write("HELLO PHV2\n".getBytes(StandardCharsets.UTF_8));
            os.flush();

            String challLine = readAsciiLine(is, 160);
            if (challLine.startsWith("CHALLENGE ")) {
                String[] parts = challLine.substring("CHALLENGE ".length()).trim().split("\\s+");
                String srvNonce = parts.length >= 1 ? parts[0].trim() : "";
                String srvPub = parts.length >= 2 ? parts[1].trim() : "";
                String hmacHex = VoiceCodeConfig.computeAuth2HmacHex(authHex, srvNonce);
                if (!hmacHex.isEmpty()) {
                    os.write(("AUTH2 " + hmacHex + "\n").getBytes(StandardCharsets.UTF_8));
                    os.flush();
                    String okLine = readAsciiLine(is, 280);
                    if (okLine.startsWith("OK PHV1")) {
                        String parsedNonce = srvNonce;
                        String parsedPub = srvPub;
                        String parsedSmac = "";
                        for (String tok : okLine.split("\\s+")) {
                            if (tok.startsWith("NONCE=") && tok.length() >= 38) {
                                parsedNonce = tok.substring(6, 38);
                            } else if (tok.startsWith("PUB=") && tok.length() >= 68) {
                                parsedPub = tok.substring(4, 68);
                            } else if (tok.startsWith("SMAC=") && tok.length() >= 69) {
                                parsedSmac = tok.substring(5, 69);
                            }
                        }
                        if (!VoiceCodeConfig.verifyServerPubMac(authHex, parsedNonce, parsedPub, parsedSmac)) {
                            try { s.close(); } catch (Throwable ignored) {}
                            return null;
                        }
                        s.setSoTimeout(12000);
                        activeServerNonceHex = parsedNonce;
                        activeServerEphPubHex = parsedPub;
                        activeOut = os;
                        return s;
                    }
                }
            }
        } catch (Throwable ignored) {}
        try { s.close(); } catch (Throwable ignored) {}
        return null;
    }

    private void runActiveDuplexStreaming(final Socket sock, final String authHex, final String macUser, final String macPass) {
        final AtomicBoolean linkAlive = new AtomicBoolean(true);

        Thread uplinkThread = new Thread(new Runnable() {
            @Override
            public void run() {
                runMicUplinkLoop(linkAlive);
            }
        }, "PHUD-VoiceUplink");

        Thread keepaliveThread = new Thread(new Runnable() {
            @Override
            public void run() {
                byte[] ping = new byte[8];
                writePhv1Header(ping, PHV1_TYPE_PING, (byte) 0, 0);
                while (workerRunning.get() && linkAlive.get()) {
                    try {
                        Thread.sleep(3000);
                        synchronized (sendLock) {
                            if (activeOut != null) {
                                activeOut.write(ping);
                                activeOut.flush();
                            }
                        }
                    } catch (Throwable t) {
                        linkAlive.set(false);
                        break;
                    }
                }
            }
        }, "PHUD-VoicePing");

        uplinkThread.start();
        keepaliveThread.start();

        runSpeakerDownlinkLoop(sock, linkAlive, authHex, macUser, macPass);

        linkAlive.set(false);
        closeActiveSocket();
        uplinkThread.interrupt();
        keepaliveThread.interrupt();
        try { uplinkThread.join(500); } catch (InterruptedException ignored) {}
    }

    @SuppressLint("MissingPermission")
    private void runMicUplinkLoop(AtomicBoolean linkAlive) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        int minBuf = AudioRecord.getMinBufferSize(
                UP_SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minBuf <= 0) minBuf = 2048;
        int bufSize = Math.max(minBuf * 2, UP_SAMPLES_20MS * 8);

        AudioRecord recorder = null;
        AcousticEchoCanceler aec = null;
        NoiseSuppressor ns = null;

        try {
            int[] sources = new int[] {
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    MediaRecorder.AudioSource.MIC
            };
            for (int src : sources) {
                try {
                    AudioRecord r = new AudioRecord(
                            src, UP_SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bufSize);
                    if (r.getState() == AudioRecord.STATE_INITIALIZED) {
                        recorder = r;
                        break;
                    }
                    r.release();
                } catch (Throwable ignored) {}
            }
            if (recorder == null) {
                Log.w(TAG, "Microphone unavailable; keeping voice socket open for downlink & shortcuts");
                return;
            }

            int sid = recorder.getAudioSessionId();
            if (AcousticEchoCanceler.isAvailable()) {
                try {
                    aec = AcousticEchoCanceler.create(sid);
                    if (aec != null) aec.setEnabled(true);
                } catch (Throwable ignored) {}
            }
            if (NoiseSuppressor.isAvailable()) {
                try {
                    ns = NoiseSuppressor.create(sid);
                    if (ns != null) ns.setEnabled(true);
                } catch (Throwable ignored) {}
            }

            recorder.startRecording();

            short[] pcm = new short[UP_SAMPLES_20MS];
            int phudLen = 12 + UP_SAMPLES_20MS * 2;
            byte[] wire = new byte[8 + phudLen];
            writePhv1Header(wire, PHV1_TYPE_AUDIO_UP, (byte) 0, phudLen);
            ByteBuffer leBuf = ByteBuffer.wrap(wire, 8 + 12, UP_SAMPLES_20MS * 2).order(ByteOrder.LITTLE_ENDIAN);
            int seq = 0;

            while (workerRunning.get() && linkAlive.get() && !Thread.currentThread().isInterrupted()) {
                int readTotal = 0;
                while (readTotal < UP_SAMPLES_20MS && workerRunning.get() && linkAlive.get()) {
                    int n = recorder.read(pcm, readTotal, UP_SAMPLES_20MS - readTotal);
                    if (n <= 0) break;
                    readTotal += n;
                }
                if (readTotal < UP_SAMPLES_20MS) continue;
                if (micMuted) continue;

                writePhudPcmHeader(wire, 8, seq++, UP_SAMPLE_RATE, 1);
                leBuf.position(0);
                leBuf.asShortBuffer().put(pcm, 0, UP_SAMPLES_20MS);

                synchronized (sendLock) {
                    OutputStream os = activeOut;
                    if (os == null) break;
                    os.write(wire);
                }
            }
        } catch (Throwable t) {
            linkAlive.set(false);
        } finally {
            if (aec != null) { try { aec.release(); } catch (Throwable ignored) {} }
            if (ns != null) { try { ns.release(); } catch (Throwable ignored) {} }
            if (recorder != null) {
                try { recorder.stop(); } catch (Throwable ignored) {}
                try { recorder.release(); } catch (Throwable ignored) {}
            }
        }
    }

    private AudioTrack createResilientAudioTrack(int trackBufBytes) {
        AudioFormat fmt = new AudioFormat.Builder()
                .setSampleRate(DOWN_SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .build();

        // Tier 1: Standard VOICE_COMMUNICATION without PERFORMANCE_MODE_LOW_LATENCY
        // (USB-C DisplayPort AR glasses HDMI audio HALs reject LOW_LATENCY @ 24kHz with UnsupportedOperationException!)
        try {
            AudioAttributes voiceAttrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build();
            AudioTrack t = new AudioTrack(
                    voiceAttrs, fmt, trackBufBytes, AudioTrack.MODE_STREAM, AudioManager.AUDIO_SESSION_ID_GENERATE);
            if (t.getState() == AudioTrack.STATE_INITIALIZED) {
                t.play();
                return t;
            }
            t.release();
        } catch (Throwable ignored) {}

        // Tier 2: Standard USAGE_MEDIA fallback (guaranteed resampler path on all USB-C DP / HDMI HMD audio sinks)
        try {
            AudioAttributes mediaAttrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build();
            AudioTrack t = new AudioTrack(
                    mediaAttrs, fmt, trackBufBytes, AudioTrack.MODE_STREAM, AudioManager.AUDIO_SESSION_ID_GENERATE);
            if (t.getState() == AudioTrack.STATE_INITIALIZED) {
                t.play();
                return t;
            }
            t.release();
        } catch (Throwable ignored) {}

        return null;
    }

    private void runSpeakerDownlinkLoop(Socket sock, AtomicBoolean linkAlive, String authHex, String macUser, String macPass) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        long lastAutoUnlockMs = 0L;
        int minTrackBuf = AudioTrack.getMinBufferSize(
                DOWN_SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minTrackBuf <= 0) minTrackBuf = 4096;
        int trackBufBytes = Math.max(minTrackBuf * 2, (DOWN_SAMPLE_RATE * 2 * 100) / 1000);

        AudioTrack track = createResilientAudioTrack(trackBufBytes);
        try {
            InputStream is = sock.getInputStream();
            byte[] hdr = new byte[8];
            byte[] payload = new byte[4096];

            while (workerRunning.get() && linkAlive.get()) {
                readFully(is, hdr, 8);
                if (hdr[0] != 'P' || hdr[1] != 'H' || hdr[2] != 'V' || hdr[3] != '1') {
                    break;
                }
                byte ftype = hdr[4];
                int flen = ((hdr[6] & 0xFF) << 8) | (hdr[7] & 0xFF);
                if (flen < 0 || flen > payload.length) {
                    break;
                }
                if (flen > 0) {
                    readFully(is, payload, flen);
                }

                if (ftype == PHV1_TYPE_AUDIO_DOWN && flen > 12) {
                    if (track != null && payload[0] == 'P' && payload[1] == 'H' && payload[2] == 'U' && payload[3] == 'D') {
                        try {
                            track.write(payload, 12, flen - 12);
                        } catch (Throwable ignored) {}
                    }
                } else if (ftype == PHV1_TYPE_META && flen > 0) {
                    String meta = new String(payload, 0, flen, StandardCharsets.UTF_8).trim();
                    if ("SUPERSEDED".equals(meta)) {
                        supersededByPeer.set(true);
                        linkAlive.set(false);
                        break;
                    } else if (meta.startsWith("VNC_USER:")) {
                        String u = meta.substring("VNC_USER:".length()).trim();
                        int pipeIdx = u.indexOf('|');
                        if (pipeIdx >= 0) {
                            u = u.substring(0, pipeIdx).trim();
                        }
                        if (!u.isEmpty()) {
                            activeMacUser = u;
                        }
                    } else if (meta.startsWith("MEETING_URL:")) {
                        String url = meta.substring("MEETING_URL:".length()).trim();
                        if (!url.isEmpty()) {
                            activeFeishuMeetingUrl = url;
                            activeFeishuStateText = "🟢 Mac 飞书会议共享已开启，正在跳转飞书...";
                            feishuEventSeq++;
                        }
                    } else if (meta.startsWith("MAC_LOCK_STATE:")) {
                        String st = meta.substring("MAC_LOCK_STATE:".length()).trim();
                        if ("LOCKED".equals(st) && !macPass.isEmpty() && !activeServerNonceHex.isEmpty() && !activeServerEphPubHex.isEmpty()) {
                            long nowMs = System.currentTimeMillis();
                            if (nowMs - lastAutoUnlockMs >= 3200L) {
                                lastAutoUnlockMs = nowMs;
                                String u = !macUser.isEmpty() ? macUser : activeMacUser;
                                String sealedUnlock = VoiceCodeConfig.sealUnlockEnvelope(authHex, activeServerNonceHex, activeServerEphPubHex, u, macPass);
                                if (!sealedUnlock.isEmpty()) {
                                    writeControlCommand(sealedUnlock);
                                }
                            }
                        }
                    } else if (meta.startsWith("FEISHU_STATE:")) {
                        String rest = meta.substring("FEISHU_STATE:".length()).trim();
                        int sep = rest.indexOf(':');
                        activeFeishuStateText = sep >= 0 ? rest.substring(sep + 1).trim() : rest;
                        feishuEventSeq++;
                    }
                }
            }
        } catch (Throwable t) {
            linkAlive.set(false);
        } finally {
            if (track != null) {
                try { track.stop(); } catch (Throwable ignored) {}
                try { track.release(); } catch (Throwable ignored) {}
            }
        }
    }

    public void writeControlCommand(String cmd) {
        if (cmd == null || cmd.isEmpty()) return;
        byte[] cmdBytes = cmd.getBytes(StandardCharsets.UTF_8);
        byte[] frame = new byte[8 + cmdBytes.length];
        writePhv1Header(frame, PHV1_TYPE_CMD_KEY, (byte) 0, cmdBytes.length);
        System.arraycopy(cmdBytes, 0, frame, 8, cmdBytes.length);
        try {
            synchronized (sendLock) {
                if (activeOut != null) {
                    activeOut.write(frame);
                    activeOut.flush();
                }
            }
        } catch (Throwable ignored) {}
    }

    @SuppressLint("MissingPermission")
    private void routeAudioToBluetoothHeadset() {
        try {
            AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
            if (am == null) return;
            am.setMode(AudioManager.MODE_IN_COMMUNICATION);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                boolean btAllowed = checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT)
                        == android.content.pm.PackageManager.PERMISSION_GRANTED;
                List<AudioDeviceInfo> devs = am.getAvailableCommunicationDevices();
                AudioDeviceInfo chosen = null;
                for (AudioDeviceInfo d : devs) {
                    int t = d.getType();
                    if (btAllowed && (t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || t == AudioDeviceInfo.TYPE_BLE_HEADSET)) {
                        chosen = d;
                        break;
                    }
                    if (t == AudioDeviceInfo.TYPE_WIRED_HEADSET || t == AudioDeviceInfo.TYPE_USB_HEADSET) {
                        chosen = d;
                    }
                }
                if (chosen != null) {
                    am.setCommunicationDevice(chosen);
                }
            } else {
                am.startBluetoothSco();
                am.setBluetoothScoOn(true);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Bluetooth audio routing note: " + t);
        }
    }

    @SuppressLint("MissingPermission")
    private void restoreNormalAudioRouting() {
        try {
            AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
            if (am == null) return;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                am.clearCommunicationDevice();
            } else {
                am.setBluetoothScoOn(false);
                am.stopBluetoothSco();
            }
            am.setMode(AudioManager.MODE_NORMAL);
        } catch (Throwable ignored) {}
    }

    private static List<String> discoverSameLanHosts(String discTag, int port) {
        Set<String> hits = new LinkedHashSet<>();
        DatagramSocket ds = null;
        try {
            ds = new DatagramSocket();
            ds.setBroadcast(true);
            ds.setSoTimeout(220);
            byte[] probe = ("PHUD_VDISC:" + discTag).getBytes(StandardCharsets.UTF_8);

            Set<InetAddress> bcasts = new LinkedHashSet<>();
            try { bcasts.add(InetAddress.getByName("255.255.255.255")); } catch (Throwable ignored) {}
            Enumeration<NetworkInterface> nifs = NetworkInterface.getNetworkInterfaces();
            while (nifs != null && nifs.hasMoreElements()) {
                NetworkInterface nif = nifs.nextElement();
                if (!nif.isUp() || nif.isLoopback()) continue;
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress bc = ia.getBroadcast();
                    if (bc instanceof Inet4Address) bcasts.add(bc);
                }
            }
            for (InetAddress dst : bcasts) {
                try { ds.send(new DatagramPacket(probe, probe.length, dst, port)); } catch (Throwable ignored) {}
            }

            byte[] rbuf = new byte[128];
            String prefix = "PHUD_VHERE:" + discTag;
            long deadline = System.currentTimeMillis() + 220L;
            while (System.currentTimeMillis() < deadline) {
                DatagramPacket pkt = new DatagramPacket(rbuf, rbuf.length);
                ds.receive(pkt);
                String s = new String(pkt.getData(), pkt.getOffset(), pkt.getLength(), StandardCharsets.UTF_8).trim();
                if (s.startsWith(prefix) && pkt.getAddress() != null) {
                    hits.add(pkt.getAddress().getHostAddress());
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (ds != null) ds.close();
        }
        return new ArrayList<>(hits);
    }

    private static void readFully(InputStream is, byte[] buf, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = is.read(buf, off, len - off);
            if (n < 0) throw new IOException("EOF");
            off += n;
        }
    }

    private static void writePhv1Header(byte[] dst, byte type, byte flags, int len) {
        dst[0] = 'P';
        dst[1] = 'H';
        dst[2] = 'V';
        dst[3] = '1';
        dst[4] = type;
        dst[5] = flags;
        dst[6] = (byte) ((len >>> 8) & 0xFF);
        dst[7] = (byte) (len & 0xFF);
    }

    private static void writePhudPcmHeader(byte[] dst, int off, int seq, int sr, int ch) {
        dst[off] = 'P';
        dst[off + 1] = 'H';
        dst[off + 2] = 'U';
        dst[off + 3] = 'D';
        dst[off + 4] = (byte) ((seq >>> 24) & 0xFF);
        dst[off + 5] = (byte) ((seq >>> 16) & 0xFF);
        dst[off + 6] = (byte) ((seq >>> 8) & 0xFF);
        dst[off + 7] = (byte) (seq & 0xFF);
        dst[off + 8] = (byte) ((sr >>> 8) & 0xFF);
        dst[off + 9] = (byte) (sr & 0xFF);
        dst[off + 10] = (byte) ((ch >>> 8) & 0xFF);
        dst[off + 11] = (byte) (ch & 0xFF);
    }

    private void createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, "PocketHUD 双工语音通道", NotificationManager.IMPORTANCE_LOW);
            ch.setDescription("保持揣兜状态下与办公电脑的双向实时语音连接");
            NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm != null) nm.createNotificationChannel(ch);
        }
    }

    private Notification buildNotification(String content) {
        int piFlags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0;

        Intent openIntent = new Intent(this, VoiceMainActivity.class);
        PendingIntent openPi = PendingIntent.getActivity(this, 1, openIntent, piFlags);

        Intent wakeIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_WAKE_AI);
        PendingIntent wakePi = PendingIntent.getService(this, 2, wakeIntent, piFlags);

        Intent lockIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_TOGGLE_TOUCH_LOCK);
        PendingIntent lockPi = PendingIntent.getService(this, 4, lockIntent, piFlags);

        Intent stopIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(this, 3, stopIntent, piFlags);

        Notification.Builder b = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);

        b.setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle("ARMux 全双工语音与远程触控 v1.7.1")
                .setContentText(content)
                .setContentIntent(openPi)
                .setOngoing(true)
                .addAction(android.R.drawable.ic_media_play, "⌥ 唤醒 AI", wakePi)
                .addAction(android.R.drawable.ic_lock_idle_lock, touchGuardActive ? "解锁触摸" : "防误触", lockPi)
                .addAction(android.R.drawable.ic_menu_close_clear_cancel, "断开锁屏", stopPi);

        return b.build();
    }

    private void updateNotification(String text) {
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm != null) {
            nm.notify(NOTIF_ID, buildNotification(text));
        }
    }
}
