package com.pockethud.voice;

import android.annotation.SuppressLint;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.media.AudioAttributes;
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
import android.os.IBinder;
import android.os.PowerManager;
import android.os.Process;
import android.util.Log;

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
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

public class VoiceDuplexService extends Service {
    private static final String TAG = "PocketHUD-Voice";
    private static final String CHANNEL_ID = "pockethud_voice_channel";
    private static final int NOTIF_ID = 48020;

    public static final String ACTION_START = "com.pockethud.voice.START";
    public static final String ACTION_STOP = "com.pockethud.voice.STOP";
    public static final String ACTION_WAKE_AI = "com.pockethud.voice.WAKE_AI";

    private static final byte PHV1_TYPE_AUDIO_UP = 0x01;
    private static final byte PHV1_TYPE_AUDIO_DOWN = 0x02;
    private static final byte PHV1_TYPE_CMD_KEY = 0x03;
    private static final byte PHV1_TYPE_PING = 0x04;
    private static final byte PHV1_TYPE_PONG = 0x05;

    private static final int UP_SAMPLE_RATE = 16000;
    private static final int UP_SAMPLES_20MS = 320;
    private static final int DOWN_SAMPLE_RATE = 24000;

    private static volatile boolean serviceRunning = false;
    private static volatile boolean sessionConnected = false;
    private static volatile boolean micMuted = false;
    private static volatile String statusText = "未连接";
    private static volatile String activeHost = "";
    private static volatile VoiceDuplexService activeInstance = null;

    private final AtomicBoolean workerRunning = new AtomicBoolean(false);
    private final Object sendLock = new Object();
    private volatile Socket activeSocket = null;
    private volatile OutputStream activeOut = null;
    private Thread sessionThread;

    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;

    public static boolean isServiceRunning() { return serviceRunning; }
    public static boolean isSessionConnected() { return sessionConnected; }
    public static boolean isMicMuted() { return micMuted; }
    public static String getStatusText() { return statusText; }
    public static String getActiveHost() { return activeHost; }

    public static void setMicMuted(boolean muted) {
        micMuted = muted;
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

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        activeInstance = this;
        createNotificationChannel();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : null;
        if (ACTION_STOP.equals(action)) {
            stopDuplexEngine();
            stopForeground(true);
            stopSelf();
            return START_NOT_STICKY;
        }
        if (ACTION_WAKE_AI.equals(action)) {
            sendShortcutToMac("WAKE_OPTION");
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

    @Override
    public void onDestroy() {
        stopDuplexEngine();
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

    private synchronized void startDuplexEngine(final VoiceCodeConfig cfg) {
        stopDuplexEngine();
        serviceRunning = true;
        micMuted = false;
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
        statusText = "已断开";
        closeActiveSocket();
        if (sessionThread != null) {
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
        while (workerRunning.get() && !Thread.currentThread().isInterrupted()) {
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
                        ? "暂未连上电脑：请确认手机已开启飞连 VPN 且电脑已打开 PocketHUD-Voice"
                        : "正在寻址办公电脑语音桥 (" + attempt + ")...";
                updateNotification(statusText);
                try { Thread.sleep(1200); } catch (InterruptedException e) { break; }
                continue;
            }

            attempt = 0;
            activeSocket = connectedSock;
            activeHost = wonHost;
            sessionConnected = true;
            statusText = "双工语音在线 (" + wonHost + ") · 蓝牙耳机已接通";
            updateNotification("🟢 双工语音在线 · 可锁屏揣兜使用");

            routeAudioToBluetoothHeadset();
            runActiveDuplexStreaming(connectedSock);

            sessionConnected = false;
            closeActiveSocket();
            if (workerRunning.get()) {
                statusText = "网络切换，正在秒级自动重连...";
                updateNotification(statusText);
                try { Thread.sleep(600); } catch (InterruptedException e) { break; }
            }
        }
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

            byte[] authCmd = ("AUTH " + authHex + "\n").getBytes(StandardCharsets.UTF_8);
            os.write(authCmd);
            os.flush();

            StringBuilder line = new StringBuilder();
            for (int i = 0; i < 64; i++) {
                int b = is.read();
                if (b < 0) break;
                if (b == '\n') break;
                if (b != '\r') line.append((char) b);
            }
            if (line.toString().startsWith("OK PHV1")) {
                s.setSoTimeout(12000);
                activeOut = os;
                return s;
            }
        } catch (Throwable ignored) {}
        try { s.close(); } catch (Throwable ignored) {}
        return null;
    }

    private void runActiveDuplexStreaming(final Socket sock) {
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

        runSpeakerDownlinkLoop(sock, linkAlive);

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
                statusText = "无法打开麦克风（请检查录音权限）";
                linkAlive.set(false);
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
            int phudLen = 12 + UP_SAMPLES_20MS * 2; // 652 bytes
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

    private void runSpeakerDownlinkLoop(Socket sock, AtomicBoolean linkAlive) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        int minTrackBuf = AudioTrack.getMinBufferSize(
                DOWN_SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minTrackBuf <= 0) minTrackBuf = 4096;
        // Keep buffer tight (~80ms max) so ChatGPT voice feels instantaneous
        int trackBufBytes = Math.max(minTrackBuf, (DOWN_SAMPLE_RATE * 2 * 80) / 1000);

        AudioTrack track = null;
        try {
            AudioAttributes attrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build();
            AudioFormat fmt = new AudioFormat.Builder()
                    .setSampleRate(DOWN_SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build();

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                track = new AudioTrack.Builder()
                        .setAudioAttributes(attrs)
                        .setAudioFormat(fmt)
                        .setBufferSizeInBytes(trackBufBytes)
                        .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                        .build();
            } else {
                track = new AudioTrack(attrs, fmt, trackBufBytes, AudioTrack.MODE_STREAM, AudioManager.AUDIO_SESSION_ID_GENERATE);
            }
            track.play();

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
                    if (payload[0] == 'P' && payload[1] == 'H' && payload[2] == 'U' && payload[3] == 'D') {
                        track.write(payload, 12, flen - 12);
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
                List<AudioDeviceInfo> devs = am.getAvailableCommunicationDevices();
                AudioDeviceInfo chosen = null;
                for (AudioDeviceInfo d : devs) {
                    int t = d.getType();
                    if (t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || t == AudioDeviceInfo.TYPE_BLE_HEADSET) {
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
            ch.setDescription("保持锁屏揣兜状态下与办公电脑的双向实时语音连接");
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

        Intent stopIntent = new Intent(this, VoiceDuplexService.class).setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(this, 3, stopIntent, piFlags);

        Notification.Builder b = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);

        b.setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle("PocketHUD 飞连双工语音")
                .setContentText(content)
                .setContentIntent(openPi)
                .setOngoing(true)
                .addAction(android.R.drawable.ic_media_play, "⌥ 唤醒 AI", wakePi)
                .addAction(android.R.drawable.ic_menu_close_clear_cancel, "断开", stopPi);

        return b.build();
    }

    private void updateNotification(String text) {
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm != null) {
            nm.notify(NOTIF_ID, buildNotification(text));
        }
    }
}
