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
import android.provider.Settings;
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

public class VoiceMainActivity extends Activity {
    private static final int REQ_PERMS = 2901;

    private EditText codeInput;
    private Button primaryConnectBtn;
    private TextView statusView;
    private LinearLayout setupCard;
    private LinearLayout pocketDeckCard;
    private TextView liveHostLabel;
    private Button feishuJumpBtn;
    private Button touchLockBtn;
    private Button muteToggleBtn;
    private FrameLayout inAppLockOverlay;
    private boolean windowDimmed = false;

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
        uiHandler.post(pollUiRunnable);
    }

    @Override
    protected void onPause() {
        uiHandler.removeCallbacks(pollUiRunnable);
        super.onPause();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && codeInput != null && codeInput.getText().toString().trim().isEmpty()) {
            tryPasteFromClipboard();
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
        b.setPadding(dp(14), dp(padVdp), dp(14), dp(padVdp));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(bgColor);
        bg.setCornerRadius(dp(14));
        b.setBackground(bg);
        return b;
    }

    private void buildUi() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            getWindow().setStatusBarColor(0xFF071318);
            getWindow().setNavigationBarColor(0xFF071318);
        }

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF071318);
        root.setPadding(dp(20), statusBarTopInset() + dp(10), dp(20), dp(20));

        TextView gearBtn = new TextView(this);
        gearBtn.setText("⚙️");
        gearBtn.setTextSize(20f);
        gearBtn.setTextColor(0xFF94A3B8);
        gearBtn.setGravity(Gravity.CENTER);
        FrameLayout.LayoutParams gearLp = new FrameLayout.LayoutParams(dp(44), dp(44));
        gearLp.gravity = Gravity.TOP | Gravity.END;
        gearBtn.setLayoutParams(gearLp);
        gearBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showPermissionSettingsDialog();
            }
        });
        root.addView(gearBtn);

        int maxW = Math.min(getResources().getDisplayMetrics().widthPixels - dp(40), dp(430));

        // 1. Disconnected Minimalist Setup Card
        setupCard = new LinearLayout(this);
        setupCard.setOrientation(LinearLayout.VERTICAL);
        setupCard.setGravity(Gravity.CENTER_HORIZONTAL);
        setupCard.setPadding(dp(24), dp(26), dp(24), dp(26));
        GradientDrawable cardBg = new GradientDrawable();
        cardBg.setColor(0xFF0D2129);
        cardBg.setCornerRadius(dp(20));
        cardBg.setStroke(dp(1), 0x5534D399);
        setupCard.setBackground(cardBg);
        FrameLayout.LayoutParams setupLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        setupLp.gravity = Gravity.CENTER;
        setupCard.setLayoutParams(setupLp);

        TextView title = new TextView(this);
        title.setText("PocketHUD 语音 v1.3.0");
        title.setTextSize(22f);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(Color.WHITE);
        title.setGravity(Gravity.CENTER);
        setupCard.addView(title);

        TextView subtitle = new TextView(this);
        subtitle.setText("连上自动拉起电脑飞书投屏 + 双端自动降最低亮度\n断开自动挂断会议并恢复原本亮度");
        subtitle.setTextSize(12.5f);
        subtitle.setTextColor(0xFF94A3B8);
        subtitle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(6);
        subtitle.setLayoutParams(subLp);
        setupCard.addView(subtitle);

        codeInput = new EditText(this);
        codeInput.setSingleLine(true);
        codeInput.setHint("输入电脑语音连接码");
        codeInput.setHintTextColor(0xFF475569);
        codeInput.setTextColor(Color.WHITE);
        codeInput.setTextSize(16f);
        codeInput.setTypeface(Typeface.MONOSPACE);
        codeInput.setGravity(Gravity.CENTER);
        codeInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        codeInput.setImeOptions(EditorInfo.IME_ACTION_GO);
        codeInput.setPadding(dp(16), dp(14), dp(16), dp(14));
        GradientDrawable inputBg = new GradientDrawable();
        inputBg.setColor(0xFF071318);
        inputBg.setCornerRadius(dp(12));
        inputBg.setStroke(dp(1), 0xFF1E3A44);
        codeInput.setBackground(inputBg);

        VoiceCodeConfig saved = VoiceCodeConfig.load(this);
        if (!saved.rawInput.isEmpty()) {
            codeInput.setText(saved.rawInput);
            codeInput.setSelection(saved.rawInput.length());
        }
        codeInput.setOnEditorActionListener(new TextView.OnEditorActionListener() {
            @Override
            public boolean onEditorAction(TextView v, int actionId, KeyEvent event) {
                if (actionId == EditorInfo.IME_ACTION_GO || actionId == EditorInfo.IME_ACTION_DONE) {
                    onStartOrCancelClicked();
                    return true;
                }
                return false;
            }
        });
        LinearLayout.LayoutParams inLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        inLp.topMargin = dp(20);
        codeInput.setLayoutParams(inLp);
        setupCard.addView(codeInput);

        primaryConnectBtn = styledButton("🎙️ 立即连接并自动拉起投屏", 0xFF10B981, 16f, 13);
        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(15);
        primaryConnectBtn.setLayoutParams(btnLp);
        primaryConnectBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onStartOrCancelClicked();
            }
        });
        setupCard.addView(primaryConnectBtn);

        statusView = new TextView(this);
        statusView.setTextSize(12.5f);
        statusView.setTextColor(0xFF34D399);
        statusView.setGravity(Gravity.CENTER);
        statusView.setVisibility(View.GONE);
        LinearLayout.LayoutParams stLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        stLp.topMargin = dp(14);
        statusView.setLayoutParams(stLp);
        setupCard.addView(statusView);

        // 2. Connected Pocket Blind-Press Deck Card
        pocketDeckCard = new LinearLayout(this);
        pocketDeckCard.setOrientation(LinearLayout.VERTICAL);
        pocketDeckCard.setGravity(Gravity.CENTER_HORIZONTAL);
        pocketDeckCard.setPadding(dp(20), dp(22), dp(20), dp(22));
        pocketDeckCard.setBackground(cardBg);
        pocketDeckCard.setVisibility(View.GONE);
        FrameLayout.LayoutParams deckLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        deckLp.gravity = Gravity.CENTER;
        pocketDeckCard.setLayoutParams(deckLp);

        liveHostLabel = new TextView(this);
        liveHostLabel.setText("🟢 双工语音在线 · 双端已自动调暗");
        liveHostLabel.setTextSize(14.5f);
        liveHostLabel.setTypeface(Typeface.DEFAULT_BOLD);
        liveHostLabel.setTextColor(0xFF34D399);
        liveHostLabel.setGravity(Gravity.CENTER);
        pocketDeckCard.addView(liveHostLabel);

        feishuJumpBtn = styledButton("📺 一键跳入飞书投屏会议", 0xFF2563EB, 14.5f, 12);
        LinearLayout.LayoutParams fjLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        fjLp.topMargin = dp(12);
        feishuJumpBtn.setLayoutParams(fjLp);
        feishuJumpBtn.setVisibility(View.GONE);
        feishuJumpBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                VoiceDuplexService.launchFeishuMeetingUrl(VoiceMainActivity.this, VoiceDuplexService.getActiveMeetingUrl());
            }
        });
        pocketDeckCard.addView(feishuJumpBtn);

        Button wakeBtn = styledButton("⌥ 唤醒 / 切换语音 (Right Option)", 0xFF0EA5E9, 17f, 22);
        LinearLayout.LayoutParams wakeLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        wakeLp.topMargin = dp(12);
        wakeBtn.setLayoutParams(wakeLp);
        wakeBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                VoiceDuplexService.sendShortcutToMac("WAKE_OPTION");
            }
        });
        pocketDeckCard.addView(wakeBtn);

        LinearLayout midRow = new LinearLayout(this);
        midRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams midLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        midLp.topMargin = dp(10);
        midRow.setLayoutParams(midLp);

        Button spaceBtn = styledButton("⌥+Space 对话", 0xFF1E293B, 13.5f, 14);
        LinearLayout.LayoutParams half1 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        half1.rightMargin = dp(5);
        spaceBtn.setLayoutParams(half1);
        spaceBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                VoiceDuplexService.sendShortcutToMac("OPT_SPACE");
            }
        });
        midRow.addView(spaceBtn);

        Button escBtn = styledButton("⏹ 双击 Esc 打断", 0xFF7F1D1D, 13.5f, 14);
        LinearLayout.LayoutParams half2 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        half2.leftMargin = dp(5);
        escBtn.setLayoutParams(half2);
        escBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                VoiceDuplexService.sendShortcutToMac("DOUBLE_ESC");
            }
        });
        midRow.addView(escBtn);
        pocketDeckCard.addView(midRow);

        LinearLayout macCtrlRow = new LinearLayout(this);
        macCtrlRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams mcLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        mcLp.topMargin = dp(10);
        macCtrlRow.setLayoutParams(mcLp);

        Button macDimBtn = styledButton("🌑 切换电脑黑屏", 0xFF1E293B, 13f, 12);
        macDimBtn.setLayoutParams(half1);
        macDimBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                VoiceDuplexService.sendShortcutToMac("TOGGLE_MAC_BLACKOUT");
            }
        });
        macCtrlRow.addView(macDimBtn);

        Button macShareBtn = styledButton("📺 重开飞书投屏", 0xFF1E293B, 13f, 12);
        macShareBtn.setLayoutParams(half2);
        macShareBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                VoiceDuplexService.sendShortcutToMac("LAUNCH_FEISHU_SHARE");
            }
        });
        macCtrlRow.addView(macShareBtn);
        pocketDeckCard.addView(macCtrlRow);

        touchLockBtn = styledButton("🛡️ 开启透明防误触锁（长按 1.5s 解锁）", 0xFF0F172A, 13.5f, 13);
        LinearLayout.LayoutParams tlLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        tlLp.topMargin = dp(10);
        touchLockBtn.setLayoutParams(tlLp);
        touchLockBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (Settings.canDrawOverlays(VoiceMainActivity.this)) {
                    VoiceDuplexService.requestOverlayTouchLock(!VoiceDuplexService.isTouchGuardActive());
                } else {
                    inAppLockOverlay.setVisibility(View.VISIBLE);
                    applyWindowBrightness(true);
                }
            }
        });
        pocketDeckCard.addView(touchLockBtn);

        LinearLayout botRow = new LinearLayout(this);
        botRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams botLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        botLp.topMargin = dp(10);
        botRow.setLayoutParams(botLp);

        muteToggleBtn = styledButton("🎙️ 麦克风开启中", 0xFF065F46, 13.5f, 13);
        LinearLayout.LayoutParams b1 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.4f);
        b1.rightMargin = dp(6);
        muteToggleBtn.setLayoutParams(b1);
        muteToggleBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                boolean next = !VoiceDuplexService.isMicMuted();
                VoiceDuplexService.setMicMuted(next);
                refreshUiState();
            }
        });
        botRow.addView(muteToggleBtn);

        Button stopBtn = styledButton("断开语音", 0xFF334155, 13.5f, 13);
        LinearLayout.LayoutParams b2 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.8f);
        b2.leftMargin = dp(6);
        stopBtn.setLayoutParams(b2);
        stopBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                Intent stop = new Intent(VoiceMainActivity.this, VoiceDuplexService.class)
                        .setAction(VoiceDuplexService.ACTION_STOP);
                startService(stop);
                applyWindowBrightness(false);
                refreshUiState();
            }
        });
        botRow.addView(stopBtn);
        pocketDeckCard.addView(botRow);

        // Built-in fallback touch lock (requires zero extra permissions)
        inAppLockOverlay = new FrameLayout(this);
        inAppLockOverlay.setBackgroundColor(Color.BLACK);
        inAppLockOverlay.setVisibility(View.GONE);
        TextView lockTxt = new TextView(this);
        lockTxt.setText("纯黑揣兜防误触中\n双击 = ⌥ 唤醒 AI\n长按 1.5 秒 = 解锁");
        lockTxt.setTextColor(0x55FFFFFF);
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
        root.addView(pocketDeckCard);
        root.addView(inAppLockOverlay, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
    }

    private void showPermissionSettingsDialog() {
        boolean overlayOk = Settings.canDrawOverlays(this);
        boolean writeOk = Settings.System.canWrite(this);
        String msg = "开启以下两项可选权限后，连上电脑切去飞书看投屏时也能自动把手机压到最低亮度并开启全透明防误触浮窗（不遮挡头显画面）：\n\n"
                + "• 跨飞书透明防误触浮窗权限：" + (overlayOk ? "✅ 已开启" : "未开启") + "\n"
                + "• 全局自动最低亮度恢复权限：" + (writeOk ? "✅ 已开启" : "未开启");

        new AlertDialog.Builder(this)
                .setTitle("揣兜自动调暗与透明防误触设置")
                .setMessage(msg)
                .setPositiveButton("开启透明防误触权限", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        Intent i = new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:" + getPackageName()));
                        startActivity(i);
                    }
                })
                .setNeutralButton("开启全局调光权限", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface d, int w) {
                        Intent i = new Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS,
                                Uri.parse("package:" + getPackageName()));
                        startActivity(i);
                    }
                })
                .setNegativeButton("关闭", null)
                .show();
    }

    private void handleIntentLink(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        if (data != null && "phudvoice".equalsIgnoreCase(data.getScheme())) {
            String s = data.toString();
            codeInput.setText(s);
            codeInput.setSelection(s.length());
            startVoiceConnection();
        }
    }

    private void tryPasteFromClipboard() {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null || !cm.hasPrimaryClip()) return;
            ClipData cd = cm.getPrimaryClip();
            if (cd == null || cd.getItemCount() == 0) return;
            CharSequence cs = cd.getItemAt(0).getText();
            if (cs == null) return;
            String t = cs.toString().trim();
            if (VoiceCodeConfig.looksLikeVoiceClipboard(t)) {
                codeInput.setText(t);
                codeInput.setSelection(t.length());
            }
        } catch (Throwable ignored) {}
    }

    private void onStartOrCancelClicked() {
        if (VoiceDuplexService.isServiceRunning()) {
            startService(new Intent(this, VoiceDuplexService.class).setAction(VoiceDuplexService.ACTION_STOP));
            applyWindowBrightness(false);
            refreshUiState();
            return;
        }
        startVoiceConnection();
    }

    private void startVoiceConnection() {
        String raw = codeInput.getText().toString().trim();
        if (raw.isEmpty()) {
            tryPasteFromClipboard();
            raw = codeInput.getText().toString().trim();
        }
        VoiceCodeConfig parsed = VoiceCodeConfig.parse(raw);
        if (!parsed.valid) {
            Toast.makeText(this, "请输入电脑 PocketHUD-Voice 显示的连接码", Toast.LENGTH_SHORT).show();
            return;
        }
        VoiceCodeConfig.save(this, raw);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            List<String> missing = new ArrayList<>();
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.RECORD_AUDIO);
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.BLUETOOTH_CONNECT);
            }
            if (Build.VERSION.SDK_INT >= 33 &&
                    checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                missing.add(Manifest.permission.POST_NOTIFICATIONS);
            }
            if (!missing.isEmpty()) {
                requestPermissions(missing.toArray(new String[0]), REQ_PERMS);
                return;
            }
        }

        launchForegroundService();
    }

    private void launchForegroundService() {
        Intent svc = new Intent(this, VoiceDuplexService.class).setAction(VoiceDuplexService.ACTION_START);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(svc);
        } else {
            startService(svc);
        }
        refreshUiState();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_PERMS) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                    checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                Toast.makeText(this, "必须允许麦克风权限才能进行双工语音对话", Toast.LENGTH_LONG).show();
                return;
            }
            launchForegroundService();
        }
    }

    private void refreshUiState() {
        boolean running = VoiceDuplexService.isServiceRunning();
        boolean connected = VoiceDuplexService.isSessionConnected();

        if (connected) {
            applyWindowBrightness(true);
            setupCard.setVisibility(View.GONE);
            pocketDeckCard.setVisibility(View.VISIBLE);
            liveHostLabel.setText("🟢 双工在线 (" + VoiceDuplexService.getActiveHost() + ") · 双端已调暗");

            String mtgUrl = VoiceDuplexService.getActiveMeetingUrl();
            feishuJumpBtn.setVisibility((mtgUrl != null && !mtgUrl.isEmpty()) ? View.VISIBLE : View.GONE);

            boolean guardOn = VoiceDuplexService.isTouchGuardActive();
            touchLockBtn.setText(guardOn
                    ? "🛡️ 透明防误触已锁（点此或长按 1.5s 解锁）"
                    : "🛡️ 开启透明防误触锁（长按 1.5s 解锁）");

            boolean muted = VoiceDuplexService.isMicMuted();
            muteToggleBtn.setText(muted ? "🔇 已静音（点此开麦）" : "🎙️ 麦克风开启中");
            GradientDrawable mbg = new GradientDrawable();
            mbg.setColor(muted ? 0xFF475569 : 0xFF065F46);
            mbg.setCornerRadius(dp(14));
            muteToggleBtn.setBackground(mbg);
        } else {
            applyWindowBrightness(false);
            inAppLockOverlay.setVisibility(View.GONE);
            pocketDeckCard.setVisibility(View.GONE);
            setupCard.setVisibility(View.VISIBLE);
            codeInput.setEnabled(!running);
            primaryConnectBtn.setText(running ? "取消连接" : "🎙️ 立即连接并自动拉起投屏");
            if (running) {
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(0xFF38BDF8);
                statusView.setText(VoiceDuplexService.getStatusText());
            } else {
                String st = VoiceDuplexService.getStatusText();
                if (st != null && !st.isEmpty() && !"未连接".equals(st) && !"已断开".equals(st)) {
                    statusView.setVisibility(View.VISIBLE);
                    statusView.setTextColor(0xFF34D399);
                    statusView.setText(st);
                } else {
                    statusView.setVisibility(View.GONE);
                }
            }
        }
    }
}
