package com.limelight.pockethud;

import android.app.Activity;
import android.content.Context;
import android.graphics.Color;
import android.hardware.display.DisplayManager;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * v1.3.0 Display & Pocket Touch Guard for Personal Edition Android (Moonlight Stream):
 * 1. Automatically dims phone hardware backlight (screenBrightness = 0.01f) on stream start
 *    and restores original brightness on stream exit, without darkening AR glasses output.
 * 2. Sends periodic authenticated /phud/ping keepalives while streaming and immediate
 *    CLIENT_DISCONNECT upon stream stop so Mac PocketHUD auto-blackouts & restores brightness.
 * 3. Monitors DisplayManager so unplugging AR glasses automatically closes the stream cleanly.
 * 4. Provides a 100% transparent full-screen touch-absorbing pocket guard (long-press 1.5s to
 *    unlock, double-tap to send Right Option wake AI).
 */
public final class PocketHudDisplayGuard {
    private final Activity activity;
    private final String streamHost;
    private final String authToken;
    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private final AtomicBoolean active = new AtomicBoolean(false);

    private DisplayManager displayManager;
    private boolean hadExternalDisplay = false;
    private float savedWindowBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE;
    private boolean dimmedWindow = false;
    private Thread keepaliveThread;

    private FrameLayout touchLockView;
    private Runnable longPressUnlockRunnable;
    private long lastTapMs = 0L;

    private final DisplayManager.DisplayListener displayListener = new DisplayManager.DisplayListener() {
        @Override
        public void onDisplayAdded(int displayId) {
            if (displayId != Display.DEFAULT_DISPLAY) {
                hadExternalDisplay = true;
            }
        }

        @Override
        public void onDisplayRemoved(int displayId) {
            if (displayId != Display.DEFAULT_DISPLAY && hadExternalDisplay && active.get()) {
                hadExternalDisplay = false;
                uiHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        Toast.makeText(activity, "头显已拔出，正在自动断开并恢复双端亮度", Toast.LENGTH_SHORT).show();
                        activity.finish();
                    }
                });
            }
        }

        @Override
        public void onDisplayChanged(int displayId) {}
    };

    public PocketHudDisplayGuard(Activity activity, String streamHost) {
        this.activity = activity;
        this.streamHost = streamHost != null ? streamHost.trim() : "";
        this.authToken = PocketHudConfig.load(activity).getAuthToken();
    }

    public void onStreamStarted() {
        if (active.getAndSet(true)) {
            return;
        }
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                try {
                    WindowManager.LayoutParams lp = activity.getWindow().getAttributes();
                    savedWindowBrightness = lp.screenBrightness;
                    lp.screenBrightness = 0.01f;
                    activity.getWindow().setAttributes(lp);
                    dimmedWindow = true;
                } catch (Throwable ignored) {}

                displayManager = (DisplayManager) activity.getSystemService(Context.DISPLAY_SERVICE);
                if (displayManager != null) {
                    Display[] displays = displayManager.getDisplays();
                    hadExternalDisplay = displays != null && displays.length > 1;
                    displayManager.registerDisplayListener(displayListener, uiHandler);
                }
            }
        });

        keepaliveThread = new Thread(new Runnable() {
            @Override
            public void run() {
                while (active.get() && !Thread.currentThread().isInterrupted()) {
                    sendBrokerPingSync(streamHost, authToken);
                    try {
                        Thread.sleep(18000L);
                    } catch (InterruptedException e) {
                        break;
                    }
                }
            }
        }, "PocketHUD-StreamKeepalive");
        keepaliveThread.setDaemon(true);
        keepaliveThread.start();
    }

    public void onStreamStopped() {
        if (!active.getAndSet(false)) {
            return;
        }
        if (keepaliveThread != null) {
            keepaliveThread.interrupt();
            keepaliveThread = null;
        }
        sendBrokerCommandAsync(streamHost, authToken, "CLIENT_DISCONNECT");

        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                disengageTouchLock();
                if (displayManager != null) {
                    try {
                        displayManager.unregisterDisplayListener(displayListener);
                    } catch (Throwable ignored) {}
                    displayManager = null;
                }
                if (dimmedWindow) {
                    try {
                        WindowManager.LayoutParams lp = activity.getWindow().getAttributes();
                        lp.screenBrightness = savedWindowBrightness;
                        activity.getWindow().setAttributes(lp);
                    } catch (Throwable ignored) {}
                    dimmedWindow = false;
                }
            }
        });
    }

    public void toggleRemoteMacBlackout() {
        sendBrokerCommandAsync(streamHost, authToken, "TOGGLE_MAC_BLACKOUT");
    }

    public void engageTouchLock(final Runnable onDoubleTapWake) {
        if (touchLockView != null) {
            touchLockView.setVisibility(View.VISIBLE);
            return;
        }
        FrameLayout guard = new FrameLayout(activity);
        // Transparent so mirrored AR glasses continue showing the crisp 1080p/120fps Mac desktop!
        guard.setBackgroundColor(Color.TRANSPARENT);

        TextView badge = new TextView(activity);
        badge.setText("🛡️ 揣兜防误触已锁（双击唤醒AI · 长按 1.5s 解锁）");
        badge.setTextSize(11f);
        badge.setTextColor(0x66FFFFFF);
        badge.setPadding(24, 10, 24, 10);
        FrameLayout.LayoutParams bp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        bp.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
        bp.bottomMargin = 28;
        guard.addView(badge, bp);

        guard.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(View v, MotionEvent ev) {
                int act = ev.getActionMasked();
                if (act == MotionEvent.ACTION_DOWN) {
                    longPressUnlockRunnable = new Runnable() {
                        @Override
                        public void run() {
                            v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                            disengageTouchLock();
                        }
                    };
                    uiHandler.postDelayed(longPressUnlockRunnable, 1450L);
                } else if (act == MotionEvent.ACTION_UP || act == MotionEvent.ACTION_CANCEL) {
                    if (longPressUnlockRunnable != null) {
                        uiHandler.removeCallbacks(longPressUnlockRunnable);
                        longPressUnlockRunnable = null;
                    }
                    if (act == MotionEvent.ACTION_UP) {
                        long now = System.currentTimeMillis();
                        if (now - lastTapMs < 350L) {
                            v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                            if (onDoubleTapWake != null) {
                                onDoubleTapWake.run();
                            }
                            lastTapMs = 0L;
                        } else {
                            lastTapMs = now;
                        }
                    }
                }
                return true;
            }
        });

        activity.addContentView(guard, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        touchLockView = guard;
    }

    public void disengageTouchLock() {
        if (longPressUnlockRunnable != null) {
            uiHandler.removeCallbacks(longPressUnlockRunnable);
            longPressUnlockRunnable = null;
        }
        if (touchLockView != null) {
            touchLockView.setVisibility(View.GONE);
        }
    }

    private static String formatHost(String host) {
        if (host.contains(":") && !host.startsWith("[")) {
            return "[" + host + "]";
        }
        return host;
    }

    private static void sendBrokerPingSync(String host, String authToken) {
        if (host == null || host.isEmpty() || authToken == null || authToken.isEmpty()) return;
        HttpURLConnection conn = null;
        try {
            URL url = new URL("http://" + formatHost(host) + ":" + PocketHudConfig.AUTO_PAIR_PORT + "/phud/ping");
            conn = (HttpURLConnection) url.openConnection();
            conn.setConnectTimeout(1500);
            conn.setReadTimeout(1500);
            conn.setRequestMethod("GET");
            conn.setRequestProperty("X-PocketHUD-Auth", authToken);
            conn.getResponseCode();
        } catch (Throwable ignored) {
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    public static void sendBrokerCommandAsync(final String host, final String authToken, final String cmd) {
        if (host == null || host.isEmpty() || authToken == null || authToken.isEmpty()) return;
        new Thread(new Runnable() {
            @Override
            public void run() {
                HttpURLConnection conn = null;
                try {
                    URL url = new URL("http://" + formatHost(host) + ":" + PocketHudConfig.AUTO_PAIR_PORT + "/phud/key");
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setConnectTimeout(1800);
                    conn.setReadTimeout(1800);
                    conn.setRequestMethod("POST");
                    conn.setDoOutput(true);
                    conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
                    conn.setRequestProperty("X-PocketHUD-Auth", authToken);
                    byte[] body = ("{\"cmd\":\"" + cmd + "\"}").getBytes(StandardCharsets.UTF_8);
                    conn.setFixedLengthStreamingMode(body.length);
                    OutputStream os = conn.getOutputStream();
                    os.write(body);
                    os.flush();
                    os.close();
                    conn.getResponseCode();
                } catch (Throwable ignored) {
                } finally {
                    if (conn != null) conn.disconnect();
                }
            }
        }, "PocketHUD-BrokerCmd").start();
    }
}
