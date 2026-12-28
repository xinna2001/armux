package com.pockethud.voice;

import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbManager;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.Enumeration;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * XREAL Eye First-Person Camera & Mixed-Reality Screen Recorder for Android:
 * - Hardware-verified on XREAL 1 Pro+ (`USB 3318:0444`, generic `VID=0x3318` support, never restricted to `0436`):
 *   Uses wired USB Ethernet routes (`NCM 169.254.2.10 -> 169.254.2.1`, `ECM 169.254.1.10 -> 169.254.1.1`)
 *   simultaneously alongside 1080p DisplayPort projection.
 * - Strictly zero phone-camera access: NEVER imports or opens phone built-in camera APIs!
 * - Zero idle power drain: normal projection and availability checks NEVER start the Eye stream (`0x2781`);
 *   the camera is opened ONLY when the user explicitly taps "拍照" or "虚实录屏", and immediately stopped (`0x2782`) afterwards.
 * - Wire protocol verified on 1 Pro+:
 *   1. Connect video TCP `:52995` first, then control TCP `:52999`, send 12-byte start `0x2781`.
 *   2. Video packet `0x2785`: 6-byte BE header + 97-byte metadata + 1280x720 HEVC Annex-B payload (offset 103).
 *   3. Control channel interleaves `0x278A` telemetry; stop `0x2782` matches `0x2782` + success payload without requiring echoed txId.
 * - Auto-saves JPEG photos (`DCIM/ARMux`) and 720p30 H.264 MP4 mixed-reality videos (`Movies/ARMux`) directly to MediaStore.
 */
public final class XrealEyeCameraController {
    public static final int XREAL_USB_VENDOR_ID = 0x3318;
    public static final int XREAL_ONE_PRO_PLUS_PID = 0x0444;
    public static final int XREAL_ONE_PRO_PID = 0x0436;

    public static final String EYE_NCM_HOST = "169.254.2.1";
    public static final String EYE_ECM_HOST = "169.254.1.1";
    public static final int EYE_VIDEO_PORT = 52995;
    public static final int EYE_CONTROL_PORT = 52999;

    public static final int MSG_START_REQ = 0x2781;
    public static final int MSG_STOP_REQ = 0x2782;
    public static final int MSG_VIDEO_FRAME = 0x2785;
    public static final int MSG_CTRL_TELEMETRY = 0x278A;

    public static final int EYE_HEADER_BYTES = 6;
    public static final int EYE_VIDEO_METADATA_BYTES = 97;
    public static final int EYE_HEVC_TOTAL_OFFSET = EYE_HEADER_BYTES + EYE_VIDEO_METADATA_BYTES; // 103
    public static final int MAX_EYE_BODY_BYTES = 4 * 1024 * 1024;

    public static final int MR_WIDTH = 1280;
    public static final int MR_HEIGHT = 720;
    public static final int MR_FPS = 30;
    public static final int MR_BITRATE = 4_500_000;
    public static final float DEFAULT_DESKTOP_WINDOW_WIDTH_RATIO = 0.60f;
    public static final int DEFAULT_DESKTOP_WINDOW_ALPHA = 242; // ~95% near-opaque floating window (Option A)

    public static final class EyeWiredRoute {
        public final String interfaceName;
        public final Inet4Address localAddress;
        public final String eyeHost;
        public final int videoPort;
        public final int controlPort;

        public EyeWiredRoute(String interfaceName, Inet4Address localAddress, String eyeHost, int videoPort, int controlPort) {
            this.interfaceName = interfaceName;
            this.localAddress = localAddress;
            this.eyeHost = eyeHost;
            this.videoPort = videoPort;
            this.controlPort = controlPort;
        }
    }

    public static final class EyeMessage {
        public final int type;
        public final byte[] body;

        public EyeMessage(int type, byte[] body) {
            this.type = type;
            this.body = body;
        }
    }

    public interface DesktopFrameProvider {
        Bitmap copyCurrentDesktopBitmap();
    }

    public interface Listener {
        void onEyeStateChanged(boolean eyeAvailable, boolean recording, int recordingSeconds);
        void onEyeToast(String message);
    }

    private static final XrealEyeCameraController INSTANCE = new XrealEyeCameraController();

    public static XrealEyeCameraController get() {
        return INSTANCE;
    }

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object stateLock = new Object();
    private final AtomicBoolean captureInFlight = new AtomicBoolean(false);
    private final AtomicBoolean recordingActive = new AtomicBoolean(false);
    private final AtomicBoolean stopRecordingRequested = new AtomicBoolean(false);

    private volatile boolean eyeAvailable = false;
    private volatile EyeWiredRoute activeRoute = null;
    private volatile long lastRouteProbeAtMs = 0L;
    private volatile long recordingStartedAtMs = 0L;
    private Listener uiListener = null;
    private DesktopFrameProvider desktopProvider = null;
    private EyeWiredRoute testOverrideRoute = null;

    private final Runnable timerTickRunnable = new Runnable() {
        @Override
        public void run() {
            if (!recordingActive.get()) return;
            notifyStateOnMain();
            mainHandler.postDelayed(this, 1000L);
        }
    };

    private XrealEyeCameraController() {}

    public void attach(Listener listener, DesktopFrameProvider provider) {
        synchronized (stateLock) {
            this.uiListener = listener;
            this.desktopProvider = provider;
        }
    }

    public void detach(Listener listener) {
        synchronized (stateLock) {
            if (this.uiListener == listener) {
                this.uiListener = null;
                this.desktopProvider = null;
            }
        }
    }

    public void setTestOverrideRoute(EyeWiredRoute route) {
        this.testOverrideRoute = route;
        this.eyeAvailable = (route != null);
        this.activeRoute = route;
    }

    public boolean isEyeAvailable() {
        return eyeAvailable;
    }

    public boolean isRecording() {
        return recordingActive.get();
    }

    public int getRecordingElapsedSeconds() {
        if (!recordingActive.get() || recordingStartedAtMs <= 0L) return 0;
        return (int) Math.max(0L, (System.currentTimeMillis() - recordingStartedAtMs) / 1000L);
    }

    /**
     * Strictly accepts only wired USB Ethernet (CDC-NCM / CDC-ECM / RNDIS) interfaces and rejects
     * Wi-Fi, Cellular, VPN, Loopback, and P2P interfaces so traffic never leaves the wired glasses link.
     */
    public static boolean isWiredUsbEthernetInterfaceName(String ifName) {
        if (ifName == null) return false;
        String n = ifName.trim().toLowerCase(Locale.US);
        if (n.isEmpty()) return false;
        if (n.startsWith("wlan") || n.startsWith("ap") || n.startsWith("p2p")
                || n.startsWith("rmnet") || n.startsWith("ccmni") || n.startsWith("pdp")
                || n.startsWith("tun") || n.startsWith("tap") || n.startsWith("ppp")
                || n.startsWith("ipsec") || n.startsWith("v4-") || n.startsWith("dummy")
                || n.startsWith("lo") || n.startsWith("bt-")) {
            return false;
        }
        return n.startsWith("usb") || n.startsWith("ncm") || n.startsWith("ecm")
                || n.startsWith("eth") || n.startsWith("en") || n.startsWith("rndis");
    }

    /**
     * Maps a local link-local IPv4 (`169.254.2.x` -> `169.254.2.1`, `169.254.1.x` -> `169.254.1.1`)
     * to the glasses-side Eye host IP. Never matches `169.254.x.1` itself.
     */
    public static String matchEyePeerForLocalIpv4(byte[] ipv4) {
        if (ipv4 == null || ipv4.length != 4) return null;
        int a = ipv4[0] & 0xFF;
        int b = ipv4[1] & 0xFF;
        int c = ipv4[2] & 0xFF;
        int d = ipv4[3] & 0xFF;
        if (a != 169 || b != 254 || d == 0 || d == 1 || d == 255) {
            return null;
        }
        if (c == 2) return EYE_NCM_HOST;
        if (c == 1) return EYE_ECM_HOST;
        return null;
    }

    public static boolean hasConnectedXrealUsbDevice(Context context) {
        if (context == null) return false;
        try {
            UsbManager um = (UsbManager) context.getSystemService(Context.USB_SERVICE);
            if (um == null) return false;
            Map<String, UsbDevice> map = um.getDeviceList();
            if (map == null) return false;
            for (UsbDevice dev : map.values()) {
                // Generic VID=0x3318 check covers XREAL 1 Pro+ (0x0444), One Pro (0x0436), 1S, etc.
                if (dev != null && dev.getVendorId() == XREAL_USB_VENDOR_ID) {
                    return true;
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    public static List<EyeWiredRoute> discoverCandidateWiredRoutes() {
        List<EyeWiredRoute> ncmRoutes = new ArrayList<>();
        List<EyeWiredRoute> ecmRoutes = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> nifs = NetworkInterface.getNetworkInterfaces();
            while (nifs != null && nifs.hasMoreElements()) {
                NetworkInterface nif = nifs.nextElement();
                if (nif == null || !nif.isUp() || nif.isLoopback() || nif.isPointToPoint()) {
                    continue;
                }
                String name = nif.getName();
                if (!isWiredUsbEthernetInterfaceName(name)) {
                    continue;
                }
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress addr = ia != null ? ia.getAddress() : null;
                    if (!(addr instanceof Inet4Address)) continue;
                    String eyePeer = matchEyePeerForLocalIpv4(addr.getAddress());
                    if (EYE_NCM_HOST.equals(eyePeer)) {
                        ncmRoutes.add(new EyeWiredRoute(name, (Inet4Address) addr, EYE_NCM_HOST, EYE_VIDEO_PORT, EYE_CONTROL_PORT));
                    } else if (EYE_ECM_HOST.equals(eyePeer)) {
                        ecmRoutes.add(new EyeWiredRoute(name, (Inet4Address) addr, EYE_ECM_HOST, EYE_VIDEO_PORT, EYE_CONTROL_PORT));
                    }
                }
            }
        } catch (Throwable ignored) {}

        List<EyeWiredRoute> ordered = new ArrayList<>(ncmRoutes.size() + ecmRoutes.size());
        ordered.addAll(ncmRoutes);
        ordered.addAll(ecmRoutes);
        return ordered;
    }

    private static Socket connectBoundSocket(EyeWiredRoute route, int targetPort, int timeoutMs) throws IOException {
        Socket sock = new Socket();
        boolean ok = false;
        try {
            if (route.localAddress != null) {
                sock.bind(new InetSocketAddress(route.localAddress, 0));
            }
            sock.connect(new InetSocketAddress(InetAddress.getByName(route.eyeHost), targetPort), timeoutMs);
            sock.setTcpNoDelay(true);
            ok = true;
            return sock;
        } finally {
            if (!ok) {
                try { sock.close(); } catch (Throwable ignored) {}
            }
        }
    }

    /**
     * Non-invasive availability check: verifies wired link-local route + TCP `:52999` reachability
     * WITHOUT sending `0x2781`, so the Eye camera never turns on during idle projection!
     */
    public void refreshAvailabilityAsync(final Context context, final boolean force) {
        if (testOverrideRoute != null || captureInFlight.get()) return;
        if (!hasConnectedXrealUsbDevice(context)) {
            activeRoute = null;
            if (eyeAvailable) { eyeAvailable = false; notifyStateOnMain(); }
            return;
        }
        long now = System.currentTimeMillis();
        if (!force && (now - lastRouteProbeAtMs) < 2500L) {
            return;
        }
        lastRouteProbeAtMs = now;

        Thread probe = new Thread(new Runnable() {
            @Override
            public void run() {
                List<EyeWiredRoute> routes = discoverCandidateWiredRoutes();
                EyeWiredRoute found = null;
                for (EyeWiredRoute r : routes) {
                    Socket s = null;
                    try {
                        s = connectBoundSocket(r, r.controlPort, 320);
                        found = r;
                        break;
                    } catch (Throwable ignored) {
                    } finally {
                        if (s != null) {
                            try { s.close(); } catch (Throwable ignored) {}
                        }
                    }
                }
                boolean wasAvail = eyeAvailable;
                activeRoute = found;
                eyeAvailable = (found != null);
                if (wasAvail && !eyeAvailable && recordingActive.get()) {
                    stopRecordingRequested.set(true);
                    notifyToastOnMain("Eye 已断开，正在保存并结束录制");
                }
                if (wasAvail != eyeAvailable) {
                    notifyStateOnMain();
                }
            }
        }, "ARMux-EyeProbe");
        probe.setDaemon(true);
        probe.start();
    }

    public static byte[] buildStartRequestPacket(int txId) {
        return new byte[]{
                0x27, (byte) 0x81,
                0x00, 0x00, 0x00, 0x06,
                (byte) ((txId >>> 24) & 0xFF),
                (byte) ((txId >>> 16) & 0xFF),
                (byte) ((txId >>> 8) & 0xFF),
                (byte) (txId & 0xFF),
                0x1A, 0x00
        };
    }

    public static byte[] buildStopRequestPacket(int txId) {
        return new byte[]{
                0x27, (byte) 0x82,
                0x00, 0x00, 0x00, 0x06,
                (byte) ((txId >>> 24) & 0xFF),
                (byte) ((txId >>> 16) & 0xFF),
                (byte) ((txId >>> 8) & 0xFF),
                (byte) (txId & 0xFF),
                0x1A, 0x00
        };
    }

    private static void readExact(InputStream is, byte[] dst, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = is.read(dst, off, len - off);
            if (n < 0) throw new IOException("EOF");
            off += n;
        }
    }

    public static EyeMessage readOneEyePacket(InputStream is) throws IOException {
        byte[] hdr = new byte[EYE_HEADER_BYTES];
        readExact(is, hdr, EYE_HEADER_BYTES);
        int type = ((hdr[0] & 0xFF) << 8) | (hdr[1] & 0xFF);
        long bodyLenLong = ((long) (hdr[2] & 0xFF) << 24)
                | ((long) (hdr[3] & 0xFF) << 16)
                | ((long) (hdr[4] & 0xFF) << 8)
                | ((long) (hdr[5] & 0xFF));
        if (bodyLenLong < 0L || bodyLenLong > MAX_EYE_BODY_BYTES) {
            throw new IOException("Invalid Eye frame length: " + bodyLenLong);
        }
        int bodyLen = (int) bodyLenLong;
        byte[] body = new byte[bodyLen];
        if (bodyLen > 0) {
            readExact(is, body, bodyLen);
        }
        return new EyeMessage(type, body);
    }

    /**
     * Strips the 97-byte metadata prefix from a `0x2785` video message body, returning raw HEVC Annex-B bytes.
     */
    public static byte[] extractHevcAnnexBFromVideoBody(byte[] body) throws IOException {
        if (body == null || body.length <= EYE_VIDEO_METADATA_BYTES) {
            throw new IOException("Eye 0x2785 payload shorter than 97-byte metadata: "
                    + (body == null ? -1 : body.length));
        }
        int hevcLen = body.length - EYE_VIDEO_METADATA_BYTES;
        byte[] out = new byte[hevcLen];
        System.arraycopy(body, EYE_VIDEO_METADATA_BYTES, out, 0, hevcLen);
        return out;
    }

    /**
     * Sends `0x2782` Stop and drains interleaved `0x278A` control telemetry frames until `0x2782` ack arrives
     * or timeout elapses. Does NOT require transaction ID echo (per XREAL 1 Pro+ hardware verification).
     */
    public static boolean sendStopAndAwaitAck(Socket ctrlSock, int txId, int waitTimeoutMs) {
        if (ctrlSock == null) return false;
        try {
            ctrlSock.setSoTimeout(Math.max(120, waitTimeoutMs));
            OutputStream os = ctrlSock.getOutputStream();
            InputStream is = ctrlSock.getInputStream();
            os.write(buildStopRequestPacket(txId));
            os.flush();

            long deadline = System.currentTimeMillis() + Math.max(120, waitTimeoutMs);
            while (System.currentTimeMillis() < deadline) {
                EyeMessage msg = readOneEyePacket(is);
                if (msg.type == MSG_CTRL_TELEMETRY) {
                    continue; // Ignore interleaved 0x278A telemetry
                }
                if (msg.type == MSG_STOP_REQ) {
                    // Accept empty ack, 4-byte txId + 0x00 status, or non-error status payload
                    if (msg.body.length == 0) return true;
                    byte lastByte = msg.body[msg.body.length - 1];
                    return lastByte == 0;
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    /**
     * Composites a 1280x720 real-world Eye frame with the live Mac desktop window (60% width upper-center
     * floating spatial window by default, excluding phone buttons and recording timer).
     */
    public static Bitmap compositeMixedRealityFrame(
            Bitmap eyeBackground,
            Bitmap macDesktop,
            float windowWidthRatio,
            int windowAlpha
    ) {
        Bitmap out = Bitmap.createBitmap(MR_WIDTH, MR_HEIGHT, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(out);
        Paint bmpPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);

        if (eyeBackground != null && !eyeBackground.isRecycled()) {
            canvas.drawBitmap(eyeBackground, null, new RectF(0f, 0f, MR_WIDTH, MR_HEIGHT), bmpPaint);
        } else {
            canvas.drawColor(0xFF0A1018);
        }

        if (macDesktop != null && !macDesktop.isRecycled() && macDesktop.getWidth() > 0 && macDesktop.getHeight() > 0) {
            float ratio = Math.max(0.40f, Math.min(0.88f, windowWidthRatio));
            float winW = MR_WIDTH * ratio;
            float aspect = (float) macDesktop.getHeight() / Math.max(1f, (float) macDesktop.getWidth());
            float winH = Math.min(MR_HEIGHT * 0.74f, winW * aspect);
            winW = winH / Math.max(0.1f, aspect);

            float left = (MR_WIDTH - winW) * 0.5f;
            float top = MR_HEIGHT * 0.45f - winH * 0.5f;
            RectF winRect = new RectF(left, top, left + winW, top + winH);

            Paint framePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
            framePaint.setStyle(Paint.Style.FILL);
            framePaint.setColor(0x66060B14);
            RectF shadowRect = new RectF(left - 4f, top - 3f, left + winW + 4f, top + winH + 6f);
            canvas.drawRoundRect(shadowRect, 18f, 18f, framePaint);

            Paint desktopPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);
            desktopPaint.setAlpha(Math.max(80, Math.min(255, windowAlpha)));
            canvas.drawBitmap(macDesktop, null, winRect, desktopPaint);

            Paint borderPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
            borderPaint.setStyle(Paint.Style.STROKE);
            borderPaint.setStrokeWidth(1.8f);
            borderPaint.setColor(0x669CEFE0);
            canvas.drawRoundRect(winRect, 14f, 14f, borderPaint);
        }
        return out;
    }

    /**
     * Scans HEVC Annex-B byte stream for NAL unit types (`(nalHeaderByte0 >> 1) & 0x3F`).
     * Extracts VPS (32), SPS (33), PPS (34) parameter sets and detects IRAP keyframes (16..21).
     */
    public static final class HevcAnnexBInspector {
        private ByteArrayOutputStream csdAccum = new ByteArrayOutputStream();
        private boolean hasVps = false;
        private boolean hasSps = false;
        private boolean hasPps = false;

        public boolean inspectAndCollectCsd(byte[] annexB, boolean[] outIsKeyframe) {
            if (annexB == null || annexB.length < 5) return false;
            boolean sawIrap = false;
            int n = annexB.length;
            int i = 0;
            while (i + 3 < n) {
                int scLen = 0;
                if (annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 1) {
                    scLen = 3;
                } else if (i + 4 < n && annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 0 && annexB[i + 3] == 1) {
                    scLen = 4;
                }
                if (scLen == 0) {
                    i++;
                    continue;
                }
                int nalStart = i;
                int hdrPos = i + scLen;
                if (hdrPos >= n) break;
                int nalType = (annexB[hdrPos] >> 1) & 0x3F;

                int next = hdrPos + 1;
                while (next + 3 < n) {
                    if (annexB[next] == 0 && annexB[next + 1] == 0
                            && (annexB[next + 2] == 1 || (next + 3 < n && annexB[next + 2] == 0 && annexB[next + 3] == 1))) {
                        break;
                    }
                    next++;
                }
                int nalEnd = (next + 3 < n) ? next : n;

                if (nalType == 32 || nalType == 33 || nalType == 34) {
                    csdAccum.write(annexB, nalStart, nalEnd - nalStart);
                    if (nalType == 32) hasVps = true;
                    if (nalType == 33) hasSps = true;
                    if (nalType == 34) hasPps = true;
                } else if (nalType >= 16 && nalType <= 21) {
                    sawIrap = true;
                }
                i = nalEnd;
            }
            if (outIsKeyframe != null && outIsKeyframe.length > 0) {
                outIsKeyframe[0] = sawIrap;
            }
            return hasVps && hasSps && hasPps;
        }

        public byte[] getCsdBytes() {
            return csdAccum.toByteArray();
        }
    }

    public void capturePhotoToGallery(final Context context) {
        if (context == null) return;
        if (recordingActive.get()) {
            notifyToastOnMain("正在虚实录屏中，请先停止录制再单独拍照");
            return;
        }
        if (!captureInFlight.compareAndSet(false, true)) {
            return;
        }
        stopRecordingRequested.set(false);
        final Context appCtx = context.getApplicationContext();
        notifyToastOnMain("正在拍摄第一视角照片...");

        Thread worker = new Thread(new Runnable() {
            @Override
            public void run() {
                Socket videoSock = null;
                Socket ctrlSock = null;
                MediaCodec decoder = null;
                try {
                    if (!captureAllowed(appCtx)) return;
                    EyeWiredRoute route = resolveLiveRoute();
                    if (route == null) {
                        eyeAvailable = false;
                        notifyStateOnMain();
                        notifyToastOnMain("未检测到可用的 Eye 相机");
                        return;
                    }

                    // 1. Connect video :52995 first, then control :52999, send 0x2781 Start
                    videoSock = connectBoundSocket(route, route.videoPort, 1200);
                    videoSock.setSoTimeout(2500);
                    ctrlSock = connectBoundSocket(route, route.controlPort, 1200);
                    if (!captureAllowed(appCtx)) return;
                    ctrlSock.getOutputStream().write(buildStartRequestPacket(0x80000001));
                    ctrlSock.getOutputStream().flush();

                    InputStream vis = videoSock.getInputStream();
                    HevcAnnexBInspector inspector = new HevcAnnexBInspector();
                    boolean decoderConfigured = false;
                    Bitmap latestDecoded = null;
                    int decodedCount = 0;
                    long deadline = System.currentTimeMillis() + 2800L;

                    while (!stopRecordingRequested.get() && System.currentTimeMillis() < deadline && decodedCount < 6) {
                        EyeMessage msg = readOneEyePacket(vis);
                        if (msg.type != MSG_VIDEO_FRAME) continue;
                        byte[] hevc = extractHevcAnnexBFromVideoBody(msg.body);
                        boolean[] isKf = new boolean[]{false};
                        boolean hasCsd = inspector.inspectAndCollectCsd(hevc, isKf);

                        if (!decoderConfigured) {
                            if (!hasCsd || !isKf[0]) continue;
                            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
                            MediaFormat fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, MR_WIDTH, MR_HEIGHT);
                            fmt.setByteBuffer("csd-0", ByteBuffer.wrap(inspector.getCsdBytes()));
                            fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                            decoder.configure(fmt, null, null, 0);
                            decoder.start();
                            decoderConfigured = true;
                        }

                        Bitmap frame = feedAndDrainHevcDecoder(decoder, hevc, decodedCount * 33_333L);
                        if (frame != null) {
                            latestDecoded = frame;
                            decodedCount++;
                        }
                    }

                    sendStopAndAwaitAck(ctrlSock, 0x80000002, 350);
                    ctrlSock.close();
                    ctrlSock = null;
                    if (!captureAllowed(appCtx)) return;

                    if (latestDecoded == null) {
                        notifyToastOnMain("Eye 取景超时，请重试");
                        return;
                    }
                    boolean saved = saveJpegToMediaStore(appCtx, latestDecoded);
                    notifyToastOnMain(saved ? "照片已保存到相册" : "保存照片到相册失败");
                } catch (Throwable t) {
                    notifyToastOnMain("Eye 拍照失败，请检查头显连接");
                } finally {
                    if (decoder != null) {
                        try { decoder.stop(); } catch (Throwable ignored) {}
                        try { decoder.release(); } catch (Throwable ignored) {}
                    }
                    if (ctrlSock != null) {
                        sendStopAndAwaitAck(ctrlSock, 0x80000103, 350);
                        try { ctrlSock.close(); } catch (Throwable ignored) {}
                    }
                    if (videoSock != null) { try { videoSock.close(); } catch (Throwable ignored) {} }
                    captureInFlight.set(false);
                }
            }
        }, "ARMux-EyePhoto");
        worker.setDaemon(true);
        worker.start();
    }

    public void toggleMixedRealityRecording(final Context context) {
        if (recordingActive.get()) {
            stopRecordingRequested.set(true);
            return;
        }
        if (context == null) return;
        if (!captureInFlight.compareAndSet(false, true)) {
            notifyToastOnMain("Eye 相机正在拍照，请稍候");
            return;
        }

        final Context appCtx = context.getApplicationContext();
        stopRecordingRequested.set(false);
        recordingStartedAtMs = System.currentTimeMillis();
        recordingActive.set(true);
        notifyStateOnMain();
        mainHandler.removeCallbacks(timerTickRunnable);
        mainHandler.postDelayed(timerTickRunnable, 1000L);

        Thread recWorker = new Thread(new Runnable() {
            @Override
            public void run() {
                Socket videoSock = null;
                Socket ctrlSock = null;
                MediaCodec decoder = null;
                MediaCodec encoder = null;
                MediaMuxer muxer = null;
                boolean muxerStarted = false;
                int videoTrackIndex = -1;
                File tempMp4 = new File(appCtx.getCacheDir(), "armux_mr_" + System.currentTimeMillis() + ".mp4");
                int encodedFrames = 0;

                try {
                    if (!captureAllowed(appCtx)) return;
                    EyeWiredRoute route = resolveLiveRoute();
                    if (route == null) {
                        eyeAvailable = false;
                        notifyToastOnMain("未检测到可用的 Eye 相机");
                        return;
                    }

                    videoSock = connectBoundSocket(route, route.videoPort, 1200);
                    videoSock.setSoTimeout(2500);
                    ctrlSock = connectBoundSocket(route, route.controlPort, 1200);
                    if (!captureAllowed(appCtx)) return;
                    ctrlSock.getOutputStream().write(buildStartRequestPacket(0x80000101));
                    ctrlSock.getOutputStream().flush();

                    encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
                    MediaFormat encFmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, MR_WIDTH, MR_HEIGHT);
                    encFmt.setInteger(MediaFormat.KEY_BIT_RATE, MR_BITRATE);
                    encFmt.setInteger(MediaFormat.KEY_FRAME_RATE, MR_FPS);
                    encFmt.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
                    encFmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                    encoder.configure(encFmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                    encoder.start();

                    muxer = new MediaMuxer(tempMp4.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
                    MediaCodec.BufferInfo encInfo = new MediaCodec.BufferInfo();

                    InputStream vis = videoSock.getInputStream();
                    HevcAnnexBInspector inspector = new HevcAnnexBInspector();
                    boolean decoderConfigured = false;
                    long lastEncodeWallMs = 0L;
                    long startPtsUs = -1L;
                    long lastPtsUs = -1L;

                    long firstFrameDeadline = System.nanoTime() + 4_000_000_000L;
                    while (!stopRecordingRequested.get()) {
                        if (encodedFrames == 0 && System.nanoTime() > firstFrameDeadline) throw new IOException("Eye timeout");
                        EyeMessage msg = readOneEyePacket(vis);
                        if (msg.type != MSG_VIDEO_FRAME) continue;
                        byte[] hevc = extractHevcAnnexBFromVideoBody(msg.body);
                        boolean[] isKf = new boolean[]{false};
                        boolean hasCsd = inspector.inspectAndCollectCsd(hevc, isKf);

                        if (!decoderConfigured) {
                            if (!hasCsd || !isKf[0]) continue;
                            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
                            MediaFormat decFmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, MR_WIDTH, MR_HEIGHT);
                            decFmt.setByteBuffer("csd-0", ByteBuffer.wrap(inspector.getCsdBytes()));
                            decFmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                            decoder.configure(decFmt, null, null, 0);
                            decoder.start();
                            decoderConfigured = true;
                        }

                        long nowMs = System.nanoTime() / 1_000_000L;
                        Bitmap eyeBmp = feedAndDrainHevcDecoder(decoder, hevc, nowMs * 1000L);
                        if (eyeBmp == null) continue;

                        // Thermal & headset smoothness budget: cap MR encoding at 30fps (~32ms interval)
                        if (nowMs - lastEncodeWallMs < 31L) {
                            continue;
                        }
                        lastEncodeWallMs = nowMs;

                        DesktopFrameProvider provider;
                        synchronized (stateLock) {
                            provider = desktopProvider;
                        }
                        Bitmap macBmp = provider != null ? provider.copyCurrentDesktopBitmap() : null;
                        if (stopRecordingRequested.get() || !VoiceDuplexService.canUseEye()
                                || macBmp == null || macBmp.isRecycled()) {
                            if (encodedFrames == 0) notifyToastOnMain("电脑画面不可用，录制已停止");
                            break;
                        }
                        Bitmap composited = compositeMixedRealityFrame(
                                eyeBmp,
                                macBmp,
                                DEFAULT_DESKTOP_WINDOW_WIDTH_RATIO,
                                DEFAULT_DESKTOP_WINDOW_ALPHA);

                        if (startPtsUs < 0L) startPtsUs = nowMs * 1000L;
                        long ptsUs = Math.max(encodedFrames * 33_333L, (nowMs * 1000L) - startPtsUs);

                        int inIdx = encoder.dequeueInputBuffer(12_000L);
                        if (inIdx >= 0) {
                            byte[] nv12 = bitmapToNv12(composited, MR_WIDTH, MR_HEIGHT);
                            Image raw = encoder.getInputImage(inIdx);
                            if (raw != null) {
                                transfer420(raw, nv12, MR_WIDTH, MR_HEIGHT, true);
                            } else {
                                ByteBuffer inBuf = encoder.getInputBuffer(inIdx);
                                if (inBuf == null || inBuf.capacity() < nv12.length) throw new IOException("Short encoder input");
                                inBuf.clear();
                                inBuf.put(nv12);
                            }
                            encoder.queueInputBuffer(inIdx, 0, nv12.length, ptsUs, 0);
                            lastPtsUs = ptsUs;
                            encodedFrames++;
                        }

                        int[] trackHolder = new int[]{videoTrackIndex};
                        boolean[] startedHolder = new boolean[]{muxerStarted};
                        drainAvcEncoder(encoder, muxer, encInfo, trackHolder, startedHolder, false);
                        videoTrackIndex = trackHolder[0];
                        muxerStarted = startedHolder[0];
                    }

                    // Signal EOS and drain final encoded MP4 samples
                    int eosIdx = encoder.dequeueInputBuffer(15_000L);
                    if (eosIdx >= 0) {
                        encoder.queueInputBuffer(eosIdx, 0, 0, lastPtsUs + 33_333L, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                    }
                    int[] trackHolder = new int[]{videoTrackIndex};
                    boolean[] startedHolder = new boolean[]{muxerStarted};
                    drainAvcEncoder(encoder, muxer, encInfo, trackHolder, startedHolder, true);
                    muxerStarted = startedHolder[0];

                    sendStopAndAwaitAck(ctrlSock, 0x80000102, 350);
                    ctrlSock.close();
                    ctrlSock = null;
                } catch (Throwable t) {
                    if (encodedFrames == 0) {
                        notifyToastOnMain("虚实录屏启动失败，请检查 Eye 连接");
                    }
                } finally {
                    mainHandler.removeCallbacks(timerTickRunnable);
                    recordingActive.set(false);
                    stopRecordingRequested.set(false);
                    if (decoder != null) {
                        try { decoder.stop(); } catch (Throwable ignored) {}
                        try { decoder.release(); } catch (Throwable ignored) {}
                    }
                    if (encoder != null) {
                        try { encoder.stop(); } catch (Throwable ignored) {}
                        try { encoder.release(); } catch (Throwable ignored) {}
                    }
                    if (muxer != null) {
                        if (muxerStarted) {
                            try { muxer.stop(); } catch (Throwable failure) {
                                muxerStarted = false;
                                notifyToastOnMain("视频封装失败，未写入相册");
                            }
                        }
                        try { muxer.release(); } catch (Throwable ignored) {}
                    }
                    if (ctrlSock != null) {
                        sendStopAndAwaitAck(ctrlSock, 0x80000103, 350);
                        try { ctrlSock.close(); } catch (Throwable ignored) {}
                    }
                    if (videoSock != null) { try { videoSock.close(); } catch (Throwable ignored) {} }

                    if (muxerStarted && encodedFrames >= 2 && tempMp4.exists() && tempMp4.length() > 1024L) {
                        boolean saved = saveMp4ToMediaStore(appCtx, tempMp4);
                        notifyToastOnMain(saved ? "虚实录屏已保存到相册" : "视频写入系统相册失败");
                    }
                    // Clean up temporary MP4 cache file
                    if (tempMp4.exists()) {
                        //noinspection ResultOfMethodCallIgnored
                        tempMp4.delete();
                    }
                    captureInFlight.set(false);
                    notifyStateOnMain();
                }
            }
        }, "ARMux-EyeMrRecorder");
        recWorker.setDaemon(true);
        recWorker.start();
    }

    public void stopRecordingIfActive() {
        if (captureInFlight.get()) stopRecordingRequested.set(true);
    }

    private EyeWiredRoute resolveLiveRoute() {
        if (testOverrideRoute != null) return testOverrideRoute;
        EyeWiredRoute cached = activeRoute;
        if (cached != null) return cached;
        List<EyeWiredRoute> list = discoverCandidateWiredRoutes();
        if (!list.isEmpty()) {
            activeRoute = list.get(0);
            eyeAvailable = true;
            return activeRoute;
        }
        return null;
    }

    // One reader owns 52999, including telemetry before the stop acknowledgement.
    private boolean captureAllowed(Context ctx) {
        return !stopRecordingRequested.get() && (testOverrideRoute != null ||
                (VoiceDuplexService.canUseEye() && hasConnectedXrealUsbDevice(ctx)));
    }

    private static Bitmap feedAndDrainHevcDecoder(MediaCodec decoder, byte[] annexB, long ptsUs) {
        int inIdx = decoder.dequeueInputBuffer(15_000L);
        if (inIdx >= 0) {
            ByteBuffer ib = decoder.getInputBuffer(inIdx);
            if (ib != null) {
                ib.clear();
                if (ib.remaining() < annexB.length) throw new IllegalStateException("HEVC input too small");
                int len = annexB.length;
                ib.put(annexB, 0, len);
                decoder.queueInputBuffer(inIdx, 0, len, ptsUs, 0);
            }
        }
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        Bitmap latest = null;
        while (true) {
            int outIdx = decoder.dequeueOutputBuffer(info, 8_000L);
            if (outIdx < 0) break;
            try {
                Image raw = decoder.getOutputImage(outIdx);
                MediaFormat outFmt = decoder.getOutputFormat();
                int w = outFmt.containsKey(MediaFormat.KEY_WIDTH) ? outFmt.getInteger(MediaFormat.KEY_WIDTH) : MR_WIDTH;
                int h = outFmt.containsKey(MediaFormat.KEY_HEIGHT) ? outFmt.getInteger(MediaFormat.KEY_HEIGHT) : MR_HEIGHT;
                int stride = outFmt.containsKey(MediaFormat.KEY_STRIDE) ? outFmt.getInteger(MediaFormat.KEY_STRIDE) : w;
                int sliceH = outFmt.containsKey(MediaFormat.KEY_SLICE_HEIGHT) ? outFmt.getInteger(MediaFormat.KEY_SLICE_HEIGHT) : h;
                if (w <= 0 || h <= 0 || w > 4096 || h > 2160 || (w & 1) != 0 || (h & 1) != 0) {
                    throw new IllegalStateException("Unsupported Eye format");
                }
                if (raw != null) {
                    byte[] nv12 = new byte[w * h * 3 / 2];
                    transfer420(raw, nv12, w, h, false);
                    latest = nv12BufferToBitmap(ByteBuffer.wrap(nv12), w, h, w, h);
                } else {
                    ByteBuffer ob = decoder.getOutputBuffer(outIdx);
                    if (ob != null && info.size >= w * h) {
                        latest = nv12BufferToBitmap(ob, w, h, Math.max(w, stride), Math.max(h, sliceH));
                    }
                }
            } finally {
                decoder.releaseOutputBuffer(outIdx, false);
            }
        }
        return latest;
    }

    private static void drainAvcEncoder(
            MediaCodec encoder,
            MediaMuxer muxer,
            MediaCodec.BufferInfo info,
            int[] trackIdxHolder,
            boolean[] startedHolder,
            boolean waitForEos
    ) {
        int loops = 0;
        while (loops++ < 60) {
            int outIdx = encoder.dequeueOutputBuffer(info, waitForEos ? 10_000L : 0L);
            if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                if (!waitForEos) break;
            } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                if (!startedHolder[0]) {
                    trackIdxHolder[0] = muxer.addTrack(encoder.getOutputFormat());
                    muxer.start();
                    startedHolder[0] = true;
                }
            } else if (outIdx >= 0) {
                ByteBuffer encoded = encoder.getOutputBuffer(outIdx);
                if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                    info.size = 0;
                }
                if (info.size > 0 && startedHolder[0] && encoded != null) {
                    encoded.position(info.offset);
                    encoded.limit(info.offset + info.size);
                    muxer.writeSampleData(trackIdxHolder[0], encoded, info);
                }
                encoder.releaseOutputBuffer(outIdx, false);
                if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                    break;
                }
            } else {
                break;
            }
        }
    }

    // COLOR_FormatYUV420Flexible can be planar or interleaved with row padding.
    // Convert through the actual platform planes. The codec owns the Image until
    // queueInputBuffer/releaseOutputBuffer. Never assume separate U/V strides match.
    private static void transfer420(Image image, byte[] nv12, int w, int h, boolean intoImage) {
        Image.Plane[] planes = image.getPlanes();
        if (planes.length < 3) throw new IllegalStateException("No YUV planes");
        for (int p = 0; p < 3; ++p) {
            Image.Plane plane = planes[p];
            ByteBuffer buf = plane.getBuffer();
            int samples = p == 0 ? w : w / 2, rows = p == 0 ? h : h / 2;
            int packedStride = p == 0 ? 1 : 2;
            int offset = p == 0 ? 0 : w * h + p - 1;
            int base = buf.position(), step = plane.getPixelStride(), row = plane.getRowStride();
            for (int y = 0; y < rows; ++y) {
                int start = base + y * row, packed = offset + y * w;
                if (step == 1 && packedStride == 1) {
                    buf.position(start);
                    if (intoImage) buf.put(nv12, packed, samples);
                    else buf.get(nv12, packed, samples);
                } else {
                    for (int x = 0; x < samples; ++x) {
                        int index = packed + x * packedStride;
                        if (intoImage) buf.put(start + x * step, nv12[index]);
                        else nv12[index] = buf.get(start + x * step);
                    }
                }
            }
        }
    }

    private static Bitmap nv12BufferToBitmap(ByteBuffer buf, int w, int h, int stride, int sliceH) {
        int[] argb = new int[w * h];
        int basePos = buf.position();
        int limit = buf.limit();
        int uvBase = basePos + stride * sliceH;
        for (int y = 0; y < h; y++) {
            int yRow = basePos + y * stride;
            int uvRow = uvBase + (y >> 1) * stride;
            int outRow = y * w;
            for (int x = 0; x < w; x++) {
                int yIdx = yRow + x;
                int uvIdx = uvRow + (x & ~1);
                int yy = (yIdx < limit ? (buf.get(yIdx) & 0xFF) : 16) - 16;
                if (yy < 0) yy = 0;
                int u = (uvIdx < limit ? (buf.get(uvIdx) & 0xFF) : 128) - 128;
                int v = (uvIdx + 1 < limit ? (buf.get(uvIdx + 1) & 0xFF) : 128) - 128;
                int y1192 = 1192 * yy;
                int r = (y1192 + 1634 * v) >> 10;
                int g = (y1192 - 833 * v - 400 * u) >> 10;
                int b = (y1192 + 2066 * u) >> 10;
                if (r < 0) r = 0; else if (r > 255) r = 255;
                if (g < 0) g = 0; else if (g > 255) g = 255;
                if (b < 0) b = 0; else if (b > 255) b = 255;
                argb[outRow + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        bmp.setPixels(argb, 0, w, 0, 0, w, h);
        return bmp;
    }

    public static byte[] bitmapToNv12(Bitmap bmp, int w, int h) {
        int[] argb = new int[w * h];
        bmp.getPixels(argb, 0, w, 0, 0, w, h);
        byte[] yuv = new byte[w * h * 3 / 2];
        int yIndex = 0;
        int uvIndex = w * h;
        for (int j = 0; j < h; j++) {
            for (int i = 0; i < w; i++) {
                int c = argb[j * w + i];
                int r = (c >> 16) & 0xFF;
                int g = (c >> 8) & 0xFF;
                int b = c & 0xFF;
                int y = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
                yuv[yIndex++] = (byte) Math.max(0, Math.min(255, y));
                if ((j & 1) == 0 && (i & 1) == 0 && uvIndex + 1 < yuv.length) {
                    int u = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
                    int v = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
                    yuv[uvIndex++] = (byte) Math.max(0, Math.min(255, u));
                    yuv[uvIndex++] = (byte) Math.max(0, Math.min(255, v));
                }
            }
        }
        return yuv;
    }

    private static boolean saveJpegToMediaStore(Context context, Bitmap bitmap) {
        String ts = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
        String displayName = "ARMux_Eye_" + ts + ".jpg";
        ContentResolver resolver = context.getContentResolver();
        if (resolver != null) {
            ContentValues cv = new ContentValues();
            cv.put(MediaStore.MediaColumns.DISPLAY_NAME, displayName);
            cv.put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg");
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DCIM + "/ARMux");
                cv.put(MediaStore.MediaColumns.IS_PENDING, 1);
            }
            Uri uri = null;
            try {
                uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv);
                if (uri != null) {
                    OutputStream os = resolver.openOutputStream(uri);
                    if (os == null) throw new IOException("No photo stream");
                    try (OutputStream photo = os) {
                        if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 94, photo)) throw new IOException("No JPEG");
                        photo.flush();
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        ContentValues done = new ContentValues();
                        done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                        if (resolver.update(uri, done, null, null) <= 0) throw new IOException("Gallery publish failed");
                    }
                    return true;
                }
            } catch (Throwable t) {
                if (uri != null) {
                    try { resolver.delete(uri, null, null); } catch (Throwable ignored) {}
                }
            }
        }
        return false;
    }

    private static boolean saveMp4ToMediaStore(Context context, File srcMp4) {
        String ts = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
        String displayName = "ARMux_MR_" + ts + ".mp4";
        ContentResolver resolver = context.getContentResolver();
        if (resolver == null) return false;
        ContentValues cv = new ContentValues();
        cv.put(MediaStore.MediaColumns.DISPLAY_NAME, displayName);
        cv.put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4");
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/ARMux");
            cv.put(MediaStore.MediaColumns.IS_PENDING, 1);
        }
        Uri uri = null;
        try {
            uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, cv);
            if (uri != null) {
                OutputStream os = resolver.openOutputStream(uri);
                if (os == null) throw new IOException("No movie stream");
                try (OutputStream movie = os; FileInputStream fis = new FileInputStream(srcMp4)) {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = fis.read(buf)) > 0) movie.write(buf, 0, n);
                    movie.flush();
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    ContentValues done = new ContentValues();
                    done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                    if (resolver.update(uri, done, null, null) <= 0) throw new IOException("Gallery publish failed");
                }
                return true;
            }
        } catch (Throwable t) {
            if (uri != null) {
                try { resolver.delete(uri, null, null); } catch (Throwable ignored) {}
            }
        }
        return false;
    }

    private void notifyStateOnMain() {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                Listener l;
                synchronized (stateLock) {
                    l = uiListener;
                }
                if (l != null) {
                    l.onEyeStateChanged(eyeAvailable, recordingActive.get(), getRecordingElapsedSeconds());
                }
            }
        });
    }

    private void notifyToastOnMain(final String message) {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                Listener l;
                synchronized (stateLock) {
                    l = uiListener;
                }
                if (l != null && message != null && !message.isEmpty()) {
                    l.onEyeToast(message);
                }
            }
        });
    }
}
