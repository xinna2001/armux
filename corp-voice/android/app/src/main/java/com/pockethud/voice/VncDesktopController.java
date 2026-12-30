package com.pockethud.voice;

import android.app.Activity;
import android.app.Presentation;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.Rect;
import android.graphics.RectF;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.View;
import android.view.WindowManager;
import android.widget.Toast;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Manages the built-in macOS ARD VNC desktop stream + Dual-Screen USB-C AR Glasses Presentation.
 * Uses monotonic session generations so exiting worker threads never tear down a newer session/presentation,
 * safely absorbs `:48021` PHDV `0x17` `IDLE_HEARTBEAT` control packets without error/disconnect,
 * and dispatches pointer/keyboard events on a lossless FIFO ExecutorService with in-place move coalescing
 * and bounded non-motion backpressure.
 */
public final class VncDesktopController {
    private static final VncDesktopController INSTANCE = new VncDesktopController();
    public static final int PHDV_CTRL_IDLE_HEARTBEAT = 0x17;
    public static final int PHDV_CTRL_CLIENT_SESSION = 0x19;
    public static final int PHDV_CTRL_AI_SESSION_STATE = 0x1B;
    public static final String INPUT_QUEUE_BUSY_WARNING = "输入队列繁忙，请稍候重试";

    private static final int MAX_INPUT_QUEUE = 256;
    private static final int MAX_QUEUED_MOVES = 32;
    private static final int MAX_LOSSLESS_NON_MOTION = 4096;
    private static final long QUEUE_BUSY_WARN_THROTTLE_MS = 1500L;

    public static VncDesktopController get() {
        return INSTANCE;
    }

    public interface UiListener {
        void onVncStateChanged();
        void onFrameRendered();
    }

    public interface QueueWarningListener {
        void onQueueBusyWarning(String message);
    }

    public interface InputSinkForTest {
        void onPointer(int buttonMask, int x, int y);
        void onText(String text);
        void onKey(boolean down, int keysym);
    }

    private enum InputKind {
        POINTER_MOVE,
        POINTER_CLICK,
        TEXT,
        KEYSYM,
        KEY_EVENT
    }

    private static final class QueuedVncInput {
        final long gen;
        final RfbArdCore targetCore;
        final InputKind kind;
        int x;
        int y;
        final int buttonMask;
        final String text;
        final int keysym;
        final boolean keyDown;

        QueuedVncInput(
                long gen,
                RfbArdCore targetCore,
                InputKind kind,
                int x,
                int y,
                int buttonMask,
                String text,
                int keysym,
                boolean keyDown
        ) {
            this.gen = gen;
            this.targetCore = targetCore;
            this.kind = kind;
            this.x = x;
            this.y = y;
            this.buttonMask = buttonMask;
            this.text = text;
            this.keysym = keysym;
            this.keyDown = keyDown;
        }
    }

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final AtomicLong sessionGen = new AtomicLong(0L);
    private final AtomicLong idleHeartbeatCount = new AtomicLong(0L);
    private volatile long lastIdleHeartbeatAtMs = 0L;
    private final Object bmpLock = new Object();

    private final Object inputQueueLock = new Object();
    private final ArrayDeque<QueuedVncInput> inputQueue = new ArrayDeque<>();
    private boolean inputDrainScheduled = false;
    private boolean inputDrainExecuting = false;
    private volatile InputSinkForTest testInputSink = null;
    private volatile QueueWarningListener queueWarningListener = null;
    private final AtomicLong lastQueueBusyWarnAtMs = new AtomicLong(0L);
    private final AtomicLong inputQueueBusyRejectCount = new AtomicLong(0L);
    private volatile String activeSessionToken = "";
    private volatile long clickHoldDelayMs = 22L;
    private volatile long keysymTapDelayMs = 18L;
    private final ExecutorService inputExecutor = Executors.newSingleThreadExecutor(new ThreadFactory() {
        @Override
        public Thread newThread(Runnable r) {
            Thread t = new Thread(r, "ARMux-VncInputFIFO");
            t.setDaemon(true);
            return t;
        }
    });

    private final Runnable drainInputRunnable = new Runnable() {
        @Override
        public void run() {
            while (true) {
                QueuedVncInput item;
                synchronized (inputQueueLock) {
                    item = inputQueue.pollFirst();
                    if (item == null) {
                        inputDrainScheduled = false;
                        inputDrainExecuting = false;
                        inputQueueLock.notifyAll();
                        return;
                    }
                    inputDrainExecuting = true;
                    inputQueueLock.notifyAll();
                }
                try {
                    if (item.gen != sessionGen.get() || !running.get()) {
                        continue;
                    }
                    RfbArdCore cur = core;
                    InputSinkForTest sink = testInputSink;
                    if (!connected || (sink == null && (cur == null || cur != item.targetCore))) {
                        continue;
                    }
                    switch (item.kind) {
                        case POINTER_MOVE:
                            if (sink != null) sink.onPointer(0, item.x, item.y);
                            else cur.sendPointer(0, item.x, item.y);
                            break;
                        case POINTER_CLICK:
                            if (sink != null) sink.onPointer(item.buttonMask, item.x, item.y);
                            else cur.sendPointer(item.buttonMask, item.x, item.y);
                            if (clickHoldDelayMs > 0L) {
                                try { Thread.sleep(clickHoldDelayMs); } catch (InterruptedException ignored) {}
                            }
                            if (item.gen == sessionGen.get() && (sink != null || core == cur)) {
                                if (sink != null) sink.onPointer(0, item.x, item.y);
                                else cur.sendPointer(0, item.x, item.y);
                            }
                            break;
                        case TEXT:
                            if (sink != null) sink.onText(item.text);
                            else cur.sendText(item.text);
                            break;
                        case KEYSYM:
                            if (sink != null) sink.onKey(true, item.keysym);
                            else cur.sendKey(true, item.keysym);
                            if (keysymTapDelayMs > 0L) {
                                try { Thread.sleep(keysymTapDelayMs); } catch (InterruptedException ignored) {}
                            }
                            if (item.gen == sessionGen.get() && (sink != null || core == cur)) {
                                if (sink != null) sink.onKey(false, item.keysym);
                                else cur.sendKey(false, item.keysym);
                            }
                            break;
                        case KEY_EVENT:
                            if (sink != null) sink.onKey(item.keyDown, item.keysym);
                            else cur.sendKey(item.keyDown, item.keysym);
                            break;
                    }
                } finally {
                    synchronized (inputQueueLock) {
                        if (inputQueue.isEmpty()) {
                            inputDrainExecuting = false;
                            inputQueueLock.notifyAll();
                        }
                    }
                }
            }
        }
    };

    private volatile RfbArdCore core;
    private Thread workerThread;
    private Bitmap frameBitmap;
    private int fbWidth = 1280;
    private int fbHeight = 800;
    private float cursorX = 640f;
    private float cursorY = 400f;
    private float hudNormX = 0.5f;
    private float hudNormY = 0.5f;
    private float inputAnchorNormX = 0.5f;
    private float inputAnchorNormY = 0.45f;
    private final HeadsetKeyboardOverlay headsetKeyboard = new HeadsetKeyboardOverlay();

    private volatile boolean hudDictationActive = false;
    private volatile String hudDictationBadge = "";
    private volatile String hudDictationText = "";
    private volatile String hudDictationHint = "";
    private volatile String hudToastText = "";
    private volatile long hudToastExpireAtMs = 0L;
    private volatile boolean hudMrRecording = false;
    private volatile int hudMrRecordingSeconds = 0;
    private volatile float viewportZoomScale = 1.0f;
    private volatile boolean pointerTouching = false;
    private Bitmap eyeWorkspaceScratch = null;

    private volatile boolean connected = false;
    private volatile boolean connecting = false;
    private volatile boolean reconnecting = false;
    private volatile boolean hasFirstFrame = false;
    private volatile boolean port5900Blocked = false;
    private volatile String preferredVoiceHost = "";
    private volatile String lastError = "";
    private volatile boolean presentationShowing = false;
    private volatile boolean glassesFillFullScreen = true;
    private volatile boolean glassesCornerMode = false;
    private volatile float focusAnimFrom = 1.0f;
    private volatile float focusAnimTo = 1.0f;
    private volatile long focusAnimStartNs = 0L;
    private static final long FOCUS_ANIM_DURATION_NS = 600_000_000L;
    private int failedPresentationDisplayId = -1;

    private DisplayManager displayManager;
    private HmdPresentation activePresentation;
    private HmdSurfaceView presentationView;
    private UiListener uiListener;
    private Activity boundActivity;

    private final DisplayManager.DisplayListener displayListener = new DisplayManager.DisplayListener() {
        @Override
        public void onDisplayAdded(int displayId) {
            if (displayId != Display.DEFAULT_DISPLAY) {
                failedPresentationDisplayId = -1;
                if (boundActivity != null && !boundActivity.isFinishing() && !boundActivity.isDestroyed()) {
                    bindPresentationWithActivity(boundActivity);
                    notifyState();
                }
            }
        }

        @Override
        public void onDisplayRemoved(int displayId) {
            if (activePresentation != null && activePresentation.getDisplay() != null
                    && activePresentation.getDisplay().getDisplayId() == displayId) {
                dismissPresentation();
                notifyState();
            }
        }

        @Override
        public void onDisplayChanged(int displayId) {
            if (displayId != Display.DEFAULT_DISPLAY) {
                if (displayId == failedPresentationDisplayId) {
                    failedPresentationDisplayId = -1;
                }
                if (!presentationShowing && boundActivity != null
                        && !boundActivity.isFinishing() && !boundActivity.isDestroyed()
                        && (connected || connecting || reconnecting)) {
                    bindPresentationWithActivity(boundActivity);
                    notifyState();
                }
            }
            if (presentationView != null) {
                presentationView.postInvalidate();
            }
        }
    };

    private VncDesktopController() {}

    public void attachUi(Activity activity, UiListener listener) {
        this.boundActivity = activity;
        this.uiListener = listener;
        if (displayManager == null && activity != null) {
            displayManager = (DisplayManager) activity.getApplicationContext().getSystemService(Context.DISPLAY_SERVICE);
            if (displayManager != null) {
                displayManager.registerDisplayListener(displayListener, mainHandler);
            }
        }
        bindPresentationWithActivity(activity);
    }

    /**
     * Called from Activity.onStop(): detaches foreground UI callback while keeping HmdPresentation lit
     * on AR glasses when the phone screen is locked for pocket mode!
     */
    public void onActivityStopped(Activity activity, UiListener listener) {
        if (this.uiListener == listener) {
            this.uiListener = null;
        }
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            if (this.boundActivity == activity) {
                dismissPresentation();
                this.boundActivity = null;
            }
        }
    }

    /**
     * Called from Activity.onDestroy(): tears down HmdPresentation and releases Activity reference.
     */
    public void detachUi(Activity activity, UiListener listener) {
        if (this.uiListener == listener) {
            this.uiListener = null;
        }
        if (this.boundActivity == null || this.boundActivity == activity) {
            dismissPresentation();
            this.boundActivity = null;
        }
    }

    public void detachUi(UiListener listener) {
        detachUi(this.boundActivity, listener);
    }

    public boolean isConnected() { return connected; }
    public boolean isConnecting() { return connecting; }
    public boolean isReconnecting() { return reconnecting; }
    public boolean hasFirstFrame() { return hasFirstFrame; }
    public boolean isPort5900Blocked() { return port5900Blocked; }
    public String getLastError() { return lastError; }
    public boolean isPresentationShowing() { return presentationShowing; }
    public boolean isGlassesFillFullScreen() { return glassesFillFullScreen; }
    public void toggleGlassesFillFullScreen() {
        glassesFillFullScreen = !glassesFillFullScreen;
        notifyFrame();
    }
    public boolean isGlassesCornerMode() { return glassesCornerMode; }

    public float evaluateGlassesFocusProgress() {
        long startNs = focusAnimStartNs;
        if (startNs <= 0L) {
            return focusAnimTo;
        }
        long elapsed = System.nanoTime() - startNs;
        if (elapsed >= FOCUS_ANIM_DURATION_NS) {
            return focusAnimTo;
        }
        if (elapsed <= 0L) {
            return focusAnimFrom;
        }
        float u = Math.min(1f, Math.max(0f, (float) elapsed / (float) FOCUS_ANIM_DURATION_NS));
        float inv = 1f - u;
        float eased = 1f - (inv * inv * inv);
        return focusAnimFrom + (focusAnimTo - focusAnimFrom) * eased;
    }

    public boolean isGlassesFocusAnimating() {
        long startNs = focusAnimStartNs;
        return startNs > 0L && (System.nanoTime() - startNs) < (FOCUS_ANIM_DURATION_NS + 25_000_000L);
    }

    public void setGlassesCornerMode(boolean corner, boolean animated) {
        if (glassesCornerMode == corner && !isGlassesFocusAnimating()) {
            return;
        }
        float target = corner ? 0.0f : 1.0f;
        float current = evaluateGlassesFocusProgress();
        if (animated && Math.abs(current - target) > 0.005f) {
            focusAnimFrom = current;
            focusAnimTo = target;
            focusAnimStartNs = System.nanoTime();
        } else {
            focusAnimFrom = target;
            focusAnimTo = target;
            focusAnimStartNs = 0L;
        }
        glassesCornerMode = corner;
        notifyState();
        notifyFrame();
    }

    public void toggleGlassesCornerFocusMode() {
        if (headsetKeyboard.isVisible() && !glassesCornerMode) {
            headsetKeyboard.setVisible(false);
        }
        boolean nextCorner = !glassesCornerMode;
        setGlassesCornerMode(nextCorner, true);
        showHudToast(nextCorner ? "已切换至右上角小窗" : "已切换至全视野聚焦");
    }

    public void notifyUiStateChanged() {
        notifyState();
    }
    public int getFbWidth() { return fbWidth; }
    public int getFbHeight() { return fbHeight; }
    public float getCursorX() { return cursorX; }
    public float getCursorY() { return cursorY; }
    public float getHudNormX() { return hudNormX; }
    public float getHudNormY() { return hudNormY; }
    public float getInputAnchorNormY() { return inputAnchorNormY; }
    public HeadsetKeyboardOverlay getHeadsetKeyboard() { return headsetKeyboard; }
    public boolean isHeadsetKeyboardVisible() { return headsetKeyboard.isVisible(); }

    public void setHeadsetKeyboardVisible(boolean visible) {
        boolean prev = headsetKeyboard.isVisible();
        headsetKeyboard.setVisible(visible);
        if (visible && !prev) {
            hudNormX = 0.50f;
            hudNormY = headsetKeyboard.isDockAtTop() ? 0.18f : 0.82f;
        }
        notifyState();
        notifyFrame();
    }

    public boolean toggleHeadsetKeyboard() {
        boolean next = !headsetKeyboard.isVisible();
        setHeadsetKeyboardVisible(next);
        return next;
    }

    public void updateHudDictationOverlay(boolean active, String badge, String text, String hint) {
        this.hudDictationActive = active;
        this.hudDictationBadge = badge != null ? badge : "";
        this.hudDictationText = text != null ? text : "";
        this.hudDictationHint = hint != null ? hint : "";
        notifyFrame();
    }

    public void showHudToast(String message) {
        if (message == null || message.trim().isEmpty()) return;
        this.hudToastText = message.trim();
        final long exp = System.currentTimeMillis() + 3400L;
        this.hudToastExpireAtMs = exp;
        notifyFrame();
        mainHandler.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (hudToastExpireAtMs == exp) {
                    hudToastText = "";
                    notifyFrame();
                }
            }
        }, 3500L);
    }

    public String getActiveHudToast() {
        if (hudToastText == null || hudToastText.isEmpty()) return "";
        return System.currentTimeMillis() <= hudToastExpireAtMs ? hudToastText : "";
    }

    public void updateHudMrRecordingState(boolean recording, int elapsedSeconds) {
        this.hudMrRecording = recording;
        this.hudMrRecordingSeconds = Math.max(0, elapsedSeconds);
        notifyFrame();
    }

    public void setViewportZoomScale(float zoom) {
        this.viewportZoomScale = Math.max(1.0f, Math.min(3.5f, zoom));
    }

    public float getViewportZoomScale() {
        return viewportZoomScale;
    }

    public void setPointerTouching(boolean touching) {
        this.pointerTouching = touching;
    }

    private static void drawMrPointer(Canvas canvas, float px, float py, float scale, boolean touching) {
        Paint fill = new Paint(Paint.ANTI_ALIAS_FLAG);
        fill.setStyle(Paint.Style.FILL);
        Paint stroke = new Paint(Paint.ANTI_ALIAS_FLAG);
        stroke.setStyle(Paint.Style.STROKE);
        stroke.setStrokeJoin(Paint.Join.ROUND);
        stroke.setStrokeCap(Paint.Cap.ROUND);
        stroke.setStrokeWidth(Math.max(1.6f, 2.0f * scale));

        if (touching) {
            float r = Math.max(6f, 10f * scale);
            fill.setColor(0xFF1AEBC0);
            stroke.setColor(Color.WHITE);
            canvas.drawCircle(px, py, r, fill);
            canvas.drawCircle(px, py, r, stroke);
        } else {
            Path arrow = new Path();
            arrow.moveTo(px, py);
            arrow.lineTo(px, py + 30f * scale);
            arrow.lineTo(px + 8f * scale, py + 22f * scale);
            arrow.lineTo(px + 14f * scale, py + 35f * scale);
            arrow.lineTo(px + 20f * scale, py + 32f * scale);
            arrow.lineTo(px + 14f * scale, py + 19f * scale);
            arrow.lineTo(px + 26f * scale, py + 19f * scale);
            arrow.close();
            fill.setColor(Color.WHITE);
            stroke.setColor(0xF2101418);
            canvas.drawPath(arrow, fill);
            canvas.drawPath(arrow, stroke);
        }
    }

    /**
     * Thread-safe snapshot of the clean Mac desktop Bitmap (preserving Full-HD detail up to 1920x1240).
     */
    public Bitmap copyCurrentDesktopBitmap() {
        synchronized (bmpLock) {
            if (!connected || !hasFirstFrame || frameBitmap == null || frameBitmap.isRecycled()) {
                return null;
            }
            int w = frameBitmap.getWidth();
            int h = frameBitmap.getHeight();
            if (w <= 0 || h <= 0) return null;
            try {
                float scale = Math.min(1f, Math.min(1920f / w, 1240f / h));
                int targetW = Math.max(1, Math.round(w * scale));
                int targetH = Math.max(1, Math.round(h * scale));
                Bitmap frame = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888);
                new Canvas(frame).drawBitmap(frameBitmap, null, new RectF(0, 0, targetW, targetH),
                        new Paint(Paint.FILTER_BITMAP_FLAG));
                return frame;
            } catch (Throwable t) {
                return null;
            }
        }
    }

    /**
     * Renders the headset workspace for Mixed-Reality video recording:
     * - Includes the zoomed desktop viewport, headset pointer, and optional 35/65 partitioned keyboard
     *   (keeping side margins beside the reduced 65% desktop 100% transparent to real-world scenery).
     * - Strictly excludes phone buttons, recording timer, transient toast, and dictation draft overlays.
     */
    public Bitmap renderEyeWorkspaceBitmap() {
        boolean kbdVis = headsetKeyboard.isVisible();
        boolean dockTop = headsetKeyboard.isDockAtTop();
        float zoom = viewportZoomScale;
        boolean touching = pointerTouching || kbdVis;

        synchronized (bmpLock) {
            if (!connected || !hasFirstFrame || frameBitmap == null || frameBitmap.isRecycled()) {
                return null;
            }
            int w = frameBitmap.getWidth();
            int h = frameBitmap.getHeight();
            if (w <= 0 || h <= 0) return null;

            float normCurX = Math.max(0f, Math.min(1f, cursorX / Math.max(1f, w)));
            float normCurY = Math.max(0f, Math.min(1f, cursorY / Math.max(1f, h)));

            Rect srcCrop;
            float relCurX = normCurX;
            float relCurY = normCurY;
            if (!kbdVis && zoom > 1.001f) {
                int cropW = Math.max(1, Math.round(w / zoom));
                int cropH = Math.max(1, Math.round(h / zoom));
                int cx = Math.max(0, Math.min(w - cropW, Math.round(w * normCurX - cropW * 0.5f)));
                int cy = Math.max(0, Math.min(h - cropH, Math.round(h * normCurY - cropH * 0.5f)));
                srcCrop = new Rect(cx, cy, cx + cropW, cy + cropH);
                relCurX = Math.max(0f, Math.min(1f, (w * normCurX - cx) / Math.max(1f, cropW)));
                relCurY = Math.max(0f, Math.min(1f, (h * normCurY - cy) / Math.max(1f, cropH)));
            } else {
                srcCrop = new Rect(0, 0, w, h);
            }

            try {
                Paint filterPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);
                if (!kbdVis) {
                    int cw = Math.max(1, srcCrop.right - srcCrop.left);
                    int ch = Math.max(1, srcCrop.bottom - srcCrop.top);
                    float scale = Math.min(1f, Math.min(1920f / cw, 1240f / ch));
                    int outW = Math.max(1, Math.round(cw * scale));
                    int outH = Math.max(1, Math.round(ch * scale));
                    if (eyeWorkspaceScratch == null
                            || eyeWorkspaceScratch.isRecycled()
                            || eyeWorkspaceScratch.getWidth() != outW
                            || eyeWorkspaceScratch.getHeight() != outH) {
                        eyeWorkspaceScratch = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888);
                    }
                    Canvas c = new Canvas(eyeWorkspaceScratch);
                    c.drawColor(Color.TRANSPARENT, android.graphics.PorterDuff.Mode.CLEAR);
                    c.drawBitmap(frameBitmap, srcCrop, new RectF(0f, 0f, outW, outH), filterPaint);
                    float ptrScale = Math.max(0.55f, outW / 1920f);
                    drawMrPointer(c, relCurX * outW, relCurY * outH, ptrScale, touching);
                    return eyeWorkspaceScratch;
                }

                int wsW = XrealEyeCameraController.MR_WIDTH;
                int wsH = XrealEyeCameraController.MR_HEIGHT;
                if (eyeWorkspaceScratch == null
                        || eyeWorkspaceScratch.isRecycled()
                        || eyeWorkspaceScratch.getWidth() != wsW
                        || eyeWorkspaceScratch.getHeight() != wsH) {
                    eyeWorkspaceScratch = Bitmap.createBitmap(wsW, wsH, Bitmap.Config.ARGB_8888);
                }
                Canvas c = new Canvas(eyeWorkspaceScratch);
                // Keep side margins beside the reduced 65% desktop transparent to real-world Eye scenery!
                c.drawColor(Color.TRANSPARENT, android.graphics.PorterDuff.Mode.CLEAR);

                RectF deskBand = HeadsetKeyboardOverlay.computeDesktopViewportRect(wsW, wsH, true, dockTop);
                float[] winNorm = HeadsetKeyboardOverlay.computeDesktopVerticalWindowNorm(true, inputAnchorNormY);
                int sy0 = Math.max(0, Math.min(h - 1, Math.round(winNorm[0] * h)));
                int sy1 = Math.max(sy0 + 1, Math.min(h, Math.round(winNorm[1] * h)));
                int sliceH = Math.max(1, sy1 - sy0);
                float fit = Math.min(deskBand.width() / Math.max(1f, w), deskBand.height() / sliceH);
                float dw = w * fit;
                float dh = sliceH * fit;
                float dLeft = deskBand.left + (deskBand.width() - dw) * 0.5f;
                float dTop = deskBand.top + (deskBand.height() - dh) * 0.5f;
                c.drawBitmap(frameBitmap, new Rect(0, sy0, w, sy1), new RectF(dLeft, dTop, dLeft + dw, dTop + dh), filterPaint);

                headsetKeyboard.drawForMrWorkspace(c, wsW, wsH, hudNormX, hudNormY);
                drawMrPointer(c, hudNormX * wsW, hudNormY * wsH, 1.0f, true);
                return eyeWorkspaceScratch;
            } catch (Throwable t) {
                return null;
            }
        }
    }

    /**
     * Safely records/ignores `:48021` PHDV `0x17` `IDLE_HEARTBEAT` control packets from Mac
     * so idle desktop keepalive packets never trigger an unknown-frame error or disconnect.
     */
    public boolean handleControlPacket(int packetType, byte[] payload, int offset, int length) {
        int pt = packetType & 0xFF;
        if (pt == PHDV_CTRL_IDLE_HEARTBEAT) {
            idleHeartbeatCount.incrementAndGet();
            lastIdleHeartbeatAtMs = System.currentTimeMillis();
            return true;
        }
        if (pt == PHDV_CTRL_AI_SESSION_STATE) {
            if (payload != null && offset >= 0 && length >= 1 && offset + 1 <= payload.length) {
                VoiceDuplexService.setSkydiveActiveOptimistic(payload[offset] != 0);
                notifyState();
            }
            return true;
        }
        return false;
    }

    public long getIdleHeartbeatCount() {
        return idleHeartbeatCount.get();
    }

    public long getLastIdleHeartbeatAtMs() {
        return lastIdleHeartbeatAtMs;
    }

    public void promoteVerifiedVoiceHost(String host) {
        if (host != null && !host.trim().isEmpty()) {
            this.preferredVoiceHost = host.trim();
        } else if (host != null) {
            this.preferredVoiceHost = "";
        }
    }

    public void bindSessionToken(String sessionToken) {
        if (VoiceDuplexService.isValidSessionTokenHex(sessionToken)) {
            this.activeSessionToken = sessionToken;
        } else if (sessionToken == null || sessionToken.isEmpty()) {
            this.activeSessionToken = "";
        }
    }

    public String getBoundSessionToken() {
        return activeSessionToken;
    }

    public void setQueueWarningListener(QueueWarningListener listener) {
        this.queueWarningListener = listener;
    }

    public long getInputQueueBusyRejectCount() {
        return inputQueueBusyRejectCount.get();
    }

    public void resetQueueBusyWarningStateForTest() {
        inputQueueBusyRejectCount.set(0L);
        lastQueueBusyWarnAtMs.set(0L);
    }

    /**
     * Builds the 42-byte `:48021` PHDV `type = 0x19` (`CLIENT_SESS`) control frame:
     * `PHDV` + `0x19` + `0x00` + 4-byte BE length `32` + 32 lowercase ASCII hex bytes of `sessionToken`.
     */
    public static byte[] buildPhdvClientSessionFrame(String sessionToken) {
        if (!VoiceDuplexService.isValidSessionTokenHex(sessionToken)) {
            return null;
        }
        byte[] ascii = sessionToken.getBytes(StandardCharsets.US_ASCII);
        if (ascii.length != 32) {
            return null;
        }
        byte[] frame = new byte[10 + 32];
        frame[0] = 'P';
        frame[1] = 'H';
        frame[2] = 'D';
        frame[3] = 'V';
        frame[4] = (byte) PHDV_CTRL_CLIENT_SESSION;
        frame[5] = 0x00;
        frame[6] = 0x00;
        frame[7] = 0x00;
        frame[8] = 0x00;
        frame[9] = 0x20;
        System.arraycopy(ascii, 0, frame, 10, 32);
        return frame;
    }

    public static void sendPhdvClientSessionFrame(OutputStream os, String sessionToken) throws IOException {
        if (os == null) return;
        byte[] pkt = buildPhdvClientSessionFrame(sessionToken);
        if (pkt != null) {
            os.write(pkt);
            os.flush();
        }
    }

    private static String readPhdvAsciiLine(InputStream is, int maxChars) throws IOException {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < maxChars; i++) {
            int b = is.read();
            if (b < 0) break;
            if (b == '\n') break;
            if (b != '\r') sb.append((char) b);
        }
        return sb.toString().trim();
    }

    /**
     * Executes the `:48021` PHDV2 challenge-response handshake (`HELLO PHDV2` -> `CHALLENGE <nonce>` ->
     * `AUTH2 <hmac>` -> `OK PHDV1`) and immediately emits the `type = 0x19` 32-hex `sessionToken` frame!
     */
    public boolean performPhdvHandshakeAndBindSession(
            InputStream is,
            OutputStream os,
            String authHex,
            String sessionToken
    ) throws IOException {
        if (is == null || os == null || authHex == null || authHex.length() != 64) {
            return false;
        }
        String effectiveToken = VoiceDuplexService.isValidSessionTokenHex(sessionToken)
                ? sessionToken
                : this.activeSessionToken;
        os.write("HELLO PHDV2\n".getBytes(StandardCharsets.UTF_8));
        os.flush();
        String chall = readPhdvAsciiLine(is, 160);
        if (!chall.startsWith("CHALLENGE ")) {
            return false;
        }
        String srvNonce = chall.substring("CHALLENGE ".length()).trim();
        int sp = srvNonce.indexOf(' ');
        if (sp > 0) {
            srvNonce = srvNonce.substring(0, sp).trim();
        }
        String hmacHex = VoiceCodeConfig.computeAuth2HmacHex(authHex, srvNonce);
        if (hmacHex.isEmpty()) {
            return false;
        }
        os.write(("AUTH2 " + hmacHex + "\n").getBytes(StandardCharsets.UTF_8));
        os.flush();
        String ok = readPhdvAsciiLine(is, 160);
        if (!ok.startsWith("OK PHDV1")) {
            return false;
        }
        if (VoiceDuplexService.isValidSessionTokenHex(effectiveToken)) {
            sendPhdvClientSessionFrame(os, effectiveToken);
        }
        return true;
    }

    public void resetTransientState() {
        stop();
        preferredVoiceHost = "";
        activeSessionToken = "";
        lastError = "";
        failedPresentationDisplayId = -1;
        idleHeartbeatCount.set(0L);
        lastIdleHeartbeatAtMs = 0L;
        inputQueueBusyRejectCount.set(0L);
        lastQueueBusyWarnAtMs.set(0L);
    }

    private void clearQueuedInputs() {
        synchronized (inputQueueLock) {
            inputQueue.clear();
            inputQueueLock.notifyAll();
        }
    }

    private static boolean isAndroidMainUiThread() {
        Looper main = Looper.getMainLooper();
        return main != null && Looper.myLooper() == main;
    }

    private int countQueuedPointerMovesLocked(long gen, RfbArdCore targetCore) {
        int n = 0;
        for (QueuedVncInput q : inputQueue) {
            if (q.kind == InputKind.POINTER_MOVE && q.gen == gen && q.targetCore == targetCore) {
                n++;
            }
        }
        return n;
    }

    private boolean evictOldestPointerMoveLocked() {
        for (Iterator<QueuedVncInput> it = inputQueue.iterator(); it.hasNext(); ) {
            QueuedVncInput q = it.next();
            if (q.kind == InputKind.POINTER_MOVE) {
                it.remove();
                return true;
            }
        }
        return false;
    }

    private void ensureInputDrainScheduledLocked() {
        if (!inputDrainScheduled) {
            inputDrainScheduled = true;
            inputExecutor.execute(drainInputRunnable);
        }
    }

    private void enqueueInput(QueuedVncInput item) {
        if (item == null || item.targetCore == null) return;
        final boolean onUiThread = isAndroidMainUiThread();
        synchronized (inputQueueLock) {
            if (item.gen != sessionGen.get() || !running.get()) {
                return;
            }

            if (item.kind == InputKind.POINTER_MOVE) {
                QueuedVncInput tail = inputQueue.peekLast();
                if (tail != null && tail.kind == InputKind.POINTER_MOVE
                        && tail.gen == item.gen && tail.targetCore == item.targetCore) {
                    tail.x = item.x;
                    tail.y = item.y;
                    ensureInputDrainScheduledLocked();
                    return;
                }
                if (countQueuedPointerMovesLocked(item.gen, item.targetCore) >= MAX_QUEUED_MOVES) {
                    evictOldestPointerMoveLocked();
                }
                if (inputQueue.size() >= MAX_INPUT_QUEUE) {
                    if (!evictOldestPointerMoveLocked()) {
                        // Queue is 100% non-motion events: update last queued move in-place if any, else drop ONLY this pure move!
                        for (Iterator<QueuedVncInput> it = inputQueue.descendingIterator(); it.hasNext(); ) {
                            QueuedVncInput prev = it.next();
                            if (prev.kind == InputKind.POINTER_MOVE
                                    && prev.gen == item.gen && prev.targetCore == item.targetCore) {
                                prev.x = item.x;
                                prev.y = item.y;
                                ensureInputDrainScheduledLocked();
                                return;
                            }
                        }
                        ensureInputDrainScheduledLocked();
                        return;
                    }
                }
                inputQueue.addLast(item);
                ensureInputDrainScheduledLocked();
                return;
            }

            // Non-motion input (key down/up, text, return, click): NEVER evict or silently drop!
            boolean rejectedForBusyCap = false;
            while (inputQueue.size() >= MAX_INPUT_QUEUE) {
                if (evictOldestPointerMoveLocked()) {
                    continue;
                }
                ensureInputDrainScheduledLocked();
                if (onUiThread) {
                    if (inputQueue.size() < MAX_LOSSLESS_NON_MOTION) {
                        break;
                    }
                    rejectedForBusyCap = true;
                    break;
                }
                if (item.gen != sessionGen.get() || !running.get()) {
                    return;
                }
                try {
                    inputQueueLock.wait(20L);
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    return;
                }
                if (inputQueue.size() < MAX_LOSSLESS_NON_MOTION) {
                    break;
                }
            }

            if (!rejectedForBusyCap) {
                if (item.gen != sessionGen.get() || !running.get()) {
                    return;
                }
                inputQueue.addLast(item);
                ensureInputDrainScheduledLocked();
                return;
            }
        }
        notifyInputQueueBusyThrottled();
    }

    private void notifyInputQueueBusyThrottled() {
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
        if (running.get()) {
            lastError = INPUT_QUEUE_BUSY_WARNING;
            notifyState();
        }
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                QueueWarningListener l = queueWarningListener;
                if (l != null) {
                    l.onQueueBusyWarning(INPUT_QUEUE_BUSY_WARNING);
                }
                Activity act = boundActivity;
                if (act != null && !act.isFinishing() && !act.isDestroyed()) {
                    try {
                        Toast.makeText(act, INPUT_QUEUE_BUSY_WARNING, Toast.LENGTH_SHORT).show();
                    } catch (Throwable ignored) {}
                }
            }
        });
    }

    public void start(final Context ctx, final String host, final String username, final String password) {
        List<String> single = new ArrayList<>();
        if (host != null && !host.trim().isEmpty()) single.add(host.trim());
        startWithCandidates(ctx, single, username, password);
    }

    public void startWithCandidates(final Context ctx, final List<String> initialHosts, final String username, final String password) {
        stop();
        final List<String> baseHosts = new ArrayList<>();
        if (initialHosts != null) {
            for (String h : initialHosts) {
                if (h != null && !h.trim().isEmpty() && !baseHosts.contains(h.trim())) {
                    baseHosts.add(h.trim());
                }
            }
        }
        if (baseHosts.isEmpty()) {
            lastError = "未获取到办公电脑 IP";
            notifyState();
            return;
        }

        final long myGen = sessionGen.incrementAndGet();
        clearQueuedInputs();
        idleHeartbeatCount.set(0L);
        lastIdleHeartbeatAtMs = 0L;
        running.set(true);
        connecting = true;
        reconnecting = false;
        connected = false;
        hasFirstFrame = false;
        port5900Blocked = false;
        lastError = "";
        failedPresentationDisplayId = -1;
        notifyState();

        Thread worker = new Thread(new Runnable() {
            @Override
            public void run() {
                String u = (username == null || username.trim().isEmpty()) ? "bytedance" : username.trim();
                String p = (password != null) ? password : "";
                int passCount = 0;

                while (running.get() && sessionGen.get() == myGen && !Thread.currentThread().isInterrupted()) {
                    passCount++;
                    Set<String> ordered = new LinkedHashSet<>();
                    String vHost = !VoiceDuplexService.getActiveHost().isEmpty()
                            ? VoiceDuplexService.getActiveHost()
                            : preferredVoiceHost;
                    if (vHost != null && !vHost.isEmpty()) ordered.add(vHost);
                    ordered.addAll(baseHosts);

                    boolean connectedAny = false;
                    for (String targetHost : ordered) {
                        if (!running.get() || sessionGen.get() != myGen || Thread.currentThread().isInterrupted()) break;
                        final RfbArdCore client = new RfbArdCore();
                        if (sessionGen.get() == myGen) {
                            core = client;
                        }
                        try {
                            client.connect(targetHost, 5900, u, p);
                            if (!running.get() || sessionGen.get() != myGen) {
                                client.close();
                                break;
                            }
                            int w = client.getWidth();
                            int h = client.getHeight();
                            synchronized (bmpLock) {
                                fbWidth = w;
                                fbHeight = h;
                                cursorX = w * 0.5f;
                                cursorY = h * 0.5f;
                                if (frameBitmap == null || frameBitmap.getWidth() != w || frameBitmap.getHeight() != h) {
                                    frameBitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
                                }
                            }
                            connecting = false;
                            reconnecting = false;
                            connected = true;
                            port5900Blocked = false;
                            connectedAny = true;
                            lastError = "";
                            mainHandler.post(new Runnable() {
                                @Override
                                public void run() {
                                    if (sessionGen.get() != myGen) return;
                                    if (boundActivity != null && !boundActivity.isFinishing() && !boundActivity.isDestroyed()) {
                                        bindPresentationWithActivity(boundActivity);
                                    }
                                    notifyState();
                                }
                            });

                            while (running.get() && sessionGen.get() == myGen && !Thread.currentThread().isInterrupted()) {
                                client.step(new RfbArdCore.FrameListener() {
                                    @Override
                                    public void onFrameUpdated(int width, int height, int[] argbPixels, long frameSeq) {
                                        if (sessionGen.get() != myGen) return;
                                        synchronized (bmpLock) {
                                            if (frameBitmap == null || frameBitmap.getWidth() != width || frameBitmap.getHeight() != height) {
                                                fbWidth = width;
                                                fbHeight = height;
                                                frameBitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
                                            }
                                            frameBitmap.setPixels(argbPixels, 0, width, 0, 0, width, height);
                                            hasFirstFrame = true;
                                        }
                                        notifyFrame();
                                    }
                                });
                            }
                        } catch (SecurityException authEx) {
                            if (sessionGen.get() == myGen) {
                                lastError = authEx.getMessage() != null ? authEx.getMessage() : "Mac 用户名或锁屏密码不正确";
                                running.set(false);
                                reconnecting = false;
                            }
                            break;
                        } catch (Throwable t) {
                            client.close();
                        } finally {
                            if (core == client) {
                                core = null;
                            }
                            client.dispose();
                        }
                        if (connectedAny || !running.get() || sessionGen.get() != myGen) break;
                    }

                    if (!running.get() || sessionGen.get() != myGen) break;
                    connected = false;
                    connecting = false;
                    reconnecting = true;
                    clearQueuedInputs();
                    if (!port5900Blocked && !connectedAny) {
                        port5900Blocked = true;
                        lastError = "当前网络未放通 :5900 桌面画面，全双工语音与触控板仍可正常使用";
                    }
                    mainHandler.post(new Runnable() {
                        @Override
                        public void run() {
                            if (sessionGen.get() != myGen) return;
                            notifyState();
                        }
                    });
                    try {
                        Thread.sleep(passCount == 1 ? 3500L : 6000L);
                    } catch (InterruptedException ie) {
                        break;
                    }
                }

                // Only tear down shared state & presentation if no newer session has replaced myGen!
                if (sessionGen.get() == myGen) {
                    connecting = false;
                    reconnecting = false;
                    connected = false;
                    mainHandler.post(new Runnable() {
                        @Override
                        public void run() {
                            if (sessionGen.get() != myGen) return;
                            dismissPresentation();
                            notifyState();
                        }
                    });
                }
            }
        }, "ARMux-BuiltinVNC-" + myGen);
        worker.setDaemon(true);
        workerThread = worker;
        worker.start();
    }

    public void stop() {
        final long stopGen = sessionGen.incrementAndGet();
        running.set(false);
        connecting = false;
        reconnecting = false;
        connected = false;
        hasFirstFrame = false;
        port5900Blocked = false;
        activeSessionToken = "";
        testInputSink = null;
        headsetKeyboard.setVisible(false);
        hudDictationActive = false;
        hudMrRecording = false;
        hudMrRecordingSeconds = 0;
        clearQueuedInputs();
        RfbArdCore c = this.core;
        this.core = null;
        if (c != null) {
            c.close();
        }
        Thread wt = this.workerThread;
        this.workerThread = null;
        if (wt != null) {
            wt.interrupt();
        }
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                if (sessionGen.get() != stopGen) return;
                dismissPresentation();
                notifyState();
            }
        });
    }

    public void drawCurrentFrame(Canvas canvas, RectF dstRect, Paint paint, Paint cursorPaint) {
        synchronized (bmpLock) {
            if (frameBitmap != null && !frameBitmap.isRecycled()) {
                canvas.drawBitmap(frameBitmap, null, dstRect, paint);
            }
        }
        if (fbWidth > 0 && fbHeight > 0) {
            float cx = dstRect.left + (cursorX / fbWidth) * dstRect.width();
            float cy = dstRect.top + (cursorY / fbHeight) * dstRect.height();
            cursorPaint.setStyle(Paint.Style.FILL);
            cursorPaint.setColor(0xEE10B981);
            canvas.drawCircle(cx, cy, 7f, cursorPaint);
            cursorPaint.setStyle(Paint.Style.STROKE);
            cursorPaint.setStrokeWidth(2.2f);
            cursorPaint.setColor(Color.WHITE);
            canvas.drawCircle(cx, cy, 7f, cursorPaint);
        }
    }

    public void drawPartitionedWorkspaceAndHud(
            Canvas canvas,
            int vw,
            int vh,
            boolean fillFull,
            RectF fallbackDstRect,
            Paint bmpPaint,
            Paint curPaint
    ) {
        if (vw <= 0 || vh <= 0) return;
        boolean kbdVis = headsetKeyboard.isVisible();
        boolean dockTop = headsetKeyboard.isDockAtTop();

        if (!kbdVis) {
            drawCurrentFrame(canvas, fallbackDstRect, bmpPaint, curPaint);
        } else {
            RectF deskViewport = HeadsetKeyboardOverlay.computeDesktopViewportRect(vw, vh, true, dockTop);
            float[] winNorm = HeadsetKeyboardOverlay.computeDesktopVerticalWindowNorm(true, inputAnchorNormY);
            synchronized (bmpLock) {
                if (frameBitmap != null && !frameBitmap.isRecycled()) {
                    int bw = frameBitmap.getWidth();
                    int bh = frameBitmap.getHeight();
                    int sy0 = Math.max(0, Math.min(bh - 1, Math.round(winNorm[0] * bh)));
                    int sy1 = Math.max(sy0 + 1, Math.min(bh, Math.round(winNorm[1] * bh)));
                    Rect srcRect = new Rect(0, sy0, bw, sy1);
                    RectF dstFit;
                    if (fillFull) {
                        dstFit = deskViewport;
                    } else {
                        int sliceH = Math.max(1, sy1 - sy0);
                        float scale = Math.min(deskViewport.width() / Math.max(1f, bw), deskViewport.height() / sliceH);
                        float dw = bw * scale;
                        float dh = sliceH * scale;
                        float left = deskViewport.left + (deskViewport.width() - dw) * 0.5f;
                        float top = deskViewport.top + (deskViewport.height() - dh) * 0.5f;
                        dstFit = new RectF(left, top, left + dw, top + dh);
                    }
                    canvas.drawBitmap(frameBitmap, srcRect, dstFit, bmpPaint);
                }
            }
            headsetKeyboard.draw(canvas, vw, vh, hudNormX, hudNormY);

            // Crisp unified HUD cursor across both the 65% desktop band and 35% keyboard band
            float px = hudNormX * vw;
            float py = hudNormY * vh;
            curPaint.setStyle(Paint.Style.FILL);
            curPaint.setColor(0xEE5EEAD4);
            canvas.drawCircle(px, py, 7.5f, curPaint);
            curPaint.setStyle(Paint.Style.STROKE);
            curPaint.setStrokeWidth(2.2f);
            curPaint.setColor(Color.WHITE);
            canvas.drawCircle(px, py, 7.5f, curPaint);
        }

        drawHudStatusOverlays(canvas, vw, vh);
    }

    public void drawHudStatusOverlays(Canvas canvas, int vw, int vh) {
        if (vw <= 0 || vh <= 0) return;
        Paint boxPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        strokePaint.setStyle(Paint.Style.STROKE);
        Paint txtPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        txtPaint.setFakeBoldText(true);

        // 1. Top-left Mixed-Reality Recording Timer Badge (HUD-only, never baked into MP4!)
        if (hudMrRecording) {
            int mins = hudMrRecordingSeconds / 60;
            int secs = hudMrRecordingSeconds % 60;
            String timerStr = String.format(Locale.US, "%02d:%02d", mins, secs);
            float pillH = Math.max(28f, vh * 0.052f);
            float pillW = pillH * 2.95f;
            float left = vw * 0.024f;
            float top = vh * 0.032f;
            RectF r = new RectF(left, top, left + pillW, top + pillH);
            boxPaint.setStyle(Paint.Style.FILL);
            boxPaint.setColor(0xE8120E0E);
            canvas.drawRoundRect(r, pillH * 0.5f, pillH * 0.5f, boxPaint);
            strokePaint.setStrokeWidth(1.4f);
            strokePaint.setColor(0x55FFFFFF);
            canvas.drawRoundRect(r, pillH * 0.5f, pillH * 0.5f, strokePaint);

            boxPaint.setColor(0xFFFF5755);
            canvas.drawCircle(left + pillH * 0.48f, top + pillH * 0.5f, pillH * 0.16f, boxPaint);

            txtPaint.setTextAlign(Paint.Align.LEFT);
            txtPaint.setColor(Color.WHITE);
            txtPaint.setTextSize(pillH * 0.46f);
            canvas.drawText(timerStr, left + pillH * 0.82f, top + pillH * 0.66f, txtPaint);
        }

        // 2. Bottom-center Live Dictation `.spot` Capsule
        if (hudDictationActive) {
            String badge = hudDictationBadge.isEmpty() ? "正在听写" : hudDictationBadge;
            String body = hudDictationText.isEmpty() ? "..." : hudDictationText;
            if (body.length() > 28) {
                body = "…" + body.substring(body.length() - 27);
            }
            String full = badge + "  |  " + body
                    + (hudDictationHint.isEmpty() ? "" : ("   " + hudDictationHint));
            float spotH = Math.max(36f, vh * 0.068f);
            float fontPx = spotH * 0.38f;
            txtPaint.setTextSize(fontPx);
            txtPaint.setTextAlign(Paint.Align.CENTER);
            float estW = Math.min(vw * 0.88f, Math.max(vw * 0.36f, full.length() * fontPx * 0.72f + spotH));
            float left = (vw - estW) * 0.5f;
            float bottomBase = headsetKeyboard.isVisible() && !headsetKeyboard.isDockAtTop()
                    ? (vh * HeadsetKeyboardOverlay.DESKTOP_BAND_FRAC - spotH * 0.35f)
                    : (vh * 0.86f);
            RectF r = new RectF(left, bottomBase - spotH, left + estW, bottomBase);
            boxPaint.setStyle(Paint.Style.FILL);
            boxPaint.setColor(0xF50C1824);
            canvas.drawRoundRect(r, spotH * 0.5f, spotH * 0.5f, boxPaint);
            strokePaint.setStrokeWidth(1.5f);
            strokePaint.setColor(0x587DF6D9);
            canvas.drawRoundRect(r, spotH * 0.5f, spotH * 0.5f, strokePaint);
            txtPaint.setColor(0xFFE6FFFA);
            canvas.drawText(full, vw * 0.5f, r.top + spotH * 0.63f, txtPaint);
        }

        // 3. Top-center Spatial Toast Capsule
        String toast = getActiveHudToast();
        if (!toast.isEmpty()) {
            float th = Math.max(34f, vh * 0.062f);
            float fontPx = th * 0.40f;
            txtPaint.setTextSize(fontPx);
            txtPaint.setTextAlign(Paint.Align.CENTER);
            float tw = Math.min(vw * 0.90f, Math.max(vw * 0.32f, toast.length() * fontPx * 0.82f + th * 1.2f));
            float left = (vw - tw) * 0.5f;
            float top = vh * 0.055f;
            RectF r = new RectF(left, top, left + tw, top + th);
            boxPaint.setStyle(Paint.Style.FILL);
            boxPaint.setColor(0xF007141F);
            canvas.drawRoundRect(r, th * 0.5f, th * 0.5f, boxPaint);
            strokePaint.setStrokeWidth(1.4f);
            strokePaint.setColor(0x66A7FAE5);
            canvas.drawRoundRect(r, th * 0.5f, th * 0.5f, strokePaint);
            txtPaint.setColor(0xFFF1F5F9);
            canvas.drawText(toast, vw * 0.5f, top + th * 0.64f, txtPaint);
        }
    }

    public void moveCursorRelative(float dxScreen, float dyScreen, float sensitivity) {
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;

        if (headsetKeyboard.isVisible()) {
            float refW = Math.max(1f, fbWidth);
            float refH = Math.max(1f, fbHeight);
            hudNormX = Math.max(0f, Math.min(1f, hudNormX + (dxScreen * sensitivity) / refW));
            hudNormY = Math.max(0f, Math.min(1f, hudNormY + (dyScreen * sensitivity) / refH));
            if (!headsetKeyboard.isPointInKeyboardBand(hudNormY)) {
                float deskNormY = HeadsetKeyboardOverlay.mapViewportYToDesktopNormY(
                        hudNormY, true, headsetKeyboard.isDockAtTop(), inputAnchorNormY);
                cursorX = Math.max(0f, Math.min(fbWidth - 1f, hudNormX * fbWidth));
                cursorY = Math.max(0f, Math.min(fbHeight - 1f, deskNormY * fbHeight));
                final int ix = Math.round(cursorX);
                final int iy = Math.round(cursorY);
                enqueueInput(new QueuedVncInput(gen, c, InputKind.POINTER_MOVE, ix, iy, 0, null, 0, false));
            }
            notifyFrame();
            return;
        }

        cursorX = Math.max(0f, Math.min(fbWidth - 1f, cursorX + dxScreen * sensitivity));
        cursorY = Math.max(0f, Math.min(fbHeight - 1f, cursorY + dyScreen * sensitivity));
        if (fbWidth > 1 && fbHeight > 1) {
            hudNormX = cursorX / fbWidth;
            hudNormY = cursorY / fbHeight;
        }
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        enqueueInput(new QueuedVncInput(gen, c, InputKind.POINTER_MOVE, ix, iy, 0, null, 0, false));
        notifyFrame();
    }

    public void moveHudPointerVoiceOnly(float dxScreen, float dyScreen, float sensitivity) {
        hudNormX = Math.max(0f, Math.min(1f, hudNormX + (dxScreen * sensitivity) / 1280f));
        hudNormY = Math.max(0f, Math.min(1f, hudNormY + (dyScreen * sensitivity) / 800f));
        if (!headsetKeyboard.isVisible() || !headsetKeyboard.isPointInKeyboardBand(hudNormY)) {
            int mdx = Math.round(dxScreen * sensitivity * 1.35f);
            int mdy = Math.round(dyScreen * sensitivity * 1.35f);
            if (mdx != 0 || mdy != 0) {
                VoiceDuplexService.sendShortcutToMac("MOUSE_REL:" + mdx + "," + mdy);
            }
        }
        notifyFrame();
    }

    public boolean tapHudPointerVoiceOnly(int buttonMask) {
        if (buttonMask == 1 && headsetKeyboard.isVisible() && headsetKeyboard.isPointInKeyboardBand(hudNormY)) {
            boolean wasVis = headsetKeyboard.isVisible();
            boolean handled = headsetKeyboard.handleTap(hudNormX, hudNormY);
            if (wasVis != headsetKeyboard.isVisible()) {
                notifyState();
            }
            notifyFrame();
            return handled;
        }
        VoiceDuplexService.sendShortcutToMac(buttonMask == 2 ? "MOUSE_CLICK:2" : "MOUSE_CLICK:1");
        return true;
    }

    public void moveCursorAbsoluteAndClick(float normX, float normY, final int buttonMask) {
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;
        cursorX = Math.max(0f, Math.min(fbWidth - 1f, normX * fbWidth));
        cursorY = Math.max(0f, Math.min(fbHeight - 1f, normY * fbHeight));
        hudNormX = Math.max(0f, Math.min(1f, normX));
        hudNormY = Math.max(0f, Math.min(1f, normY));
        if (buttonMask == 1) {
            inputAnchorNormX = hudNormX;
            inputAnchorNormY = hudNormY;
        }
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        enqueueInput(new QueuedVncInput(gen, c, InputKind.POINTER_CLICK, ix, iy, buttonMask, null, 0, false));
        notifyFrame();
    }

    public void clickAtCurrentCursor(final int buttonMask) {
        if (buttonMask == 1 && headsetKeyboard.isVisible() && headsetKeyboard.isPointInKeyboardBand(hudNormY)) {
            boolean wasVis = headsetKeyboard.isVisible();
            headsetKeyboard.handleTap(hudNormX, hudNormY);
            if (wasVis != headsetKeyboard.isVisible()) {
                notifyState();
            }
            notifyFrame();
            return;
        }
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;
        if (buttonMask == 1 && fbWidth > 1 && fbHeight > 1) {
            inputAnchorNormX = Math.max(0f, Math.min(1f, cursorX / fbWidth));
            inputAnchorNormY = Math.max(0f, Math.min(1f, cursorY / fbHeight));
        }
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        enqueueInput(new QueuedVncInput(gen, c, InputKind.POINTER_CLICK, ix, iy, buttonMask, null, 0, false));
    }

    public void scrollAtCurrentCursor(final boolean up) {
        clickAtCurrentCursor(up ? 8 : 16);
    }

    public void sendTextToMac(final String text) {
        if (text == null || text.isEmpty()) return;
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;
        enqueueInput(new QueuedVncInput(gen, c, InputKind.TEXT, 0, 0, 0, text, 0, false));
    }

    public void sendSpecialKeysym(final int keysym) {
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;
        enqueueInput(new QueuedVncInput(gen, c, InputKind.KEYSYM, 0, 0, 0, null, keysym, false));
    }

    public void sendKeyEvent(final boolean down, final int keysym) {
        RfbArdCore c = this.core;
        long gen = sessionGen.get();
        if (c == null || !connected) return;
        enqueueInput(new QueuedVncInput(gen, c, InputKind.KEY_EVENT, 0, 0, 0, null, keysym, down));
    }

    public void attachConnectedSinkForTest(InputSinkForTest sink, long clickDelayMs, long keyDelayMs) {
        stop();
        sessionGen.incrementAndGet();
        clearQueuedInputs();
        this.clickHoldDelayMs = Math.max(0L, clickDelayMs);
        this.keysymTapDelayMs = Math.max(0L, keyDelayMs);
        this.core = new RfbArdCore();
        this.testInputSink = sink;
        this.fbWidth = 1920;
        this.fbHeight = 1080;
        this.cursorX = 960f;
        this.cursorY = 540f;
        this.running.set(true);
        this.connected = true;
    }

    public void waitForInputDrainForTest(long timeoutMs) throws InterruptedException {
        long deadline = System.currentTimeMillis() + Math.max(1L, timeoutMs);
        synchronized (inputQueueLock) {
            while ((!inputQueue.isEmpty() || inputDrainScheduled || inputDrainExecuting)
                    && System.currentTimeMillis() < deadline) {
                inputQueueLock.wait(15L);
            }
        }
    }

    private int getActivityDisplayId(Activity activity) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && activity.getDisplay() != null) {
                return activity.getDisplay().getDisplayId();
            }
            return activity.getWindowManager().getDefaultDisplay().getDisplayId();
        } catch (Throwable ignored) {
            return Display.DEFAULT_DISPLAY;
        }
    }

    private Display findPresentationDisplayForPhoneActivity(Activity activity) {
        if (displayManager == null || activity == null) return null;
        int myDisplayId = getActivityDisplayId(activity);
        // If user launched ARMux directly inside Samsung DeX on the AR glasses, render directly in that window!
        if (myDisplayId != Display.DEFAULT_DISPLAY) {
            return null;
        }
        Display[] pres = displayManager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION);
        if (pres != null) {
            for (Display d : pres) {
                if (d != null
                        && d.isValid()
                        && d.getDisplayId() != Display.DEFAULT_DISPLAY
                        && d.getDisplayId() != myDisplayId
                        && d.getDisplayId() != failedPresentationDisplayId
                        && (d.getFlags() & Display.FLAG_PRESENTATION) != 0) {
                    return d;
                }
            }
        }
        return null;
    }

    public void bindPresentationWithActivity(Activity activity) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            dismissPresentation();
            return;
        }
        Display ext = findPresentationDisplayForPhoneActivity(activity);
        if ((!connected && !connecting && !reconnecting) || ext == null || !ext.isValid()) {
            dismissPresentation();
            return;
        }
        if (activePresentation != null && activePresentation.isShowing()
                && activePresentation.getDisplay() != null
                && activePresentation.getDisplay().isValid()
                && activePresentation.getDisplay().getDisplayId() == ext.getDisplayId()) {
            presentationShowing = true;
            return;
        }
        dismissPresentation();
        try {
            HmdPresentation p = new HmdPresentation(activity, ext);
            p.show();
            activePresentation = p;
            presentationShowing = true;
        } catch (Throwable t) {
            // Display does not allow secondary Presentation (e.g. Samsung DeX / restricted mirror) -> never loop!
            failedPresentationDisplayId = ext.getDisplayId();
            activePresentation = null;
            presentationShowing = false;
        }
    }

    public void dismissPresentation() {
        presentationShowing = false;
        glassesCornerMode = false;
        focusAnimFrom = 1.0f;
        focusAnimTo = 1.0f;
        focusAnimStartNs = 0L;
        HmdPresentation p = activePresentation;
        activePresentation = null;
        presentationView = null;
        if (p != null) {
            try { p.dismiss(); } catch (Throwable ignored) {}
        }
    }

    private void notifyState() {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                if (uiListener != null) uiListener.onVncStateChanged();
            }
        });
    }

    private void notifyFrame() {
        View pv = presentationView;
        if (pv != null) {
            pv.postInvalidate();
        }
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                if (uiListener != null) uiListener.onFrameRendered();
            }
        });
    }

    private final class HmdPresentation extends Presentation {
        HmdPresentation(Context outerContext, Display display) {
            super(outerContext, display);
        }

        @Override
        protected void onCreate(Bundle savedInstanceState) {
            super.onCreate(savedInstanceState);
            if (getWindow() != null) {
                getWindow().addFlags(
                        WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                        | WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
            }
            presentationView = new HmdSurfaceView(getContext());
            setContentView(presentationView);
        }

        @Override
        protected void onStop() {
            super.onStop();
            if (activePresentation == this) {
                activePresentation = null;
                presentationView = null;
                presentationShowing = false;
                notifyState();
            }
        }
    }

    private final class HmdSurfaceView extends View {
        private final Paint bmpPaint = new Paint(Paint.FILTER_BITMAP_FLAG);
        private final Paint curPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF dst = new RectF();

        HmdSurfaceView(Context context) {
            super(context);
            setBackgroundColor(Color.BLACK);
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            canvas.drawColor(Color.BLACK);
            int vw = getWidth();
            int vh = getHeight();
            int fw = Math.max(1, fbWidth);
            int fh = Math.max(1, fbHeight);
            float focusLeft = 0f, focusTop = 0f, focusRight = vw, focusBottom = vh;
            if (!glassesFillFullScreen) {
                float scale = Math.min((float) vw / fw, (float) vh / fh);
                float dw = fw * scale;
                float dh = fh * scale;
                focusLeft = (vw - dw) * 0.5f;
                focusTop = (vh - dh) * 0.5f;
                focusRight = focusLeft + dw;
                focusBottom = focusTop + dh;
            }
            float t = evaluateGlassesFocusProgress();
            if (t >= 0.999f) {
                dst.set(focusLeft, focusTop, focusRight, focusBottom);
                bmpPaint.setAlpha(255);
                drawPartitionedWorkspaceAndHud(canvas, vw, vh, glassesFillFullScreen, dst, bmpPaint, curPaint);
            } else {
                float cornerTargetW = vw * 0.30f;
                float kCorner = Math.min(cornerTargetW / fw, (vh * 0.42f) / fh);
                float cw = fw * kCorner;
                float ch = fh * kCorner;
                float cLeft = vw - (vw * 0.026f) - cw;
                float cTop = vh * 0.036f;
                float cRight = cLeft + cw;
                float cBottom = cTop + ch;
                dst.set(
                        cLeft + (focusLeft - cLeft) * t,
                        cTop + (focusTop - cTop) * t,
                        cRight + (focusRight - cRight) * t,
                        cBottom + (focusBottom - cBottom) * t);
                bmpPaint.setAlpha(Math.round(238f + 17f * t));
                drawCurrentFrame(canvas, dst, bmpPaint, curPaint);
            }
            if (isGlassesFocusAnimating()) {
                mainHandler.postDelayed(new Runnable() {
                    @Override
                    public void run() {
                        postInvalidate();
                    }
                }, 16L);
            }
        }
    }
}
