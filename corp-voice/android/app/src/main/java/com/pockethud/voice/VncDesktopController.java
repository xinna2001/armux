package com.pockethud.voice;

import android.app.Presentation;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.hardware.display.DisplayManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.View;
import android.view.WindowManager;

import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Manages the built-in macOS ARD VNC desktop stream + Dual-Screen USB-C AR Glasses Presentation.
 * When USB-C AR glasses are plugged in, renders full-screen 16:9 Mac desktop exclusively on the
 * external glasses Display while keeping the phone screen as an independent #000000 OLED trackpad.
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
    private volatile String lastError = "";
    private volatile boolean externalDisplayActive = false;

    private DisplayManager displayManager;
    private HmdPresentation activePresentation;
    private HmdSurfaceView presentationView;
    private UiListener uiListener;
    private Context appContext;

    private final DisplayManager.DisplayListener displayListener = new DisplayManager.DisplayListener() {
        @Override
        public void onDisplayAdded(int displayId) {
            syncExternalPresentation();
        }

        @Override
        public void onDisplayRemoved(int displayId) {
            syncExternalPresentation();
        }

        @Override
        public void onDisplayChanged(int displayId) {
            if (presentationView != null) {
                presentationView.postInvalidate();
            }
        }
    };

    private VncDesktopController() {}

    public void attachUi(Context context, UiListener listener) {
        this.appContext = context.getApplicationContext();
        this.uiListener = listener;
        if (displayManager == null) {
            displayManager = (DisplayManager) appContext.getSystemService(Context.DISPLAY_SERVICE);
            if (displayManager != null) {
                displayManager.registerDisplayListener(displayListener, mainHandler);
            }
        }
        syncExternalPresentation();
    }

    public void detachUi(UiListener listener) {
        if (this.uiListener == listener) {
            this.uiListener = null;
        }
    }

    public boolean isConnected() { return connected; }
    public boolean isConnecting() { return connecting; }
    public String getLastError() { return lastError; }
    public boolean isExternalDisplayActive() { return externalDisplayActive; }
    public int getFbWidth() { return fbWidth; }
    public int getFbHeight() { return fbHeight; }
    public float getCursorX() { return cursorX; }
    public float getCursorY() { return cursorY; }

    public void start(final Context ctx, final String host, final String username, final String password) {
        stop();
        if (host == null || host.trim().isEmpty()) {
            lastError = "未获取到办公电脑 IP";
            notifyState();
            return;
        }
        if (appContext == null && ctx != null) {
            appContext = ctx.getApplicationContext();
        }
        running.set(true);
        connecting = true;
        connected = false;
        lastError = "";
        notifyState();

        final RfbArdCore client = new RfbArdCore();
        this.core = client;

        workerThread = new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    String u = (username == null || username.trim().isEmpty()) ? "bytedance" : username.trim();
                    client.connect(host.trim(), 5900, u, password != null ? password : "");
                    int w = client.getWidth();
                    int h = client.getHeight();
                    synchronized (bmpLock) {
                        fbWidth = w;
                        fbHeight = h;
                        cursorX = w * 0.5f;
                        cursorY = h * 0.5f;
                        frameBitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
                    }
                    connecting = false;
                    connected = true;
                    mainHandler.post(new Runnable() {
                        @Override
                        public void run() {
                            syncExternalPresentation();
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
                                }
                                notifyFrame();
                            }
                        });
                    }
                } catch (Throwable t) {
                    if (running.get()) {
                        String msg = t.getMessage();
                        lastError = (msg != null && !msg.isEmpty()) ? msg : "桌面画面连接已断开";
                    }
                } finally {
                    connecting = false;
                    connected = false;
                    client.close();
                    mainHandler.post(new Runnable() {
                        @Override
                        public void run() {
                            dismissPresentation();
                            notifyState();
                        }
                    });
                }
            }
        }, "PHUD-BuiltinVNC");
        workerThread.setDaemon(true);
        workerThread.start();
    }

    public void stop() {
        running.set(false);
        connecting = false;
        connected = false;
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
        // RFB button 4 (mask 8) = wheel up, button 5 (mask 16) = wheel down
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

    private Display findExternalDisplay() {
        if (displayManager == null) return null;
        Display[] pres = displayManager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION);
        if (pres != null && pres.length > 0) {
            return pres[0];
        }
        Display[] all = displayManager.getDisplays();
        if (all != null) {
            for (Display d : all) {
                if (d.getDisplayId() != Display.DEFAULT_DISPLAY) {
                    return d;
                }
            }
        }
        return null;
    }

    public void syncExternalPresentation() {
        if (appContext == null) return;
        Display ext = findExternalDisplay();
        boolean hasExt = (ext != null);
        externalDisplayActive = hasExt;

        if (!connected || !hasExt) {
            dismissPresentation();
            notifyState();
            return;
        }

        if (activePresentation != null && activePresentation.getDisplay().getDisplayId() == ext.getDisplayId()) {
            notifyState();
            return;
        }
        dismissPresentation();
        try {
            HmdPresentation p = new HmdPresentation(appContext, ext);
            if (p.getWindow() != null) {
                // Allow showing Presentation from application/activity context when external display is attached
                try {
                    p.show();
                    activePresentation = p;
                } catch (Throwable ignored) {
                    // Fallback: VoiceMainActivity will re-bind with Activity context if needed
                }
            }
        } catch (Throwable ignored) {}
        notifyState();
    }

    public void bindPresentationWithActivity(Context activityContext) {
        Display ext = findExternalDisplay();
        externalDisplayActive = (ext != null);
        if (!connected || ext == null) {
            dismissPresentation();
            return;
        }
        if (activePresentation != null && activePresentation.isShowing()
                && activePresentation.getDisplay().getDisplayId() == ext.getDisplayId()) {
            return;
        }
        dismissPresentation();
        try {
            HmdPresentation p = new HmdPresentation(activityContext, ext);
            p.show();
            activePresentation = p;
        } catch (Throwable ignored) {}
        notifyState();
    }

    private void dismissPresentation() {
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
                getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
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
            int fw = Math.max(1, fbWidth);
            int fh = Math.max(1, fbHeight);
            float scale = Math.min((float) vw / fw, (float) vh / fh);
            float dw = fw * scale;
            float dh = fh * scale;
            float left = (vw - dw) * 0.5f;
            float top = (vh - dh) * 0.5f;
            dst.set(left, top, left + dw, top + dh);
            drawCurrentFrame(canvas, dst, bmpPaint, curPaint);
        }
    }
}
