package com.pockethud.voice;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;

/**
 * Dual-Mode Mac Desktop Surface & Pure #000000 OLED Blackout Trackpad View:
 * - When blackoutTrackpadMode == true (automatically enabled when AR glasses Presentation is active):
 *   Phone screen renders pure #000000 OLED black with zero backlight glare while acting as a smooth
 *   Mac trackpad (1-finger move = cursor, tap = left click, 2-finger tap = right click, 2-finger drag = scroll).
 * - When blackoutTrackpadMode == false (handheld phone without glasses):
 *   Renders live Mac desktop with pinch-to-zoom (1.0x - 3.5x), 1-finger trackpad/pan, tap to click!
 */
public final class VncCanvasView extends View {
    private final Paint bmpPaint = new Paint(Paint.FILTER_BITMAP_FLAG);
    private final Paint cursorPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint hintPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF dstRect = new RectF();

    private boolean blackoutTrackpadMode = false;
    private float zoomScale = 1.0f;
    private float panX = 0f;
    private float panY = 0f;

    private float lastTouchX;
    private float lastTouchY;
    private float downTouchX;
    private float downTouchY;
    private long downTimeMs;
    private int maxPointersInGesture = 0;
    private float scrollAccumY = 0f;

    private final ScaleGestureDetector scaleDetector;

    public VncCanvasView(Context context) {
        super(context);
        setBackgroundColor(Color.BLACK);
        hintPaint.setColor(0x44FFFFFF);
        hintPaint.setTextAlign(Paint.Align.CENTER);
        hintPaint.setTextSize(13f * context.getResources().getDisplayMetrics().density);

        scaleDetector = new ScaleGestureDetector(context, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override
            public boolean onScale(ScaleGestureDetector detector) {
                if (blackoutTrackpadMode) return false;
                zoomScale = Math.max(1.0f, Math.min(3.5f, zoomScale * detector.getScaleFactor()));
                if (zoomScale <= 1.02f) {
                    zoomScale = 1.0f;
                    panX = 0f;
                    panY = 0f;
                }
                invalidate();
                return true;
            }
        });
    }

    public void setBlackoutTrackpadMode(boolean enabled) {
        if (this.blackoutTrackpadMode != enabled) {
            this.blackoutTrackpadMode = enabled;
            invalidate();
        }
    }

    public boolean isBlackoutTrackpadMode() {
        return blackoutTrackpadMode;
    }

    private void computeDestRect(int vw, int vh) {
        VncDesktopController ctrl = VncDesktopController.get();
        int fw = Math.max(1, ctrl.getFbWidth());
        int fh = Math.max(1, ctrl.getFbHeight());
        float baseScale = Math.min((float) vw / fw, (float) vh / fh) * zoomScale;
        float dw = fw * baseScale;
        float dh = fh * baseScale;

        float maxPanX = Math.max(0f, (dw - vw) * 0.5f);
        float maxPanY = Math.max(0f, (dh - vh) * 0.5f);
        panX = Math.max(-maxPanX, Math.min(maxPanX, panX));
        panY = Math.max(-maxPanY, Math.min(maxPanY, panY));

        float left = (vw - dw) * 0.5f + panX;
        float top = (vh - dh) * 0.5f + panY;
        dstRect.set(left, top, left + dw, top + dh);
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        canvas.drawColor(Color.BLACK);

        VncDesktopController ctrl = VncDesktopController.get();
        if (!ctrl.isConnected()) {
            if (VoiceDuplexService.isSessionConnected()) {
                float d = getResources().getDisplayMetrics().density;
                float by = getHeight() - 96f * d;
                canvas.drawText("🕹️ 远程触控板已接通 (:48020) · 配合飞书会议投屏使用", getWidth() * 0.5f, by, hintPaint);
                canvas.drawText("单指滑动移鼠标 · 单击左键 · 双指轻点右键 · 双指上下滚轮", getWidth() * 0.5f, by + 22f * d, hintPaint);
            } else {
                String msg = ctrl.isConnecting() ? "正在连接 Mac 屏幕共享并自动验证锁屏密码..." : ctrl.getLastError();
                if (msg != null && !msg.isEmpty()) {
                    canvas.drawText(msg, getWidth() * 0.5f, getHeight() * 0.5f, hintPaint);
                }
            }
            return;
        }

        if (blackoutTrackpadMode) {
            // Pure #000000 OLED trackpad mode (glasses display the desktop independently)
            float cy = getHeight() * 0.48f;
            canvas.drawText("🕶️ 眼镜独立显示桌面中 · 手机纯黑触控板", getWidth() * 0.5f, cy, hintPaint);
            canvas.drawText("单指滑动移鼠标 · 单击左键 · 双指轻点右键 · 双指上下滚轮", getWidth() * 0.5f, cy + 28f * getResources().getDisplayMetrics().density, hintPaint);
            return;
        }

        if (!ctrl.hasFirstFrame()) {
            canvas.drawText("🟢 已通过认证，正在加载 Mac 高清桌面首帧...", getWidth() * 0.5f, getHeight() * 0.5f, hintPaint);
            return;
        }

        computeDestRect(getWidth(), getHeight());
        ctrl.drawCurrentFrame(canvas, dstRect, bmpPaint, cursorPaint);
    }

    @Override
    public boolean onTouchEvent(MotionEvent ev) {
        scaleDetector.onTouchEvent(ev);
        VncDesktopController ctrl = VncDesktopController.get();
        boolean vncReady = ctrl.isConnected();
        boolean voiceBridgeTrackpad = !vncReady && VoiceDuplexService.isSessionConnected();
        if (!vncReady && !voiceBridgeTrackpad) return true;

        int action = ev.getActionMasked();
        int pCount = ev.getPointerCount();
        maxPointersInGesture = Math.max(maxPointersInGesture, pCount);

        if (action == MotionEvent.ACTION_DOWN) {
            maxPointersInGesture = 1;
            downTouchX = lastTouchX = ev.getX();
            downTouchY = lastTouchY = ev.getY();
            downTimeMs = System.currentTimeMillis();
            scrollAccumY = 0f;
            return true;
        }

        if (action == MotionEvent.ACTION_POINTER_DOWN) {
            if (ev.getPointerCount() >= 2) {
                lastTouchX = (ev.getX(0) + ev.getX(1)) * 0.5f;
                lastTouchY = (ev.getY(0) + ev.getY(1)) * 0.5f;
            }
            return true;
        }

        if (action == MotionEvent.ACTION_MOVE) {
            if (pCount >= 2) {
                float mx = (ev.getX(0) + ev.getX(1)) * 0.5f;
                float my = (ev.getY(0) + ev.getY(1)) * 0.5f;
                float dy = my - lastTouchY;
                float dx = mx - lastTouchX;
                lastTouchX = mx;
                lastTouchY = my;

                if (vncReady && !blackoutTrackpadMode && zoomScale > 1.03f && !scaleDetector.isInProgress()) {
                    panX += dx;
                    panY += dy;
                    invalidate();
                } else if (!scaleDetector.isInProgress()) {
                    scrollAccumY += dy;
                    float stepPx = 26f * getResources().getDisplayMetrics().density;
                    while (Math.abs(scrollAccumY) >= stepPx) {
                        boolean up = scrollAccumY > 0;
                        if (vncReady) {
                            ctrl.scrollAtCurrentCursor(up);
                        } else {
                            VoiceDuplexService.sendShortcutToMac(up ? "MOUSE_CLICK:4" : "MOUSE_CLICK:5");
                        }
                        scrollAccumY += up ? -stepPx : stepPx;
                    }
                }
            } else if (pCount == 1 && maxPointersInGesture == 1) {
                float x = ev.getX();
                float y = ev.getY();
                float dx = x - lastTouchX;
                float dy = y - lastTouchY;
                lastTouchX = x;
                lastTouchY = y;
                float density = getResources().getDisplayMetrics().density;
                float sens = 1.65f / Math.max(1f, density * 0.55f);
                if (vncReady) {
                    ctrl.moveCursorRelative(dx, dy, sens);
                    if (!blackoutTrackpadMode) invalidate();
                } else {
                    int mdx = Math.round(dx * sens * 1.35f);
                    int mdy = Math.round(dy * sens * 1.35f);
                    if (mdx != 0 || mdy != 0) {
                        VoiceDuplexService.sendShortcutToMac("MOUSE_REL:" + mdx + "," + mdy);
                    }
                }
            }
            return true;
        }

        if (action == MotionEvent.ACTION_UP) {
            long elapsed = System.currentTimeMillis() - downTimeMs;
            float moveDist = (float) Math.hypot(ev.getX() - downTouchX, ev.getY() - downTouchY);
            float tapSlop = 14f * getResources().getDisplayMetrics().density;

            if (elapsed < 280L && moveDist < tapSlop) {
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                if (maxPointersInGesture == 2) {
                    if (vncReady) {
                        ctrl.clickAtCurrentCursor(4);
                    } else {
                        VoiceDuplexService.sendShortcutToMac("MOUSE_CLICK:2");
                    }
                } else if (maxPointersInGesture == 1) {
                    if (vncReady) {
                        if (!blackoutTrackpadMode) {
                            computeDestRect(getWidth(), getHeight());
                            if (dstRect.contains(ev.getX(), ev.getY()) && dstRect.width() > 1f && dstRect.height() > 1f) {
                                float nx = (ev.getX() - dstRect.left) / dstRect.width();
                                float ny = (ev.getY() - dstRect.top) / dstRect.height();
                                ctrl.moveCursorAbsoluteAndClick(nx, ny, 1);
                                maxPointersInGesture = 0;
                                return true;
                            }
                        }
                        ctrl.clickAtCurrentCursor(1);
                    } else {
                        VoiceDuplexService.sendShortcutToMac("MOUSE_CLICK:1");
                    }
                }
            }
            maxPointersInGesture = 0;
            return true;
        }

        if (action == MotionEvent.ACTION_CANCEL) {
            maxPointersInGesture = 0;
        }
        return true;
    }
}
