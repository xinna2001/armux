package com.pockethud.voice;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.List;

public class VoiceMainActivity extends Activity implements VncDesktopController.UiListener {
    private static final int REQ_PERMS = 2901;

    private EditText codeInput;
    private EditText macPassInput;
    private CheckBox rememberPassCheck;
    private Button primaryConnectBtn;
    private Button updateBannerBtn;
    private TextView statusView;
    private LinearLayout setupCard;

    private FrameLayout workspaceLayer;
    private VncCanvasView vncCanvas;
    private TextView hudTopBadge;
    private LinearLayout feishuFallbackCard;
    private TextView feishuFallbackStatus;
    private Button feishuLaunchBtn;
    private Button screenModeBtn;
    private Button muteToggleBtn;
    private FrameLayout inAppLockOverlay;

    private boolean windowDimmed = false;
    private boolean manualPhoneBlackout = false;
    private boolean hideFeishuCardManually = false;
    private long lastAutoJumpedFeishuSeq = 0L;
    private String lastAutoJumpedUrl = "";
    private AppUpdateManager.ReleaseInfo pendingReleaseInfo = null;
    private String customMacUser = "bytedance";
    private boolean requestedOptionalPermsOnce = false;

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private Runnable inAppUnlockRunnable;
    private long lastInAppTapMs = 0L;

    private final Runnable pollUiRunnable = new Runnable() {
        @Override
        public void run() {
            refreshUiState();
            uiHandler.postDelayed(this, 600);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        buildUi();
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
        VncDesktopController.get().attachUi(this, this);
    }

    @Override
    protected void onResume() {
        super.onResume();
        VncDesktopController.get().attachUi(this, this);
        uiHandler.post(pollUiRunnable);
    }

    @Override
    protected void onPause() {
        uiHandler.removeCallbacks(pollUiRunnable);
        super.onPause();
    }

    @Override
    protected void onStop() {
        VncDesktopController.get().detachUi(this);
        super.onStop();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && codeInput != null && codeInput.getText().toString().trim().isEmpty()) {
            tryPasteFromClipboard();
        }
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

    private void applyWindowBrightness(boolean dimToMinimum) {
        if (windowDimmed == dimToMinimum) return;
        windowDimmed = dimToMinimum;
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        lp.screenBrightness = dimToMinimum ? 0.01f : WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE;
        getWindow().setAttributes(lp);
    }

    private Button styledButton(String text, int bgColor, float textSizeSp, int padVdp) {
        Button b = new Button(this);
        b.setText(text);
        b.setAllCaps(false);
        b.setTextSize(textSizeSp);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setTextColor(Color.WHITE);
        b.setPadding(dp(10), dp(padVdp), dp(10), dp(padVdp));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(bgColor);
        bg.setCornerRadius(dp(12));
        b.setBackground(bg);
        return b;
    }

    private EditText styledInput(String hint, boolean password) {
        EditText ed = new EditText(this);
        ed.setSingleLine(true);
        ed.setHint(hint);
        ed.setHintTextColor(0xFF475569);
        ed.setTextColor(Color.WHITE);
        ed.setTextSize(15.5f);
        ed.setTypeface(Typeface.MONOSPACE);
        ed.setGravity(Gravity.CENTER);
        ed.setInputType(password
                ? (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD)
                : (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS));
        ed.setPadding(dp(14), dp(13), dp(14), dp(13));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(0xFF071318);
        bg.setCornerRadius(dp(12));
        bg.setStroke(dp(1), 0xFF1E3A44);
        ed.setBackground(bg);
        return ed;
    }

    private void buildUi() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            getWindow().setStatusBarColor(Color.BLACK);
            getWindow().setNavigationBarColor(Color.BLACK);
        }

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF071318);

        int maxW = Math.min(getResources().getDisplayMetrics().widthPixels - dp(36), dp(430));

        // 1. Minimalist Setup Card (Single App: Voice + Built-in ARD VNC + Dual-Screen HMD)
        setupCard = new LinearLayout(this);
        setupCard.setOrientation(LinearLayout.VERTICAL);
        setupCard.setGravity(Gravity.CENTER_HORIZONTAL);
        setupCard.setPadding(dp(22), dp(24), dp(22), dp(24));
        GradientDrawable cardBg = new GradientDrawable();
        cardBg.setColor(0xFF0D2129);
        cardBg.setCornerRadius(dp(20));
        cardBg.setStroke(dp(1), 0x5534D399);
        setupCard.setBackground(cardBg);
        FrameLayout.LayoutParams setupLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        setupLp.gravity = Gravity.CENTER;
        setupCard.setLayoutParams(setupLp);

        LinearLayout headerRow = new LinearLayout(this);
        headerRow.setOrientation(LinearLayout.HORIZONTAL);
        headerRow.setGravity(Gravity.CENTER_VERTICAL);
        TextView title = new TextView(this);
        title.setText("🕶️ ARMux 安全版 v1.7.1");
        title.setTextSize(20.5f);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(Color.WHITE);
        headerRow.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView gearBtn = new TextView(this);
        gearBtn.setText("⚙️");
        gearBtn.setTextSize(19f);
        gearBtn.setPadding(dp(6), dp(2), dp(2), dp(2));
        gearBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showMacUserSettingsDialog();
            }
        });
        headerRow.addView(gearBtn);
        setupCard.addView(headerRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        updateBannerBtn = styledButton("⬆️ 发现新版本 · 点击一键下载更新", 0xFF0284C7, 13f, 10);
        updateBannerBtn.setVisibility(View.GONE);
        LinearLayout.LayoutParams upLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        upLp.topMargin = dp(10);
        updateBannerBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startOneTapUpdate();
            }
        });
        setupCard.addView(updateBannerBtn, upLp);

        TextView subtitle = new TextView(this);
        subtitle.setText("同网段内置原生 VNC 桌面 · 跨飞连自动支持飞书会议投屏回退\n插头显自动双屏（眼镜亮桌面 · 手机纯黑触控板 + OpenAI 双向语音）");
        subtitle.setTextSize(12f);
        subtitle.setTextColor(0xFF94A3B8);
        subtitle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(8);
        setupCard.addView(subtitle, subLp);

        VoiceCodeConfig saved = VoiceCodeConfig.load(this);
        customMacUser = saved.macUsername;

        codeInput = styledInput("输入电脑 14 位连接码", false);
        if (!saved.rawInput.isEmpty()) {
            codeInput.setText(saved.rawInput);
            codeInput.setSelection(saved.rawInput.length());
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

        LinearLayout passOptRow = new LinearLayout(this);
        passOptRow.setOrientation(LinearLayout.HORIZONTAL);
        passOptRow.setGravity(Gravity.CENTER_VERTICAL);
        rememberPassCheck = new CheckBox(this);
        rememberPassCheck.setText("记住密码（Keystore 加密）");
        rememberPassCheck.setTextSize(12f);
        rememberPassCheck.setTextColor(0xFF94A3B8);
        rememberPassCheck.setChecked(saved.rememberPassword);
        passOptRow.addView(rememberPassCheck, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        Button clearPassBtn = styledButton("🗑️ 清除", 0xFF1E293B, 11.5f, 6);
        clearPassBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                macPassInput.setText("");
                rememberPassCheck.setChecked(false);
                VoiceCodeConfig.clearSavedPassword(VoiceMainActivity.this);
                Toast.makeText(VoiceMainActivity.this, "已清除本机保存的开机密码", Toast.LENGTH_SHORT).show();
            }
        });
        passOptRow.addView(clearPassBtn);
        LinearLayout.LayoutParams optRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        optRowLp.topMargin = dp(6);
        setupCard.addView(passOptRow, optRowLp);

        primaryConnectBtn = styledButton("🚀 一键连接（内置桌面 + 全双工语音）", 0xFF10B981, 15.5f, 14);
        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(15);
        primaryConnectBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onStartOrCancelClicked();
            }
        });
        setupCard.addView(primaryConnectBtn, btnLp);

        statusView = new TextView(this);
        statusView.setTextSize(12f);
        statusView.setTextColor(0xFF34D399);
        statusView.setGravity(Gravity.CENTER);
        statusView.setVisibility(View.GONE);
        LinearLayout.LayoutParams stLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        stLp.topMargin = dp(12);
        setupCard.addView(statusView, stLp);

        // 2. Full-Screen All-in-One Workspace (Built-in VNC Desktop OR Pure Black OLED Trackpad + Floating HUD)
        workspaceLayer = new FrameLayout(this);
        workspaceLayer.setBackgroundColor(Color.BLACK);
        workspaceLayer.setVisibility(View.GONE);

        vncCanvas = new VncCanvasView(this);
        workspaceLayer.addView(vncCanvas, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        hudTopBadge = new TextView(this);
        hudTopBadge.setText("🟢 在线");
        hudTopBadge.setTextSize(11.5f);
        hudTopBadge.setTextColor(0xCC34D399);
        hudTopBadge.setPadding(dp(12), dp(5), dp(12), dp(5));
        GradientDrawable badgeBg = new GradientDrawable();
        badgeBg.setColor(0xAA061217);
        badgeBg.setCornerRadius(dp(999));
        hudTopBadge.setBackground(badgeBg);
        FrameLayout.LayoutParams topLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        topLp.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        topLp.topMargin = statusBarTopInset() + dp(4);
        workspaceLayer.addView(hudTopBadge, topLp);

        // 2b. Cross-Subnet Port 5900 Blocked -> One-Tap Feishu Meeting Share Fallback Card
        feishuFallbackCard = new LinearLayout(this);
        feishuFallbackCard.setOrientation(LinearLayout.VERTICAL);
        feishuFallbackCard.setGravity(Gravity.CENTER_HORIZONTAL);
        feishuFallbackCard.setPadding(dp(18), dp(16), dp(18), dp(16));
        GradientDrawable fbBg = new GradientDrawable();
        fbBg.setColor(0xEE0B1D26);
        fbBg.setCornerRadius(dp(18));
        fbBg.setStroke(dp(1), 0x6638BDF8);
        feishuFallbackCard.setBackground(fbBg);
        feishuFallbackCard.setVisibility(View.GONE);

        TextView fbTitle = new TextView(this);
        fbTitle.setText("📹 跨网段飞书会议投屏模式");
        fbTitle.setTextSize(15.5f);
        fbTitle.setTypeface(Typeface.DEFAULT_BOLD);
        fbTitle.setTextColor(Color.WHITE);
        feishuFallbackCard.addView(fbTitle);

        feishuFallbackStatus = new TextView(this);
        feishuFallbackStatus.setText("跨网段 :5900 画面被网关拦截，但全双工语音与远程触控板已接通！点击下方一键让 Mac 拉起飞书共享桌面：");
        feishuFallbackStatus.setTextSize(12f);
        feishuFallbackStatus.setTextColor(0xFFCBD5E1);
        feishuFallbackStatus.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams fbStLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        fbStLp.topMargin = dp(8);
        feishuFallbackCard.addView(feishuFallbackStatus, fbStLp);

        feishuLaunchBtn = styledButton("📹 一键拉起 Mac 飞书会议投屏", 0xFF10B981, 14.5f, 12);
        LinearLayout.LayoutParams fbBtnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        fbBtnLp.topMargin = dp(12);
        feishuLaunchBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                triggerOrOpenFeishuMeeting();
            }
        });
        feishuFallbackCard.addView(feishuLaunchBtn, fbBtnLp);

        LinearLayout fbSubRow = new LinearLayout(this);
        fbSubRow.setOrientation(LinearLayout.HORIZONTAL);
        Button retryVncBtn = styledButton("🔄 重试内置桌面", 0xFF1E293B, 11.5f, 8);
        retryVncBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                VoiceCodeConfig savedCfg = VoiceCodeConfig.load(VoiceMainActivity.this);
                List<String> hosts = new ArrayList<>();
                if (!VoiceDuplexService.getActiveHost().isEmpty()) hosts.add(VoiceDuplexService.getActiveHost());
                hosts.addAll(savedCfg.candidateHosts);
                VncDesktopController.get().startWithCandidates(VoiceMainActivity.this, hosts, savedCfg.macUsername, savedCfg.macPassword);
            }
        });
        Button hideCardBtn = styledButton("🕹️ 纯黑全屏触控板", 0xFF0F172A, 11.5f, 8);
        hideCardBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                hideFeishuCardManually = true;
                refreshUiState();
            }
        });
        LinearLayout.LayoutParams r1Lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        LinearLayout.LayoutParams r2Lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        r2Lp.leftMargin = dp(8);
        fbSubRow.addView(retryVncBtn, r1Lp);
        fbSubRow.addView(hideCardBtn, r2Lp);
        LinearLayout.LayoutParams subRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subRowLp.topMargin = dp(8);
        feishuFallbackCard.addView(fbSubRow, subRowLp);

        FrameLayout.LayoutParams fbCardLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        fbCardLp.gravity = Gravity.CENTER;
        workspaceLayer.addView(feishuFallbackCard, fbCardLp);

        LinearLayout bottomBar = new LinearLayout(this);
        bottomBar.setOrientation(LinearLayout.HORIZONTAL);
        bottomBar.setGravity(Gravity.CENTER);
        bottomBar.setPadding(dp(8), dp(7), dp(8), dp(7));
        GradientDrawable barBg = new GradientDrawable();
        barBg.setColor(0xCC09181F);
        barBg.setCornerRadius(dp(16));
        barBg.setStroke(dp(1), 0x4434D399);
        bottomBar.setBackground(barBg);

        Button wakeBtn = styledButton("⌥ AI", 0xFF0EA5E9, 12.5f, 9);
        wakeBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                if (VoiceDuplexService.isMicMuted()) {
                    VoiceDuplexService.setMicMuted(false);
                    refreshUiState();
                }
                VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
            }
        });

        Button escBtn = styledButton("⏹ 打断", 0xFF7F1D1D, 12f, 9);
        escBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                VoiceDuplexService.sendShortcutToMac("STOP_SKYDIVE");
            }
        });

        Button kbdBtn = styledButton("⌨️ 键盘", 0xFF1E293B, 12f, 9);
        kbdBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showQuickKeyboardDialog();
            }
        });

        screenModeBtn = styledButton("🕶️ 黑屏板", 0xFF0F172A, 12f, 9);
        screenModeBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (VncDesktopController.get().isPresentationShowing()) {
                    VncDesktopController.get().toggleGlassesFillFullScreen();
                } else {
                    manualPhoneBlackout = !manualPhoneBlackout;
                }
                refreshUiState();
            }
        });

        muteToggleBtn = styledButton("🎙️ 麦", 0xFF065F46, 12f, 9);
        muteToggleBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                VoiceDuplexService.setMicMuted(!VoiceDuplexService.isMicMuted());
                refreshUiState();
            }
        });

        Button pocketBtn = styledButton("🌑 揣兜", 0xFF020617, 12f, 9);
        pocketBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                inAppLockOverlay.setVisibility(View.VISIBLE);
                applyWindowBrightness(true);
            }
        });

        Button feishuQuickBtn = styledButton("📹 飞书", 0xFF0284C7, 12f, 9);
        feishuQuickBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                hideFeishuCardManually = false;
                feishuFallbackCard.setVisibility(View.VISIBLE);
                triggerOrOpenFeishuMeeting();
            }
        });

        Button stopBtn = styledButton("🔒 断开", 0xFF334155, 12f, 9);
        stopBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                disconnectEverything();
            }
        });

        View[] btns = new View[]{wakeBtn, escBtn, kbdBtn, feishuQuickBtn, screenModeBtn, muteToggleBtn, pocketBtn, stopBtn};
        for (int i = 0; i < btns.length; i++) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(4);
            bottomBar.addView(btns[i], lp);
        }

        FrameLayout.LayoutParams barLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        barLp.gravity = Gravity.BOTTOM;
        barLp.leftMargin = dp(8);
        barLp.rightMargin = dp(8);
        barLp.bottomMargin = dp(12);
        workspaceLayer.addView(bottomBar, barLp);

        // 3. Pure #000000 Pocket Lock Overlay + Bottom-Right Same-Spot Unlock Button
        inAppLockOverlay = new FrameLayout(this);
        inAppLockOverlay.setBackgroundColor(Color.BLACK);
        inAppLockOverlay.setVisibility(View.GONE);
        TextView lockTxt = new TextView(this);
        lockTxt.setText("🌑 揣兜防误触已锁定\n双击屏幕 = 盲按 ⌥ 唤醒 AI\n点右下角解锁或长按 1.5 秒解锁");
        lockTxt.setTextColor(0x44FFFFFF);
        lockTxt.setTextSize(13f);
        lockTxt.setGravity(Gravity.CENTER);
        FrameLayout.LayoutParams ltLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        ltLp.gravity = Gravity.CENTER;
        inAppLockOverlay.addView(lockTxt, ltLp);

        Button sameSpotUnlockBtn = styledButton("🔓 解锁", 0xFF0F242C, 12f, 10);
        sameSpotUnlockBtn.setTextColor(0xCC6EE7B7);
        sameSpotUnlockBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                inAppLockOverlay.setVisibility(View.GONE);
                refreshUiState();
            }
        });
        FrameLayout.LayoutParams unLp = new FrameLayout.LayoutParams(
                dp(74), ViewGroup.LayoutParams.WRAP_CONTENT);
        unLp.gravity = Gravity.BOTTOM | Gravity.END;
        unLp.rightMargin = dp(16);
        unLp.bottomMargin = dp(18);
        inAppLockOverlay.addView(sameSpotUnlockBtn, unLp);

        inAppLockOverlay.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(View v, MotionEvent ev) {
                int act = ev.getActionMasked();
                if (act == MotionEvent.ACTION_DOWN) {
                    inAppUnlockRunnable = new Runnable() {
                        @Override
                        public void run() {
                            v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                            inAppLockOverlay.setVisibility(View.GONE);
                            refreshUiState();
                        }
                    };
                    uiHandler.postDelayed(inAppUnlockRunnable, 1450L);
                } else if (act == MotionEvent.ACTION_UP || act == MotionEvent.ACTION_CANCEL) {
                    if (inAppUnlockRunnable != null) {
                        uiHandler.removeCallbacks(inAppUnlockRunnable);
                        inAppUnlockRunnable = null;
                    }
                    if (act == MotionEvent.ACTION_UP) {
                        long now = System.currentTimeMillis();
                        if (now - lastInAppTapMs < 350L) {
                            if (VoiceDuplexService.isMicMuted()) {
                                VoiceDuplexService.setMicMuted(false);
                                refreshUiState();
                            }
                            VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
                            lastInAppTapMs = 0L;
                        } else {
                            lastInAppTapMs = now;
                        }
                    }
                }
                return true;
            }
        });

        root.addView(setupCard);
        root.addView(workspaceLayer, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        root.addView(inAppLockOverlay, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
    }

    private void checkGithubUpdateSilently(final boolean manualToast) {
        AppUpdateManager.checkForUpdates(true, new AppUpdateManager.CheckCallback() {
            @Override
            public void onResult(AppUpdateManager.ReleaseInfo info, String error) {
                if (info != null && info.hasUpdate) {
                    pendingReleaseInfo = info;
                    if (updateBannerBtn != null) {
                        updateBannerBtn.setText("⬆️ 发现新版本 v" + info.latestVersion + " · 点击一键更新");
                        updateBannerBtn.setVisibility(View.VISIBLE);
                    }
                    if (manualToast) {
                        Toast.makeText(VoiceMainActivity.this, "发现新版本 v" + info.latestVersion + "，正在开始下载更新...", Toast.LENGTH_SHORT).show();
                        startOneTapUpdate();
                    }
                } else if (manualToast) {
                    String msg = (error != null)
                            ? ("检查更新失败: " + error)
                            : ("当前已是最新版本 v" + AppUpdateManager.CURRENT_VERSION);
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
        updateBannerBtn.setEnabled(false);
        updateBannerBtn.setText("⬇️ 正在下载更新 0%...");
        AppUpdateManager.downloadAndInstall(
                this,
                pendingReleaseInfo,
                "com.pockethud.voice.apkprovider",
                new AppUpdateManager.DownloadCallback() {
                    @Override
                    public void onProgress(int percent) {
                        updateBannerBtn.setText("⬇️ 正在下载更新 " + percent + "%...");
                    }

                    @Override
                    public void onFinished(boolean launchedInstaller, String message) {
                        updateBannerBtn.setEnabled(true);
                        updateBannerBtn.setText("⬆️ 发现新版本 v" + pendingReleaseInfo.latestVersion + " · 点击一键更新");
                        if (message != null && !message.isEmpty()) {
                            Toast.makeText(VoiceMainActivity.this, message, Toast.LENGTH_LONG).show();
                        }
                    }
                });
    }

    private void triggerOrOpenFeishuMeeting() {
        String existingUrl = VoiceDuplexService.getActiveFeishuMeetingUrl();
        if (existingUrl != null && !existingUrl.isEmpty()) {
            openFeishuDeepLink(existingUrl);
            return;
        }
        if (feishuFallbackStatus != null) {
            feishuFallbackStatus.setText("⏳ 正在通知办公 Mac 自动拉起飞书会议并开启桌面共享...");
        }
        VoiceDuplexService.sendShortcutToMac("START_FEISHU_SHARE");
    }

    private void openFeishuDeepLink(String rawUrl) {
        try {
            Intent it = new Intent(Intent.ACTION_VIEW, Uri.parse(rawUrl));
            it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(it);
        } catch (Throwable t) {
            try {
                Intent fallback = new Intent(Intent.ACTION_VIEW, Uri.parse("https://vc.feishu.cn/"));
                fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(fallback);
            } catch (Throwable ignored) {}
        }
    }

    private void showMacUserSettingsDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(18), dp(10), dp(18), dp(4));

        final EditText userEd = styledInput("Mac 登录用户名（默认 bytedance）", false);
        userEd.setText(customMacUser);
        box.addView(userEd);

        Button chkBtn = styledButton("🔄 检查 GitHub 新版本 (当前 v" + AppUpdateManager.CURRENT_VERSION + ")", 0xFF0284C7, 13.5f, 11);
        LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        cLp.topMargin = dp(12);
        chkBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                checkGithubUpdateSilently(true);
            }
        });
        box.addView(chkBtn, cLp);

        new AlertDialog.Builder(this)
                .setTitle("ARMux 设置与更新")
                .setMessage("默认使用你电脑的用户名 bytedance，如需修改可在下方填写：")
                .setView(box)
                .setPositiveButton("保存", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String u = userEd.getText().toString().trim();
                        customMacUser = u.isEmpty() ? "bytedance" : u;
                        macPassInput.setHint("Mac 锁屏密码（账号 " + customMacUser + "，本机记住）");
                        VoiceCodeConfig.saveAll(
                                VoiceMainActivity.this,
                                codeInput.getText().toString(),
                                customMacUser,
                                macPassInput.getText().toString());
                    }
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private void showQuickKeyboardDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(18), dp(12), dp(18), dp(6));

        final EditText input = new EditText(this);
        input.setHint("输入要发送到 Mac 的文字或命令...");
        box.addView(input);

        LinearLayout keysRow = new LinearLayout(this);
        keysRow.setOrientation(LinearLayout.HORIZONTAL);
        Button retBtn = new Button(this);
        retBtn.setText("回车 ⏎");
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
        bkspBtn.setText("退格 ⌫");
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
        tabBtn.setText("Tab ⇥");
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

        new AlertDialog.Builder(this)
                .setTitle("⌨️ 远程键盘输入")
                .setView(box)
                .setPositiveButton("发送并回车", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String t = input.getText().toString();
                        if (VoiceDuplexService.isSessionConnected()) {
                            if (!t.isEmpty()) VoiceDuplexService.sendShortcutToMac("KEY_TEXT:" + t);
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
                                VoiceDuplexService.sendShortcutToMac("KEY_TEXT:" + t);
                            } else if (VncDesktopController.get().isConnected()) {
                                VncDesktopController.get().sendTextToMac(t);
                            } else {
                                Toast.makeText(VoiceMainActivity.this, "当前未连接电脑，文字已保留", Toast.LENGTH_SHORT).show();
                            }
                        }
                    }
                })
                .setNegativeButton("关闭", null)
                .show();
    }

    private void disconnectEverything() {
        manualPhoneBlackout = false;
        inAppLockOverlay.setVisibility(View.GONE);
        VncDesktopController.get().stop();
        Intent stop = new Intent(VoiceMainActivity.this, VoiceDuplexService.class)
                .setAction(VoiceDuplexService.ACTION_STOP);
        startService(stop);
        applyWindowBrightness(false);
        refreshUiState();
    }

    private void handleIntentLink(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        if (data != null && "phudvoice".equalsIgnoreCase(data.getScheme())) {
            String raw = data.toString();
            codeInput.setText(raw);
            codeInput.setSelection(raw.length());
            VoiceCodeConfig.saveAll(this, raw, customMacUser, macPassInput.getText().toString());
            if (!macPassInput.getText().toString().isEmpty()) {
                onStartOrCancelClicked();
            }
        }
    }

    private void tryPasteFromClipboard() {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null || !cm.hasPrimaryClip()) return;
            ClipData clip = cm.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) return;
            CharSequence txt = clip.getItemAt(0).getText();
            if (txt != null && VoiceCodeConfig.looksLikeVoiceClipboard(txt.toString())) {
                String clean = txt.toString().trim();
                codeInput.setText(clean);
                codeInput.setSelection(clean.length());
            }
        } catch (Throwable ignored) {}
    }

    private void onStartOrCancelClicked() {
        ensurePermissionsAndStart(false);
    }

    private void ensurePermissionsAndStart(boolean fromPermCallback) {
        if (VoiceDuplexService.isServiceRunning() || VncDesktopController.get().isConnected() || VncDesktopController.get().isConnecting()) {
            disconnectEverything();
            return;
        }

        String raw = codeInput.getText().toString().trim();
        String pass = macPassInput.getText().toString();
        boolean remember = rememberPassCheck != null && rememberPassCheck.isChecked();
        VoiceCodeConfig parsed = VoiceCodeConfig.parseWithContext(this, raw, true);
        if (!parsed.valid || parsed.candidateHosts.isEmpty()) {
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFF87171);
            statusView.setText("请输入电脑端显示的 14 位连接码或 IP-密钥");
            return;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !fromPermCallback) {
            List<String> missing = new ArrayList<>();
            boolean needMic = checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED;
            if (needMic) {
                missing.add(Manifest.permission.RECORD_AUDIO);
            }
            // Ask optional Bluetooth & Notification permissions at most ONCE per session; denying them NEVER blocks connection!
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
                requestPermissions(missing.toArray(new String[0]), REQ_PERMS);
                return;
            }
        }

        String cleanDisp = VoiceCodeConfig.cleanDisplayCode(this, raw);
        if (!cleanDisp.isEmpty() && !cleanDisp.equals(raw)) {
            codeInput.setText(cleanDisp);
            codeInput.setSelection(cleanDisp.length());
        }
        VoiceCodeConfig.saveAll(this, raw, customMacUser, pass, remember);
        hideFeishuCardManually = false;
        lastAutoJumpedUrl = "";

        boolean micGranted = Build.VERSION.SDK_INT < Build.VERSION_CODES.M
                || checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;

        if (!micGranted) {
            // Mic denied: still allow VNC desktop connection if password is set, and give direct App Settings shortcut!
            if (!pass.isEmpty()) {
                VncDesktopController.get().startWithCandidates(this, parsed.candidateHosts, customMacUser, pass);
            }
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFFBBF24);
            statusView.setText("⚠️ 未开启麦克风权限（语音暂不可用，点此前往系统设置授权）");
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
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(start);
        } else {
            startService(start);
        }
        refreshUiState();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_PERMS) {
            requestedOptionalPermsOnce = true;
            ensurePermissionsAndStart(true);
        }
    }

    private void refreshUiState() {
        VncDesktopController vnc = VncDesktopController.get();
        boolean voiceConn = VoiceDuplexService.isSessionConnected();
        boolean voiceRun = VoiceDuplexService.isServiceRunning();
        boolean vncConn = vnc.isConnected();
        boolean vncConnecting = vnc.isConnecting();

        if (vncConn || voiceConn || vncConnecting || voiceRun) {
            setupCard.setVisibility(View.GONE);
            workspaceLayer.setVisibility(View.VISIBLE);

            boolean extHmd = vnc.isPresentationShowing();
            boolean useBlackoutTrackpad = (extHmd && vnc.hasFirstFrame()) || manualPhoneBlackout;
            vncCanvas.setBlackoutTrackpadMode(useBlackoutTrackpad);
            applyWindowBrightness(useBlackoutTrackpad || inAppLockOverlay.getVisibility() == View.VISIBLE);

            String host = !VoiceDuplexService.getActiveHost().isEmpty()
                    ? VoiceDuplexService.getActiveHost()
                    : "Mac";

            String fUrl = VoiceDuplexService.getActiveFeishuMeetingUrl();
            String fState = VoiceDuplexService.getActiveFeishuStateText();
            long fSeq = VoiceDuplexService.getFeishuEventSeq();
            if (!fUrl.isEmpty() && (fSeq != lastAutoJumpedFeishuSeq || !fUrl.equals(lastAutoJumpedUrl))) {
                lastAutoJumpedFeishuSeq = fSeq;
                lastAutoJumpedUrl = fUrl;
                openFeishuDeepLink(fUrl);
            }

            if (vncConn) {
                feishuFallbackCard.setVisibility(View.GONE);
            } else if (voiceConn && (vnc.isPort5900Blocked() || !vncConnecting) && !hideFeishuCardManually) {
                feishuFallbackCard.setVisibility(View.VISIBLE);
                if (!fState.isEmpty()) {
                    feishuFallbackStatus.setText(fState);
                }
                feishuLaunchBtn.setText(!fUrl.isEmpty() ? "🎥 打开飞书观看桌面画面" : "📹 一键拉起 Mac 飞书会议投屏");
            } else if (!voiceConn) {
                feishuFallbackCard.setVisibility(View.GONE);
            }

            if (!vncConn && !voiceConn) {
                hudTopBadge.setText("🔵 正在连接办公 Mac 并验证锁屏密码...");
                screenModeBtn.setText("🕶️ 黑屏板");
            } else if (!vncConn && voiceConn) {
                hudTopBadge.setText("🟢 语音与触控在线 (" + host + ") · 点「📹 飞书」看桌面");
                screenModeBtn.setText(manualPhoneBlackout ? "🖥️ 面板" : "🕶️ 黑屏板");
            } else if (extHmd) {
                hudTopBadge.setText("🕶️ 双屏头显在线 (" + host + ") · 眼镜满屏 + 手机纯黑触控");
                screenModeBtn.setText(vnc.isGlassesFillFullScreen() ? "🖥️ 满屏" : "📐 等比");
            } else if (manualPhoneBlackout) {
                hudTopBadge.setText("🌑 纯黑触控板 (" + host + ") · 点下方切回画面");
                screenModeBtn.setText("🖥️ 看画面");
            } else {
                hudTopBadge.setText("🟢 桌面+双工语音在线 (" + host + ")");
                screenModeBtn.setText("🕶️ 黑屏板");
            }

            boolean muted = VoiceDuplexService.isMicMuted();
            muteToggleBtn.setText(muted ? "🔇 静音" : "🎙️ 开麦");
            GradientDrawable mBg = new GradientDrawable();
            mBg.setColor(muted ? 0xFF475569 : 0xFF065F46);
            mBg.setCornerRadius(dp(12));
            muteToggleBtn.setBackground(mBg);
        } else {
            workspaceLayer.setVisibility(View.GONE);
            feishuFallbackCard.setVisibility(View.GONE);
            inAppLockOverlay.setVisibility(View.GONE);
            setupCard.setVisibility(View.VISIBLE);
            applyWindowBrightness(false);

            primaryConnectBtn.setText("🚀 一键连接（内置桌面 + 全双工语音）");
            GradientDrawable pBg = new GradientDrawable();
            pBg.setColor(0xFF10B981);
            pBg.setCornerRadius(dp(12));
            primaryConnectBtn.setBackground(pBg);

            String vErr = vnc.getLastError();
            String sMsg = !vErr.isEmpty() ? vErr : VoiceDuplexService.getStatusText();
            if (sMsg != null && !sMsg.isEmpty() && !"未连接".equals(sMsg)) {
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(sMsg.contains("不正确") || sMsg.contains("无法") ? 0xFFF87171 : 0xFF34D399);
                statusView.setText(sMsg);
            } else {
                statusView.setVisibility(View.GONE);
            }
        }
    }
}
