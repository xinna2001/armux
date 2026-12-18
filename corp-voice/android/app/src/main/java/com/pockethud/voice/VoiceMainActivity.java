package com.pockethud.voice;

import android.Manifest;
import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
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
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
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
    private Button muteToggleBtn;

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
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
        root.setPadding(dp(20), statusBarTopInset() + dp(12), dp(20), dp(20));

        int maxW = Math.min(getResources().getDisplayMetrics().widthPixels - dp(40), dp(430));

        // 1. Disconnected Minimalist Setup Card
        setupCard = new LinearLayout(this);
        setupCard.setOrientation(LinearLayout.VERTICAL);
        setupCard.setGravity(Gravity.CENTER_HORIZONTAL);
        setupCard.setPadding(dp(24), dp(28), dp(24), dp(28));
        GradientDrawable cardBg = new GradientDrawable();
        cardBg.setColor(0xFF0D2129);
        cardBg.setCornerRadius(dp(20));
        cardBg.setStroke(dp(1), 0x5534D399);
        setupCard.setBackground(cardBg);
        FrameLayout.LayoutParams setupLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        setupLp.gravity = Gravity.CENTER;
        setupCard.setLayoutParams(setupLp);

        TextView title = new TextView(this);
        title.setText("PocketHUD 语音");
        title.setTextSize(23f);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(Color.WHITE);
        title.setGravity(Gravity.CENTER);
        setupCard.addView(title);

        TextView subtitle = new TextView(this);
        subtitle.setText("头显用飞书看屏 · 手机开飞连输连接码接通双工语音");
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
        inLp.topMargin = dp(22);
        codeInput.setLayoutParams(inLp);
        setupCard.addView(codeInput);

        primaryConnectBtn = styledButton("🎙️ 立即连接双工语音", 0xFF10B981, 16f, 13);
        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(16);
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
        pocketDeckCard.setPadding(dp(20), dp(24), dp(20), dp(24));
        pocketDeckCard.setBackground(cardBg);
        pocketDeckCard.setVisibility(View.GONE);
        FrameLayout.LayoutParams deckLp = new FrameLayout.LayoutParams(maxW, ViewGroup.LayoutParams.WRAP_CONTENT);
        deckLp.gravity = Gravity.CENTER;
        pocketDeckCard.setLayoutParams(deckLp);

        liveHostLabel = new TextView(this);
        liveHostLabel.setText("🟢 蓝牙耳机双工语音在线");
        liveHostLabel.setTextSize(15f);
        liveHostLabel.setTypeface(Typeface.DEFAULT_BOLD);
        liveHostLabel.setTextColor(0xFF34D399);
        liveHostLabel.setGravity(Gravity.CENTER);
        pocketDeckCard.addView(liveHostLabel);

        Button wakeBtn = styledButton("⌥ 唤醒 / 切换语音 (Right Option)", 0xFF0EA5E9, 17f, 26);
        LinearLayout.LayoutParams wakeLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        wakeLp.topMargin = dp(18);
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
        midLp.topMargin = dp(12);
        midRow.setLayoutParams(midLp);

        Button spaceBtn = styledButton("⌥+Space 对话框", 0xFF1E293B, 14f, 16);
        LinearLayout.LayoutParams half1 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        half1.rightMargin = dp(6);
        spaceBtn.setLayoutParams(half1);
        spaceBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
                VoiceDuplexService.sendShortcutToMac("OPT_SPACE");
            }
        });
        midRow.addView(spaceBtn);

        Button escBtn = styledButton("⏹ 双击 Esc 打断", 0xFF7F1D1D, 14f, 16);
        LinearLayout.LayoutParams half2 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        half2.leftMargin = dp(6);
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

        LinearLayout botRow = new LinearLayout(this);
        botRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams botLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        botLp.topMargin = dp(12);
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
                refreshUiState();
            }
        });
        botRow.addView(stopBtn);
        pocketDeckCard.addView(botRow);

        TextView pocketHint = new TextView(this);
        pocketHint.setText("已开启后台防休眠保活：现在可直接锁屏揣兜或切去飞书看投屏");
        pocketHint.setTextSize(11.5f);
        pocketHint.setTextColor(0xFF94A3B8);
        pocketHint.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams phLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        phLp.topMargin = dp(16);
        pocketHint.setLayoutParams(phLp);
        pocketDeckCard.addView(pocketHint);

        root.addView(setupCard);
        root.addView(pocketDeckCard);
        setContentView(root);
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
            setupCard.setVisibility(View.GONE);
            pocketDeckCard.setVisibility(View.VISIBLE);
            liveHostLabel.setText("🟢 双工语音在线 (" + VoiceDuplexService.getActiveHost() + ")");
            boolean muted = VoiceDuplexService.isMicMuted();
            muteToggleBtn.setText(muted ? "🔇 已静音（点此开麦）" : "🎙️ 麦克风开启中");
            GradientDrawable mbg = new GradientDrawable();
            mbg.setColor(muted ? 0xFF475569 : 0xFF065F46);
            mbg.setCornerRadius(dp(14));
            muteToggleBtn.setBackground(mbg);
        } else {
            pocketDeckCard.setVisibility(View.GONE);
            setupCard.setVisibility(View.VISIBLE);
            codeInput.setEnabled(!running);
            primaryConnectBtn.setText(running ? "取消连接" : "🎙️ 立即连接双工语音");
            if (running) {
                statusView.setVisibility(View.VISIBLE);
                statusView.setTextColor(0xFF38BDF8);
                statusView.setText(VoiceDuplexService.getStatusText());
            } else {
                String st = VoiceDuplexService.getStatusText();
                if (st != null && !st.isEmpty() && !"未连接".equals(st) && !"已断开".equals(st)) {
                    statusView.setVisibility(View.VISIBLE);
                    statusView.setTextColor(0xFFF87171);
                    statusView.setText(st);
                } else {
                    statusView.setVisibility(View.GONE);
                }
            }
        }
    }
}
