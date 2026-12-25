package com.pockethud.voice;

import android.app.Activity;
import android.app.Presentation;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.View;
import android.view.WindowManager;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Manages the built-in macOS ARD VNC desktop stream + Dual-Screen USB-C AR Glasses Presentation.
 * Strictly avoids recursive notifyState loops and gracefully handles Samsung DeX vs DP Presentation displays.
 */
public final class VncDesktopController {
    private static final VncDesktopController INSTANCE = new VncDesktopController();

    public static VncDesktopController get() {
        return INSTANCE;
    }

    public interface UiListener {
        void onVncStateChanged();
        void onFrameRendered();
    }

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final Object bmpLock = new Object();

    private volatile RfbArdCore core;
    private Thread workerThread;
    private Bitmap frameBitmap;
    private int fbWidth = 1280;
    private int fbHeight = 800;
    private float cursorX = 640f;
    private float cursorY = 400f;

    private volatile boolean connected = false;
    private volatile boolean connecting = false;
    private volatile boolean hasFirstFrame = false;
    private volatile boolean port5900Blocked = false;
    private volatile String preferredVoiceHost = "";
    private volatile String lastError = "";
    private volatile boolean presentationShowing = false;
    private volatile boolean glassesFillFullScreen = true;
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
                if (boundActivity != null) {
                    bindPresentationWithActivity(boundActivity);
                    notifyState();
                }
            }
        }

        @Override
        public void onDisplayRemoved(int displayId) {
            if (activePresentation != null && activePresentation.getDisplay().getDisplayId() == displayId) {
                dismissPresentation();
                notifyState();
            }
        }

        @Override
        public void onDisplayChanged(int displayId) {
            if (presentationView != null) {
                presentationView.postInvalidate();
            }
        }
    };

    private VncDesktopController() {}

    public void attachUi(Activity activity, UiListener listener) {
        this.boundActivity = activity;
        this.uiListener = listener;
        if (displayManager == null) {
            displayManager = (DisplayManager) activity.getApplicationContext().getSystemService(Context.DISPLAY_SERVICE);
            if (displayManager != null) {
                displayManager.registerDisplayListener(displayListener, mainHandler);
            }
        }
        bindPresentationWithActivity(activity);
    }

    public void detachUi(UiListener listener) {
        if (this.uiListener == listener) {
            this.uiListener = null;
        }
        dismissPresentation();
        this.boundActivity = null;
    }

    public boolean isConnected() { return connected; }
    public boolean isConnecting() { return connecting; }
    public boolean hasFirstFrame() { return hasFirstFrame; }
    public boolean isPort5900Blocked() { return port5900Blocked; }
    public String getLastError() { return lastError; }
    public boolean isPresentationShowing() { return presentationShowing; }
    public boolean isGlassesFillFullScreen() { return glassesFillFullScreen; }
    public void toggleGlassesFillFullScreen() {
        glassesFillFullScreen = !glassesFillFullScreen;
        notifyFrame();
    }
    public int getFbWidth() { return fbWidth; }
    public int getFbHeight() { return fbHeight; }
    public float getCursorX() { return cursorX; }
    public float getCursorY() { return cursorY; }

    public void promoteVerifiedVoiceHost(String host) {
        if (host != null && !host.trim().isEmpty()) {
            this.preferredVoiceHost = host.trim();
        }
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
        running.set(true);
        connecting = true;
        connected = false;
        hasFirstFrame = false;
        port5900Blocked = false;
        lastError = "";
        failedPresentationDisplayId = -1;
        notifyState();

        workerThread = new Thread(new Runnable() {
            @Override
            public void run() {
                String u = (username == null || username.trim().isEmpty()) ? "bytedance" : username.trim();
                String p = (password != null) ? password : "";
                int passCount = 0;

                while (running.get() && !Thread.currentThread().isInterrupted()) {
                    passCount++;
                    Set<String> ordered = new LinkedHashSet<>();
                    String vHost = !VoiceDuplexService.getActiveHost().isEmpty()
                            ? VoiceDuplexService.getActiveHost()
                            : preferredVoiceHost;
                    if (vHost != null && !vHost.isEmpty()) ordered.add(vHost);
                    ordered.addAll(baseHosts);

                    boolean connectedAny = false;
                    for (String targetHost : ordered) {
                        if (!running.get() || Thread.currentThread().isInterrupted()) break;
                        final RfbArdCore client = new RfbArdCore();
                        core = client;
                        try {
                            client.connect(targetHost, 5900, u, p);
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
                            connected = true;
                            port5900Blocked = false;
                            connectedAny = true;
                            lastError = "";
                            mainHandler.post(new Runnable() {
                                @Override
                                public void run() {
                                    if (boundActivity != null) {
                                        bindPresentationWithActivity(boundActivity);
                                    }
                                    notifyState();
                                }
                            });

                            while (running.get() && !Thread.currentThread().isInterrupted()) {
                                client.step(new RfbArdCore.FrameListener() {
                                    @Override
                                    public void onFrameUpdated(int width, int height, int[] argbPixels, long frameSeq) {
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
                            lastError = authEx.getMessage() != null ? authEx.getMessage() : "Mac 用户名或锁屏密码不正确";
                            running.set(false);
                            break;
                        } catch (Throwable t) {
                            client.close();
                        } finally {
                            client.close();
                        }
                        if (connectedAny || !running.get()) break;
                    }

                    if (!running.get()) break;
                    connected = false;
                    connecting = false;
                    if (!port5900Blocked) {
                        port5900Blocked = true;
                        lastError = "当前网络未放通 :5900 桌面画面，全双工语音与触控板仍可正常使用";
                        mainHandler.post(new Runnable() {
                            @Override
                            public void run() {
                                notifyState();
                            }
                        });
                    }
                    try {
                        Thread.sleep(passCount == 1 ? 3500L : 6000L);
                    } catch (InterruptedException ie) {
                        break;
                    }
                }

                connecting = false;
                connected = false;
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        dismissPresentation();
                        notifyState();
                    }
                });
            }
        }, "ARMux-BuiltinVNC");
        workerThread.setDaemon(true);
        workerThread.start();
    }

    public void stop() {
        running.set(false);
        connecting = false;
        connected = false;
        hasFirstFrame = false;
        port5900Blocked = false;
        RfbArdCore c = this.core;
        this.core = null;
        if (c != null) {
            c.close();
        }
        if (workerThread != null) {
            workerThread.interrupt();
            workerThread = null;
        }
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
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

    public void moveCursorRelative(float dxScreen, float dyScreen, float sensitivity) {
        RfbArdCore c = this.core;
        if (c == null || !connected) return;
        cursorX = Math.max(0f, Math.min(fbWidth - 1f, cursorX + dxScreen * sensitivity));
        cursorY = Math.max(0f, Math.min(fbHeight - 1f, cursorY + dyScreen * sensitivity));
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        new Thread(new Runnable() {
            @Override
            public void run() {
                RfbArdCore cur = core;
                if (cur != null) cur.sendPointer(0, ix, iy);
            }
        }).start();
        notifyFrame();
    }

    public void moveCursorAbsoluteAndClick(float normX, float normY, final int buttonMask) {
        RfbArdCore c = this.core;
        if (c == null || !connected) return;
        cursorX = Math.max(0f, Math.min(fbWidth - 1f, normX * fbWidth));
        cursorY = Math.max(0f, Math.min(fbHeight - 1f, normY * fbHeight));
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        new Thread(new Runnable() {
            @Override
            public void run() {
                RfbArdCore cur = core;
                if (cur != null) {
                    cur.sendPointer(buttonMask, ix, iy);
                    try { Thread.sleep(25); } catch (InterruptedException ignored) {}
                    cur.sendPointer(0, ix, iy);
                }
            }
        }).start();
        notifyFrame();
    }

    public void clickAtCurrentCursor(final int buttonMask) {
        RfbArdCore c = this.core;
        if (c == null || !connected) return;
        final int ix = Math.round(cursorX);
        final int iy = Math.round(cursorY);
        new Thread(new Runnable() {
            @Override
            public void run() {
                RfbArdCore cur = core;
                if (cur != null) {
                    cur.sendPointer(buttonMask, ix, iy);
                    try { Thread.sleep(25); } catch (InterruptedException ignored) {}
                    cur.sendPointer(0, ix, iy);
                }
            }
        }).start();
    }

    public void scrollAtCurrentCursor(final boolean up) {
        clickAtCurrentCursor(up ? 8 : 16);
    }

    public void sendTextToMac(final String text) {
        if (text == null || text.isEmpty()) return;
        new Thread(new Runnable() {
            @Override
            public void run() {
                RfbArdCore cur = core;
                if (cur != null) cur.sendText(text);
            }
        }).start();
    }

    public void sendSpecialKeysym(final int keysym) {
        new Thread(new Runnable() {
            @Override
            public void run() {
                RfbArdCore cur = core;
                if (cur != null) {
                    cur.sendKey(true, keysym);
                    try { Thread.sleep(20); } catch (InterruptedException ignored) {}
                    cur.sendKey(false, keysym);
                }
            }
        }).start();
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
                if (d.getDisplayId() != Display.DEFAULT_DISPLAY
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
        if (activity == null || activity.isFinishing()) {
            dismissPresentation();
            return;
        }
        Display ext = findPresentationDisplayForPhoneActivity(activity);
        if ((!connected && !connecting) || ext == null) {
            dismissPresentation();
            return;
        }
        if (activePresentation != null && activePresentation.isShowing()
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

    private void dismissPresentation() {
        presentationShowing = false;
        if (activePresentation != null) {
            try { activePresentation.dismiss(); } catch (Throwable ignored) {}
            activePresentation = null;
            presentationView = null;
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
        if (presentationView != null) {
            presentationView.postInvalidate();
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
            if (glassesFillFullScreen) {
                dst.set(0f, 0f, vw, vh);
            } else {
                int fw = Math.max(1, fbWidth);
                int fh = Math.max(1, fbHeight);
                float scale = Math.min((float) vw / fw, (float) vh / fh);
                float dw = fw * scale;
                float dh = fh * scale;
                float left = (vw - dw) * 0.5f;
                float top = (vh - dh) * 0.5f;
                dst.set(left, top, left + dw, top + dh);
            }
            drawCurrentFrame(canvas, dst, bmpPaint, curPaint);
        }
    }
}
