package com.pockethud.voice;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RadialGradient;
import android.graphics.RectF;
import android.graphics.Shader;
import android.os.Build;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;

/**
 * Dual-Mode Mac Desktop Surface & Pure #000000 Spatial OLED Trackpad View:
 * - When blackoutTrackpadMode == true (automatically enabled when AR glasses Presentation is active):
 *   Phone screen renders pure #000000 OLED black with subtle Spatial Corner Brackets while acting as a smooth
 *   Mac trackpad (1-finger move = cursor, tap = left click, 2-finger tap = right click, 2-finger drag = scroll).
 * - When blackoutTrackpadMode == false (handheld phone without glasses):
 *   Renders live Mac desktop with pinch-to-zoom (1.0x - 3.5x), 1-finger trackpad/pan, tap to click.
 */
public final class VncCanvasView extends View {
    private final Paint bmpPaint = new Paint(Paint.FILTER_BITMAP_FLAG);
    private final Paint cursorPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint titlePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint hintPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint bracketPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glideRingPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glideDotPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path bracketPath = new Path();
    private final RectF dstRect = new RectF();

    private boolean blackoutTrackpadMode = false;
    private float zoomScale = 1.0f;
    private float panX = 0f;
    private float panY = 0f;
    private Runnable onZoomChangedListener = null;

    private float lastTouchX;
    private float lastTouchY;
    private float downTouchX;
    private float downTouchY;
    private long downTimeMs;
    private int maxPointersInGesture = 0;
    private float scrollAccumY = 0f;
    private boolean touchGliding = false;

    private final ScaleGestureDetector scaleDetector;

    public VncCanvasView(Context context) {
        super(context);
        setBackgroundColor(Color.BLACK);
        float d = context.getResources().getDisplayMetrics().density;

        titlePaint.setColor(0x3D94A3B8);
        titlePaint.setTextAlign(Paint.Align.CENTER);
        titlePaint.setFakeBoldText(true);
        titlePaint.setTextSize(12.5f * d);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            titlePaint.setLetterSpacing(0.14f);
        }

        hintPaint.setColor(0x3394A3B8);
        hintPaint.setTextAlign(Paint.Align.CENTER);
        hintPaint.setTextSize(11.5f * d);

        bracketPaint.setStyle(Paint.Style.STROKE);
        bracketPaint.setStrokeCap(Paint.Cap.ROUND);
        bracketPaint.setStrokeJoin(Paint.Join.ROUND);
        bracketPaint.setStrokeWidth(1.5f * d);
        bracketPaint.setColor(0x2E38BDF8);

        glideRingPaint.setStyle(Paint.Style.FILL);
        glideDotPaint.setStyle(Paint.Style.FILL);
        glideDotPaint.setColor(0xCC5EEAD4);

        scaleDetector = new ScaleGestureDetector(context, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override
            public boolean onScale(ScaleGestureDetector detector) {
                if (blackoutTrackpadMode) return false;
                float prev = zoomScale;
                zoomScale = Math.max(1.0f, Math.min(3.5f, zoomScale * detector.getScaleFactor()));
                if (zoomScale <= 1.02f) {
                    zoomScale = 1.0f;
                    panX = 0f;
                    panY = 0f;
                }
                if (Math.abs(zoomScale - prev) > 0.005f && onZoomChangedListener != null) {
                    onZoomChangedListener.run();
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

    public float getZoomScale() {
        return zoomScale;
    }

    public void resetZoom() {
        zoomScale = 1.0f;
        panX = 0f;
        panY = 0f;
        if (onZoomChangedListener != null) {
            onZoomChangedListener.run();
        }
        invalidate();
    }

    public void setOnZoomChangedListener(Runnable listener) {
        this.onZoomChangedListener = listener;
    }

    private void drawSpatialCornerBrackets(Canvas canvas, int vw, int vh) {
        float d = getResources().getDisplayMetrics().density;
        float left = 18f * d;
        float right = vw - 18f * d;
        float top = 62f * d;
        float bottom = vh - 86f * d;
        if (right - left < 80f * d || bottom - top < 80f * d) return;

        float len = 18f * d;
        float r = 8f * d;
        bracketPath.reset();
        // Top-Left
        bracketPath.moveTo(left, top + len);
        bracketPath.lineTo(left, top + r);
        bracketPath.quadTo(left, top, left + r, top);
        bracketPath.lineTo(left + len, top);
        // Top-Right
        bracketPath.moveTo(right - len, top);
        bracketPath.lineTo(right - r, top);
        bracketPath.quadTo(right, top, right, top + r);
        bracketPath.lineTo(right, top + len);
        // Bottom-Left
        bracketPath.moveTo(left, bottom - len);
        bracketPath.lineTo(left, bottom - r);
        bracketPath.quadTo(left, bottom, left + r, bottom);
        bracketPath.lineTo(left + len, bottom);
        // Bottom-Right
        bracketPath.moveTo(right - len, bottom);
        bracketPath.lineTo(right - r, bottom);
        bracketPath.quadTo(right, bottom, right, bottom - r);
        bracketPath.lineTo(right, bottom - len);

        canvas.drawPath(bracketPath, bracketPaint);
    }

    private void drawGlideIndicatorIfNeeded(Canvas canvas) {
        if (!touchGliding) return;
        float d = getResources().getDisplayMetrics().density;
        float radius = 22f * d;
        glideRingPaint.setShader(new RadialGradient(
                lastTouchX,
                lastTouchY,
                radius,
                new int[]{0x422DD4BF, 0x1238BDF8, 0x00000000},
                new float[]{0.08f, 0.55f, 1.0f},
                Shader.TileMode.CLAMP));
        canvas.drawCircle(lastTouchX, lastTouchY, radius, glideRingPaint);
        canvas.drawCircle(lastTouchX, lastTouchY, 3.8f * d, glideDotPaint);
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

        float d = getResources().getDisplayMetrics().density;
        VncDesktopController ctrl = VncDesktopController.get();
        if (!ctrl.isConnected()) {
            if (VoiceDuplexService.isSessionConnected()) {
                drawSpatialCornerBrackets(canvas, getWidth(), getHeight());
                float cy = getHeight() * 0.46f;
                canvas.drawText("SPATIAL OLED TRACKPAD", getWidth() * 0.5f, cy, titlePaint);
                canvas.drawText("全双工语音与纯黑触控已接通", getWidth() * 0.5f, cy + 24f * d, hintPaint);
                canvas.drawText("单指移鼠 · 轻点左键 · 双指轻点右键 · 双指滚轮", getWidth() * 0.5f, cy + 44f * d, hintPaint);
                drawGlideIndicatorIfNeeded(canvas);
            } else {
                String msg = ctrl.isConnecting() ? "正在连接办公 Mac 并验证锁屏密码..." : ctrl.getLastError();
                if (msg != null && !msg.isEmpty()) {
                    canvas.drawText(msg, getWidth() * 0.5f, getHeight() * 0.5f, hintPaint);
                }
            }
            return;
        }

        if (blackoutTrackpadMode) {
            drawSpatialCornerBrackets(canvas, getWidth(), getHeight());
            float cy = getHeight() * 0.46f;
            canvas.drawText("SPATIAL OLED TRACKPAD", getWidth() * 0.5f, cy, titlePaint);
            String sub = ctrl.isPresentationShowing()
                    ? "眼镜独立显示桌面中 · 手机盲操触控板"
                    : "纯黑无背光触控板 · 节能防窥模式";
            canvas.drawText(sub, getWidth() * 0.5f, cy + 24f * d, hintPaint);
            canvas.drawText("单指移鼠 · 轻点左键 · 双指轻点右键 · 双指滚轮", getWidth() * 0.5f, cy + 44f * d, hintPaint);
            drawGlideIndicatorIfNeeded(canvas);
            return;
        }

        if (!ctrl.hasFirstFrame()) {
            canvas.drawText("已通过安全认证，正在加载 Mac 桌面首帧...", getWidth() * 0.5f, getHeight() * 0.5f, hintPaint);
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
            touchGliding = blackoutTrackpadMode || voiceBridgeTrackpad;
            if (touchGliding) invalidate();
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
                    if (touchGliding) invalidate();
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
                    invalidate();
                } else {
                    int mdx = Math.round(dx * sens * 1.35f);
                    int mdy = Math.round(dy * sens * 1.35f);
                    if (mdx != 0 || mdy != 0) {
                        VoiceDuplexService.sendShortcutToMac("MOUSE_REL:" + mdx + "," + mdy);
                    }
                    if (touchGliding) invalidate();
                }
            }
            return true;
        }

        if (action == MotionEvent.ACTION_UP) {
            if (touchGliding) {
                touchGliding = false;
                invalidate();
            }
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
            if (touchGliding) {
                touchGliding = false;
                invalidate();
            }
            maxPointersInGesture = 0;
        }
        return true;
    }
}
