package com.pockethud.voice;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.hardware.display.DisplayManager;
import android.media.AudioAttributes;
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.Process;
import android.util.Log;
import android.view.Display;
import android.widget.Toast;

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
import java.security.SecureRandom;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.Iterator;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

public class VoiceDuplexService extends Service {
    private static final String TAG = "PocketHUD-Voice";
    private static final String CHANNEL_ID = "pockethud_voice_channel";
    private static final int NOTIF_ID = 48020;

    public static final String ACTION_START = "com.pockethud.voice.START";
    public static final String ACTION_STOP = "com.pockethud.voice.STOP";
    public static final String ACTION_WAKE_AI = "com.pockethud.voice.WAKE_AI";
    public static final String ACTION_TOGGLE_TOUCH_LOCK = "com.pockethud.voice.TOGGLE_TOUCH_LOCK";
    public static final String EXTRA_ENGAGE_POCKET_LOCK = "com.pockethud.voice.EXTRA_ENGAGE_POCKET_LOCK";

    public static final String DISCONNECTED_LOCK_REQUESTED_STATUS = "已断开 · 已请求 Mac 锁屏";
    public static final String DISCONNECTED_LOCK_CONFIRMED_STATUS = "已断开 · Mac 已确认锁屏";
    public static final String INPUT_QUEUE_BUSY_WARNING = "输入队列繁忙，请稍候重试";
    public static final String CLIENT_SESS_PREFIX = "CLIENT_SESS:";

    public static final int MAX_KEY_TEXT_WIRE_BYTES = 1024;
    private static final String KEY_TEXT_PREFIX = "KEY_TEXT:";
    private static final String MOUSE_REL_PREFIX = "MOUSE_REL:";
    private static final int MAX_CMD_QUEUE = 256;
    private static final int MAX_QUEUED_MOVES = 32;
    private static final int MAX_LOSSLESS_NON_MOTION = 4096;
    private static final long QUEUE_BUSY_WARN_THROTTLE_MS = 1500L;
    private static final SecureRandom SESSION_RNG = new SecureRandom();
    private static final char[] LOWER_HEX = "0123456789abcdef".toCharArray();

    public interface QueueWarningListener {
        void onQueueBusyWarning(String message);
    }

    public static String generateSessionTokenHex() {
        byte[] rnd = new byte[16];
        SESSION_RNG.nextBytes(rnd);
        char[] out = new char[32];
        for (int i = 0; i < rnd.length; i++) {
            int v = rnd[i] & 0xFF;
            out[i * 2] = LOWER_HEX[v >>> 4];
            out[i * 2 + 1] = LOWER_HEX[v & 0x0F];
        }
        return new String(out);
    }

    public static boolean isValidSessionTokenHex(String s) {
        if (s == null || s.length() != 32) return false;
        for (int i = 0; i < 32; i++) {
            char c = s.charAt(i);
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
                return false;
            }
        }
        return true;
    }

    private static final byte PHV1_TYPE_AUDIO_UP = 0x01;
    private static final byte PHV1_TYPE_AUDIO_DOWN = 0x02;
    private static final byte PHV1_TYPE_CMD_KEY = 0x03;
    private static final byte PHV1_TYPE_PING = 0x04;
    private static final byte PHV1_TYPE_PONG = 0x05;
    private static final byte PHV1_TYPE_META = 0x06;
    private static final byte PHV1_TYPE_IDLE_HEARTBEAT = 0x17;

    private static final int UP_SAMPLE_RATE = 16000;
    private static final int UP_SAMPLES_20MS = 320;
    private static final int DOWN_SAMPLE_RATE = 24000;

    private static volatile boolean serviceRunning = false;
    private static volatile boolean sessionConnected = false;
    private static volatile boolean skydiveActive = false;
    private static volatile boolean micMuted = false;
    private static volatile boolean dictationFnMicOverride = false;
    private static volatile boolean phoneLocalDictationCapturing = false;
    private static volatile boolean touchGuardActive = false;
    private static volatile String statusText = "未连接";
    private static volatile String activeHost = "";
    private static volatile String activeMacUser = "bytedance";
    private static volatile String activeFeishuStateText = "";
    private static volatile long feishuEventSeq = 0L;
    private static volatile VoiceDuplexService activeInstance = null;

    public static boolean isSkydiveActive() {
        return skydiveActive && sessionConnected;
    }

    public static void setSkydiveActiveOptimistic(boolean active) {
        skydiveActive = active;
    }

    /**
     * Immutable snapshot of target connection & credential metadata captured once at session start.
     * Prevents late socket connects from reading newer SharedPreferences belonging to a superseded/different target.
     */
    public static final class SessionTargetSnapshot {
        public final long sessionGen;
        public final String sessionToken;
        public final String shortCode;
        public final String secret;
        public final String authTokenHex;
        public final String discoveryTag;
        public final List<String> hosts;
        public final int port;
        public final int videoPort;
        public final String macUser;
        public final String macPassword;

        public SessionTargetSnapshot(long sessionGen, VoiceCodeConfig cfg) {
            this.sessionGen = sessionGen;
            this.sessionToken = generateSessionTokenHex();
            this.shortCode = cfg != null ? cfg.getDisplayShortCode() : "";
            this.secret = (cfg != null && cfg.secret != null) ? cfg.secret : "";
            this.authTokenHex = cfg != null ? cfg.getAuthTokenHex() : "";
            this.discoveryTag = cfg != null ? cfg.getDiscoveryTag() : "PHUD";
            this.hosts = (cfg != null && cfg.candidateHosts != null)
                    ? Collections.unmodifiableList(new ArrayList<>(cfg.candidateHosts))
                    : Collections.<String>emptyList();
            this.port = (cfg != null && VoiceCodeConfig.isValidVoicePort(cfg.port))
                    ? cfg.port
                    : VoiceCodeConfig.DEFAULT_PORT;
            this.videoPort = this.port + 1;
            this.macUser = (cfg != null && cfg.macUsername != null && !cfg.macUsername.trim().isEmpty())
                    ? cfg.macUsername.trim()
                    : "bytedance";
            this.macPassword = (cfg != null && cfg.macPassword != null) ? cfg.macPassword : "";
        }
    }

    private static final class SessionToken {
        final long gen;
        final SessionTargetSnapshot target;
        final AtomicBoolean cancelled = new AtomicBoolean(false);
        final AtomicBoolean superseded = new AtomicBoolean(false);
        final Object connWriteLock = new Object();
        volatile boolean micAllowedForFgs = true;
        volatile boolean disconnectingForLock = false;
        volatile boolean macLockConfirmed = false;
        volatile Socket pendingConnectSocket = null;
        volatile Socket activeConnSocket = null;
        volatile OutputStream activeConnOut = null;
        volatile String serverNonceHex = "";
        volatile String serverEphPubHex = "";
        volatile String negotiatedMacUser = "";
        volatile Runnable pendingVncLaunchRunnable = null;

        SessionToken(long gen, SessionTargetSnapshot target, boolean micAllowedForFgs) {
            this.gen = gen;
            this.target = target;
            this.micAllowedForFgs = micAllowedForFgs;
        }

        boolean isActive() {
            return !cancelled.get() && !superseded.get() && !Thread.currentThread().isInterrupted();
        }
    }

    private static final class QueuedControlCmd {
        final SessionToken token;
        final OutputStream targetOut;
        final Object writeLock;
        final boolean isPointerMove;
        final boolean isCritical;
        int moveDx;
        int moveDy;
        final String rawCmd;

        QueuedControlCmd(
                SessionToken token,
                OutputStream targetOut,
                Object writeLock,
                boolean isPointerMove,
                boolean isCritical,
                int moveDx,
                int moveDy,
                String rawCmd
        ) {
            this.token = token;
            this.targetOut = targetOut;
            this.writeLock = writeLock;
            this.isPointerMove = isPointerMove;
            this.isCritical = isCritical;
            this.moveDx = moveDx;
            this.moveDy = moveDy;
            this.rawCmd = rawCmd;
        }

        String materializeCommand() {
            if (isPointerMove) {
                return MOUSE_REL_PREFIX + moveDx + "," + moveDy;
            }
            return rawCmd;
        }
    }

    private final Object sessionStateLock = new Object();
    private final AtomicLong serviceGen = new AtomicLong(0L);
    private volatile int latestStartId = 0;
    private volatile boolean isInForeground = false;
    private volatile SessionToken currentSession = null;
    private Thread sessionThread;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object cmdQueueLock = new Object();
    private final ArrayDeque<QueuedControlCmd> cmdQueue = new ArrayDeque<>();
    private boolean cmdDrainScheduled = false;
    private boolean cmdDrainExecuting = false;
    private final AtomicLong lastQueueBusyWarnAtMs = new AtomicLong(0L);
    private final AtomicLong inputQueueBusyRejectCount = new AtomicLong(0L);
    private volatile QueueWarningListener queueWarningListener = null;
    private final ExecutorService cmdExecutor = Executors.newSingleThreadExecutor(new ThreadFactory() {
        @Override
        public Thread newThread(Runnable r) {
            Thread t = new Thread(r, "PHUD-CmdFIFO");
            t.setDaemon(true);
            return t;
        }
    });

    private final Runnable drainCmdRunnable = new Runnable() {
        @Override
        public void run() {
            while (true) {
                QueuedControlCmd item;
                synchronized (cmdQueueLock) {
                    item = cmdQueue.pollFirst();
                    if (item == null) {
                        cmdDrainScheduled = false;
                        cmdDrainExecuting = false;
                        cmdQueueLock.notifyAll();
                        return;
                    }
                    cmdDrainExecuting = true;
                    cmdQueueLock.notifyAll();
                }
                try {
                    if (item.token == null || item.targetOut == null) continue;
                    if (!item.isCritical && (item.token != currentSession || item.token.cancelled.get())) {
                        continue;
                    }
                    if (item.isPointerMove && item.moveDx == 0 && item.moveDy == 0) {
                        continue;
                    }
                    writeControlCommandToStream(item.targetOut, item.writeLock, item.materializeCommand());
                } finally {
                    synchronized (cmdQueueLock) {
                        if (cmdQueue.isEmpty()) {
                            cmdDrainExecuting = false;
                            cmdQueueLock.notifyAll();
                        }
                    }
                }
            }
        }
    };

    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;
    private DisplayManager displayManager = null;
    private int trackedHmdDisplayId = -1;
    private boolean audioCallbackRegistered = false;
    private volatile boolean externalCommHeadsetActive = false;

    private final AudioDeviceCallback audioRouteCallback = new AudioDeviceCallback() {
        @Override
        public void onAudioDevicesAdded(AudioDeviceInfo[] addedDevices) {
            if (serviceRunning && sessionConnected) {
                refreshSmartAudioRouting();
            }
        }

        @Override
        public void onAudioDevicesRemoved(AudioDeviceInfo[] removedDevices) {
            if (serviceRunning && sessionConnected) {
                refreshSmartAudioRouting();
            }
        }
    };

    private int findPhysicalPresentationDisplayId() {
        if (displayManager == null) return -1;
        Display[] pres = displayManager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION);
        if (pres != null) {
            for (Display d : pres) {
                if (d != null && d.isValid() && d.getDisplayId() != Display.DEFAULT_DISPLAY) {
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
                    SessionToken cur = currentSession;
                    statusText = (cur != null && cur.macLockConfirmed)
                            ? "检测到头显已拔出 · 已断开（Mac 已确认锁屏）"
                            : "检测到头显已拔出 · 已断开并请求 Mac 锁屏";
                    gracefulUserStop();
                }
            }
        }

        @Override
        public void onDisplayChanged(int displayId) {}
    };

    public static boolean isServiceRunning() { return serviceRunning; }
    public static boolean isSessionConnected() { return sessionConnected; }
    public static boolean canUseEye() {
        VoiceDuplexService svc = activeInstance;
        SessionToken token = svc != null ? svc.currentSession : null;
        return sessionConnected && token != null && token.isActive()
                && !token.macLockConfirmed && !token.disconnectingForLock && !touchGuardActive;
    }
    public static boolean isMicMuted() { return micMuted; }
    public static boolean isDictationFnMicOverride() { return dictationFnMicOverride; }
    public static void setDictationFnMicOverride(boolean active) { dictationFnMicOverride = active; }
    public static boolean isPhoneLocalDictationCapturing() { return phoneLocalDictationCapturing; }
    public static void setPhoneLocalDictationCapturing(boolean capturing) { phoneLocalDictationCapturing = capturing; }
    public static boolean isTouchGuardActive() { return touchGuardActive; }
    public static String getStatusText() { return statusText; }
    public static String getActiveHost() { return activeHost; }
    public static String getActiveMacUser() { return activeMacUser; }
    public static String getActiveFeishuStateText() { return activeFeishuStateText; }
    public static long getFeishuEventSeq() { return feishuEventSeq; }

    public static void resetTransientState() {
        dictationFnMicOverride = false;
        phoneLocalDictationCapturing = false;
        if (!serviceRunning) {
            activeHost = "";
            activeMacUser = "bytedance";
            activeFeishuStateText = "";
            statusText = "未连接";
            touchGuardActive = false;
        }
    }

    public static void setInAppPocketLockActive(boolean active) {
        if (touchGuardActive != active) {
            touchGuardActive = active;
            VoiceDuplexService inst = activeInstance;
            if (inst != null && serviceRunning && inst.isInForeground) {
                inst.updateNotification(active
                        ? "揣兜防误触已锁定 · 点通知栏唤醒或断开"
                        : (sessionConnected ? "双工语音在线 · 可点通知栏唤醒或断开" : statusText));
            }
        }
    }

    private static String stripLeadingWarningEmoji(String s) {
        if (s == null || s.isEmpty()) return "";
        int i = 0;
        int n = s.length();
        while (i < n) {
            char c = s.charAt(i);
            if (c == '\u26A0' || c == '\uFE0F' || Character.isWhitespace(c)) {
                i++;
            } else {
                break;
            }
        }
        return s.substring(i).trim();
    }

    private static int utf8BytesForCodePoint(int cp) {
        if (cp <= 0x7F) return 1;
        if (cp <= 0x7FF) return 2;
        if (cp <= 0xFFFF) return 3;
        return 4;
    }

    /**
     * Splits arbitrary text into `KEY_TEXT:<chunk>` wire commands where every command is strictly <= 1024 UTF-8 bytes
     * and never splits a Unicode surrogate pair or multi-byte UTF-8 sequence.
     */
    public static List<String> chunkKeyTextCommands(String text) {
        if (text == null || text.isEmpty()) {
            return Collections.emptyList();
        }
        int prefixBytes = KEY_TEXT_PREFIX.getBytes(StandardCharsets.UTF_8).length;
        int maxChunkBytes = MAX_KEY_TEXT_WIRE_BYTES - prefixBytes;
        List<String> out = new ArrayList<>();
        int start = 0;
        int curBytes = 0;
        int len = text.length();

        for (int i = 0; i < len; ) {
            int cp = text.codePointAt(i);
            int chars = Character.charCount(cp);
            int cpBytes = utf8BytesForCodePoint(cp);
            if (curBytes + cpBytes > maxChunkBytes && start < i) {
                out.add(KEY_TEXT_PREFIX + text.substring(start, i));
                start = i;
                curBytes = 0;
            }
            i += chars;
            curBytes += cpBytes;
        }
        if (start < len) {
            out.add(KEY_TEXT_PREFIX + text.substring(start, len));
        }
        return out;
    }

    public static boolean sendTextToMacChunked(String text) {
        List<String> cmds = chunkKeyTextCommands(text);
        if (cmds.isEmpty()) return false;
        boolean ok = true;
        for (String cmd : cmds) {
            if (!sendShortcutToMac(cmd)) {
                ok = false;
                break;
            }
        }
        return ok;
    }

    public static void setMicMuted(boolean muted) {
        micMuted = muted;
        sendShortcutToMac(muted ? "MUTE_AI_NOW" : "UNMUTE_STANDBY");
    }

    public static boolean sendShortcutToMac(final String cmdName) {
        final VoiceDuplexService inst = activeInstance;
        if (inst == null || cmdName == null || cmdName.isEmpty()) return false;
        if (cmdName.startsWith(KEY_TEXT_PREFIX)
                && cmdName.getBytes(StandardCharsets.UTF_8).length > MAX_KEY_TEXT_WIRE_BYTES) {
            return sendTextToMacChunked(cmdName.substring(KEY_TEXT_PREFIX.length()));
        }
        return inst.enqueueControlCommand(cmdName, false);
    }

    private static boolean isAndroidMainUiThread() {
        Looper main = Looper.getMainLooper();
        return main != null && Looper.myLooper() == main;
    }

    private int countQueuedPointerMovesLocked(SessionToken tok, OutputStream out) {
        int n = 0;
        for (QueuedControlCmd q : cmdQueue) {
            if (q.isPointerMove && q.token == tok && q.targetOut == out) {
                n++;
            }
        }
        return n;
    }

    /**
     * Reclaims one pure pointer-move slot for the given session/stream by folding its delta into the next
     * queued pointer-move if present (preserving total relative displacement), or dropping the oldest pure move.
     * NEVER touches or evicts any non-motion command!
     */
    private boolean compactOneQueuedMoveLocked(SessionToken tok, OutputStream out) {
        QueuedControlCmd firstMove = null;
        for (Iterator<QueuedControlCmd> it = cmdQueue.iterator(); it.hasNext(); ) {
            QueuedControlCmd q = it.next();
            if (q.isPointerMove && q.token == tok && q.targetOut == out) {
                firstMove = q;
                it.remove();
                break;
            }
        }
        if (firstMove == null) {
            for (Iterator<QueuedControlCmd> it = cmdQueue.iterator(); it.hasNext(); ) {
                QueuedControlCmd q = it.next();
                if (q.isPointerMove) {
                    it.remove();
                    return true;
                }
            }
            return false;
        }
        for (QueuedControlCmd q : cmdQueue) {
            if (q.isPointerMove && q.token == tok && q.targetOut == out) {
                q.moveDx += firstMove.moveDx;
                q.moveDy += firstMove.moveDy;
                break;
            }
        }
        return true;
    }

    private void ensureCmdDrainScheduledLocked() {
        if (!cmdDrainScheduled) {
            cmdDrainScheduled = true;
            cmdExecutor.execute(drainCmdRunnable);
        }
    }

    private boolean enqueueControlCommand(String cmdName, boolean critical) {
        SessionToken tok = this.currentSession;
        if (tok == null || (!critical && !sessionConnected)) return false;
        return enqueueControlCommandForToken(tok, cmdName, critical);
    }

    private boolean enqueueControlCommandForToken(SessionToken tok, String cmdName, boolean critical) {
        if (tok == null || cmdName == null || cmdName.isEmpty()) return false;
        OutputStream out = tok.activeConnOut;
        if (out == null) return false;

        boolean isMove = false;
        int dx = 0;
        int dy = 0;
        if (cmdName.startsWith(MOUSE_REL_PREFIX)) {
            String rest = cmdName.substring(MOUSE_REL_PREFIX.length());
            int comma = rest.indexOf(',');
            if (comma > 0) {
                try {
                    dx = Integer.parseInt(rest.substring(0, comma).trim());
                    dy = Integer.parseInt(rest.substring(comma + 1).trim());
                    isMove = true;
                } catch (Throwable ignored) {}
            }
        }

        final boolean onUiThread = isAndroidMainUiThread();
        synchronized (cmdQueueLock) {
            if (!critical && (tok != this.currentSession || tok.cancelled.get())) {
                return false;
            }

            if (isMove) {
                QueuedControlCmd tail = cmdQueue.peekLast();
                if (tail != null && tail.isPointerMove && tail.token == tok && tail.targetOut == out) {
                    tail.moveDx += dx;
                    tail.moveDy += dy;
                    ensureCmdDrainScheduledLocked();
                    return true;
                }
                if (countQueuedPointerMovesLocked(tok, out) >= MAX_QUEUED_MOVES) {
                    compactOneQueuedMoveLocked(tok, out);
                }
                if (cmdQueue.size() >= MAX_CMD_QUEUE) {
                    if (!compactOneQueuedMoveLocked(tok, out)) {
                        // Queue is 100% non-motion commands: coalesce into last queued move if any, else drop ONLY this pure move
                        for (Iterator<QueuedControlCmd> it = cmdQueue.descendingIterator(); it.hasNext(); ) {
                            QueuedControlCmd prev = it.next();
                            if (prev.isPointerMove && prev.token == tok && prev.targetOut == out) {
                                prev.moveDx += dx;
                                prev.moveDy += dy;
                                ensureCmdDrainScheduledLocked();
                                return true;
                            }
                        }
                        ensureCmdDrainScheduledLocked();
                        return false;
                    }
                }
                cmdQueue.addLast(new QueuedControlCmd(tok, out, tok.connWriteLock, true, false, dx, dy, cmdName));
                ensureCmdDrainScheduledLocked();
                return true;
            }

            // Non-motion command (key down/up, text, return, click, shortcut, disconnect): NEVER evict or silently drop!
            boolean rejectedForBusyCap = false;
            while (cmdQueue.size() >= MAX_CMD_QUEUE) {
                if (compactOneQueuedMoveLocked(tok, out)) {
                    continue;
                }
                ensureCmdDrainScheduledLocked();
                if (onUiThread || critical) {
                    if (cmdQueue.size() < MAX_LOSSLESS_NON_MOTION || critical) {
                        break;
                    }
                    rejectedForBusyCap = true;
                    break;
                }
                if (!critical && (tok != this.currentSession || tok.cancelled.get())) {
                    return false;
                }
                try {
                    cmdQueueLock.wait(20L);
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    return false;
                }
                if (cmdQueue.size() >= MAX_LOSSLESS_NON_MOTION) {
                    if (!critical && (tok != this.currentSession || tok.cancelled.get())) {
                        return false;
                    }
                } else {
                    break;
                }
            }

            if (!rejectedForBusyCap) {
                if (!critical && (tok != this.currentSession || tok.cancelled.get())) {
                    return false;
                }
                cmdQueue.addLast(new QueuedControlCmd(tok, out, tok.connWriteLock, false, critical, 0, 0, cmdName));
                ensureCmdDrainScheduledLocked();
                return true;
            }
        }
        notifyInputQueueBusyThrottled(tok);
        return false;
    }

    private void notifyInputQueueBusyThrottled(final SessionToken tok) {
        inputQueueBusyRejectCount.incrementAndGet();
        final long now = System.currentTimeMillis();
        while (true) {
            long prev = lastQueueBusyWarnAtMs.get();
            if (prev > 0L && (now - prev) < QUEUE_BUSY_WARN_THROTTLE_MS) {
                return;
            }
            if (lastQueueBusyWarnAtMs.compareAndSet(prev, now)) {
                break;
            }
        }
        synchronized (sessionStateLock) {
            if (tok != null && tok == this.currentSession && !tok.disconnectingForLock && serviceRunning && sessionConnected) {
                statusText = INPUT_QUEUE_BUSY_WARNING;
            }
        }
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                QueueWarningListener l = queueWarningListener;
                if (l != null) {
                    l.onQueueBusyWarning(INPUT_QUEUE_BUSY_WARNING);
                }
                try {
                    Toast.makeText(getApplicationContext(), INPUT_QUEUE_BUSY_WARNING, Toast.LENGTH_SHORT).show();
                } catch (Throwable ignored) {}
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
        try {
            AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
            if (am != null) {
                am.registerAudioDeviceCallback(audioRouteCallback, mainHandler);
                audioCallbackRegistered = true;
            }
        } catch (Throwable ignored) {}
    }

    private boolean hasRecordAudioPermission() {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.M
                || checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
    }

    /**
     * Promotes service to foreground safely under Android 14/15 (`targetSdk 35`):
     * - Checks RECORD_AUDIO runtime permission before requesting FOREGROUND_SERVICE_TYPE_MICROPHONE
     * - Catches Android 14/15 WIU SecurityException on MICROPHONE and degrades cleanly to MEDIA_PLAYBACK
     *   (disabling mic capture rather than crashing the app!)
     * - Returns Boolean[2]: [0] = foregroundActive, [1] = micFgsAllowed
     */
    private boolean[] promoteToForegroundSafely(String notifText, boolean wantMic) {
        Notification notif = buildNotification(notifText);
        boolean micPerm = wantMic && hasRecordAudioPermission();

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && micPerm) {
            int combinedType = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                    | ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
            try {
                startForeground(NOTIF_ID, notif, combinedType);
                isInForeground = true;
                return new boolean[]{true, true};
            } catch (SecurityException wiuEx) {
                Log.w(TAG, "FGS MICROPHONE blocked by Android WIU policy; degrading to MEDIA_PLAYBACK only: " + wiuEx);
            } catch (Throwable t) {
                Log.w(TAG, "Combined FGS start warning: " + t);
            }
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
            } else {
                startForeground(NOTIF_ID, notif);
            }
            isInForeground = true;
            return new boolean[]{true, Build.VERSION.SDK_INT < Build.VERSION_CODES.R && micPerm};
        } catch (Throwable fatalFgsEx) {
            Log.e(TAG, "FGS start blocked completely: " + fatalFgsEx);
            isInForeground = false;
            return new boolean[]{false, false};
        }
    }

    private void ensureSafeEarlyStop(int startId) {
        if (!isInForeground) {
            promoteToForegroundSafely("正在结束后台语音服务...", false);
        }
        try {
            stopForeground(true);
        } catch (Throwable ignored) {}
        isInForeground = false;
        stopSelfResult(startId);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        latestStartId = startId;
        String action = intent != null ? intent.getAction() : null;

        if (ACTION_STOP.equals(action)) {
            boolean alreadyConfirmedLock;
            boolean idleNow;
            synchronized (sessionStateLock) {
                alreadyConfirmedLock = currentSession != null && currentSession.macLockConfirmed;
                statusText = alreadyConfirmedLock
                        ? DISCONNECTED_LOCK_CONFIRMED_STATUS
                        : DISCONNECTED_LOCK_REQUESTED_STATUS;
                idleNow = !serviceRunning && currentSession == null;
            }
            if (idleNow) {
                ensureSafeEarlyStop(startId);
                return START_NOT_STICKY;
            }
            gracefulUserStop();
            return START_NOT_STICKY;
        }

        if (ACTION_WAKE_AI.equals(action)) {
            if (!serviceRunning) {
                ensureSafeEarlyStop(startId);
                return START_NOT_STICKY;
            }
            micMuted = false;
            sendShortcutToMac("WAKE_OPTION");
            return START_NOT_STICKY;
        }

        if (ACTION_TOGGLE_TOUCH_LOCK.equals(action)) {
            if (!serviceRunning) {
                ensureSafeEarlyStop(startId);
                return START_NOT_STICKY;
            }
            try {
                Intent lockUi = new Intent(this, VoiceMainActivity.class)
                        .setAction(ACTION_TOGGLE_TOUCH_LOCK)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP)
                        .putExtra(EXTRA_ENGAGE_POCKET_LOCK, true);
                startActivity(lockUi);
            } catch (Throwable t) {
                Log.w(TAG, "Launch in-app pocket lock note: " + t);
            }
            return START_NOT_STICKY;
        }

        VoiceCodeConfig cfg = VoiceCodeConfig.load(this);
        if (!cfg.valid || cfg.candidateHosts.isEmpty()) {
            statusText = "连接码格式有误";
            ensureSafeEarlyStop(startId);
            return START_NOT_STICKY;
        }

        boolean[] fgsState = promoteToForegroundSafely("正在通过飞连内网连接办公 Mac...", true);
        if (!fgsState[0]) {
            statusText = "系统后台限制无法启动前台语音服务，请回到界面重试";
            stopSelfResult(startId);
            return START_NOT_STICKY;
        }

        acquireLocks();
        startDuplexEngine(cfg, fgsState[1]);
        return START_NOT_STICKY;
    }

    private void gracefulUserStop() {
        final long stopGen;
        final int targetStartId = latestStartId;
        final SessionToken stoppingTok;
        final boolean wasConnected;
        final OutputStream finalOut;
        final Object finalLock;

        synchronized (sessionStateLock) {
            stopGen = serviceGen.incrementAndGet();
            stoppingTok = this.currentSession;
            wasConnected = sessionConnected;
            finalOut = stoppingTok != null ? stoppingTok.activeConnOut : null;
            finalLock = stoppingTok != null ? stoppingTok.connWriteLock : new Object();

            if (stoppingTok != null) {
                stoppingTok.disconnectingForLock = true;
                Runnable pendingVnc = stoppingTok.pendingVncLaunchRunnable;
                if (pendingVnc != null) {
                    mainHandler.removeCallbacks(pendingVnc);
                    stoppingTok.pendingVncLaunchRunnable = null;
                }
            }
            serviceRunning = false;
            sessionConnected = false;
            touchGuardActive = false;
        }
        VncDesktopController.get().stop();

        cmdExecutor.execute(new Runnable() {
            @Override
            public void run() {
                if (wasConnected && finalOut != null) {
                    writeControlCommandToStream(finalOut, finalLock, "END_SESSION");
                    try { Thread.sleep(90L); } catch (InterruptedException ignored) {}
                }
                if (stoppingTok != null) {
                    synchronized (sessionStateLock) {
                        if (serviceGen.get() == stopGen && stoppingTok.macLockConfirmed
                                && DISCONNECTED_LOCK_REQUESTED_STATUS.equals(statusText)) {
                            statusText = DISCONNECTED_LOCK_CONFIRMED_STATUS;
                        }
                    }
                    cancelSessionToken(stoppingTok);
                }
                if (serviceGen.get() != stopGen) {
                    return;
                }
                stopDuplexEngineForGen(stopGen);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (serviceGen.get() != stopGen) return;
                        try { stopForeground(true); } catch (Throwable ignored) {}
                        isInForeground = false;
                        releaseLocks();
                        stopSelfResult(targetStartId);
                    }
                });
            }
        });
    }

    @Override
    public void onDestroy() {
        serviceGen.incrementAndGet();
        if (displayManager != null) {
            try { displayManager.unregisterDisplayListener(hmdDisplayListener); } catch (Throwable ignored) {}
        }
        if (audioCallbackRegistered) {
            try {
                AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
                if (am != null) am.unregisterAudioDeviceCallback(audioRouteCallback);
            } catch (Throwable ignored) {}
            audioCallbackRegistered = false;
        }
        touchGuardActive = false;
        stopDuplexEngineImmediate();
        isInForeground = false;
        releaseLocks();
        if (activeInstance == this) {
            activeInstance = null;
        }
        super.onDestroy();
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

    private void cancelSessionToken(SessionToken tok) {
        if (tok == null) return;
        tok.cancelled.set(true);
        synchronized (cmdQueueLock) {
            cmdQueueLock.notifyAll();
        }
        Runnable pendingVnc = tok.pendingVncLaunchRunnable;
        if (pendingVnc != null) {
            mainHandler.removeCallbacks(pendingVnc);
            tok.pendingVncLaunchRunnable = null;
        }
        Socket ps = tok.pendingConnectSocket;
        tok.pendingConnectSocket = null;
        if (ps != null) {
            try { ps.close(); } catch (Throwable ignored) {}
        }
        Socket cs = tok.activeConnSocket;
        tok.activeConnSocket = null;
        tok.activeConnOut = null;
        if (cs != null) {
            try { cs.close(); } catch (Throwable ignored) {}
        }
    }

    private boolean isSessionActiveLocked(long expectedGen, SessionToken tok, String expectedShortCode) {
        if (tok == null || currentSession != tok) return false;
        if (serviceGen.get() != expectedGen || tok.gen != expectedGen) return false;
        if (!serviceRunning || tok.cancelled.get() || tok.superseded.get()) return false;
        if (expectedShortCode != null && !expectedShortCode.equals(tok.target.shortCode)) return false;
        return true;
    }

    private boolean tryCommitConnectedSocket(
            SessionToken tok,
            String expectedShortCode,
            Socket connectedSock,
            OutputStream connectedOut,
            String wonHost,
            String negotiatedUser
    ) {
        if (tok == null || connectedSock == null || connectedOut == null) {
            if (connectedSock != null) {
                try { connectedSock.close(); } catch (Throwable ignored) {}
            }
            return false;
        }
        synchronized (sessionStateLock) {
            if (!isSessionActiveLocked(tok.gen, tok, expectedShortCode)) {
                tok.activeConnOut = null;
                tok.activeConnSocket = null;
                try { connectedSock.close(); } catch (Throwable ignored) {}
                return false;
            }
            tok.activeConnSocket = connectedSock;
            tok.activeConnOut = connectedOut;
            activeHost = wonHost != null ? wonHost : "";
            if (negotiatedUser != null && !negotiatedUser.isEmpty()) {
                activeMacUser = negotiatedUser;
            } else {
                activeMacUser = tok.target.macUser;
            }
            sessionConnected = true;
            return true;
        }
    }

    private void startDuplexEngine(final VoiceCodeConfig cfg, final boolean micAllowedForFgs) {
        final SessionToken prev;
        final Thread prevThread;
        final SessionToken tok;
        final SessionTargetSnapshot targetSnapshot;

        synchronized (sessionStateLock) {
            prev = this.currentSession;
            prevThread = this.sessionThread;
            this.sessionThread = null;

            final long gen = serviceGen.incrementAndGet();
            targetSnapshot = new SessionTargetSnapshot(gen, cfg);
            tok = new SessionToken(gen, targetSnapshot, micAllowedForFgs);
            this.currentSession = tok;

            serviceRunning = true;
            sessionConnected = false;
            micMuted = false;
            activeHost = "";
            activeMacUser = targetSnapshot.macUser;
            activeFeishuStateText = "";
            statusText = "正在连接飞连内网语音桥...";
        }

        if (prev != null) {
            cancelSessionToken(prev);
        }
        if (prevThread != null && prevThread != Thread.currentThread()) {
            prevThread.interrupt();
        }
        synchronized (cmdQueueLock) {
            cmdQueue.clear();
            cmdQueueLock.notifyAll();
        }

        Thread worker = new Thread(new Runnable() {
            @Override
            public void run() {
                runSupervisorLoop(tok, targetSnapshot);
            }
        }, "PocketHUD-VoiceSupervisor-" + tok.gen);
        synchronized (sessionStateLock) {
            if (this.currentSession == tok) {
                sessionThread = worker;
            }
        }
        worker.start();
    }

    private void stopDuplexEngineForGen(long expectedGen) {
        SessionToken tok;
        Thread st;
        synchronized (sessionStateLock) {
            if (serviceGen.get() != expectedGen) return;
            tok = this.currentSession;
            this.currentSession = null;
            serviceRunning = false;
            sessionConnected = false;
            activeHost = "";
            activeFeishuStateText = "";
            st = this.sessionThread;
            this.sessionThread = null;
        }
        if (tok != null) {
            cancelSessionToken(tok);
        }
        if (st != null && st != Thread.currentThread()) {
            st.interrupt();
            try { st.join(500); } catch (InterruptedException ignored) {}
        }
        if (serviceGen.get() == expectedGen) {
            restoreNormalAudioRouting();
        }
    }

    private void stopDuplexEngineImmediate() {
        SessionToken tok;
        Thread st;
        synchronized (sessionStateLock) {
            tok = this.currentSession;
            this.currentSession = null;
            serviceRunning = false;
            sessionConnected = false;
            activeHost = "";
            activeFeishuStateText = "";
            st = this.sessionThread;
            this.sessionThread = null;
        }
        if (tok != null) {
            cancelSessionToken(tok);
        }
        synchronized (cmdQueueLock) {
            cmdQueue.clear();
            cmdQueueLock.notifyAll();
        }
        if (st != null && st != Thread.currentThread()) {
            st.interrupt();
            try { st.join(500); } catch (InterruptedException ignored) {}
        }
        restoreNormalAudioRouting();
    }

    private void stopServiceIfStillCurrentGen(final long gen, final int startIdSnapshot) {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                if (serviceGen.get() != gen) return;
                touchGuardActive = false;
                try { stopForeground(true); } catch (Throwable ignored) {}
                isInForeground = false;
                releaseLocks();
                stopSelfResult(startIdSnapshot);
            }
        });
    }

    private void runSupervisorLoop(final SessionToken tok, final SessionTargetSnapshot target) {
        int attempt = 0;
        boolean autoLaunchedVncOnce = false;
        final int boundStartId = latestStartId;

        while (tok.isActive()) {
            synchronized (sessionStateLock) {
                if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                    break;
                }
            }
            attempt++;
            Set<String> candidates = new LinkedHashSet<>(target.hosts);
            List<String> discovered = discoverSameLanHosts(target.discoveryTag, target.port);
            candidates.addAll(discovered);

            if (candidates.isEmpty()) {
                synchronized (sessionStateLock) {
                    if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                        statusText = "未找到内网地址：请确认手机已打开飞连 (Seal)";
                    } else {
                        break;
                    }
                }
                if (!tok.micAllowedForFgs && attempt >= 2) {
                    synchronized (sessionStateLock) {
                        if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                            serviceRunning = false;
                        } else {
                            return;
                        }
                    }
                    stopServiceIfStillCurrentGen(tok.gen, boundStartId);
                    return;
                }
                try { Thread.sleep(1500); } catch (InterruptedException e) { break; }
                continue;
            }

            Socket connectedSock = null;
            OutputStream connectedOut = null;
            String wonHost = null;

            for (String host : candidates) {
                synchronized (sessionStateLock) {
                    if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                        return;
                    }
                    statusText = "正在连接 " + host + ":" + target.port + " ...";
                }
                Socket s = tryConnectAndAuthenticate(tok, host, target.port, target.authTokenHex);
                if (s != null) {
                    connectedSock = s;
                    connectedOut = tok.activeConnOut;
                    wonHost = host;
                    break;
                }
            }

            if (tok.superseded.get()) {
                handleSupersededTermination(tok, boundStartId);
                return;
            }

            if (connectedSock == null || connectedOut == null) {
                synchronized (sessionStateLock) {
                    if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                        return;
                    }
                    sessionConnected = false;
                    if (!tok.micAllowedForFgs && attempt >= 2) {
                        statusText = "后台麦克风受系统限制且未连上音频流，已自动释放前台服务";
                        serviceRunning = false;
                        stopServiceIfStillCurrentGen(tok.gen, boundStartId);
                        return;
                    }
                    statusText = attempt >= 2
                            ? "暂未连上电脑：请确认手机已开启飞连 VPN 且电脑已打开 ARMux"
                            : "正在寻址办公电脑语音桥 (" + attempt + ")...";
                }
                updateNotification(statusText);
                try { Thread.sleep(1200); } catch (InterruptedException e) { break; }
                continue;
            }

            // Final atomic session & target ownership check before publishing activeHost or starting audio/VNC!
            if (!tryCommitConnectedSocket(
                    tok,
                    target.shortCode,
                    connectedSock,
                    connectedOut,
                    wonHost,
                    tok.negotiatedMacUser)) {
                return;
            }
            VncDesktopController.get().bindSessionToken(target.sessionToken);
            attempt = 0;

            // Re-check runtime mic permission & FGS state dynamically
            if (tok.micAllowedForFgs && !hasRecordAudioPermission()) {
                tok.micAllowedForFgs = false;
                promoteToForegroundSafely("下行音频与触控在线（麦克风未授权）", false);
            }

            synchronized (sessionStateLock) {
                if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                    try { connectedSock.close(); } catch (Throwable ignored) {}
                    return;
                }
                statusText = tok.micAllowedForFgs
                        ? ("双工语音在线 (" + wonHost + ") · 双端已自动调暗")
                        : ("下行音频与触控在线 (" + wonHost + ") · 麦克风受限已停采");
            }
            updateNotification(tok.micAllowedForFgs
                    ? "双工语音在线 · 可点通知栏防误触或断开"
                    : "下行音频与触控在线（后台麦克风已停采）");

            final boolean shouldAutoLaunchVnc = !autoLaunchedVncOnce;
            final String vncHost = wonHost;
            final String srvNonce = tok.serverNonceHex;
            final String srvPub = tok.serverEphPubHex;
            final OutputStream connOut = connectedOut;
            final String effectivePass = target.macPassword;
            final String effectiveUser = !tok.negotiatedMacUser.isEmpty() ? tok.negotiatedMacUser : target.macUser;

            if (!effectivePass.isEmpty() && !srvNonce.isEmpty() && !srvPub.isEmpty()) {
                String sealedUnlock = VoiceCodeConfig.sealUnlockEnvelope(
                        target.authTokenHex, srvNonce, srvPub, effectiveUser, effectivePass);
                if (!sealedUnlock.isEmpty()) {
                    writeControlCommandToStream(connOut, tok.connWriteLock, sealedUnlock);
                }
            }

            Runnable prevVncRunnable = tok.pendingVncLaunchRunnable;
            if (prevVncRunnable != null) {
                mainHandler.removeCallbacks(prevVncRunnable);
            }
            Runnable vncLaunchRunnable = new Runnable() {
                @Override
                public void run() {
                    synchronized (sessionStateLock) {
                        if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode) || !sessionConnected) {
                            return;
                        }
                    }
                    VncDesktopController.get().promoteVerifiedVoiceHost(vncHost);
                    if (shouldAutoLaunchVnc
                            && !VncDesktopController.get().isConnected()
                            && !VncDesktopController.get().isConnecting()) {
                        if (!effectivePass.isEmpty()) {
                            List<String> hosts = new ArrayList<>();
                            hosts.add(vncHost);
                            hosts.addAll(target.hosts);
                            VncDesktopController.get().startWithCandidates(
                                    VoiceDuplexService.this, hosts, effectiveUser, effectivePass);
                        }
                    }
                }
            };
            tok.pendingVncLaunchRunnable = vncLaunchRunnable;
            mainHandler.postDelayed(vncLaunchRunnable, effectivePass.isEmpty() ? 0L : 1450L);

            refreshSmartAudioRouting();
            runActiveDuplexStreaming(tok, target, connectedSock, connOut, effectiveUser, effectivePass);
            autoLaunchedVncOnce = true;

            mainHandler.removeCallbacks(vncLaunchRunnable);
            if (tok.pendingVncLaunchRunnable == vncLaunchRunnable) {
                tok.pendingVncLaunchRunnable = null;
            }
            synchronized (sessionStateLock) {
                if (this.currentSession == tok && serviceGen.get() == tok.gen) {
                    sessionConnected = false;
                }
            }
            tok.activeConnOut = null;
            tok.activeConnSocket = null;
            try { connectedSock.close(); } catch (Throwable ignored) {}

            if (tok.superseded.get()) {
                handleSupersededTermination(tok, boundStartId);
                return;
            }

            if (!tok.micAllowedForFgs) {
                boolean shouldStopSelf = false;
                synchronized (sessionStateLock) {
                    if (this.currentSession == tok && serviceGen.get() == tok.gen) {
                        serviceRunning = false;
                        shouldStopSelf = true;
                    }
                }
                if (shouldStopSelf) {
                    restoreNormalAudioRouting();
                    stopServiceIfStillCurrentGen(tok.gen, boundStartId);
                }
                return;
            }

            boolean stillOwner;
            synchronized (sessionStateLock) {
                stillOwner = isSessionActiveLocked(target.sessionGen, tok, target.shortCode);
                if (stillOwner) {
                    statusText = "网络切换，正在秒级自动重连...";
                }
            }
            if (stillOwner && tok.isActive()) {
                updateNotification(statusText);
                try { Thread.sleep(600); } catch (InterruptedException e) { break; }
            } else {
                break;
            }
        }

        synchronized (sessionStateLock) {
            if (serviceGen.get() != tok.gen) {
                return;
            }
        }
        restoreNormalAudioRouting();
    }

    private void handleSupersededTermination(SessionToken tok, int boundStartId) {
        synchronized (sessionStateLock) {
            if (serviceGen.get() != tok.gen || this.currentSession != tok) return;
            statusText = "已在另一台手机接管会话，本机已自动释放";
            tok.cancelled.set(true);
            serviceRunning = false;
            sessionConnected = false;
            activeHost = "";
        }
        VncDesktopController.get().stop();
        restoreNormalAudioRouting();
        stopServiceIfStillCurrentGen(tok.gen, boundStartId);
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

    private Socket tryConnectAndAuthenticate(SessionToken tok, String host, int port, String authHex) {
        if (!tok.isActive()) return null;
        Socket s = new Socket();
        tok.pendingConnectSocket = s;
        boolean succeeded = false;
        try {
            if (!tok.isActive()) {
                s.close();
                return null;
            }
            s.connect(new InetSocketAddress(host, port), 1400);
            if (!tok.isActive()) {
                s.close();
                return null;
            }
            s.setTcpNoDelay(true);
            try { s.setKeepAlive(true); } catch (Throwable ignored) {}
            try { s.setTrafficClass(0x10); } catch (Throwable ignored) {}
            s.setSoTimeout(4000);

            OutputStream os = s.getOutputStream();
            InputStream is = s.getInputStream();

            os.write("HELLO PHV2\n".getBytes(StandardCharsets.UTF_8));
            os.flush();

            String challLine = readAsciiLine(is, 160);
            if (challLine.contains("SUPERSEDED")) {
                tok.superseded.set(true);
                return null;
            }
            if (challLine.startsWith("CHALLENGE ")) {
                String[] parts = challLine.substring("CHALLENGE ".length()).trim().split("\\s+");
                String srvNonce = parts.length >= 1 ? parts[0].trim() : "";
                String srvPub = parts.length >= 2 ? parts[1].trim() : "";
                String hmacHex = VoiceCodeConfig.computeAuth2HmacHex(authHex, srvNonce);
                if (!hmacHex.isEmpty()) {
                    os.write(("AUTH2 " + hmacHex + "\n").getBytes(StandardCharsets.UTF_8));
                    os.flush();
                    String okLine = readAsciiLine(is, 280);
                    if (okLine.contains("SUPERSEDED")) {
                        tok.superseded.set(true);
                        return null;
                    }
                    if (okLine.startsWith("OK PHV1")) {
                        String parsedNonce = srvNonce;
                        String parsedPub = srvPub;
                        String parsedSmac = "";
                        String parsedUser = "";
                        for (String tokStr : okLine.split("\\s+")) {
                            if (tokStr.startsWith("NONCE=") && tokStr.length() >= 38) {
                                parsedNonce = tokStr.substring(6, 38);
                            } else if (tokStr.startsWith("PUB=") && tokStr.length() >= 68) {
                                parsedPub = tokStr.substring(4, 68);
                            } else if (tokStr.startsWith("SMAC=") && tokStr.length() >= 69) {
                                parsedSmac = tokStr.substring(5, 69);
                            } else if (tokStr.startsWith("USER=") && tokStr.length() > 5) {
                                parsedUser = tokStr.substring(5);
                            }
                        }
                        if (!VoiceCodeConfig.verifyServerPubMac(authHex, parsedNonce, parsedPub, parsedSmac)) {
                            return null;
                        }
                        if (!tok.isActive()) {
                            return null;
                        }
                        s.setSoTimeout(12000);
                        tok.serverNonceHex = parsedNonce;
                        tok.serverEphPubHex = parsedPub;
                        tok.negotiatedMacUser = parsedUser;
                        tok.activeConnOut = os;
                        if (tok.target != null && isValidSessionTokenHex(tok.target.sessionToken)) {
                            writeControlCommandToStream(
                                    os,
                                    tok.connWriteLock,
                                    CLIENT_SESS_PREFIX + tok.target.sessionToken);
                        }
                        succeeded = true;
                        return s;
                    }
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (tok.pendingConnectSocket == s) {
                tok.pendingConnectSocket = null;
            }
            if (!succeeded) {
                try { s.close(); } catch (Throwable ignored) {}
            }
        }
        return null;
    }

    private void runActiveDuplexStreaming(
            final SessionToken tok,
            final SessionTargetSnapshot target,
            final Socket sock,
            final OutputStream connOut,
            final String macUser,
            final String macPass
    ) {
        synchronized (sessionStateLock) {
            if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                try { sock.close(); } catch (Throwable ignored) {}
                return;
            }
        }

        final AtomicBoolean linkAlive = new AtomicBoolean(true);
        final Object writeLock = tok.connWriteLock;

        Thread uplinkThread = new Thread(new Runnable() {
            @Override
            public void run() {
                runMicUplinkLoop(tok, target, linkAlive, connOut, writeLock);
            }
        }, "PHUD-VoiceUplink-" + tok.gen);

        Thread keepaliveThread = new Thread(new Runnable() {
            @Override
            public void run() {
                byte[] ping = new byte[8];
                writePhv1Header(ping, PHV1_TYPE_PING, (byte) 0, 0);
                while (tok.isActive() && linkAlive.get()) {
                    try {
                        Thread.sleep(3000);
                        if (!tok.isActive() || !linkAlive.get()) break;
                        synchronized (writeLock) {
                            connOut.write(ping);
                            connOut.flush();
                        }
                    } catch (Throwable t) {
                        linkAlive.set(false);
                        break;
                    }
                }
            }
        }, "PHUD-VoicePing-" + tok.gen);

        uplinkThread.start();
        keepaliveThread.start();

        try {
            runSpeakerDownlinkLoop(tok, target, sock, connOut, writeLock, linkAlive, macUser, macPass);
        } finally {
            linkAlive.set(false);
            if (currentSession == tok) {
                XrealEyeCameraController.get().stopRecordingIfActive();
                mainHandler.post(() -> {
                    if (currentSession == tok && tok.activeConnOut == connOut) VoiceDictationCoordinator.get().cancelHold();
                });
            }
            try { sock.close(); } catch (Throwable ignored) {}
            uplinkThread.interrupt();
            keepaliveThread.interrupt();
            try { uplinkThread.join(500); } catch (InterruptedException ignored) {}
            try { keepaliveThread.join(500); } catch (InterruptedException ignored) {}
        }
    }

    @SuppressLint("MissingPermission")
    private void runMicUplinkLoop(
            final SessionToken tok,
            final SessionTargetSnapshot target,
            final AtomicBoolean linkAlive,
            final OutputStream connOut,
            final Object writeLock
    ) {
        if (!tok.micAllowedForFgs || !hasRecordAudioPermission()) {
            Log.i(TAG, "Mic uplink skipped cleanly (permission or WIU FGS unavailable)");
            return;
        }
        synchronized (sessionStateLock) {
            if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                return;
            }
        }
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        int minBuf = AudioRecord.getMinBufferSize(
                UP_SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minBuf <= 0) minBuf = 2048;
        int bufSize = Math.max(minBuf * 2, UP_SAMPLES_20MS * 8);

        short[] pcm = new short[UP_SAMPLES_20MS];
        int phudLen = 12 + UP_SAMPLES_20MS * 2;
        byte[] wire = new byte[8 + phudLen];
        writePhv1Header(wire, PHV1_TYPE_AUDIO_UP, (byte) 0, phudLen);
        ByteBuffer leBuf = ByteBuffer.wrap(wire, 8 + 12, UP_SAMPLES_20MS * 2).order(ByteOrder.LITTLE_ENDIAN);
        int seq = 0;
        long backoffMs = 250L;

        while (tok.isActive() && linkAlive.get() && tok.micAllowedForFgs && hasRecordAudioPermission()) {
            synchronized (sessionStateLock) {
                if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                    return;
                }
            }
            if (phoneLocalDictationCapturing) {
                try { Thread.sleep(40L); } catch (InterruptedException ie) { return; }
                continue;
            }
            AudioRecord recorder = null;
            AcousticEchoCanceler aec = null;
            NoiseSuppressor ns = null;
            boolean fatalWriteErr = false;

            try {
                int[] sources = externalCommHeadsetActive
                        ? new int[]{MediaRecorder.AudioSource.VOICE_COMMUNICATION, MediaRecorder.AudioSource.MIC}
                        : new int[]{MediaRecorder.AudioSource.MIC, MediaRecorder.AudioSource.VOICE_COMMUNICATION};
                for (int src : sources) {
                    try {
                        AudioRecord r = new AudioRecord(
                                src, UP_SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bufSize);
                        if (r.getState() == AudioRecord.STATE_INITIALIZED) {
                            recorder = r;
                            break;
                        }
                        r.release();
                    } catch (SecurityException se) {
                        tok.micAllowedForFgs = false;
                        return;
                    } catch (Throwable ignored) {}
                }

                if (recorder == null) {
                    Log.w(TAG, "AudioRecord unavailable; backing off " + backoffMs + "ms");
                    try { Thread.sleep(backoffMs); } catch (InterruptedException ie) { return; }
                    backoffMs = Math.min(1500L, backoffMs * 2L);
                    continue;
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
                if (recorder.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                    throw new IllegalStateException("AudioRecord did not enter RECORDSTATE_RECORDING");
                }

                int consecutiveZeroReads = 0;
                while (tok.isActive() && linkAlive.get() && tok.micAllowedForFgs && !phoneLocalDictationCapturing) {
                    if (currentSession != tok || serviceGen.get() != target.sessionGen) {
                        return;
                    }
                    int readTotal = 0;
                    boolean brokenRecorder = false;
                    while (readTotal < UP_SAMPLES_20MS && tok.isActive() && linkAlive.get()) {
                        int n = recorder.read(pcm, readTotal, UP_SAMPLES_20MS - readTotal);
                        if (n < 0) {
                            Log.w(TAG, "AudioRecord.read returned " + n + "; recreating with backoff");
                            brokenRecorder = true;
                            break;
                        }
                        if (n == 0) {
                            consecutiveZeroReads++;
                            if (consecutiveZeroReads >= 6) {
                                brokenRecorder = true;
                                break;
                            }
                            try { Thread.sleep(8L); } catch (InterruptedException ie) { return; }
                            continue;
                        }
                        consecutiveZeroReads = 0;
                        readTotal += n;
                    }

                    if (brokenRecorder) {
                        break;
                    }
                    if (readTotal < UP_SAMPLES_20MS) {
                        break;
                    }
                    backoffMs = 250L;
                    XrealEyeCameraController.get().offerMicPcm16k(pcm, UP_SAMPLES_20MS);

                    if (micMuted && !dictationFnMicOverride) {
                        continue;
                    }

                    writePhudPcmHeader(wire, 8, seq++, UP_SAMPLE_RATE, 1);
                    leBuf.position(0);
                    leBuf.asShortBuffer().put(pcm, 0, UP_SAMPLES_20MS);

                    try {
                        synchronized (writeLock) {
                            connOut.write(wire);
                        }
                    } catch (IOException ioEx) {
                        fatalWriteErr = true;
                        linkAlive.set(false);
                        break;
                    }
                }
            } catch (SecurityException secEx) {
                tok.micAllowedForFgs = false;
                return;
            } catch (Throwable t) {
                Log.w(TAG, "AudioRecord loop warning: " + t);
            } finally {
                if (aec != null) { try { aec.release(); } catch (Throwable ignored) {} }
                if (ns != null) { try { ns.release(); } catch (Throwable ignored) {} }
                if (recorder != null) {
                    try { recorder.stop(); } catch (Throwable ignored) {}
                    try { recorder.release(); } catch (Throwable ignored) {}
                }
            }

            if (fatalWriteErr || !tok.isActive() || !linkAlive.get() || !tok.micAllowedForFgs || !hasRecordAudioPermission()) {
                break;
            }
            try {
                Thread.sleep(backoffMs);
            } catch (InterruptedException ie) {
                break;
            }
            backoffMs = Math.min(1500L, backoffMs * 2L);
        }
    }

    private AudioTrack createResilientAudioTrack(int trackBufBytes, boolean preferVoiceCommUsage) {
        AudioFormat fmt = new AudioFormat.Builder()
                .setSampleRate(DOWN_SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .build();

        int[] usages = preferVoiceCommUsage
                ? new int[]{AudioAttributes.USAGE_VOICE_COMMUNICATION, AudioAttributes.USAGE_MEDIA}
                : new int[]{AudioAttributes.USAGE_MEDIA, AudioAttributes.USAGE_VOICE_COMMUNICATION};

        for (int usage : usages) {
            try {
                AudioAttributes attrs = new AudioAttributes.Builder()
                        .setUsage(usage)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build();
                AudioTrack t = new AudioTrack(
                        attrs, fmt, trackBufBytes, AudioTrack.MODE_STREAM, AudioManager.AUDIO_SESSION_ID_GENERATE);
                if (t.getState() == AudioTrack.STATE_INITIALIZED) {
                    t.play();
                    return t;
                }
                t.release();
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private void applyMacLockStateUpdate(SessionToken tok, String lockStateValue) {
        if (tok == null || lockStateValue == null) return;
        String st = lockStateValue.trim();
        if ("LOCKED".equalsIgnoreCase(st)) {
            tok.macLockConfirmed = true;
            if (currentSession == tok) {
                XrealEyeCameraController.get().stopRecordingIfActive();
                mainHandler.post(() -> {
                    if (currentSession == tok && tok.macLockConfirmed) VoiceDictationCoordinator.get().cancelHold();
                });
            }
            synchronized (sessionStateLock) {
                if (tok.disconnectingForLock && DISCONNECTED_LOCK_REQUESTED_STATUS.equals(statusText)) {
                    statusText = DISCONNECTED_LOCK_CONFIRMED_STATUS;
                }
            }
        } else if ("UNLOCKED".equalsIgnoreCase(st)) {
            tok.macLockConfirmed = false;
        }
    }

    private void runSpeakerDownlinkLoop(
            SessionToken tok,
            SessionTargetSnapshot target,
            Socket sock,
            OutputStream connOut,
            Object writeLock,
            AtomicBoolean linkAlive,
            String macUser,
            String macPass
    ) {
        synchronized (sessionStateLock) {
            if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                return;
            }
        }
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        long lastAutoUnlockMs = 0L;
        int minTrackBuf = AudioTrack.getMinBufferSize(
                DOWN_SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minTrackBuf <= 0) minTrackBuf = 4096;
        int trackBufBytes = Math.max(minTrackBuf * 2, (DOWN_SAMPLE_RATE * 2 * 100) / 1000);

        boolean lastRouteHeadset = externalCommHeadsetActive;
        AudioTrack track = createResilientAudioTrack(trackBufBytes, lastRouteHeadset);
        try {
            InputStream is = sock.getInputStream();
            byte[] hdr = new byte[8];
            byte[] payload = new byte[4096];

            while (tok.isActive() && linkAlive.get()) {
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

                if (ftype == PHV1_TYPE_IDLE_HEARTBEAT) {
                    VncDesktopController.get().handleControlPacket(
                            VncDesktopController.PHDV_CTRL_IDLE_HEARTBEAT, payload, 0, flen);
                    continue;
                } else if (ftype == PHV1_TYPE_PING) {
                    byte[] pong = new byte[8];
                    writePhv1Header(pong, PHV1_TYPE_PONG, (byte) 0, 0);
                    synchronized (writeLock) {
                        connOut.write(pong);
                        connOut.flush();
                    }
                    continue;
                } else if (ftype == PHV1_TYPE_PONG) {
                    continue;
                }

                if (ftype == PHV1_TYPE_AUDIO_DOWN && flen > 12) {
                    if (currentSession != tok || serviceGen.get() != target.sessionGen) {
                        break;
                    }
                    boolean curHeadset = externalCommHeadsetActive;
                    if (curHeadset != lastRouteHeadset) {
                        lastRouteHeadset = curHeadset;
                        if (track != null) {
                            try { track.stop(); } catch (Throwable ignored) {}
                            try { track.release(); } catch (Throwable ignored) {}
                        }
                        track = createResilientAudioTrack(trackBufBytes, curHeadset);
                    }
                    if (payload[0] == 'P' && payload[1] == 'H' && payload[2] == 'U' && payload[3] == 'D') {
                        XrealEyeCameraController.get().offerDownlinkPcm24kLe(payload, 12, flen - 12);
                        if (track != null) {
                            try {
                                track.write(payload, 12, flen - 12);
                            } catch (Throwable ignored) {}
                        }
                    }
                } else if (ftype == PHV1_TYPE_META && flen > 0) {
                    String meta = new String(payload, 0, flen, StandardCharsets.UTF_8).trim();
                    if ("SUPERSEDED".equals(meta)) {
                        tok.superseded.set(true);
                        linkAlive.set(false);
                        break;
                    } else if ("IDLE_HEARTBEAT".equals(meta)) {
                        VncDesktopController.get().handleControlPacket(
                                VncDesktopController.PHDV_CTRL_IDLE_HEARTBEAT, payload, 0, flen);
                    } else if ("SKYDIVE_ACTIVE:1".equals(meta)) {
                        synchronized (sessionStateLock) {
                            if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                                skydiveActive = true;
                            }
                        }
                        VncDesktopController.get().notifyUiStateChanged();
                    } else if ("SKYDIVE_ACTIVE:0".equals(meta)) {
                        synchronized (sessionStateLock) {
                            if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                                skydiveActive = false;
                            }
                        }
                        VncDesktopController.get().notifyUiStateChanged();
                    } else if (meta.startsWith("VNC_USER:")) {
                        String u = meta.substring("VNC_USER:".length()).trim();
                        int pipeIdx = u.indexOf('|');
                        if (pipeIdx >= 0) {
                            u = u.substring(0, pipeIdx).trim();
                        }
                        if (!u.isEmpty()) {
                            synchronized (sessionStateLock) {
                                if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                                    activeMacUser = u;
                                }
                            }
                        }
                    } else if (meta.startsWith("MAC_LOCK_STATE:") || meta.startsWith("LOCK_STATE:")) {
                        String prefix = meta.startsWith("MAC_LOCK_STATE:") ? "MAC_LOCK_STATE:" : "LOCK_STATE:";
                        String st = meta.substring(prefix.length()).trim();
                        applyMacLockStateUpdate(tok, st);
                        boolean allowAutoUnlock;
                        synchronized (sessionStateLock) {
                            allowAutoUnlock = !tok.disconnectingForLock
                                    && isSessionActiveLocked(target.sessionGen, tok, target.shortCode);
                        }
                        if ("LOCKED".equalsIgnoreCase(st) && allowAutoUnlock && !macPass.isEmpty()
                                && !tok.serverNonceHex.isEmpty() && !tok.serverEphPubHex.isEmpty()) {
                            long nowMs = System.currentTimeMillis();
                            if (nowMs - lastAutoUnlockMs >= 3200L) {
                                lastAutoUnlockMs = nowMs;
                                String u = !macUser.isEmpty() ? macUser : target.macUser;
                                String sealedUnlock = VoiceCodeConfig.sealUnlockEnvelope(
                                        target.authTokenHex, tok.serverNonceHex, tok.serverEphPubHex, u, macPass);
                                if (!sealedUnlock.isEmpty()) {
                                    writeControlCommandToStream(connOut, writeLock, sealedUnlock);
                                }
                            }
                        }
                    } else if (meta.startsWith("DICT:") || meta.startsWith("DICT_REASON:")) {
                        // SpeechRecognizer must be created/used on the main thread.
                        mainHandler.post(() -> {
                            synchronized (sessionStateLock) {
                                if (!isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) return;
                            }
                            VoiceDictationCoordinator.get().onServerMeta(meta);
                        });
                    } else if (meta.startsWith("AI_STATE:")
                            || meta.startsWith("SKYDIVE_STATE:")
                            || meta.startsWith("SKYDIVE:")
                            || meta.startsWith("ASSISTANT_STATE:")
                            || meta.startsWith("NOTICE:")
                            || meta.startsWith("TOAST:")) {
                        int sep = meta.indexOf(':');
                        String detail = sep >= 0 ? meta.substring(sep + 1).trim() : meta;
                        if ("MISSING".equalsIgnoreCase(detail)
                                || "NOT_FOUND".equalsIgnoreCase(detail)
                                || "UNAVAILABLE".equalsIgnoreCase(detail)) {
                            skydiveActive = false;
                            VncDesktopController.get().notifyUiStateChanged();
                            detail = "未检测到电脑端有语音 AI 助手（Skydive 等产品）";
                        } else {
                            int sub = detail.indexOf(':');
                            if (sub > 0 && (detail.startsWith("WARN:") || detail.startsWith("INFO:") || detail.startsWith("ERR:"))) {
                                detail = detail.substring(sub + 1).trim();
                            }
                        }
                        String cleanNotice = stripLeadingWarningEmoji(detail);
                        if (!cleanNotice.isEmpty()) {
                            synchronized (sessionStateLock) {
                                if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                                    activeFeishuStateText = cleanNotice;
                                    feishuEventSeq++;
                                }
                            }
                            VncDesktopController.get().showHudToast(cleanNotice);
                        }
                    } else if (meta.startsWith("FEISHU_STATE:")) {
                        String rest = meta.substring("FEISHU_STATE:".length()).trim();
                        int sep = rest.indexOf(':');
                        String rawText = sep >= 0 ? rest.substring(sep + 1).trim() : rest;
                        String cleanText = stripLeadingWarningEmoji(rawText);
                        synchronized (sessionStateLock) {
                            if (isSessionActiveLocked(target.sessionGen, tok, target.shortCode)) {
                                activeFeishuStateText = cleanText;
                                feishuEventSeq++;
                            }
                        }
                        if (cleanText.contains("Skydive") || cleanText.contains("语音 AI 助手")) {
                            VncDesktopController.get().showHudToast(cleanText);
                        }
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

    private static void writeControlCommandToStream(OutputStream out, Object writeLock, String cmd) {
        if (out == null || cmd == null || cmd.isEmpty()) return;
        byte[] cmdBytes = cmd.getBytes(StandardCharsets.UTF_8);
        if (cmdBytes.length > 4096) return;
        byte[] frame = new byte[8 + cmdBytes.length];
        writePhv1Header(frame, PHV1_TYPE_CMD_KEY, (byte) 0, cmdBytes.length);
        System.arraycopy(cmdBytes, 0, frame, 8, cmdBytes.length);
        try {
            synchronized (writeLock) {
                out.write(frame);
                out.flush();
            }
        } catch (Throwable ignored) {}
    }

    public void writeControlCommand(String cmd) {
        SessionToken tok = this.currentSession;
        if (tok == null) return;
        writeControlCommandToStream(tok.activeConnOut, tok.connWriteLock, cmd);
    }

    /* Package/Test deterministic verification entrypoints exercising the exact production locks & queues */

    public Object beginSessionSnapshotForTest(VoiceCodeConfig cfg, boolean micAllowed) {
        final SessionToken prev;
        final SessionToken tok;
        synchronized (sessionStateLock) {
            prev = this.currentSession;
            long gen = serviceGen.incrementAndGet();
            SessionTargetSnapshot snap = new SessionTargetSnapshot(gen, cfg);
            tok = new SessionToken(gen, snap, micAllowed);
            this.currentSession = tok;
            activeInstance = this;
            serviceRunning = true;
            sessionConnected = false;
            activeHost = "";
            activeMacUser = snap.macUser;
            statusText = "正在连接飞连内网语音桥...";
        }
        if (prev != null) {
            cancelSessionToken(prev);
        }
        synchronized (cmdQueueLock) {
            cmdQueue.clear();
            cmdQueueLock.notifyAll();
        }
        return tok;
    }

    public SessionTargetSnapshot getSessionTargetSnapshotForTest(Object tokenHandle) {
        return (tokenHandle instanceof SessionToken) ? ((SessionToken) tokenHandle).target : null;
    }

    public boolean tryCommitConnectedSocketForTest(
            Object tokenHandle,
            String expectedShortCode,
            Socket connectedSock,
            OutputStream connectedOut,
            String wonHost,
            String negotiatedUser
    ) {
        if (!(tokenHandle instanceof SessionToken)) return false;
        return tryCommitConnectedSocket(
                (SessionToken) tokenHandle,
                expectedShortCode,
                connectedSock,
                connectedOut,
                wonHost,
                negotiatedUser);
    }

    public void stopSessionForTest() {
        SessionToken tok;
        synchronized (sessionStateLock) {
            serviceGen.incrementAndGet();
            tok = this.currentSession;
            this.currentSession = null;
            if (tok != null) {
                tok.disconnectingForLock = true;
            }
            statusText = (tok != null && tok.macLockConfirmed)
                    ? DISCONNECTED_LOCK_CONFIRMED_STATUS
                    : DISCONNECTED_LOCK_REQUESTED_STATUS;
            serviceRunning = false;
            sessionConnected = false;
            activeHost = "";
        }
        if (tok != null) {
            cancelSessionToken(tok);
        }
    }

    public void handleLockStateMetaForTest(Object tokenHandle, String lockStateValue) {
        if (tokenHandle instanceof SessionToken) {
            applyMacLockStateUpdate((SessionToken) tokenHandle, lockStateValue);
        }
    }

    public boolean enqueueControlCommandForTest(Object tokenHandle, String cmdName, boolean critical) {
        if (!(tokenHandle instanceof SessionToken)) return false;
        return enqueueControlCommandForToken((SessionToken) tokenHandle, cmdName, critical);
    }

    public Socket tryConnectAndAuthenticateForTest(Object tokenHandle, String host, int port, String authHex) {
        if (!(tokenHandle instanceof SessionToken)) return null;
        return tryConnectAndAuthenticate((SessionToken) tokenHandle, host, port, authHex);
    }

    public void setQueueWarningListener(QueueWarningListener listener) {
        this.queueWarningListener = listener;
    }

    public long getInputQueueBusyRejectCountForTest() {
        return inputQueueBusyRejectCount.get();
    }

    public void resetQueueBusyWarningStateForTest() {
        inputQueueBusyRejectCount.set(0L);
        lastQueueBusyWarnAtMs.set(0L);
    }

    public void waitForCommandDrainForTest(long timeoutMs) throws InterruptedException {
        long deadline = System.currentTimeMillis() + Math.max(1L, timeoutMs);
        synchronized (cmdQueueLock) {
            while ((!cmdQueue.isEmpty() || cmdDrainScheduled || cmdDrainExecuting)
                    && System.currentTimeMillis() < deadline) {
                cmdQueueLock.wait(15L);
            }
        }
    }

    private static boolean isExternalCommunicationHeadsetType(int type, boolean btAllowed) {
        if (type == AudioDeviceInfo.TYPE_WIRED_HEADSET
                || type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
                || type == AudioDeviceInfo.TYPE_USB_HEADSET) {
            return true;
        }
        if (btAllowed) {
            if (type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO) {
                return true;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
                    && (type == AudioDeviceInfo.TYPE_BLE_HEADSET || type == AudioDeviceInfo.TYPE_BLE_SPEAKER)) {
                return true;
            }
        }
        return false;
    }

    /**
     * Only switches AudioManager to MODE_IN_COMMUNICATION when an external BT / wired / USB communication headset
     * is actually connected; preserves MODE_NORMAL when using USB-C DisplayPort AR glasses temple speakers!
     */
    @SuppressLint("MissingPermission")
    private void refreshSmartAudioRouting() {
        try {
            AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
            if (am == null) return;

            boolean btAllowed = Build.VERSION.SDK_INT < Build.VERSION_CODES.S
                    || checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED;

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                List<AudioDeviceInfo> devs = am.getAvailableCommunicationDevices();
                AudioDeviceInfo chosen = null;
                if (devs != null) {
                    for (AudioDeviceInfo d : devs) {
                        if (d == null) continue;
                        int t = d.getType();
                        if (btAllowed && (t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || t == AudioDeviceInfo.TYPE_BLE_HEADSET)) {
                            chosen = d;
                            break;
                        }
                        if (t == AudioDeviceInfo.TYPE_WIRED_HEADSET
                                || t == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
                                || t == AudioDeviceInfo.TYPE_USB_HEADSET) {
                            chosen = d;
                        }
                    }
                }
                if (chosen != null) {
                    externalCommHeadsetActive = true;
                    if (am.getMode() != AudioManager.MODE_IN_COMMUNICATION) {
                        am.setMode(AudioManager.MODE_IN_COMMUNICATION);
                    }
                    am.setCommunicationDevice(chosen);
                } else {
                    externalCommHeadsetActive = false;
                    am.clearCommunicationDevice();
                    if (am.getMode() != AudioManager.MODE_NORMAL) {
                        am.setMode(AudioManager.MODE_NORMAL);
                    }
                }
            } else {
                AudioDeviceInfo[] outs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS);
                boolean hasBtSco = false;
                boolean hasWiredOrUsbHeadset = false;
                if (outs != null) {
                    for (AudioDeviceInfo d : outs) {
                        if (d == null) continue;
                        int t = d.getType();
                        if (btAllowed && t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO) {
                            hasBtSco = true;
                        } else if (isExternalCommunicationHeadsetType(t, btAllowed)) {
                            hasWiredOrUsbHeadset = true;
                        }
                    }
                }
                if (hasBtSco || hasWiredOrUsbHeadset) {
                    externalCommHeadsetActive = true;
                    am.setMode(AudioManager.MODE_IN_COMMUNICATION);
                    if (hasBtSco) {
                        am.startBluetoothSco();
                        am.setBluetoothScoOn(true);
                    } else {
                        am.setBluetoothScoOn(false);
                        am.stopBluetoothSco();
                    }
                } else {
                    externalCommHeadsetActive = false;
                    am.setBluetoothScoOn(false);
                    am.stopBluetoothSco();
                    am.setMode(AudioManager.MODE_NORMAL);
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Smart audio routing note: " + t);
        }
    }

    @SuppressLint("MissingPermission")
    private void restoreNormalAudioRouting() {
        externalCommHeadsetActive = false;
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
        int piFlags = PendingIntent.FLAG_UPDATE_CURRENT
                | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0);

        Intent openIntent = new Intent(this, VoiceMainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent openPi = PendingIntent.getActivity(this, 1, openIntent, piFlags);

        Intent wakeIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_WAKE_AI);
        PendingIntent wakePi = PendingIntent.getService(this, 2, wakeIntent, piFlags);

        Intent lockIntent = new Intent(this, VoiceMainActivity.class)
                .setAction(ACTION_TOGGLE_TOUCH_LOCK)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(EXTRA_ENGAGE_POCKET_LOCK, true);
        PendingIntent lockPi = PendingIntent.getActivity(this, 4, lockIntent, piFlags);

        Intent stopIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(this, 3, stopIntent, piFlags);

        Notification.Builder b = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);

        b.setSmallIcon(R.drawable.ic_stat_armux)
                .setContentTitle("ARMux 全双工语音与远程触控 v1.8.6")
                .setContentText(content)
                .setContentIntent(openPi)
                .setOngoing(true)
                .addAction(android.R.drawable.ic_media_play, "唤醒 AI", wakePi)
                .addAction(android.R.drawable.ic_lock_idle_lock, touchGuardActive ? "已锁防误触" : "防误触", lockPi)
                .addAction(android.R.drawable.ic_menu_close_clear_cancel, "断开锁屏", stopPi);

        return b.build();
    }

    private void updateNotification(String text) {
        if (!isInForeground) return;
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm != null) {
            nm.notify(NOTIF_ID, buildNotification(text));
        }
    }
}
