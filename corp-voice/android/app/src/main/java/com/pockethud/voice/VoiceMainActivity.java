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
    private Button primaryConnectBtn;
    private TextView statusView;
    private LinearLayout setupCard;

    private FrameLayout workspaceLayer;
    private VncCanvasView vncCanvas;
    private TextView hudTopBadge;
    private Button screenModeBtn;
    private Button muteToggleBtn;
    private FrameLayout inAppLockOverlay;

    private boolean windowDimmed = false;
    private boolean manualPhoneBlackout = false;
    private String customMacUser = "bytedance";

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
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIntentLink(intent);
    }

    @Override
    protected void onResume() {
        super.onResume();
        VncDesktopController.get().attachUi(this, this);
        VncDesktopController.get().bindPresentationWithActivity(this);
        uiHandler.post(pollUiRunnable);
    }

    @Override
    protected void onPause() {
        uiHandler.removeCallbacks(pollUiRunnable);
        VncDesktopController.get().detachUi(this);
        super.onPause();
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
        title.setText("🕶️ ARMux 安全版 v1.5.0");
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

        TextView subtitle = new TextView(this);
        subtitle.setText("单软件全合一：内置 Mac 桌面 + 锁屏远程解锁 + 全双工语音\n插头显自动双屏（眼镜亮桌面 · 手机纯黑触控板）");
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

        macPassInput = styledInput("Mac 锁屏密码（账号 " + customMacUser + "，本机记住）", true);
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
                VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
            }
        });

        Button escBtn = styledButton("⏹ Esc", 0xFF7F1D1D, 12f, 9);
        escBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                VoiceDuplexService.sendShortcutToMac("DOUBLE_ESC");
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
                manualPhoneBlackout = !manualPhoneBlackout;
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

        Button stopBtn = styledButton("🔒 断开", 0xFF334155, 12f, 9);
        stopBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                disconnectEverything();
            }
        });

        View[] btns = new View[]{wakeBtn, escBtn, kbdBtn, screenModeBtn, muteToggleBtn, pocketBtn, stopBtn};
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

        // 3. Pure #000000 Pocket Lock Overlay
        inAppLockOverlay = new FrameLayout(this);
        inAppLockOverlay.setBackgroundColor(Color.BLACK);
        inAppLockOverlay.setVisibility(View.GONE);
        TextView lockTxt = new TextView(this);
        lockTxt.setText("纯黑省电揣兜中\n双击屏幕 = ⌥ 唤醒 AI\n长按 1.5 秒 = 解锁触控");
        lockTxt.setTextColor(0x44FFFFFF);
        lockTxt.setTextSize(13f);
        lockTxt.setGravity(Gravity.CENTER);
        FrameLayout.LayoutParams ltLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        ltLp.gravity = Gravity.CENTER;
        inAppLockOverlay.addView(lockTxt, ltLp);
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

    private void showMacUserSettingsDialog() {
        final EditText userEd = styledInput("Mac 登录用户名（默认 bytedance）", false);
        userEd.setText(customMacUser);
        new AlertDialog.Builder(this)
                .setTitle("Mac 屏幕共享账号设置")
                .setMessage("默认使用你电脑的用户名 bytedance，如需修改可在下方填写：")
                .setView(userEd)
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
            public void onClick(View v) { VncDesktopController.get().sendSpecialKeysym(0xFF0D); }
        });
        Button bkspBtn = new Button(this);
        bkspBtn.setText("退格 ⌫");
        bkspBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) { VncDesktopController.get().sendSpecialKeysym(0xFF08); }
        });
        Button tabBtn = new Button(this);
        tabBtn.setText("Tab ⇥");
        tabBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) { VncDesktopController.get().sendSpecialKeysym(0xFF09); }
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
                        if (!t.isEmpty()) VncDesktopController.get().sendTextToMac(t + "\n");
                        else VncDesktopController.get().sendSpecialKeysym(0xFF0D);
                    }
                })
                .setNeutralButton("仅发送文字", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        String t = input.getText().toString();
                        if (!t.isEmpty()) VncDesktopController.get().sendTextToMac(t);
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
        if (VoiceDuplexService.isServiceRunning() || VncDesktopController.get().isConnected() || VncDesktopController.get().isConnecting()) {
            disconnectEverything();
            return;
        }

        String raw = codeInput.getText().toString().trim();
        String pass = macPassInput.getText().toString();
        VoiceCodeConfig parsed = VoiceCodeConfig.parse(raw);
        if (!parsed.valid || parsed.candidateHosts.isEmpty()) {
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFF87171);
            statusView.setText("请输入电脑端显示的 14 位连接码");
            return;
        }
        if (pass.isEmpty()) {
            statusView.setVisibility(View.VISIBLE);
            statusView.setTextColor(0xFFF87171);
            statusView.setText("请输入一次 Mac 锁屏密码（用于远程解锁屏幕共享，本机自动记住）");
            return;
        }

        List<String> missing = new ArrayList<>();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.RECORD_AUDIO);
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
                    && checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.BLUETOOTH_CONNECT);
            }
            if (Build.VERSION.SDK_INT >= 33
                    && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.POST_NOTIFICATIONS);
            }
            if (!missing.isEmpty()) {
                requestPermissions(missing.toArray(new String[0]), REQ_PERMS);
                return;
            }
        }

        VoiceCodeConfig.saveAll(this, raw, customMacUser, pass);

        // Launch built-in Apple ARD VNC desktop (:5900 -> unlocks locked Mac!) + Full-Duplex Voice (:48020) simultaneously
        String primaryHost = parsed.candidateHosts.get(0);
        VncDesktopController.get().start(this, primaryHost, customMacUser, pass);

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
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                    && checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                onStartOrCancelClicked();
            } else {
                Toast.makeText(this, "需要麦克风权限才能传输蓝牙耳机语音", Toast.LENGTH_LONG).show();
            }
        }
    }

    private void refreshUiState() {
        VncDesktopController vnc = VncDesktopController.get();
        boolean voiceConn = VoiceDuplexService.isSessionConnected();
        boolean voiceRun = VoiceDuplexService.isServiceRunning();
        boolean vncConn = vnc.isConnected();
        boolean vncConnecting = vnc.isConnecting();

        if (vncConn || voiceConn) {
            setupCard.setVisibility(View.GONE);
            workspaceLayer.setVisibility(View.VISIBLE);

            boolean extHmd = vnc.isExternalDisplayActive();
            boolean useBlackoutTrackpad = extHmd || manualPhoneBlackout;
            vncCanvas.setBlackoutTrackpadMode(useBlackoutTrackpad);
            applyWindowBrightness(useBlackoutTrackpad || inAppLockOverlay.getVisibility() == View.VISIBLE);

            String host = !VoiceDuplexService.getActiveHost().isEmpty()
                    ? VoiceDuplexService.getActiveHost()
                    : "Mac";
            if (extHmd) {
                hudTopBadge.setText("🕶️ 双屏头显在线 (" + host + ") · 眼镜亮桌面 + 手机黑屏触控");
                screenModeBtn.setText("🕶️ 双屏中");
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
            inAppLockOverlay.setVisibility(View.GONE);
            setupCard.setVisibility(View.VISIBLE);
            applyWindowBrightness(false);

            if (voiceRun || vncConnecting) {
                primaryConnectBtn.setText("取消连接");
                GradientDrawable cBg = new GradientDrawable();
                cBg.setColor(0xFF475569);
                cBg.setCornerRadius(dp(12));
                primaryConnectBtn.setBackground(cBg);
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(0xFF38BDF8);
                statusView.setText(vncConnecting ? "正在解锁 Mac 屏幕共享并接通全双工语音..." : VoiceDuplexService.getStatusText());
            } else {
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
}
