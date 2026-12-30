package com.pockethud.voice;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.hardware.usb.UsbManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputType;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicLong;

public class VoiceMainActivity extends Activity implements VncDesktopController.UiListener {
    private static final int REQ_PERMS = 2901;
    private static final int REQ_SAVE_EYE = 2902;

    private boolean canSaveEye() {
        if (Build.VERSION.SDK_INT >= 29 ||
                checkSelfPermission("android.permission.WRITE_EXTERNAL_STORAGE") == PackageManager.PERMISSION_GRANTED) return true;
        requestPermissions(new String[]{"android.permission.WRITE_EXTERNAL_STORAGE"}, REQ_SAVE_EYE);
        return false;
    }
    public static final String DEFERRED_FGS_CONNECT_HINT = "权限已授予，请点击连接按钮启动服务";

    /**
     * Precision 24x24 optical-grid vector icon view using 1.75dp anti-aliased ROUND stroke/join.
     * Replaces all system/color emojis across ARMux Android UI for 100% consistent Spatial Obsidian craft.
     */
    public static final class SpatialIconView extends View {
        public enum Icon {
            BRAND_A,
            GEAR,
            ARROW_UP,
            ARROW_DOWN,
            MIC,
            MIC_OFF,
            WAKE_STAR_WING,
            STOP_SQUARE,
            KEYBOARD,
            LOCK,
            UNLOCK,
            TRACKPAD,
            DISPLAY,
            ZOOM_RESET,
            POWER_DISCONNECT,
            CAMERA,
            VIDEO,
            WAVE,
            CORNER_PIP,
            FOCUS_EXPAND
        }

        private Icon icon;
        private int iconColor;
        private int accentColor;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path path = new Path();
        private final RectF oval = new RectF();

        public SpatialIconView(Activity ctx, Icon icon, int iconColor) {
            this(ctx, icon, iconColor, 0);
        }

        public SpatialIconView(Activity ctx, Icon icon, int iconColor, int accentColor) {
            super(ctx);
            this.icon = icon;
            this.iconColor = iconColor;
            this.accentColor = accentColor;
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeJoin(Paint.Join.ROUND);
        }

        public void setIcon(Icon next) {
            if (this.icon != next) {
                this.icon = next;
                invalidate();
            }
        }

        public void setIconColor(int color) {
            if (this.iconColor != color) {
                this.iconColor = color;
                invalidate();
            }
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            int vw = getWidth();
            int vh = getHeight();
            if (vw <= 0 || vh <= 0 || icon == null) return;

            float s = Math.min(vw, vh) / 24f;
            float ox = (vw - 24f * s) * 0.5f;
            float oy = (vh - 24f * s) * 0.5f;
            float d = getResources().getDisplayMetrics().density;
            float sw = (1.75f * d) / Math.max(0.01f, s);

            canvas.save();
            canvas.translate(ox, oy);
            canvas.scale(s, s);

            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(sw);
            paint.setColor(iconColor);

            switch (icon) {
                case BRAND_A: {
                    paint.setStrokeWidth(sw * 1.15f);
                    // Left wing tail peeking from behind left leg
                    paint.setColor(accentColor != 0 ? accentColor : iconColor);
                    canvas.drawLine(2.6f, 16.0f, 4.3f, 15.0f, paint);

                    // Interlocked "A" arch (left leg + apex + upper-right leg, then lower-right leg below wing gap)
                    paint.setColor(iconColor);
                    path.reset();
                    path.moveTo(5.4f, 19.3f);
                    path.quadTo(9.6f, 4.2f, 12.0f, 4.2f);
                    path.quadTo(13.8f, 4.2f, 15.6f, 9.5f);
                    canvas.drawPath(path, paint);
                    canvas.drawLine(17.5f, 15.5f, 18.7f, 19.3f, paint);

                    // Sweeping cyan-sapphire wing passing over right leg
                    paint.setColor(accentColor != 0 ? accentColor : iconColor);
                    path.reset();
                    path.moveTo(10.1f, 13.6f);
                    path.quadTo(15.4f, 11.8f, 21.3f, 12.3f);
                    canvas.drawPath(path, paint);
                    break;
                }
                case GEAR: {
                    path.reset();
                    int teeth = 8;
                    float cx = 12f, cy = 12f;
                    float rInner = 6.55f, rOuter = 8.95f;
                    for (int i = 0; i < teeth; i++) {
                        double base = i * (Math.PI * 2.0 / teeth);
                        double a0 = base - 0.22;
                        double a1 = base - 0.13;
                        double a2 = base + 0.13;
                        double a3 = base + 0.22;
                        float x0 = cx + (float) (rInner * Math.cos(a0));
                        float y0 = cy + (float) (rInner * Math.sin(a0));
                        float x1 = cx + (float) (rOuter * Math.cos(a1));
                        float y1 = cy + (float) (rOuter * Math.sin(a1));
                        float x2 = cx + (float) (rOuter * Math.cos(a2));
                        float y2 = cy + (float) (rOuter * Math.sin(a2));
                        float x3 = cx + (float) (rInner * Math.cos(a3));
                        float y3 = cy + (float) (rInner * Math.sin(a3));
                        if (i == 0) path.moveTo(x0, y0);
                        else path.lineTo(x0, y0);
                        path.lineTo(x1, y1);
                        path.lineTo(x2, y2);
                        path.lineTo(x3, y3);
                    }
                    path.close();
                    canvas.drawPath(path, paint);
                    canvas.drawCircle(12f, 12f, 3.0f, paint);
                    break;
                }
                case ARROW_UP: {
                    canvas.drawLine(12f, 19.0f, 12f, 5.2f, paint);
                    path.reset();
                    path.moveTo(6.8f, 10.4f);
                    path.lineTo(12f, 5.2f);
                    path.lineTo(17.2f, 10.4f);
                    canvas.drawPath(path, paint);
                    break;
                }
                case ARROW_DOWN: {
                    canvas.drawLine(12f, 5.0f, 12f, 18.8f, paint);
                    path.reset();
                    path.moveTo(6.8f, 13.6f);
                    path.lineTo(12f, 18.8f);
                    path.lineTo(17.2f, 13.6f);
                    canvas.drawPath(path, paint);
                    break;
                }
                case MIC: {
                    oval.set(9.1f, 3.5f, 14.9f, 13.2f);
                    canvas.drawRoundRect(oval, 2.9f, 2.9f, paint);
                    oval.set(5.9f, 7.0f, 18.1f, 16.8f);
                    canvas.drawArc(oval, 0f, 180f, false, paint);
                    canvas.drawLine(12f, 16.8f, 12f, 20.4f, paint);
                    canvas.drawLine(8.8f, 20.4f, 15.2f, 20.4f, paint);
                    break;
                }
                case MIC_OFF: {
                    oval.set(9.1f, 3.5f, 14.9f, 13.2f);
                    canvas.drawRoundRect(oval, 2.9f, 2.9f, paint);
                    oval.set(5.9f, 7.0f, 18.1f, 16.8f);
                    canvas.drawArc(oval, 15f, 150f, false, paint);
                    canvas.drawLine(12f, 16.8f, 12f, 20.4f, paint);
                    canvas.drawLine(8.8f, 20.4f, 15.2f, 20.4f, paint);
                    canvas.drawLine(4.3f, 4.3f, 19.7f, 19.7f, paint);
                    break;
                }
                case WAKE_STAR_WING: {
                    path.reset();
                    path.moveTo(12.0f, 3.3f);
                    path.quadTo(12.45f, 7.75f, 16.9f, 8.2f);
                    path.quadTo(12.45f, 8.65f, 12.0f, 13.1f);
                    path.quadTo(11.55f, 8.65f, 7.1f, 8.2f);
                    path.quadTo(11.55f, 7.75f, 12.0f, 3.3f);
                    path.close();
                    canvas.drawPath(path, paint);

                    path.reset();
                    path.moveTo(4.2f, 18.8f);
                    path.cubicTo(8.5f, 15.6f, 15.2f, 14.7f, 20.2f, 16.0f);
                    canvas.drawPath(path, paint);
                    break;
                }
                case STOP_SQUARE: {
                    oval.set(6.2f, 6.2f, 17.8f, 17.8f);
                    canvas.drawRoundRect(oval, 3.0f, 3.0f, paint);
                    break;
                }
                case KEYBOARD: {
                    oval.set(3.0f, 5.5f, 21.0f, 18.5f);
                    canvas.drawRoundRect(oval, 2.8f, 2.8f, paint);
                    float[] cols = new float[]{6.8f, 10.3f, 13.7f, 17.2f};
                    for (float x : cols) {
                        canvas.drawLine(x - 0.35f, 9.6f, x + 0.35f, 9.6f, paint);
                        canvas.drawLine(x - 0.35f, 12.6f, x + 0.35f, 12.6f, paint);
                    }
                    canvas.drawLine(8.2f, 15.6f, 15.8f, 15.6f, paint);
                    break;
                }
                case LOCK: {
                    oval.set(5.6f, 10.8f, 18.4f, 20.2f);
                    canvas.drawRoundRect(oval, 2.6f, 2.6f, paint);
                    path.reset();
                    path.moveTo(8.3f, 10.8f);
                    path.lineTo(8.3f, 7.6f);
                    oval.set(8.3f, 3.9f, 15.7f, 11.3f);
                    path.arcTo(oval, 180f, 180f, false);
                    path.lineTo(15.7f, 10.8f);
                    canvas.drawPath(path, paint);
                    canvas.drawLine(12.0f, 14.4f, 12.0f, 16.6f, paint);
                    break;
                }
                case UNLOCK: {
                    oval.set(5.6f, 10.8f, 18.4f, 20.2f);
                    canvas.drawRoundRect(oval, 2.6f, 2.6f, paint);
                    path.reset();
                    path.moveTo(8.3f, 10.8f);
                    path.lineTo(8.3f, 7.4f);
                    oval.set(8.3f, 3.7f, 15.7f, 11.1f);
                    path.arcTo(oval, 180f, 145f, false);
                    canvas.drawPath(path, paint);
                    canvas.drawLine(12.0f, 14.4f, 12.0f, 16.6f, paint);
                    break;
                }
                case TRACKPAD: {
                    oval.set(3.5f, 4.8f, 20.5f, 19.2f);
                    canvas.drawRoundRect(oval, 3.0f, 3.0f, paint);
                    canvas.drawLine(3.8f, 14.8f, 20.2f, 14.8f, paint);
                    canvas.drawLine(12.0f, 14.8f, 12.0f, 18.9f, paint);
                    break;
                }
                case DISPLAY: {
                    oval.set(3.2f, 4.5f, 20.8f, 15.8f);
                    canvas.drawRoundRect(oval, 2.4f, 2.4f, paint);
                    canvas.drawLine(12.0f, 15.8f, 12.0f, 19.5f, paint);
                    canvas.drawLine(8.2f, 19.5f, 15.8f, 19.5f, paint);
                    break;
                }
                case ZOOM_RESET: {
                    canvas.drawCircle(10.5f, 10.5f, 5.6f, paint);
                    canvas.drawLine(14.6f, 14.6f, 19.6f, 19.6f, paint);
                    canvas.drawLine(8.3f, 10.5f, 12.7f, 10.5f, paint);
                    break;
                }
                case POWER_DISCONNECT: {
                    oval.set(5.3f, 5.9f, 18.7f, 19.3f);
                    canvas.drawArc(oval, -52f, 284f, false, paint);
                    canvas.drawLine(12.0f, 4.2f, 12.0f, 11.6f, paint);
                    break;
                }
                case CAMERA: {
                    oval.set(3.2f, 7.2f, 20.8f, 19.2f);
                    canvas.drawRoundRect(oval, 2.6f, 2.6f, paint);
                    path.reset();
                    path.moveTo(8.2f, 7.2f);
                    path.lineTo(9.6f, 4.8f);
                    path.lineTo(14.4f, 4.8f);
                    path.lineTo(15.8f, 7.2f);
                    canvas.drawPath(path, paint);
                    canvas.drawCircle(12.0f, 13.2f, 3.2f, paint);
                    break;
                }
                case VIDEO: {
                    oval.set(2.8f, 6.4f, 15.6f, 17.6f);
                    canvas.drawRoundRect(oval, 2.5f, 2.5f, paint);
                    path.reset();
                    path.moveTo(15.6f, 10.2f);
                    path.lineTo(21.2f, 7.2f);
                    path.lineTo(21.2f, 16.8f);
                    path.lineTo(15.6f, 13.8f);
                    path.close();
                    canvas.drawPath(path, paint);
                    break;
                }
                case WAVE: {
                    canvas.drawLine(5.0f, 9.8f, 5.0f, 14.2f, paint);
                    canvas.drawLine(8.5f, 6.6f, 8.5f, 17.4f, paint);
                    canvas.drawLine(12.0f, 4.2f, 12.0f, 19.8f, paint);
                    canvas.drawLine(15.5f, 7.2f, 15.5f, 16.8f, paint);
                    canvas.drawLine(19.0f, 9.8f, 19.0f, 14.2f, paint);
                    break;
                }
                case CORNER_PIP: {
                    oval.set(3.2f, 5.0f, 20.8f, 19.0f);
                    canvas.drawRoundRect(oval, 2.5f, 2.5f, paint);
                    oval.set(12.2f, 7.0f, 18.8f, 11.8f);
                    canvas.drawRoundRect(oval, 1.4f, 1.4f, paint);
                    break;
                }
                case FOCUS_EXPAND: {
                    path.reset();
                    path.moveTo(3.8f, 8.8f); path.lineTo(3.8f, 4.2f); path.lineTo(8.4f, 4.2f);
                    path.moveTo(15.6f, 4.2f); path.lineTo(20.2f, 4.2f); path.lineTo(20.2f, 8.8f);
                    path.moveTo(3.8f, 15.2f); path.lineTo(3.8f, 19.8f); path.lineTo(8.4f, 19.8f);
                    path.moveTo(15.6f, 19.8f); path.lineTo(20.2f, 19.8f); path.lineTo(20.2f, 15.2f);
                    canvas.drawPath(path, paint);
                    break;
                }
            }

            canvas.restore();
        }
    }

    private ScrollView setupScrollView;
    private LinearLayout setupCard;
    private EditText codeInput;
    private EditText macPassInput;
    private CheckBox rememberPassCheck;
    private Button primaryConnectBtn;
    private TextView headerVersionCapsule;
    private LinearLayout updateBannerRow;
    private SpatialIconView updateBannerIcon;
    private TextView updateBannerText;
    private TextView statusView;

    private FrameLayout workspaceLayer;
    private VncCanvasView vncCanvas;
    private LinearLayout topAreaCol;
    private LinearLayout bottomDock;
    private View statusDot;
    private TextView hudTopBadge;
    private LinearLayout zoomResetPill;
    private TextView zoomResetLabel;
    private LinearLayout captureMenuPill;
    private SpatialIconView captureMenuIcon;
    private TextView captureMenuLabel;
    private LinearLayout capturePopoverPanel;
    private boolean capturePopoverVisible = false;
    private final Runnable autoDismissCapturePopoverRunnable = new Runnable() {
        @Override
        public void run() {
            if (capturePopoverVisible) {
                capturePopoverVisible = false;
                refreshUiState();
            }
        }
    };
    private LinearLayout screenModePill;
    private SpatialIconView screenModeIcon;
    private TextView screenModeLabel;
    private TextView workspaceWarnBanner;

    private LinearLayout micTile;
    private SpatialIconView micTileIcon;
    private TextView micTileLabel;

    private LinearLayout wakeTile;
    private SpatialIconView wakeTileIcon;
    private TextView wakeTileLabel;

    private LinearLayout kbdTile;
    private SpatialIconView kbdTileIcon;
    private TextView kbdTileLabel;

    private LinearLayout holdTalkTile;
    private SpatialIconView holdTalkTileIcon;
    private TextView holdTalkTileLabel;
    private boolean usbReceiverRegistered = false;

    private FrameLayout inAppLockOverlay;
    private LinearLayout sameSpotUnlockTile;

    private boolean windowDimmed = false;
    private boolean manualPhoneBlackout = false;
    private boolean keyboardDialogShowing = false;
    private AppUpdateManager.ReleaseInfo pendingReleaseInfo = null;
    private String customMacUser = "bytedance";
    private boolean requestedOptionalPermsOnce = false;

    private String pendingDeepLinkRaw = null;
    private String pendingDeepLinkDisplayCode = null;
    private boolean showingDeepLinkPromptBanner = false;
    private VoiceCodeConfig autoFilledPasswordTarget = null;
    private boolean suppressInputWatchers = false;
    private boolean isActivityInForeground = false;
    private long pendingPermConnectEpoch = 0L;
    private final AtomicLong uiConfigEpoch = new AtomicLong(1L);

    private Object backCallbackObj = null;
    private boolean backCallbackRegistered = false;

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private Runnable inAppUnlockRunnable;
    private Runnable pendingPocketTapActionRunnable;
    private int pocketTapCount = 0;
    private long lastPocketTapUpMs = 0L;
    private float lockTouchDownX = 0f;
    private float lockTouchDownY = 0f;
    private long lockTouchDownMs = 0L;
    private boolean lockTouchMultiPointer = false;
    private boolean lockTouchMovedBeyondSlop = false;

    private final VoiceDictationCoordinator.UiObserver dictationUiObserver = new VoiceDictationCoordinator.UiObserver() {
        @Override
        public void onDictationStateChanged(final boolean active, final String modeBadge, final String liveText, final String releaseHint) {
            uiHandler.post(new Runnable() {
                @Override
                public void run() {
                    VncDesktopController.get().updateHudDictationOverlay(active, modeBadge, liveText, releaseHint);
                    refreshUiState();
                }
            });
        }

        @Override
        public void onDictationToast(final String message, final boolean openHeadsetKeyboard) {
            uiHandler.post(new Runnable() {
                @Override
                public void run() {
                    if (openHeadsetKeyboard && isAnySessionActive()) {
                        VncDesktopController.get().setHeadsetKeyboardVisible(true);
                    }
                    VncDesktopController.get().showHudToast(message);
                    if (!isFinishing() && !isDestroyed()) {
                        Toast.makeText(VoiceMainActivity.this, message, Toast.LENGTH_SHORT).show();
                    }
                    refreshUiState();
                }
            });
        }
    };

    private final XrealEyeCameraController.Listener eyeUiListener = new XrealEyeCameraController.Listener() {
        @Override
        public void onEyeStateChanged(boolean eyeAvailable, boolean recording, int recordingSeconds) {
            VncDesktopController.get().updateHudMrRecordingState(recording, recordingSeconds);
            refreshUiState();
        }

        @Override
        public void onEyeToast(String message) {
            VncDesktopController.get().showHudToast(message);
            if (!isFinishing() && !isDestroyed()) {
                Toast.makeText(VoiceMainActivity.this, message, Toast.LENGTH_SHORT).show();
            }
            refreshUiState();
        }
    };

    private final BroadcastReceiver usbAttachReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            XrealEyeCameraController.get().refreshAvailabilityAsync(VoiceMainActivity.this, true);
        }
    };

    private final Runnable pollUiRunnable = new Runnable() {
        @Override
        public void run() {
            if (isAnySessionActive()) {
                XrealEyeCameraController.get().refreshAvailabilityAsync(VoiceMainActivity.this, false);
            }
            refreshUiState();
            uiHandler.postDelayed(this, 600);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                getWindow().setDecorFitsSystemWindows(false);
            } catch (Throwable ignored) {}
        }
        buildUi();
        setupPredictiveBackGuardIfSupported();
        handleIntentLink(getIntent());
        checkGithubUpdateSilently(false);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIntentLink(intent);
    }

    @Override
    protected void onStart() {
        super.onStart();
        isActivityInForeground = true;
        VncDesktopController.get().attachUi(this, this);
        VoiceDictationCoordinator.get().attachUi(this, dictationUiObserver);
        XrealEyeCameraController.get().attach(eyeUiListener, new XrealEyeCameraController.DesktopFrameProvider() {
            @Override
            public Bitmap copyCurrentDesktopBitmap() {
                return VncDesktopController.get().renderEyeWorkspaceBitmap();
            }
        });
        registerUsbReceiverSafely();
        XrealEyeCameraController.get().refreshAvailabilityAsync(this, true);
    }

    @Override
    protected void onResume() {
        super.onResume();
        isActivityInForeground = true;
        VncDesktopController.get().attachUi(this, this);
        VoiceDictationCoordinator.get().attachUi(this, dictationUiObserver);
        uiHandler.post(pollUiRunnable);
    }

    @Override
    protected void onPause() {
        uiHandler.removeCallbacks(pollUiRunnable);
        VoiceDictationCoordinator.get().cancelHold();
        XrealEyeCameraController.get().stopRecordingIfActive();
        super.onPause();
    }

    @Override
    protected void onStop() {
        isActivityInForeground = false;
        // Keep HmdPresentation lit on AR glasses when locking the phone screen for pocket mode!
        VncDesktopController.get().onActivityStopped(this, this);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        isActivityInForeground = false;
        pendingPermConnectEpoch = 0L;
        cancelPendingUnlockLongPress();
        cancelPendingPocketTapAction();
        unregisterPredictiveBackGuardIfNeeded();
        unregisterUsbReceiverSafely();
        VoiceDictationCoordinator.get().detachUi(dictationUiObserver);
        XrealEyeCameraController.get().detach(eyeUiListener);
        VncDesktopController.get().detachUi(this, this);
        super.onDestroy();
    }

    private void registerUsbReceiverSafely() {
        if (usbReceiverRegistered) return;
        try {
            IntentFilter filter = new IntentFilter();
            filter.addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED);
            filter.addAction(UsbManager.ACTION_USB_DEVICE_DETACHED);
            registerReceiver(usbAttachReceiver, filter);
            usbReceiverRegistered = true;
        } catch (Throwable ignored) {}
    }

    private void unregisterUsbReceiverSafely() {
        if (!usbReceiverRegistered) return;
        usbReceiverRegistered = false;
        try {
            unregisterReceiver(usbAttachReceiver);
        } catch (Throwable ignored) {}
    }

    private void setupPredictiveBackGuardIfSupported() {
        if (Build.VERSION.SDK_INT >= 33) {
            backCallbackObj = new OnBackInvokedCallback() {
                @Override
                public void onBackInvoked() {
                    handleSafeBackNavigation();
                }
            };
        }
    }

    private void syncPredictiveBackRegistration(boolean interceptBack) {
        if (Build.VERSION.SDK_INT >= 33 && backCallbackObj instanceof OnBackInvokedCallback) {
            try {
                OnBackInvokedDispatcher disp = getOnBackInvokedDispatcher();
                if (disp == null) return;
                if (interceptBack && !backCallbackRegistered) {
                    disp.registerOnBackInvokedCallback(
                            OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                            (OnBackInvokedCallback) backCallbackObj);
                    backCallbackRegistered = true;
                } else if (!interceptBack && backCallbackRegistered) {
                    disp.unregisterOnBackInvokedCallback((OnBackInvokedCallback) backCallbackObj);
                    backCallbackRegistered = false;
                }
            } catch (Throwable ignored) {}
        }
    }

    private void unregisterPredictiveBackGuardIfNeeded() {
        syncPredictiveBackRegistration(false);
    }

    private boolean isAnySessionActive() {
        VncDesktopController vnc = VncDesktopController.get();
        return vnc.isConnected()
                || vnc.isConnecting()
                || vnc.isReconnecting()
                || VoiceDuplexService.isSessionConnected()
                || VoiceDuplexService.isServiceRunning();
    }

    private void handleSafeBackNavigation() {
        if (inAppLockOverlay != null && inAppLockOverlay.getVisibility() == View.VISIBLE) {
            // Pocket lock engaged: swallow accidental edge-swipe Back completely so pocket touches never exit or unlock!
            return;
        }
        if (isAnySessionActive()) {
            // Move phone task to background without destroying Activity so AR glasses HmdPresentation stays lit!
            moveTaskToBack(true);
            return;
        }
        finish();
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        if ((inAppLockOverlay != null && inAppLockOverlay.getVisibility() == View.VISIBLE) || isAnySessionActive()) {
            handleSafeBackNavigation();
            return;
        }
        super.onBackPressed();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        // Never auto-snoop clipboard on focus change; respect user input & explicit clear.
    }

    @Override
    public void onVncStateChanged() {
        VncDesktopController.get().bindPresentationWithActivity(this);
        refreshUiState();
        if (vncCanvas != null) vncCanvas.invalidate();
    }

    @Override
    public void onFrameRendered() {
        if (vncCanvas != null && !vncCanvas.isBlackoutTrackpadMode()) {
            vncCanvas.invalidate();
        }
    }

    private int dp(int v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }

    private int statusBarTopInset() {
        int id = getResources().getIdentifier("status_bar_height", "dimen", "android");
        return id > 0 ? getResources().getDimensionPixelSize(id) : dp(28);
    }

    private void engagePocketLockOverlay(boolean engage) {
        if (inAppLockOverlay == null) return;
        cancelPendingUnlockLongPress();
        cancelPendingPocketTapAction();
        if (engage) {
            XrealEyeCameraController.get().stopRecordingIfActive();
            VoiceDictationCoordinator.get().cancelHold();
            VncDesktopController.get().setHeadsetKeyboardVisible(false);
        }
        inAppLockOverlay.setVisibility(engage ? View.VISIBLE : View.GONE);
        VoiceDuplexService.setInAppPocketLockActive(engage);
        if (engage) {
            applyWindowBrightness(true);
        }
        refreshUiState();
    }

    private void cancelPendingUnlockLongPress() {
        if (inAppUnlockRunnable != null) {
            uiHandler.removeCallbacks(inAppUnlockRunnable);
            inAppUnlockRunnable = null;
        }
    }

    private void cancelPendingPocketTapAction() {
        if (pendingPocketTapActionRunnable != null) {
            uiHandler.removeCallbacks(pendingPocketTapActionRunnable);
            pendingPocketTapActionRunnable = null;
        }
        pocketTapCount = 0;
    }

    private void applyWindowBrightness(boolean dimToMinimum) {
        if (windowDimmed == dimToMinimum) return;
        windowDimmed = dimToMinimum;
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        lp.screenBrightness = dimToMinimum ? 0.01f : WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE;
        getWindow().setAttributes(lp);
    }

    private static GradientDrawable roundedBox(int fillColor, int strokePx, int strokeColor, float radiusPx) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(fillColor);
        gd.setCornerRadius(radiusPx);
        if (strokePx > 0 && strokeColor != 0) {
            gd.setStroke(strokePx, strokeColor);
        }
        return gd;
    }

    private static GradientDrawable gradientBox(GradientDrawable.Orientation orient, int c0, int c1, int strokePx, int strokeColor, float radiusPx) {
        GradientDrawable gd = new GradientDrawable(orient, new int[]{c0, c1});
        gd.setCornerRadius(radiusPx);
        if (strokePx > 0 && strokeColor != 0) {
            gd.setStroke(strokePx, strokeColor);
        }
        return gd;
    }

    private Button styledButton(String text, int bgColor, float textSizeSp, int padVdp) {
        Button b = new Button(this);
        b.setText(text);
        b.setAllCaps(false);
        b.setTextSize(textSizeSp);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setTextColor(Color.WHITE);
        b.setPadding(dp(12), dp(padVdp), dp(12), dp(padVdp));
        b.setBackground(roundedBox(bgColor, 0, 0, dp(14)));
        return b;
    }

    private EditText styledInput(String hint, boolean password) {
        EditText ed = new EditText(this);
        ed.setSingleLine(true);
        ed.setHint(hint);
        ed.setHintTextColor(0xFF64748B);
        ed.setTextColor(0xFFF8FAFC);
        ed.setTextSize(15.5f);
        ed.setTypeface(Typeface.MONOSPACE);
        ed.setGravity(Gravity.CENTER);
        ed.setInputType(password
                ? (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD)
                : (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS));
        ed.setPadding(dp(14), dp(13), dp(14), dp(13));
        ed.setBackground(roundedBox(0xFF060A12, dp(1), 0xFF1E293B, dp(13)));
        return ed;
    }

    private LinearLayout buildTopMiniPill(SpatialIconView iconView, TextView labelView, boolean danger) {
        LinearLayout pill = new LinearLayout(this);
        pill.setOrientation(LinearLayout.HORIZONTAL);
        pill.setGravity(Gravity.CENTER_VERTICAL);
        pill.setPadding(dp(10), dp(6), dp(10), dp(6));
        int fill = danger ? 0xD9241117 : 0xCC0D1522;
        int border = danger ? 0x3DF87171 : 0x1FFFFFFF;
        pill.setBackground(roundedBox(fill, dp(1), border, dp(999)));

        LinearLayout.LayoutParams icLp = new LinearLayout.LayoutParams(dp(14), dp(14));
        icLp.rightMargin = dp(5);
        pill.addView(iconView, icLp);

        labelView.setTextSize(11f);
        labelView.setTypeface(Typeface.DEFAULT_BOLD);
        labelView.setTextColor(danger ? 0xFFFECACA : 0xFFE2E8F0);
        labelView.setSingleLine(true);
        pill.addView(labelView);
        return pill;
    }

    private LinearLayout buildDockTile(SpatialIconView iconView, TextView labelView) {
        LinearLayout tile = new LinearLayout(this);
        tile.setOrientation(LinearLayout.VERTICAL);
        tile.setGravity(Gravity.CENTER);
        tile.setPadding(dp(4), dp(4), dp(4), dp(4));

        LinearLayout.LayoutParams icLp = new LinearLayout.LayoutParams(dp(17), dp(17));
        icLp.bottomMargin = dp(2);
        tile.addView(iconView, icLp);

        labelView.setTextSize(10.5f);
        labelView.setTypeface(Typeface.DEFAULT_BOLD);
        labelView.setSingleLine(true);
        labelView.setEllipsize(TextUtils.TruncateAt.END);
        tile.addView(labelView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return tile;
    }

    private void styleIdleDockTile(LinearLayout tile, SpatialIconView icon, TextView label) {
        tile.setBackground(roundedBox(0x0AFFFFFF, 0, 0, dp(17)));
        icon.setIconColor(0xFFCBD5E1);
        label.setTextColor(0xFF94A3B8);
    }

    private void styleActiveMintDockTile(LinearLayout tile, SpatialIconView icon, TextView label) {
        tile.setBackground(roundedBox(0x2210B981, dp(1), 0x4834D399, dp(17)));
        icon.setIconColor(0xFF6EE7B7);
        label.setTextColor(0xFF6EE7B7);
    }

    private void clearAllTransientAndSavedRecords() {
        uiConfigEpoch.incrementAndGet();
        pendingPermConnectEpoch = 0L;
        pendingDeepLinkRaw = null;
        pendingDeepLinkDisplayCode = null;
        showingDeepLinkPromptBanner = false;
        pendingReleaseInfo = null;
        autoFilledPasswordTarget = null;
        customMacUser = "bytedance";

        if (isAnySessionActive()) {
            disconnectEverything();
        }
        AppUpdateManager.invalidatePendingState();
        VoiceCodeConfig.clearSavedPassword(this);
        VncDesktopController.get().resetTransientState();
        VoiceDuplexService.resetTransientState();

        suppressInputWatchers = true;
        try {
            codeInput.setText("");
            macPassInput.setText("");
            if (rememberPassCheck != null) rememberPassCheck.setChecked(false);
        } finally {
            suppressInputWatchers = false;
        }
        if (updateBannerRow != null) {
            updateBannerRow.setVisibility(View.GONE);
        }
        applyHeaderVersionCapsuleIdleStyle();
        if (statusView != null) {
            statusView.setOnClickListener(null);
            statusView.setVisibility(View.GONE);
        }
    }

    private void buildUi() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            getWindow().setStatusBarColor(0xFF050811);
            getWindow().setNavigationBarColor(Color.BLACK);
        }

        final FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF050811);

        int maxW = Math.min(getResources().getDisplayMetrics().widthPixels - dp(36), dp(430));

        // 1. Scrollable Spatial Obsidian Setup Card (Android 15/16 Edge-to-Edge & IME safe)
        setupScrollView = new ScrollView(this);
        setupScrollView.setFillViewport(true);
        setupScrollView.setClipToPadding(false);
        setupScrollView.setVerticalScrollBarEnabled(false);
        setupScrollView.setPadding(dp(18), statusBarTopInset() + dp(12), dp(18), dp(18));

        FrameLayout setupCenterWrap = new FrameLayout(this);

        setupCard = new LinearLayout(this);
        setupCard.setOrientation(LinearLayout.VERTICAL);
        setupCard.setGravity(Gravity.CENTER_HORIZONTAL);
        setupCard.setPadding(dp(22), dp(24), dp(22), dp(24));
        setupCard.setBackground(gradientBox(
                GradientDrawable.Orientation.TOP_BOTTOM,
                0xFF10192B,
                0xFF090E1A,
                dp(1),
                0x24FFFFFF,
                dp(22)));
        FrameLayout.LayoutParams setupLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        setupLp.gravity = Gravity.CENTER;
        setupCard.setLayoutParams(setupLp);
        setupCenterWrap.addView(setupCard);
        setupScrollView.addView(setupCenterWrap, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout headerRow = new LinearLayout(this);
        headerRow.setOrientation(LinearLayout.HORIZONTAL);
        headerRow.setGravity(Gravity.CENTER_VERTICAL);

        FrameLayout brandBadge = new FrameLayout(this);
        brandBadge.setBackground(roundedBox(0xFF080D18, dp(1), 0x26FFFFFF, dp(10)));
        SpatialIconView brandIcon = new SpatialIconView(this, SpatialIconView.Icon.BRAND_A, 0xFFF1F5F9, 0xFF38BDF8);
        FrameLayout.LayoutParams biLp = new FrameLayout.LayoutParams(dp(22), dp(22));
        biLp.gravity = Gravity.CENTER;
        brandBadge.addView(brandIcon, biLp);
        LinearLayout.LayoutParams bbLp = new LinearLayout.LayoutParams(dp(34), dp(34));
        bbLp.rightMargin = dp(10);
        headerRow.addView(brandBadge, bbLp);

        LinearLayout titleCol = new LinearLayout(this);
        titleCol.setOrientation(LinearLayout.HORIZONTAL);
        titleCol.setGravity(Gravity.CENTER_VERTICAL);
        TextView title = new TextView(this);
        title.setText("ARMux");
        title.setTextSize(20.5f);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(0xFFF8FAFC);
        titleCol.addView(title);

        headerVersionCapsule = new TextView(this);
        headerVersionCapsule.setSingleLine(true);
        applyHeaderVersionCapsuleIdleStyle();
        LinearLayout.LayoutParams vtLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        vtLp.leftMargin = dp(8);
        titleCol.addView(headerVersionCapsule, vtLp);
        headerRow.addView(titleCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        FrameLayout gearBtn = new FrameLayout(this);
        gearBtn.setBackground(roundedBox(0x0DFFFFFF, dp(1), 0x18FFFFFF, dp(10)));
        SpatialIconView gearIcon = new SpatialIconView(this, SpatialIconView.Icon.GEAR, 0xFFCBD5E1);
        FrameLayout.LayoutParams giLp = new FrameLayout.LayoutParams(dp(18), dp(18));
        giLp.gravity = Gravity.CENTER;
        gearBtn.addView(gearIcon, giLp);
        gearBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showMacUserSettingsDialog();
            }
        });
        headerRow.addView(gearBtn, new LinearLayout.LayoutParams(dp(34), dp(34)));
        setupCard.addView(headerRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        updateBannerRow = new LinearLayout(this);
        updateBannerRow.setOrientation(LinearLayout.HORIZONTAL);
        updateBannerRow.setGravity(Gravity.CENTER);
        updateBannerRow.setPadding(dp(12), dp(10), dp(12), dp(10));
        updateBannerRow.setBackground(roundedBox(0x2E0EA5E9, dp(1), 0x6638BDF8, dp(12)));
        updateBannerRow.setVisibility(View.GONE);
        updateBannerIcon = new SpatialIconView(this, SpatialIconView.Icon.ARROW_UP, 0xFF7DD3FC);
        LinearLayout.LayoutParams ubiLp = new LinearLayout.LayoutParams(dp(15), dp(15));
        ubiLp.rightMargin = dp(6);
        updateBannerRow.addView(updateBannerIcon, ubiLp);
        updateBannerText = new TextView(this);
        updateBannerText.setText("发现新版本 · 点击一键下载更新");
        updateBannerText.setTextSize(12.5f);
        updateBannerText.setTypeface(Typeface.DEFAULT_BOLD);
        updateBannerText.setTextColor(0xFFE0F2FE);
        updateBannerRow.addView(updateBannerText);
        updateBannerRow.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startOneTapUpdate();
            }
        });
        LinearLayout.LayoutParams upLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        upLp.topMargin = dp(12);
        setupCard.addView(updateBannerRow, upLp);

        TextView subtitle = new TextView(this);
        subtitle.setText("输入电脑连接码即可直连 · 自动记忆电脑状态\n插头显自动满屏桌面 + 手机纯黑触控板 + 全双工 AI 语音");
        subtitle.setTextSize(12f);
        subtitle.setTextColor(0xFF94A3B8);
        subtitle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(10);
        setupCard.addView(subtitle, subLp);

        VoiceCodeConfig saved = VoiceCodeConfig.load(this);
        customMacUser = saved.macUsername;
        if (saved.valid) {
            pendingDeepLinkRaw = saved.toCanonicalTargetSpec();
            pendingDeepLinkDisplayCode = saved.getDisplayShortCode();
            if (!saved.macPassword.isEmpty()) {
                autoFilledPasswordTarget = saved;
            }
        }

        codeInput = styledInput("输入电脑 14 位连接码", false);
        if (!saved.rawInput.isEmpty()) {
            String dispSaved = saved.valid ? saved.getDisplayShortCode() : saved.rawInput;
            codeInput.setText(dispSaved);
            codeInput.setSelection(dispSaved.length());
        }
        LinearLayout.LayoutParams inLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        inLp.topMargin = dp(18);
        setupCard.addView(codeInput, inLp);

        macPassInput = styledInput("电脑开机密码（未锁屏可留空）", true);
        macPassInput.setImeOptions(EditorInfo.IME_ACTION_GO);
        if (!saved.macPassword.isEmpty()) {
            macPassInput.setText(saved.macPassword);
        }
        macPassInput.setOnEditorActionListener(new TextView.OnEditorActionListener() {
            @Override
            public boolean onEditorAction(TextView v, int actionId, KeyEvent event) {
                if (actionId == EditorInfo.IME_ACTION_GO || actionId == EditorInfo.IME_ACTION_DONE) {
                    onStartOrCancelClicked();
                    return true;
                }
                return false;
            }
        });
        LinearLayout.LayoutParams passLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        passLp.topMargin = dp(10);
        setupCard.addView(macPassInput, passLp);

        codeInput.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {}

            @Override
            public void afterTextChanged(Editable s) {
                if (suppressInputWatchers) return;
                String cur = s != null ? s.toString().trim() : "";
                showingDeepLinkPromptBanner = false;
                if (VoiceCodeConfig.hasExplicitRouteMetadata(cur)) {
                    VoiceCodeConfig pasted = VoiceCodeConfig.parseWithContext(null, cur, false);
                    if (pasted.valid) {
                        String disp = pasted.getDisplayShortCode();
                        pendingDeepLinkRaw = pasted.toCanonicalTargetSpec();
                        pendingDeepLinkDisplayCode = disp;
                        if (!disp.equals(cur)) {
                            suppressInputWatchers = true;
                            try {
                                codeInput.setText(disp);
                                codeInput.setSelection(disp.length());
                            } finally {
                                suppressInputWatchers = false;
                            }
                        }
                    } else {
                        pendingDeepLinkRaw = null;
                        pendingDeepLinkDisplayCode = null;
                    }
                } else if (pendingDeepLinkDisplayCode != null && !cur.equalsIgnoreCase(pendingDeepLinkDisplayCode)) {
                    pendingDeepLinkRaw = null;
                    pendingDeepLinkDisplayCode = null;
                }
                // Never carry a previously saved password over to a newly typed different target host/secret/port!
                if (autoFilledPasswordTarget != null) {
                    String effectiveRaw = resolveEffectiveRawCodeInput();
                    VoiceCodeConfig typed = VoiceCodeConfig.parseWithContext(VoiceMainActivity.this, effectiveRaw, false);
                    if (!VoiceCodeConfig.isSameTarget(autoFilledPasswordTarget, typed)) {
                        autoFilledPasswordTarget = null;
                        VoiceCodeConfig.clearTransientSessionState();
                        VncDesktopController.get().resetTransientState();
                        suppressInputWatchers = true;
                        try {
                            macPassInput.setText("");
                        } finally {
                            suppressInputWatchers = false;
                        }
                    }
                }
            }
        });

        macPassInput.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {}

            @Override
            public void afterTextChanged(Editable s) {
                if (!suppressInputWatchers) {
                    autoFilledPasswordTarget = null;
                }
            }
        });

        LinearLayout passOptRow = new LinearLayout(this);
        passOptRow.setOrientation(LinearLayout.HORIZONTAL);
        passOptRow.setGravity(Gravity.CENTER_VERTICAL);
        rememberPassCheck = new CheckBox(this);
        rememberPassCheck.setText("记住连接码与密码");
        rememberPassCheck.setTextSize(12f);
        rememberPassCheck.setTextColor(0xFF94A3B8);
        rememberPassCheck.setChecked(saved.rememberPassword);
        passOptRow.addView(rememberPassCheck, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        Button clearPassBtn = styledButton("清除记录", 0xFF151E2E, 11.5f, 6);
        clearPassBtn.setTextColor(0xFFCBD5E1);
        clearPassBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                clearAllTransientAndSavedRecords();
                Toast.makeText(VoiceMainActivity.this, "已清除连接码、密码与临时会话记录", Toast.LENGTH_SHORT).show();
            }
        });
        passOptRow.addView(clearPassBtn);
        LinearLayout.LayoutParams optRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        optRowLp.topMargin = dp(8);
        setupCard.addView(passOptRow, optRowLp);

        primaryConnectBtn = styledButton("一键连接", 0xFF0D9488, 15.5f, 14);
        primaryConnectBtn.setBackground(gradientBox(
                GradientDrawable.Orientation.TL_BR,
                0xFF0EA5E9,
                0xFF10B981,
                dp(1),
                0x447DD3FC,
                dp(14)));
        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(16);
        primaryConnectBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onStartOrCancelClicked();
            }
        });
        setupCard.addView(primaryConnectBtn, btnLp);

        statusView = new TextView(this);
        statusView.setTextSize(12f);
        statusView.setTextColor(0xFF5EEAD4);
        statusView.setGravity(Gravity.CENTER);
        statusView.setVisibility(View.GONE);
        LinearLayout.LayoutParams stLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        stLp.topMargin = dp(12);
        setupCard.addView(statusView, stLp);

        // 2. Full-Screen Workspace (Built-in Desktop OR Pure Black Spatial OLED Trackpad)
        workspaceLayer = new FrameLayout(this);
        workspaceLayer.setBackgroundColor(Color.BLACK);
        workspaceLayer.setVisibility(View.GONE);

        vncCanvas = new VncCanvasView(this);
        vncCanvas.setOnZoomChangedListener(new Runnable() {
            @Override
            public void run() {
                refreshUiState();
            }
        });
        vncCanvas.setExternalGestureListener(new VncCanvasView.ExternalGestureListener() {
            @Override
            public void onTrackpadTouchDown() {
                dismissCapturePopoverIfVisible();
            }

            @Override
            public void onThreeFingerTap() {
                dismissCapturePopoverIfVisible();
                VncDesktopController.get().toggleGlassesCornerFocusMode();
                refreshUiState();
            }
        });
        workspaceLayer.addView(vncCanvas, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // 2a. Top Spatial Bar: Honest Status Capsule + Right-Side Mini Pills
        topAreaCol = new LinearLayout(this);
        topAreaCol.setOrientation(LinearLayout.VERTICAL);
        topAreaCol.setGravity(Gravity.CENTER_HORIZONTAL);

        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);

        LinearLayout statusCapsule = new LinearLayout(this);
        statusCapsule.setOrientation(LinearLayout.HORIZONTAL);
        statusCapsule.setGravity(Gravity.CENTER_VERTICAL);
        statusCapsule.setPadding(dp(10), dp(6), dp(11), dp(6));
        statusCapsule.setBackground(roundedBox(0xCC0B111C, dp(1), 0x1AFFFFFF, dp(999)));

        statusDot = new View(this);
        GradientDrawable dotBg = new GradientDrawable();
        dotBg.setShape(GradientDrawable.OVAL);
        dotBg.setColor(0xFF34D399);
        statusDot.setBackground(dotBg);
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(6), dp(6));
        dotLp.rightMargin = dp(7);
        statusCapsule.addView(statusDot, dotLp);

        hudTopBadge = new TextView(this);
        hudTopBadge.setText("正在连接...");
        hudTopBadge.setTextSize(11.5f);
        hudTopBadge.setTypeface(Typeface.DEFAULT_BOLD);
        hudTopBadge.setTextColor(0xFFE2E8F0);
        hudTopBadge.setSingleLine(true);
        hudTopBadge.setEllipsize(TextUtils.TruncateAt.END);
        statusCapsule.addView(hudTopBadge);
        topBar.addView(statusCapsule, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        View topSpacer = new View(this);
        topBar.addView(topSpacer, new LinearLayout.LayoutParams(0, 1, 1f));

        SpatialIconView zoomIcon = new SpatialIconView(this, SpatialIconView.Icon.ZOOM_RESET, 0xFFCBD5E1);
        zoomResetLabel = new TextView(this);
        zoomResetLabel.setText("1.0× 复位");
        zoomResetPill = buildTopMiniPill(zoomIcon, zoomResetLabel, false);
        zoomResetPill.setVisibility(View.GONE);
        zoomResetPill.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                vncCanvas.resetZoom();
                refreshUiState();
            }
        });
        LinearLayout.LayoutParams zrLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        zrLp.rightMargin = dp(6);
        topBar.addView(zoomResetPill, zrLp);

        captureMenuIcon = new SpatialIconView(this, SpatialIconView.Icon.CAMERA, 0xFFCBD5E1);
        captureMenuLabel = new TextView(this);
        captureMenuLabel.setText("拍摄");
        captureMenuPill = buildTopMiniPill(captureMenuIcon, captureMenuLabel, false);
        captureMenuPill.setVisibility(View.GONE);
        captureMenuPill.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                XrealEyeCameraController eye = XrealEyeCameraController.get();
                if (eye.isRecording()) {
                    dismissCapturePopoverIfVisible();
                    eye.stopRecordingIfActive();
                    refreshUiState();
                    return;
                }
                if (VoiceDictationCoordinator.get().isActive()) {
                    return;
                }
                capturePopoverVisible = !capturePopoverVisible;
                uiHandler.removeCallbacks(autoDismissCapturePopoverRunnable);
                if (capturePopoverVisible) {
                    uiHandler.postDelayed(autoDismissCapturePopoverRunnable, 3500L);
                }
                refreshUiState();
            }
        });
        LinearLayout.LayoutParams cmLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        cmLp.rightMargin = dp(6);
        topBar.addView(captureMenuPill, cmLp);

        screenModeIcon = new SpatialIconView(this, SpatialIconView.Icon.TRACKPAD, 0xFFCBD5E1);
        screenModeLabel = new TextView(this);
        screenModeLabel.setText("触控板");
        screenModePill = buildTopMiniPill(screenModeIcon, screenModeLabel, false);
        screenModePill.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                dismissCapturePopoverIfVisible();
                if (VncDesktopController.get().isPresentationShowing()) {
                    VncDesktopController.get().toggleGlassesCornerFocusMode();
                } else {
                    manualPhoneBlackout = !manualPhoneBlackout;
                }
                refreshUiState();
            }
        });
        LinearLayout.LayoutParams smLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        smLp.rightMargin = dp(6);
        topBar.addView(screenModePill, smLp);

        SpatialIconView discIcon = new SpatialIconView(this, SpatialIconView.Icon.POWER_DISCONNECT, 0xFFFCA5A5);
        TextView discLabel = new TextView(this);
        discLabel.setText("断开");
        LinearLayout disconnectPill = buildTopMiniPill(discIcon, discLabel, true);
        disconnectPill.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                disconnectEverything();
            }
        });
        topBar.addView(disconnectPill);
        topAreaCol.addView(topBar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        capturePopoverPanel = buildCaptureFourGridPopover();
        capturePopoverPanel.setVisibility(View.GONE);
        LinearLayout.LayoutParams cpLp = new LinearLayout.LayoutParams(dp(188), ViewGroup.LayoutParams.WRAP_CONTENT);
        cpLp.gravity = Gravity.END;
        cpLp.topMargin = dp(6);
        topAreaCol.addView(capturePopoverPanel, cpLp);

        workspaceWarnBanner = new TextView(this);
        workspaceWarnBanner.setTextSize(11f);
        workspaceWarnBanner.setTextColor(0xFFFCD34D);
        workspaceWarnBanner.setPadding(dp(12), dp(5), dp(12), dp(5));
        workspaceWarnBanner.setBackground(roundedBox(0xDD1A140B, dp(1), 0x44F59E0B, dp(999)));
        workspaceWarnBanner.setVisibility(View.GONE);
        LinearLayout.LayoutParams wbLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        wbLp.topMargin = dp(6);
        topAreaCol.addView(workspaceWarnBanner, wbLp);

        final FrameLayout.LayoutParams topLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        topLp.gravity = Gravity.TOP;
        topLp.topMargin = statusBarTopInset() + dp(6);
        topLp.leftMargin = dp(12);
        topLp.rightMargin = dp(12);
        workspaceLayer.addView(topAreaCol, topLp);

        // 2b. Unified 5-Tile Frosted Obsidian Bottom Dock (cornerRadius=24dp, border=0x1AFFFFFF)
        bottomDock = new LinearLayout(this);
        bottomDock.setOrientation(LinearLayout.HORIZONTAL);
        bottomDock.setGravity(Gravity.CENTER_VERTICAL);
        bottomDock.setPadding(dp(8), dp(7), dp(8), dp(7));
        bottomDock.setBackground(gradientBox(
                GradientDrawable.Orientation.TOP_BOTTOM,
                0xEA0F1726,
                0xF5070B13,
                dp(1),
                0x1AFFFFFF,
                dp(24)));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            bottomDock.setElevation(dp(10));
        }

        // Tile 1: 开麦 / 静音
        micTileIcon = new SpatialIconView(this, SpatialIconView.Icon.MIC, 0xFF6EE7B7);
        micTileLabel = new TextView(this);
        micTileLabel.setText("开麦");
        micTile = buildDockTile(micTileIcon, micTileLabel);
        styleActiveMintDockTile(micTile, micTileIcon, micTileLabel);
        micTile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                VoiceDuplexService.setMicMuted(!VoiceDuplexService.isMicMuted());
                refreshUiState();
            }
        });
        bottomDock.addView(micTile, new LinearLayout.LayoutParams(0, dp(46), 1f));

        // Tile 2: Smart merged [唤醒 AI] <-> [打断] (long-press always force-sends STOP_SKYDIVE)
        wakeTileIcon = new SpatialIconView(this, SpatialIconView.Icon.WAKE_STAR_WING, 0xFFF0FDFA);
        wakeTileLabel = new TextView(this);
        wakeTileLabel.setText("唤醒 AI");
        wakeTileLabel.setTextColor(0xFFF0FDFA);
        wakeTile = buildDockTile(wakeTileIcon, wakeTileLabel);
        styleSmartAiDockTile(false);
        wakeTile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                VoiceDictationCoordinator.get().cancelHold();
                if (VoiceDuplexService.isSkydiveActive()) {
                    VoiceDuplexService.setSkydiveActiveOptimistic(false);
                    VoiceDuplexService.sendShortcutToMac("STOP_SKYDIVE");
                } else {
                    if (VoiceDuplexService.isMicMuted()) {
                        VoiceDuplexService.setMicMuted(false);
                    }
                    VoiceDuplexService.setSkydiveActiveOptimistic(true);
                    VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
                }
                refreshUiState();
            }
        });
        wakeTile.setOnLongClickListener(new View.OnLongClickListener() {
            @Override
            public boolean onLongClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                VoiceDictationCoordinator.get().cancelHold();
                VoiceDuplexService.setSkydiveActiveOptimistic(false);
                VoiceDuplexService.sendShortcutToMac("STOP_SKYDIVE");
                refreshUiState();
                return true;
            }
        });
        LinearLayout.LayoutParams wkLp = new LinearLayout.LayoutParams(0, dp(46), 1.08f);
        wkLp.leftMargin = dp(6);
        bottomDock.addView(wakeTile, wkLp);

        // Tile 3 (Center): 按住说话 (real press-and-hold dictation right inside 5-tile dock; zero floating trackpad buttons!)
        holdTalkTileIcon = new SpatialIconView(this, SpatialIconView.Icon.WAVE, 0xFFB1FFEB);
        holdTalkTileLabel = new TextView(this);
        holdTalkTileLabel.setText("按住说话");
        holdTalkTile = buildDockTile(holdTalkTileIcon, holdTalkTileLabel);
        styleHoldTalkCapsule(false);
        holdTalkTile.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(View v, MotionEvent ev) {
                int act = ev.getActionMasked();
                if (act == MotionEvent.ACTION_DOWN) {
                    dismissCapturePopoverIfVisible();
                    v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                    VoiceDictationCoordinator.get().beginHold(VoiceMainActivity.this);
                    refreshUiState();
                    return true;
                } else if (act == MotionEvent.ACTION_UP) {
                    v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                    VoiceDictationCoordinator.get().endHold();
                    refreshUiState();
                    return true;
                } else if (act == MotionEvent.ACTION_CANCEL) {
                    VoiceDictationCoordinator.get().cancelHold();
                    refreshUiState();
                    return true;
                }
                return true;
            }
        });
        LinearLayout.LayoutParams spLp = new LinearLayout.LayoutParams(0, dp(46), 1.08f);
        spLp.leftMargin = dp(6);
        bottomDock.addView(holdTalkTile, spLp);

        // Tile 4: 键盘 (toggles Headset Partitioned Virtual Keyboard without popping phone input box!)
        kbdTileIcon = new SpatialIconView(this, SpatialIconView.Icon.KEYBOARD, 0xFFCBD5E1);
        kbdTileLabel = new TextView(this);
        kbdTileLabel.setText("键盘");
        kbdTile = buildDockTile(kbdTileIcon, kbdTileLabel);
        styleIdleDockTile(kbdTile, kbdTileIcon, kbdTileLabel);
        kbdTile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                dismissCapturePopoverIfVisible();
                if (VncDesktopController.get().isPresentationShowing()
                        && VncDesktopController.get().isGlassesCornerMode()
                        && !VncDesktopController.get().isHeadsetKeyboardVisible()) {
                    VncDesktopController.get().setGlassesCornerMode(false, true);
                }
                VncDesktopController.get().toggleHeadsetKeyboard();
                refreshUiState();
            }
        });
        LinearLayout.LayoutParams kbLp = new LinearLayout.LayoutParams(0, dp(46), 1f);
        kbLp.leftMargin = dp(6);
        bottomDock.addView(kbdTile, kbLp);

        // Tile 5: 揣兜 (Fixed 64x46dp — aligns 1:1 pixel-for-pixel with 解锁 in inAppLockOverlay!)
        SpatialIconView lockIcon = new SpatialIconView(this, SpatialIconView.Icon.LOCK, 0xFFCBD5E1);
        TextView lockLabel = new TextView(this);
        lockLabel.setText("揣兜");
        LinearLayout pocketTile = buildDockTile(lockIcon, lockLabel);
        styleIdleDockTile(pocketTile, lockIcon, lockLabel);
        pocketTile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                engagePocketLockOverlay(true);
            }
        });
        LinearLayout.LayoutParams pkLp = new LinearLayout.LayoutParams(dp(64), dp(46));
        pkLp.leftMargin = dp(6);
        bottomDock.addView(pocketTile, pkLp);

        final FrameLayout.LayoutParams barLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        barLp.gravity = Gravity.BOTTOM;
        barLp.leftMargin = dp(12);
        barLp.rightMargin = dp(12);
        barLp.bottomMargin = dp(12);
        workspaceLayer.addView(bottomDock, barLp);

        // 3. Pure #000000 Pocket Lock Overlay + Exact Same-Spot 64x46dp Unlock Tile
        inAppLockOverlay = new FrameLayout(this);
        inAppLockOverlay.setBackgroundColor(Color.BLACK);
        inAppLockOverlay.setVisibility(View.GONE);

        LinearLayout lockCenterCol = new LinearLayout(this);
        lockCenterCol.setOrientation(LinearLayout.VERTICAL);
        lockCenterCol.setGravity(Gravity.CENTER);
        SpatialIconView bigLockIcon = new SpatialIconView(this, SpatialIconView.Icon.LOCK, 0x3D94A3B8);
        LinearLayout.LayoutParams bliLp = new LinearLayout.LayoutParams(dp(24), dp(24));
        bliLp.bottomMargin = dp(8);
        lockCenterCol.addView(bigLockIcon, bliLp);

        TextView lockTitle = new TextView(this);
        lockTitle.setText("揣兜防误触已锁定");
        lockTitle.setTextColor(0x4294A3B8);
        lockTitle.setTextSize(12.5f);
        lockTitle.setTypeface(Typeface.DEFAULT_BOLD);
        lockTitle.setGravity(Gravity.CENTER);
        lockCenterCol.addView(lockTitle);

        TextView lockHint = new TextView(this);
        lockHint.setText("双击唤醒 AI · 三击静音打断 · 点右下角或长按 1.5s 解锁");
        lockHint.setTextColor(0x2E94A3B8);
        lockHint.setTextSize(11f);
        lockHint.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams lhLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lhLp.topMargin = dp(4);
        lockCenterCol.addView(lockHint, lhLp);

        FrameLayout.LayoutParams ltLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        ltLp.gravity = Gravity.CENTER;
        inAppLockOverlay.addView(lockCenterCol, ltLp);

        SpatialIconView unlockIcon = new SpatialIconView(this, SpatialIconView.Icon.UNLOCK, 0xCC6EE7B7);
        TextView unlockLabel = new TextView(this);
        unlockLabel.setText("解锁");
        unlockLabel.setTextColor(0xCC6EE7B7);
        sameSpotUnlockTile = buildDockTile(unlockIcon, unlockLabel);
        sameSpotUnlockTile.setBackground(roundedBox(0x90101822, dp(1), 0x5534D399, dp(17)));
        sameSpotUnlockTile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                engagePocketLockOverlay(false);
            }
        });
        // Exact 1:1 geometric match with pocketTile: dock margin (12, 12) + dock padding (8, 7) => (20, 19), size 64x46dp!
        final FrameLayout.LayoutParams unLp = new FrameLayout.LayoutParams(dp(64), dp(46));
        unLp.gravity = Gravity.BOTTOM | Gravity.END;
        unLp.rightMargin = dp(20);
        unLp.bottomMargin = dp(19);
        inAppLockOverlay.addView(sameSpotUnlockTile, unLp);

        inAppLockOverlay.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(final View v, MotionEvent ev) {
                int act = ev.getActionMasked();
                int unlockMoveSlopPx = dp(18);

                if (act == MotionEvent.ACTION_DOWN) {
                    cancelPendingUnlockLongPress();
                    lockTouchDownX = ev.getX();
                    lockTouchDownY = ev.getY();
                    lockTouchDownMs = System.currentTimeMillis();
                    lockTouchMultiPointer = false;
                    lockTouchMovedBeyondSlop = false;

                    inAppUnlockRunnable = new Runnable() {
                        @Override
                        public void run() {
                            inAppUnlockRunnable = null;
                            v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                            engagePocketLockOverlay(false);
                        }
                    };
                    uiHandler.postDelayed(inAppUnlockRunnable, 1450L);
                } else if (act == MotionEvent.ACTION_POINTER_DOWN) {
                    lockTouchMultiPointer = true;
                    cancelPendingUnlockLongPress();
                } else if (act == MotionEvent.ACTION_MOVE) {
                    if (!lockTouchMovedBeyondSlop) {
                        double dist = Math.hypot(ev.getX() - lockTouchDownX, ev.getY() - lockTouchDownY);
                        if (dist > unlockMoveSlopPx) {
                            lockTouchMovedBeyondSlop = true;
                            cancelPendingUnlockLongPress();
                        }
                    }
                } else if (act == MotionEvent.ACTION_UP || act == MotionEvent.ACTION_CANCEL) {
                    cancelPendingUnlockLongPress();
                    if (act == MotionEvent.ACTION_UP && !lockTouchMultiPointer && !lockTouchMovedBeyondSlop) {
                        long now = System.currentTimeMillis();
                        if (now - lockTouchDownMs < 280L) {
                            if (now - lastPocketTapUpMs <= 340L) {
                                pocketTapCount++;
                            } else {
                                pocketTapCount = 1;
                            }
                            lastPocketTapUpMs = now;

                            if (pendingPocketTapActionRunnable != null) {
                                uiHandler.removeCallbacks(pendingPocketTapActionRunnable);
                                pendingPocketTapActionRunnable = null;
                            }

                            if (pocketTapCount >= 3) {
                                // Blind 3-tap: Emergency Mute + Interrupt AI!
                                pocketTapCount = 0;
                                lastPocketTapUpMs = 0L;
                                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                                VoiceDuplexService.setMicMuted(true);
                                VoiceDuplexService.sendShortcutToMac("STOP_SKYDIVE");
                                refreshUiState();
                            } else if (pocketTapCount == 2) {
                                // Debounce slightly so a 3rd tap converts cleanly into Mute+Interrupt without firing Wake first!
                                pendingPocketTapActionRunnable = new Runnable() {
                                    @Override
                                    public void run() {
                                        pendingPocketTapActionRunnable = null;
                                        if (pocketTapCount == 2) {
                                            pocketTapCount = 0;
                                            v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                                            if (VoiceDuplexService.isMicMuted()) {
                                                VoiceDuplexService.setMicMuted(false);
                                                refreshUiState();
                                            }
                                            VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
                                        }
                                    }
                                };
                                uiHandler.postDelayed(pendingPocketTapActionRunnable, 260L);
                            }
                        }
                    }
                }
                return true;
            }
        });

        // Android 15/16 Edge-to-Edge WindowInsets: systemBars | displayCutout | ime
        root.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
            @Override
            @SuppressWarnings("deprecation")
            public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
                int leftInset;
                int topInset;
                int rightInset;
                int bottomSysInset;
                int bottomImeInset;

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    Insets sys = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                    Insets ime = insets.getInsets(WindowInsets.Type.ime());
                    leftInset = sys.left;
                    topInset = sys.top;
                    rightInset = sys.right;
                    bottomSysInset = sys.bottom;
                    bottomImeInset = Math.max(bottomSysInset, ime.bottom);
                } else {
                    leftInset = insets.getSystemWindowInsetLeft();
                    topInset = insets.getSystemWindowInsetTop();
                    rightInset = insets.getSystemWindowInsetRight();
                    bottomSysInset = insets.getSystemWindowInsetBottom();
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        DisplayCutout dc = insets.getDisplayCutout();
                        if (dc != null) {
                            leftInset = Math.max(leftInset, dc.getSafeInsetLeft());
                            topInset = Math.max(topInset, dc.getSafeInsetTop());
                            rightInset = Math.max(rightInset, dc.getSafeInsetRight());
                            bottomSysInset = Math.max(bottomSysInset, dc.getSafeInsetBottom());
                        }
                    }
                    bottomImeInset = bottomSysInset;
                }

                int effectiveTop = Math.max(topInset, statusBarTopInset());
                setupScrollView.setPadding(
                        leftInset + dp(18),
                        effectiveTop + dp(12),
                        rightInset + dp(18),
                        bottomImeInset + dp(18));

                topLp.topMargin = effectiveTop + dp(6);
                topLp.leftMargin = leftInset + dp(12);
                topLp.rightMargin = rightInset + dp(12);
                topAreaCol.setLayoutParams(topLp);

                // Add identical bottomSysInset + rightInset to bottomDock and sameSpotUnlockTile!
                barLp.leftMargin = leftInset + dp(12);
                barLp.rightMargin = rightInset + dp(12);
                barLp.bottomMargin = bottomSysInset + dp(12);
                bottomDock.setLayoutParams(barLp);

                unLp.rightMargin = rightInset + dp(20);
                unLp.bottomMargin = bottomSysInset + dp(19);
                sameSpotUnlockTile.setLayoutParams(unLp);

                if (vncCanvas != null) {
                    vncCanvas.setSafeInsets(leftInset, effectiveTop, rightInset, bottomSysInset + dp(56));
                }
                return insets;
            }
        });

        root.addView(setupScrollView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        root.addView(workspaceLayer, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        root.addView(inAppLockOverlay, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
    }

    private void applyHeaderVersionCapsuleIdleStyle() {
        if (headerVersionCapsule == null) return;
        headerVersionCapsule.setText("v" + AppUpdateManager.CURRENT_VERSION);
        headerVersionCapsule.setTextSize(11.5f);
        headerVersionCapsule.setTypeface(Typeface.MONOSPACE);
        headerVersionCapsule.setTextColor(0xFF64748B);
        headerVersionCapsule.setPadding(0, 0, 0, 0);
        headerVersionCapsule.setBackground(null);
        headerVersionCapsule.setOnClickListener(null);
        headerVersionCapsule.setEnabled(false);
    }

    private void applyHeaderVersionCapsuleUpdateStyle(String text, boolean enabled) {
        if (headerVersionCapsule == null) return;
        headerVersionCapsule.setText(text);
        headerVersionCapsule.setTextSize(11.0f);
        headerVersionCapsule.setTypeface(Typeface.DEFAULT_BOLD);
        headerVersionCapsule.setTextColor(0xFF7DD3FC);
        headerVersionCapsule.setPadding(dp(9), dp(3), dp(9), dp(3));
        headerVersionCapsule.setBackground(roundedBox(0x2438BDF8, dp(1), 0x6B38BDF8, dp(999)));
        headerVersionCapsule.setEnabled(enabled);
        headerVersionCapsule.setOnClickListener(enabled ? new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startOneTapUpdate();
            }
        } : null);
    }

    private void checkGithubUpdateSilently(final boolean manualToast) {
        final long epochAtStart = uiConfigEpoch.get();
        AppUpdateManager.checkForUpdates(this, true, new AppUpdateManager.CheckCallback() {
            @Override
            public void onResult(AppUpdateManager.ReleaseInfo info, String error) {
                if (uiConfigEpoch.get() != epochAtStart) return;
                if (info != null && info.hasUpdate) {
                    pendingReleaseInfo = info;
                    if (updateBannerRow != null) {
                        updateBannerRow.setVisibility(View.GONE);
                    }
                    applyHeaderVersionCapsuleUpdateStyle(
                            AppUpdateManager.CURRENT_VERSION + " \u2192 " + info.latestVersion + " \u2191",
                            true);
                    if (manualToast) {
                        Toast.makeText(
                                VoiceMainActivity.this,
                                "发现新版本 v" + info.latestVersion + "（" + info.routeSummary + "）",
                                Toast.LENGTH_SHORT).show();
                        startOneTapUpdate();
                    }
                } else if (manualToast) {
                    String msg = (error != null)
                            ? ("检查更新失败: " + error)
                            : ("当前已是最新版本 v" + AppUpdateManager.CURRENT_VERSION
                                    + " · " + AppUpdateManager.getUpdateSourceSummary(VoiceMainActivity.this));
                    Toast.makeText(VoiceMainActivity.this, msg, Toast.LENGTH_SHORT).show();
                }
            }
        });
    }

    private void startOneTapUpdate() {
        if (pendingReleaseInfo == null) {
            checkGithubUpdateSilently(true);
            return;
        }
        final AppUpdateManager.ReleaseInfo targetInfo = pendingReleaseInfo;
        applyHeaderVersionCapsuleUpdateStyle("更新中 0%…", false);
        AppUpdateManager.downloadAndInstall(
                this,
                targetInfo,
                "com.pockethud.voice.apkprovider",
                new AppUpdateManager.DownloadCallback() {
                    @Override
                    public void onProgress(int percent) {
                        applyHeaderVersionCapsuleUpdateStyle("更新中 " + percent + "%…", false);
                    }

                    @Override
                    public void onFinished(boolean launchedInstaller, String message) {
                        if (pendingReleaseInfo != null) {
                            applyHeaderVersionCapsuleUpdateStyle(
                                    AppUpdateManager.CURRENT_VERSION + " \u2192 " + pendingReleaseInfo.latestVersion + " \u2191",
                                    true);
                        } else {
                            applyHeaderVersionCapsuleIdleStyle();
                        }
                        if (message != null && !message.isEmpty()) {
                            Toast.makeText(VoiceMainActivity.this, message, Toast.LENGTH_LONG).show();
                        }
                    }
                });
    }

    private void showMacUserSettingsDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20), dp(14), dp(20), dp(6));

        TextView lbl = new TextView(this);
        lbl.setText("Mac 登录账号名（默认自动同步电脑账号）");
        lbl.setTextSize(12.5f);
        box.addView(lbl);

        final EditText userEd = new EditText(this);
        userEd.setSingleLine(true);
        userEd.setText(customMacUser != null && !customMacUser.isEmpty() ? customMacUser : "bytedance");
        userEd.setSelection(userEd.getText().length());
        box.addView(userEd);

        TextView srcHint = new TextView(this);
        srcHint.setText("更新通道：" + AppUpdateManager.getUpdateSourceSummary(this));
        srcHint.setTextSize(11.5f);
        srcHint.setTextColor(0xFF64748B);
        LinearLayout.LayoutParams shLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        shLp.topMargin = dp(8);
        box.addView(srcHint, shLp);

        new AlertDialog.Builder(this)
                .setTitle("连接设置与版本更新 (v" + AppUpdateManager.CURRENT_VERSION + ")")
                .setView(box)
                .setPositiveButton("保存", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String u = userEd.getText().toString().trim();
                        customMacUser = u.isEmpty() ? "bytedance" : u;
                        boolean remember = rememberPassCheck != null && rememberPassCheck.isChecked();
                        String codeSource = resolveEffectiveRawCodeInput();
                        VoiceCodeConfig.saveAll(
                                VoiceMainActivity.this,
                                codeSource,
                                customMacUser,
                                macPassInput.getText().toString(),
                                remember);
                    }
                })
                .setNeutralButton("检查版本更新", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        checkGithubUpdateSilently(true);
                    }
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private void showQuickKeyboardDialog() {
        keyboardDialogShowing = true;
        refreshUiState();

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(18), dp(12), dp(18), dp(6));

        final EditText input = new EditText(this);
        input.setHint("输入要发送到 Mac 的文字或命令...");
        box.addView(input);

        LinearLayout keysRow = new LinearLayout(this);
        keysRow.setOrientation(LinearLayout.HORIZONTAL);
        Button retBtn = new Button(this);
        retBtn.setText("回车");
        retBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (VncDesktopController.get().isConnected()) {
                    VncDesktopController.get().sendSpecialKeysym(0xFF0D);
                } else {
                    VoiceDuplexService.sendShortcutToMac("KEY_SPECIAL:RETURN");
                }
            }
        });
        Button bkspBtn = new Button(this);
        bkspBtn.setText("退格");
        bkspBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (VncDesktopController.get().isConnected()) {
                    VncDesktopController.get().sendSpecialKeysym(0xFF08);
                } else {
                    VoiceDuplexService.sendShortcutToMac("KEY_SPECIAL:BACKSPACE");
                }
            }
        });
        Button tabBtn = new Button(this);
        tabBtn.setText("Tab");
        tabBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (VncDesktopController.get().isConnected()) {
                    VncDesktopController.get().sendSpecialKeysym(0xFF09);
                } else {
                    VoiceDuplexService.sendShortcutToMac("KEY_SPECIAL:TAB");
                }
            }
        });
        keysRow.addView(retBtn, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        keysRow.addView(bkspBtn, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        keysRow.addView(tabBtn, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        box.addView(keysRow);

        AlertDialog dlg = new AlertDialog.Builder(this)
                .setTitle("远程键盘输入")
                .setView(box)
                .setPositiveButton("发送并回车", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String t = input.getText().toString();
                        if (VoiceDuplexService.isSessionConnected()) {
                            if (!t.isEmpty()) VoiceDuplexService.sendTextToMacChunked(t);
                            VoiceDuplexService.sendShortcutToMac("KEY_SPECIAL:RETURN");
                        } else if (VncDesktopController.get().isConnected()) {
                            if (!t.isEmpty()) VncDesktopController.get().sendTextToMac(t + "\n");
                            else VncDesktopController.get().sendSpecialKeysym(0xFF0D);
                        } else {
                            Toast.makeText(VoiceMainActivity.this, "当前未连接电脑，文字已保留", Toast.LENGTH_SHORT).show();
                        }
                    }
                })
                .setNeutralButton("仅发送文字", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String t = input.getText().toString();
                        if (!t.isEmpty()) {
                            if (VoiceDuplexService.isSessionConnected()) {
                                VoiceDuplexService.sendTextToMacChunked(t);
                            } else if (VncDesktopController.get().isConnected()) {
                                VncDesktopController.get().sendTextToMac(t);
                            } else {
                                Toast.makeText(VoiceMainActivity.this, "当前未连接电脑，文字已保留", Toast.LENGTH_SHORT).show();
                            }
                        }
                    }
                })
                .setNegativeButton("关闭", null)
                .create();
        dlg.setOnDismissListener(new DialogInterface.OnDismissListener() {
            @Override
            public void onDismiss(DialogInterface dialog) {
                keyboardDialogShowing = false;
                refreshUiState();
            }
        });
        dlg.show();
    }

    private LinearLayout buildHorizontalToolCapsule(SpatialIconView iconView, TextView labelView) {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.HORIZONTAL);
        box.setGravity(Gravity.CENTER);
        box.setPadding(dp(8), dp(6), dp(10), dp(6));

        LinearLayout.LayoutParams icLp = new LinearLayout.LayoutParams(dp(16), dp(16));
        icLp.rightMargin = dp(5);
        box.addView(iconView, icLp);

        labelView.setTextSize(12.5f);
        labelView.setTypeface(Typeface.DEFAULT_BOLD);
        labelView.setSingleLine(true);
        labelView.setEllipsize(TextUtils.TruncateAt.END);
        box.addView(labelView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return box;
    }

    private void dismissCapturePopoverIfVisible() {
        uiHandler.removeCallbacks(autoDismissCapturePopoverRunnable);
        if (capturePopoverVisible) {
            capturePopoverVisible = false;
            if (capturePopoverPanel != null) {
                capturePopoverPanel.setVisibility(View.GONE);
            }
        }
    }

    private TextView buildCaptureFourCharButton(String label, final boolean isRecordingMode, View.OnClickListener onClick) {
        TextView btn = new TextView(this);
        btn.setText(label);
        btn.setTextSize(12.5f);
        btn.setTypeface(Typeface.DEFAULT_BOLD);
        btn.setGravity(Gravity.CENTER);
        btn.setSingleLine(true);
        btn.setTextColor(isRecordingMode ? 0xFF6EE7B7 : 0xFFE2E8F0);
        btn.setBackground(roundedBox(
                isRecordingMode ? 0x2610B981 : 0x12FFFFFF,
                dp(1),
                isRecordingMode ? 0x476EE7B7 : 0x1AFFFFFF,
                dp(11)));
        btn.setOnClickListener(onClick);
        return btn;
    }

    private LinearLayout buildCaptureFourGridPopover() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(8), dp(8), dp(8), dp(8));
        card.setBackground(roundedBox(0xF20D1622, dp(1), 0x22FFFFFF, dp(16)));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            card.setElevation(dp(12));
        }

        LinearLayout row1 = new LinearLayout(this);
        row1.setOrientation(LinearLayout.HORIZONTAL);
        TextView scenePhotoBtn = buildCaptureFourCharButton("实景拍照", false, new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                dismissCapturePopoverIfVisible();
                if (canSaveEye()) {
                    XrealEyeCameraController.get().capturePhotoToGallery(VoiceMainActivity.this, false);
                }
                refreshUiState();
            }
        });
        TextView mrPhotoBtn = buildCaptureFourCharButton("虚实拍照", false, new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                dismissCapturePopoverIfVisible();
                if (canSaveEye()) {
                    XrealEyeCameraController.get().capturePhotoToGallery(VoiceMainActivity.this, true);
                }
                refreshUiState();
            }
        });
        row1.addView(scenePhotoBtn, new LinearLayout.LayoutParams(0, dp(36), 1f));
        LinearLayout.LayoutParams r1RightLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
        r1RightLp.leftMargin = dp(6);
        row1.addView(mrPhotoBtn, r1RightLp);
        card.addView(row1, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout row2 = new LinearLayout(this);
        row2.setOrientation(LinearLayout.HORIZONTAL);
        TextView sceneVideoBtn = buildCaptureFourCharButton("实景录屏", true, new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                if (canSaveEye()) {
                    XrealEyeCameraController.get().toggleRecording(VoiceMainActivity.this, false);
                }
                refreshUiState();
            }
        });
        TextView mrVideoBtn = buildCaptureFourCharButton("虚实录屏", true, new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                dismissCapturePopoverIfVisible();
                if (canSaveEye()) {
                    XrealEyeCameraController.get().toggleRecording(VoiceMainActivity.this, true);
                }
                refreshUiState();
            }
        });
        row2.addView(sceneVideoBtn, new LinearLayout.LayoutParams(0, dp(36), 1f));
        LinearLayout.LayoutParams r2RightLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
        r2RightLp.leftMargin = dp(6);
        row2.addView(mrVideoBtn, r2RightLp);
        LinearLayout.LayoutParams row2Lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        row2Lp.topMargin = dp(6);
        card.addView(row2, row2Lp);
        return card;
    }

    private void styleSmartAiDockTile(boolean aiActive) {
        if (wakeTile == null || wakeTileIcon == null || wakeTileLabel == null) return;
        if (aiActive) {
            wakeTileIcon.setIcon(SpatialIconView.Icon.STOP_SQUARE);
            wakeTileIcon.setIconColor(0xFFFFC29E);
            wakeTileLabel.setText("打断");
            wakeTileLabel.setTextColor(0xFFFFC29E);
            wakeTile.setBackground(roundedBox(0x2EF56B4D, dp(1), 0x61FA8561, dp(17)));
        } else {
            wakeTileIcon.setIcon(SpatialIconView.Icon.WAKE_STAR_WING);
            wakeTileIcon.setIconColor(0xFFF0FDFA);
            wakeTileLabel.setText("唤醒 AI");
            wakeTileLabel.setTextColor(0xFFF0FDFA);
            wakeTile.setBackground(gradientBox(
                    GradientDrawable.Orientation.TL_BR,
                    0x3E0EA5E9,
                    0x3810B981,
                    dp(1),
                    0x5C38BDF8,
                    dp(17)));
        }
    }

    private void styleHoldTalkCapsule(boolean holding) {
        if (holdTalkTile == null || holdTalkTileIcon == null || holdTalkTileLabel == null) return;
        if (holding) {
            holdTalkTile.setBackground(roundedBox(0x476EE7B7, dp(1), 0x9E6EE7B7, dp(17)));
            holdTalkTileIcon.setIconColor(0xFFFFFFFF);
            holdTalkTileLabel.setTextColor(0xFFFFFFFF);
            holdTalkTileLabel.setText("松手结束");
        } else {
            holdTalkTile.setBackground(roundedBox(0x1810B981, dp(1), 0x336EE7B7, dp(17)));
            holdTalkTileIcon.setIconColor(0xFF6EE7B7);
            holdTalkTileLabel.setTextColor(0xFF6EE7B7);
            holdTalkTileLabel.setText("按住说话");
        }
    }

    private void showMrCompositionStylePicker() {
        final XrealEyeCameraController eye = XrealEyeCameraController.get();
        final XrealEyeCameraController.CompositionStyle cur = eye.getCompositionStyle();
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(18), dp(10), dp(18), dp(6));

        final AlertDialog[] holder = new AlertDialog[]{null};
        for (final XrealEyeCameraController.CompositionStyle st : XrealEyeCameraController.CompositionStyle.values()) {
            boolean active = (st == cur);
            Button item = styledButton(
                    (active ? "✓  " : "    ") + st.title,
                    active ? 0xFF133A38 : 0xFF121A28,
                    13.5f,
                    11);
            item.setTextColor(active ? 0xFF7DFCE0 : 0xFFE2E8F0);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            lp.topMargin = dp(8);
            item.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    eye.setCompositionStyle(st);
                    Toast.makeText(VoiceMainActivity.this, "已切换录屏构图：" + st.title, Toast.LENGTH_SHORT).show();
                    if (holder[0] != null) {
                        try { holder[0].dismiss(); } catch (Throwable ignored) {}
                    }
                    refreshUiState();
                }
            });
            box.addView(item, lp);
        }

        AlertDialog dlg = new AlertDialog.Builder(this)
                .setTitle("虚实录屏构图预设（1080p 30fps）")
                .setView(box)
                .setNegativeButton("关闭", null)
                .create();
        holder[0] = dlg;
        dlg.show();
    }

    private void disconnectEverything() {
        uiConfigEpoch.incrementAndGet();
        pendingPermConnectEpoch = 0L;
        manualPhoneBlackout = false;
        keyboardDialogShowing = false;
        dismissCapturePopoverIfVisible();
        VoiceDuplexService.setSkydiveActiveOptimistic(false);
        VoiceDictationCoordinator.get().cancelHold();
        XrealEyeCameraController.get().stopRecordingIfActive();
        engagePocketLockOverlay(false);
        if (vncCanvas != null) vncCanvas.resetZoom();
        VncDesktopController.get().stop();
        if (VoiceDuplexService.isServiceRunning()) {
            Intent stop = new Intent(VoiceMainActivity.this, VoiceDuplexService.class)
                    .setAction(VoiceDuplexService.ACTION_STOP);
            try {
                startService(stop);
            } catch (Throwable ignored) {
                stopService(new Intent(VoiceMainActivity.this, VoiceDuplexService.class));
            }
        }
        applyWindowBrightness(false);
        refreshUiState();
    }

    private String resolveEffectiveRawCodeInput() {
        String cur = codeInput != null ? codeInput.getText().toString().trim() : "";
        if (pendingDeepLinkRaw != null && pendingDeepLinkDisplayCode != null
                && cur.equalsIgnoreCase(pendingDeepLinkDisplayCode)) {
            return pendingDeepLinkRaw;
        }
        return cur;
    }

    /**
     * Security-hardened deep-link & notification pocket-lock handler:
     * - Handles EXTRA_ENGAGE_POCKET_LOCK from notification "防误触" action to engage in-app pocket lock
     * - For external `phudvoice://` URIs: clears intent data immediately, parses WITHOUT overwriting persistent prefs,
     *   wipes `macPassInput` + transient memory if target secret/host/port differs from saved config,
     *   and NEVER auto-calls `onStartOrCancelClicked()`!
     */
    private void handleIntentLink(Intent intent) {
        if (intent == null) return;

        if (intent.getBooleanExtra(VoiceDuplexService.EXTRA_ENGAGE_POCKET_LOCK, false)
                || VoiceDuplexService.ACTION_TOGGLE_TOUCH_LOCK.equals(intent.getAction())) {
            intent.removeExtra(VoiceDuplexService.EXTRA_ENGAGE_POCKET_LOCK);
            if (VoiceDuplexService.ACTION_TOGGLE_TOUCH_LOCK.equals(intent.getAction())) {
                intent.setAction(null);
            }
            setIntent(intent);
            if (isAnySessionActive()) {
                boolean currentlyLocked = inAppLockOverlay != null && inAppLockOverlay.getVisibility() == View.VISIBLE;
                engagePocketLockOverlay(!currentlyLocked);
            }
        }

        Uri data = intent.getData();
        if (data != null && "phudvoice".equalsIgnoreCase(data.getScheme())) {
            uiConfigEpoch.incrementAndGet();
            pendingPermConnectEpoch = 0L;
            String raw = data.toString();
            // Clear intent URI immediately so rotation/relaunch never re-injects stale external links
            intent.setData(null);
            setIntent(intent);

            VoiceCodeConfig incoming = VoiceCodeConfig.parseWithContext(null, raw, false);
            VoiceCodeConfig saved = VoiceCodeConfig.load(this);
            boolean sameSavedTarget = VoiceCodeConfig.isSameTarget(saved, incoming);

            String displayCode = incoming.valid
                    ? incoming.getDisplayShortCode()
                    : raw.trim();

            suppressInputWatchers = true;
            try {
                codeInput.setText(displayCode);
                codeInput.setSelection(displayCode.length());
                if (!sameSavedTarget) {
                    // Different target Mac or unverified link: wipe password box & transient session state; do NOT overwrite prefs!
                    macPassInput.setText("");
                    autoFilledPasswordTarget = null;
                    VoiceCodeConfig.clearTransientSessionState();
                    VncDesktopController.get().promoteVerifiedVoiceHost("");
                }
            } finally {
                suppressInputWatchers = false;
            }

            if (incoming.valid) {
                pendingDeepLinkRaw = incoming.toCanonicalTargetSpec();
                pendingDeepLinkDisplayCode = displayCode;
                showingDeepLinkPromptBanner = true;
                statusView.setOnClickListener(null);
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(sameSavedTarget ? 0xFF5EEAD4 : 0xFFFBBF24);
                statusView.setText(sameSavedTarget
                        ? "已载入连接码，请手动点击「一键连接」确认发起"
                        : "检测到新的电脑连接码，已清空旧密码，请核对后手动点击「一键连接」");
            } else {
                pendingDeepLinkRaw = null;
                pendingDeepLinkDisplayCode = null;
                showingDeepLinkPromptBanner = true;
                statusView.setOnClickListener(null);
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(0xFFF87171);
                statusView.setText("外部连接码格式无效，请重新核对");
            }
            // NEVER auto-call onStartOrCancelClicked() from an external deep link!
        }
    }

    private void onStartOrCancelClicked() {
        ensurePermissionsAndStart(false);
    }

    private void showDeferredConnectAfterPermissionHint() {
        if (statusView != null) {
            showingDeepLinkPromptBanner = true;
            statusView.setOnClickListener(null);
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFFBBF24);
            statusView.setText(DEFERRED_FGS_CONNECT_HINT);
        }
    }

    private boolean tryStartVoiceServiceSafely(Intent startIntent) {
        if (isFinishing() || isDestroyed() || !isActivityInForeground) {
            return false;
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(startIntent);
            } else {
                startService(startIntent);
            }
            return true;
        } catch (RuntimeException fgsBlockedEx) {
            // Covers Android 12–15 ForegroundServiceStartNotAllowedException / IllegalStateException / SecurityException
            return false;
        }
    }

    private void ensurePermissionsAndStart(boolean fromPermCallback) {
        if (isAnySessionActive()) {
            disconnectEverything();
            return;
        }

        String sourceRaw = resolveEffectiveRawCodeInput();
        String pass = macPassInput.getText().toString();
        boolean remember = rememberPassCheck != null && rememberPassCheck.isChecked();
        VoiceCodeConfig parsed = VoiceCodeConfig.parseWithContext(this, sourceRaw, false);
        if (!parsed.valid || parsed.candidateHosts.isEmpty()) {
            showingDeepLinkPromptBanner = true;
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFF87171);
            statusView.setText("请输入电脑端显示的 14 位连接码或有效端口链接");
            return;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !fromPermCallback) {
            List<String> missing = new ArrayList<>();
            boolean needMic = checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED;
            if (needMic) {
                missing.add(Manifest.permission.RECORD_AUDIO);
            }
            if (!requestedOptionalPermsOnce) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
                        && checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
                    missing.add(Manifest.permission.BLUETOOTH_CONNECT);
                }
                if (Build.VERSION.SDK_INT >= 33
                        && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                    missing.add(Manifest.permission.POST_NOTIFICATIONS);
                }
                if (!missing.isEmpty()) {
                    requestedOptionalPermsOnce = true;
                }
            }
            if (!missing.isEmpty()) {
                pendingPermConnectEpoch = uiConfigEpoch.get();
                requestPermissions(missing.toArray(new String[0]), REQ_PERMS);
                return;
            }
        }

        String cleanDisp = parsed.getDisplayShortCode();
        if (!cleanDisp.isEmpty() && !cleanDisp.equals(codeInput.getText().toString())) {
            suppressInputWatchers = true;
            try {
                codeInput.setText(cleanDisp);
                codeInput.setSelection(cleanDisp.length());
            } finally {
                suppressInputWatchers = false;
            }
        }

        String canonicalSpec = parsed.toCanonicalTargetSpec();
        VoiceCodeConfig.saveAll(this, canonicalSpec, customMacUser, pass, remember);
        pendingDeepLinkRaw = canonicalSpec;
        pendingDeepLinkDisplayCode = cleanDisp;
        showingDeepLinkPromptBanner = false;
        if (remember && !pass.isEmpty()) {
            autoFilledPasswordTarget = VoiceCodeConfig.load(this);
        }

        boolean micGranted = Build.VERSION.SDK_INT < Build.VERSION_CODES.M
                || checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;

        if (!micGranted) {
            if (!pass.isEmpty()) {
                VncDesktopController.get().startWithCandidates(this, parsed.candidateHosts, customMacUser, pass);
            }
            showingDeepLinkPromptBanner = true;
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFFBBF24);
            statusView.setText("未开启麦克风权限（语音暂不可用，点此前往系统设置授权）");
            statusView.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    try {
                        Intent it = new Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.parse("package:" + getPackageName()));
                        startActivity(it);
                    } catch (Throwable ignored) {}
                }
            });
            refreshUiState();
            return;
        }
        statusView.setOnClickListener(null);

        Intent start = new Intent(this, VoiceDuplexService.class).setAction(VoiceDuplexService.ACTION_START);
        if (!tryStartVoiceServiceSafely(start)) {
            showDeferredConnectAfterPermissionHint();
            return;
        }
        refreshUiState();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_SAVE_EYE) {
            boolean granted = grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            Toast.makeText(this, granted ? "已授权，请再点一次拍照或录屏" : "无法保存，请允许写入相册", Toast.LENGTH_SHORT).show();
            return;
        }
        if (requestCode == REQ_PERMS) {
            requestedOptionalPermsOnce = true;
            long expectedEpoch = pendingPermConnectEpoch;
            pendingPermConnectEpoch = 0L;
            if (expectedEpoch == 0L || expectedEpoch != uiConfigEpoch.get()) {
                return;
            }
            if (isFinishing() || isDestroyed() || !isActivityInForeground) {
                showDeferredConnectAfterPermissionHint();
                return;
            }
            ensurePermissionsAndStart(true);
        }
    }

    public void setCodeAndPasswordForTest(String rawCode, String macPass, boolean remember) {
        if (codeInput != null) {
            codeInput.setText(rawCode != null ? rawCode : "");
            if (VoiceCodeConfig.hasExplicitRouteMetadata(rawCode)) {
                VoiceCodeConfig p = VoiceCodeConfig.parseWithContext(null, rawCode, false);
                if (p.valid) {
                    pendingDeepLinkRaw = p.toCanonicalTargetSpec();
                    pendingDeepLinkDisplayCode = p.getDisplayShortCode();
                    suppressInputWatchers = true;
                    try {
                        codeInput.setText(pendingDeepLinkDisplayCode);
                    } finally {
                        suppressInputWatchers = false;
                    }
                }
            }
        }
        if (macPassInput != null) {
            macPassInput.setText(macPass != null ? macPass : "");
        }
        if (rememberPassCheck != null) {
            rememberPassCheck.setChecked(remember);
        }
    }

    public void clickConnectForTest() {
        onStartOrCancelClicked();
    }

    public String getDisplayedStatusTextForTest() {
        return statusView != null ? statusView.getText().toString() : "";
    }

    private void refreshUiState() {
        VncDesktopController vnc = VncDesktopController.get();
        boolean voiceConn = VoiceDuplexService.isSessionConnected();
        boolean voiceRun = VoiceDuplexService.isServiceRunning();
        boolean vncConn = vnc.isConnected();
        boolean vncConnecting = vnc.isConnecting();
        boolean vncReconnecting = vnc.isReconnecting();
        boolean sessionActive = vncConn || voiceConn || vncConnecting || vncReconnecting || voiceRun;
        boolean pocketLocked = inAppLockOverlay != null && inAppLockOverlay.getVisibility() == View.VISIBLE;

        syncPredictiveBackRegistration(sessionActive || pocketLocked);

        if (sessionActive) {
            setupScrollView.setVisibility(View.GONE);
            workspaceLayer.setVisibility(View.VISIBLE);

            boolean extHmd = vnc.isPresentationShowing();
            boolean useBlackoutTrackpad = (extHmd && vnc.hasFirstFrame()) || manualPhoneBlackout;
            vncCanvas.setBlackoutTrackpadMode(useBlackoutTrackpad);
            applyWindowBrightness(useBlackoutTrackpad || pocketLocked);

            GradientDrawable dotBg = new GradientDrawable();
            dotBg.setShape(GradientDrawable.OVAL);
            int curW = vnc.getFbWidth();
            String tierText = curW >= 3200 ? "3.5K" : (curW >= 2800 ? "3K" : (curW >= 2200 ? "2.5K" : "1080p"));
            if (!vncConn && !voiceConn) {
                dotBg.setColor(0xFF38BDF8);
                hudTopBadge.setText("正在连接...");
                hudTopBadge.setTextColor(0xFFCBD5E1);
            } else if (vncConn && voiceConn) {
                boolean downshifted = curW > 0 && curW <= 1920;
                dotBg.setColor(downshifted ? 0xFFFBBF24 : 0xFF34D399);
                hudTopBadge.setText(tierText + " · 60fps");
                hudTopBadge.setTextColor(0xFFE2E8F0);
            } else if (voiceConn) {
                if (vncConnecting || vncReconnecting) {
                    dotBg.setColor(0xFFFBBF24);
                    hudTopBadge.setText("语音在线 · 桌面重连中");
                    hudTopBadge.setTextColor(0xFFFDE68A);
                } else {
                    dotBg.setColor(0xFF34D399);
                    hudTopBadge.setText("语音与触控在线");
                    hudTopBadge.setTextColor(0xFFE2E8F0);
                }
            } else {
                dotBg.setColor(voiceRun ? 0xFFFBBF24 : 0xFF34D399);
                hudTopBadge.setText(voiceRun ? (tierText + " · 语音重连中") : (tierText + " · 60fps"));
                hudTopBadge.setTextColor(0xFFE2E8F0);
            }
            statusDot.setBackground(dotBg);

            float zoom = vncCanvas.getZoomScale();
            if (vncConn && !useBlackoutTrackpad && zoom > 1.03f) {
                zoomResetLabel.setText(String.format(Locale.US, "%.1f× 复位", zoom));
                zoomResetPill.setVisibility(View.VISIBLE);
            } else {
                zoomResetPill.setVisibility(View.GONE);
            }

            XrealEyeCameraController eye = XrealEyeCameraController.get();
            boolean eyeAvail = eye.isEyeAvailable() && VoiceDuplexService.canUseEye();
            boolean mrRec = eye.isRecording();
            if (captureMenuPill != null) {
                if (extHmd && (eyeAvail || mrRec)) {
                    captureMenuPill.setVisibility(View.VISIBLE);
                    if (mrRec) {
                        int sec = eye.getRecordingElapsedSeconds();
                        captureMenuIcon.setIcon(SpatialIconView.Icon.STOP_SQUARE);
                        captureMenuIcon.setIconColor(0xFFFF9B94);
                        captureMenuLabel.setText(String.format(Locale.US, "%02d:%02d 停止", sec / 60, sec % 60));
                        captureMenuLabel.setTextColor(0xFFFFB4B4);
                        captureMenuPill.setBackground(roundedBox(0xEA47151A, dp(1), 0x8CF87171, dp(999)));
                    } else {
                        captureMenuIcon.setIcon(SpatialIconView.Icon.CAMERA);
                        captureMenuIcon.setIconColor(capturePopoverVisible ? 0xFF6EE7B7 : 0xFFCBD5E1);
                        captureMenuLabel.setText("拍摄");
                        captureMenuLabel.setTextColor(capturePopoverVisible ? 0xFF6EE7B7 : 0xFFCBD5E1);
                        captureMenuPill.setBackground(roundedBox(
                                capturePopoverVisible ? 0x2910B981 : 0xCC0B111C,
                                dp(1),
                                capturePopoverVisible ? 0x6B6EE7B7 : 0x1AFFFFFF,
                                dp(999)));
                    }
                } else {
                    captureMenuPill.setVisibility(View.GONE);
                    dismissCapturePopoverIfVisible();
                }
            }
            if (capturePopoverPanel != null) {
                capturePopoverPanel.setVisibility((capturePopoverVisible && extHmd && eyeAvail && !mrRec && !pocketLocked)
                        ? View.VISIBLE : View.GONE);
            }

            screenModePill.setVisibility(View.VISIBLE);
            if (extHmd) {
                boolean cornerMode = vnc.isGlassesCornerMode();
                screenModeIcon.setIcon(cornerMode ? SpatialIconView.Icon.FOCUS_EXPAND : SpatialIconView.Icon.CORNER_PIP);
                screenModeIcon.setIconColor(cornerMode ? 0xFF6EE7B7 : 0xFFCBD5E1);
                screenModeLabel.setText(cornerMode ? "聚焦" : "小窗");
                screenModeLabel.setTextColor(cornerMode ? 0xFF6EE7B7 : 0xFFCBD5E1);
                screenModePill.setBackground(roundedBox(
                        cornerMode ? 0x2910B981 : 0xCC0B111C,
                        dp(1),
                        cornerMode ? 0x6B6EE7B7 : 0x1AFFFFFF,
                        dp(999)));
            } else {
                screenModeIcon.setIcon(useBlackoutTrackpad ? SpatialIconView.Icon.DISPLAY : SpatialIconView.Icon.TRACKPAD);
                screenModeIcon.setIconColor(0xFFCBD5E1);
                screenModeLabel.setText(useBlackoutTrackpad ? "看画面" : "触控板");
                screenModeLabel.setTextColor(0xFFCBD5E1);
                screenModePill.setBackground(roundedBox(0xCC0B111C, dp(1), 0x1AFFFFFF, dp(999)));
            }

            String warnMsg = VoiceDuplexService.getActiveFeishuStateText();
            if (warnMsg != null && !warnMsg.isEmpty()) {
                workspaceWarnBanner.setText(warnMsg);
                workspaceWarnBanner.setVisibility(View.VISIBLE);
            } else {
                workspaceWarnBanner.setVisibility(View.GONE);
            }

            boolean muted = VoiceDuplexService.isMicMuted();
            micTileIcon.setIcon(muted ? SpatialIconView.Icon.MIC_OFF : SpatialIconView.Icon.MIC);
            micTileLabel.setText(muted ? "静音" : "开麦");
            if (muted) {
                styleIdleDockTile(micTile, micTileIcon, micTileLabel);
            } else {
                styleActiveMintDockTile(micTile, micTileIcon, micTileLabel);
            }

            styleSmartAiDockTile(VoiceDuplexService.isSkydiveActive());

            boolean kbdActive = vnc.isHeadsetKeyboardVisible() || keyboardDialogShowing;
            kbdTileLabel.setText(kbdActive ? "收键盘" : "键盘");
            if (kbdActive) {
                styleActiveMintDockTile(kbdTile, kbdTileIcon, kbdTileLabel);
            } else {
                styleIdleDockTile(kbdTile, kbdTileIcon, kbdTileLabel);
            }

            styleHoldTalkCapsule(VoiceDictationCoordinator.get().isActive());
        } else {
            workspaceLayer.setVisibility(View.GONE);
            if (pocketLocked) {
                engagePocketLockOverlay(false);
            }
            setupScrollView.setVisibility(View.VISIBLE);
            applyWindowBrightness(false);

            primaryConnectBtn.setText("一键连接");

            if (!showingDeepLinkPromptBanner) {
                String vErr = vnc.getLastError();
                String sMsg = !vErr.isEmpty() ? vErr : VoiceDuplexService.getStatusText();
                if (sMsg != null && !sMsg.isEmpty() && !"未连接".equals(sMsg)) {
                    statusView.setVisibility(View.VISIBLE);
                    statusView.setTextColor(
                            sMsg.contains("不正确") || sMsg.contains("错误") || sMsg.contains("无法") || sMsg.contains("拦截")
                                    ? 0xFFF87171
                                    : 0xFF5EEAD4);
                    statusView.setText(sMsg);
                } else {
                    statusView.setVisibility(View.GONE);
                }
            }
        }
    }
}
