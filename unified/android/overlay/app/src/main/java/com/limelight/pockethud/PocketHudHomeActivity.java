package com.limelight.pockethud;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.Service;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.ServiceConnection;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.net.VpnService;
import android.os.Build;
import android.os.Bundle;
import android.os.IBinder;
import android.text.InputType;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.LimeLog;
import com.limelight.PcView;
import com.limelight.binding.PlatformBinding;
import com.limelight.computers.ComputerDatabaseManager;
import com.limelight.computers.ComputerManagerService;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.NvApp;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.PairingManager;
import com.limelight.preferences.StreamSettings;
import com.limelight.utils.ServerHelper;

import java.io.BufferedReader;
import java.io.FileReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.LinkedHashSet;
import java.util.LinkedList;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Ultra-minimalist Launcher Activity for PocketHUD:
 * Single input field + single Connect button on main screen; all secondary options tucked under ⚙️.
 * Performs multi-path connection (LAN + IPv6 + EasyTier P2P), zero-PIN cryptographic auto-pairing
 * with Mac PocketHUD, and launches straight into fullscreen Mac Desktop.
 */
public class PocketHudHomeActivity extends Activity {
    private static final int REQ_VPN_PERMISSION = 19501;
    private static final int REQ_MIC_PERMISSION = 19502;

    private EditText codeInput;
    private Button connectButton;
    private TextView statusLabel;
    private TextView updateBannerBtn;
    private AppUpdateManager.ReleaseInfo latestReleaseInfo;

    private ComputerManagerService.ComputerManagerBinder managerBinder;
    private final AtomicBoolean connecting = new AtomicBoolean(false);
    private volatile Thread connectWorker;

    private final ServiceConnection serviceConnection = new ServiceConnection() {
        @Override
        public void onServiceConnected(ComponentName name, IBinder service) {
            final ComputerManagerService.ComputerManagerBinder binder =
                    (ComputerManagerService.ComputerManagerBinder) service;
            new Thread(new Runnable() {
                @Override
                public void run() {
                    binder.waitForReady();
                    managerBinder = binder;
                }
            }, "PocketHUD-CMSBind").start();
        }

        @Override
        public void onServiceDisconnected(ComponentName name) {
            managerBinder = null;
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);

        bindService(new Intent(this, ComputerManagerService.class), serviceConnection, Service.BIND_AUTO_CREATE);
        buildMinimalUi();
        handleDeepLinkIntent(getIntent());
        checkGithubUpdate(false);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleDeepLinkIntent(intent);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (!connecting.get()) {
            setIdleUiState();
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && codeInput != null && codeInput.getText().toString().trim().isEmpty()) {
            tryAutoFillFromClipboard();
        }
    }

    @Override
    protected void onDestroy() {
        cancelConnectWorker();
        if (managerBinder != null) {
            try {
                unbindService(serviceConnection);
            } catch (Throwable ignored) {}
            managerBinder = null;
        }
        super.onDestroy();
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private int getStatusBarTopInset() {
        int resId = getResources().getIdentifier("status_bar_height", "dimen", "android");
        if (resId > 0) {
            return getResources().getDimensionPixelSize(resId);
        }
        return dp(28);
    }

    private void buildMinimalUi() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            getWindow().setStatusBarColor(0xFF0B1120);
            getWindow().setNavigationBarColor(0xFF0B1120);
        }

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF0B1120);
        int outerPad = dp(20);
        int topPad = getStatusBarTopInset() + dp(10);
        root.setPadding(outerPad, topPad, outerPad, outerPad);

        // Subtle top-right ⚙️ settings icon button ONLY
        TextView gearBtn = new TextView(this);
        gearBtn.setText("⚙️");
        gearBtn.setTextSize(20f);
        gearBtn.setTextColor(0xFF94A3B8);
        gearBtn.setGravity(Gravity.CENTER);
        int gearSize = dp(44);
        FrameLayout.LayoutParams gearLp = new FrameLayout.LayoutParams(gearSize, gearSize);
        gearLp.gravity = Gravity.TOP | Gravity.END;
        gearBtn.setLayoutParams(gearLp);
        gearBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showSettingsDialog();
            }
        });
        root.addView(gearBtn);

        // Centered minimalist card
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setGravity(Gravity.CENTER_HORIZONTAL);
        int cardPadH = dp(24);
        int cardPadV = dp(28);
        card.setPadding(cardPadH, cardPadV, cardPadH, cardPadV);

        GradientDrawable cardBg = new GradientDrawable();
        cardBg.setColor(0xFF131C31);
        cardBg.setCornerRadius(dp(20));
        cardBg.setStroke(dp(1), 0x4438BDF8);
        card.setBackground(cardBg);

        int screenW = getResources().getDisplayMetrics().widthPixels;
        int cardWidth = Math.min(screenW - dp(40), dp(420));
        FrameLayout.LayoutParams cardLp = new FrameLayout.LayoutParams(
                cardWidth, ViewGroup.LayoutParams.WRAP_CONTENT);
        cardLp.gravity = Gravity.CENTER;
        card.setLayoutParams(cardLp);

        TextView titleView = new TextView(this);
        titleView.setText("🕶️ ARMux v1.6.1");
        titleView.setTextSize(24f);
        titleView.setTypeface(Typeface.DEFAULT_BOLD);
        titleView.setTextColor(Color.WHITE);
        titleView.setGravity(Gravity.CENTER);
        card.addView(titleView);

        updateBannerBtn = new TextView(this);
        updateBannerBtn.setText("⬆️ 发现新版本 · 点击一键更新");
        updateBannerBtn.setTextSize(12.5f);
        updateBannerBtn.setTypeface(Typeface.DEFAULT_BOLD);
        updateBannerBtn.setTextColor(Color.WHITE);
        updateBannerBtn.setGravity(Gravity.CENTER);
        updateBannerBtn.setPadding(dp(12), dp(8), dp(12), dp(8));
        GradientDrawable upBg = new GradientDrawable();
        upBg.setColor(0xFF0284C7);
        upBg.setCornerRadius(dp(10));
        updateBannerBtn.setBackground(upBg);
        updateBannerBtn.setVisibility(View.GONE);
        LinearLayout.LayoutParams upLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        upLp.topMargin = dp(8);
        updateBannerBtn.setLayoutParams(upLp);
        updateBannerBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                triggerInPlaceUpdate();
            }
        });
        card.addView(updateBannerBtn);

        TextView subView = new TextView(this);
        subView.setText("输入电脑端显示的连接码或粘贴连接链接");
        subView.setTextSize(13f);
        subView.setTextColor(0xFF94A3B8);
        subView.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(6);
        subView.setLayoutParams(subLp);
        card.addView(subView);

        // Single clean input box
        codeInput = new EditText(this);
        codeInput.setSingleLine(true);
        codeInput.setHint("如 U62LQ9-2GZ9Q4U7 或连接链接");
        codeInput.setHintTextColor(0xFF475569);
        codeInput.setTextColor(Color.WHITE);
        codeInput.setTextSize(16f);
        codeInput.setTypeface(Typeface.MONOSPACE);
        codeInput.setGravity(Gravity.CENTER);
        codeInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        codeInput.setImeOptions(EditorInfo.IME_ACTION_GO);
        codeInput.setPadding(dp(16), dp(14), dp(16), dp(14));

        GradientDrawable inputBg = new GradientDrawable();
        inputBg.setColor(0xFF0B1120);
        inputBg.setCornerRadius(dp(12));
        inputBg.setStroke(dp(1), 0xFF334155);
        codeInput.setBackground(inputBg);

        PocketHudConfig saved = PocketHudConfig.load(this);
        if (!saved.rawInput.isEmpty()) {
            codeInput.setText(saved.rawInput);
            codeInput.setSelection(saved.rawInput.length());
        }

        codeInput.setOnEditorActionListener(new TextView.OnEditorActionListener() {
            @Override
            public boolean onEditorAction(TextView v, int actionId, KeyEvent event) {
                if (actionId == EditorInfo.IME_ACTION_GO || actionId == EditorInfo.IME_ACTION_DONE) {
                    onConnectClicked();
                    return true;
                }
                return false;
            }
        });

        LinearLayout.LayoutParams inputLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        inputLp.topMargin = dp(22);
        codeInput.setLayoutParams(inputLp);
        card.addView(codeInput);

        // Single primary action button
        connectButton = new Button(this);
        connectButton.setText("立即连接");
        connectButton.setAllCaps(false);
        connectButton.setTextSize(16f);
        connectButton.setTypeface(Typeface.DEFAULT_BOLD);
        connectButton.setTextColor(Color.WHITE);
        connectButton.setPadding(dp(16), dp(13), dp(16), dp(13));

        GradientDrawable btnBg = new GradientDrawable();
        btnBg.setColor(0xFF0EA5E9);
        btnBg.setCornerRadius(dp(12));
        connectButton.setBackground(btnBg);

        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(16);
        connectButton.setLayoutParams(btnLp);
        connectButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onConnectClicked();
            }
        });
        card.addView(connectButton);

        statusLabel = new TextView(this);
        statusLabel.setText("");
        statusLabel.setTextSize(12.5f);
        statusLabel.setTextColor(0xFF38BDF8);
        statusLabel.setGravity(Gravity.CENTER);
        statusLabel.setVisibility(View.GONE);
        LinearLayout.LayoutParams statusLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        statusLp.topMargin = dp(14);
        statusLabel.setLayoutParams(statusLp);
        card.addView(statusLabel);

        root.addView(card);
        setContentView(root);
    }

    private void handleDeepLinkIntent(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        if (data != null && "pockethud".equalsIgnoreCase(data.getScheme())) {
            String full = data.toString();
            codeInput.setText(full);
            codeInput.setSelection(full.length());
            onConnectClicked();
        }
    }

    private void tryAutoFillFromClipboard() {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null || !cm.hasPrimaryClip()) return;
            ClipData clip = cm.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) return;
            CharSequence cs = clip.getItemAt(0).getText();
            if (cs == null) return;
            String text = cs.toString().trim();
            if (PocketHudConfig.looksLikePocketHudClipboard(text)) {
                codeInput.setText(text);
                codeInput.setSelection(text.length());
            }
        } catch (Throwable ignored) {}
    }

    private void onConnectClicked() {
        if (connecting.get()) {
            cancelConnectWorker();
            setIdleUiState();
            return;
        }

        String raw = codeInput.getText().toString().trim();
        if (raw.isEmpty()) {
            tryAutoFillFromClipboard();
            raw = codeInput.getText().toString().trim();
        }
        if (raw.isEmpty()) {
            Toast.makeText(this, "请先输入或粘贴电脑端的连接码", Toast.LENGTH_SHORT).show();
            return;
        }

        PocketHudConfig existing = PocketHudConfig.load(this);
        PocketHudConfig.save(this, raw, existing.relayPeer, existing.autoMicEnabled, existing.hudBarEnabled);
        PocketHudConfig cfg = PocketHudConfig.load(this);

        if (cfg.autoMicEnabled
                && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[] { Manifest.permission.RECORD_AUDIO }, REQ_MIC_PERMISSION);
            return;
        }

        proceedAfterMicCheck(cfg);
    }

    private void proceedAfterMicCheck(PocketHudConfig cfg) {
        if (cfg.mode == PocketHudConfig.Mode.MESH_ROOM) {
            Intent vpnIntent = VpnService.prepare(this);
            if (vpnIntent != null) {
                startActivityForResult(vpnIntent, REQ_VPN_PERMISSION);
                return;
            }
            Intent svc = new Intent(this, PocketHudVpnService.class);
            svc.setAction(PocketHudVpnService.ACTION_START);
            svc.putExtra(PocketHudVpnService.EXTRA_TOML_CONFIG, cfg.buildEasyTierToml());
            startService(svc);
        } else {
            PocketHudTunnelManager.stopTunnel(this);
        }

        startDirectConnectPipeline(cfg);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_MIC_PERMISSION) {
            proceedAfterMicCheck(PocketHudConfig.load(this));
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_VPN_PERMISSION) {
            if (resultCode == Activity.RESULT_OK) {
                PocketHudConfig cfg = PocketHudConfig.load(this);
                Intent svc = new Intent(this, PocketHudVpnService.class);
                svc.setAction(PocketHudVpnService.ACTION_START);
                svc.putExtra(PocketHudVpnService.EXTRA_TOML_CONFIG, cfg.buildEasyTierToml());
                startService(svc);
                startDirectConnectPipeline(cfg);
            } else {
                Toast.makeText(this, "需要允许 VPN 权限才能建立跨网加密直连", Toast.LENGTH_LONG).show();
            }
        }
    }

    private void setIdleUiState() {
        connecting.set(false);
        if (connectButton != null) {
            connectButton.setText("立即连接");
        }
        if (codeInput != null) {
            codeInput.setEnabled(true);
        }
    }

    private void updateStatusUi(final String msg, final int color) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (statusLabel != null) {
                    statusLabel.setVisibility(View.VISIBLE);
                    statusLabel.setTextColor(color);
                    statusLabel.setText(msg);
                }
            }
        });
    }

    private void cancelConnectWorker() {
        connecting.set(false);
        Thread w = connectWorker;
        if (w != null) {
            w.interrupt();
            connectWorker = null;
        }
    }

    private void startDirectConnectPipeline(final PocketHudConfig cfg) {
        cancelConnectWorker();
        connecting.set(true);
        connectButton.setText("取消连接");
        codeInput.setEnabled(false);
        updateStatusUi("正在打通直连通道...", 0xFF38BDF8);

        connectWorker = new Thread(new Runnable() {
            @Override
            public void run() {
                runDirectConnectWorker(cfg);
            }
        }, "PocketHUD-DirectConnect");
        connectWorker.start();
    }

    private void runDirectConnectWorker(final PocketHudConfig cfg) {
        try {
            // 1. Wait for ComputerManagerBinder
            for (int i = 0; i < 40 && managerBinder == null && connecting.get(); i++) {
                Thread.sleep(150);
            }
            final ComputerManagerService.ComputerManagerBinder binder = managerBinder;
            if (binder == null || !connecting.get()) {
                return;
            }

            // 2. Race all candidate addresses:
            //    - Same-network Wi-Fi / Personal Hotspot UDP auto-discovery (instant <250ms when on same LAN)
            //    - Cross-network EasyTier encrypted mesh (10.144.144.1 over 5G / multi-carrier relay + P2P)
            //    - Direct IPv6 hint if present
            Set<String> candidateSet = new LinkedHashSet<>(cfg.getCandidateStreamHosts());
            ComputerDatabaseManager dbMgr = new ComputerDatabaseManager(PocketHudHomeActivity.this);
            if (cfg.mode == PocketHudConfig.Mode.MESH_ROOM) {
                List<String> lanHits = discoverSameNetworkMacHosts(cfg.roomId, cfg.getAuthToken(), dbMgr);
                if (!lanHits.isEmpty()) {
                    Set<String> reordered = new LinkedHashSet<>(lanHits);
                    reordered.addAll(candidateSet);
                    candidateSet = reordered;
                }
            }

            String winningHost = null;
            long deadline = System.currentTimeMillis() + 32_000L;
            int round = 0;

            while (connecting.get() && System.currentTimeMillis() < deadline) {
                round++;
                if (cfg.mode == PocketHudConfig.Mode.MESH_ROOM && round % 4 == 0) {
                    List<String> lanHits = discoverSameNetworkMacHosts(cfg.roomId, cfg.getAuthToken(), dbMgr);
                    if (!lanHits.isEmpty()) {
                        Set<String> reordered = new LinkedHashSet<>(lanHits);
                        reordered.addAll(candidateSet);
                        candidateSet = reordered;
                    }
                }

                for (String host : candidateSet) {
                    if (!connecting.get()) return;
                    if (isTcpPortOpen(host, NvHTTP.DEFAULT_HTTP_PORT, 1200)) {
                        winningHost = host;
                        break;
                    }
                }
                if (winningHost != null) {
                    break;
                }
                if (cfg.mode == PocketHudConfig.Mode.MESH_ROOM) {
                    if (round >= 3 && !PocketHudVpnService.isRunning()) {
                        String err = PocketHudVpnService.getActiveSummary();
                        if (err != null && !err.isEmpty()) {
                            updateStatusUi(err, 0xFFFBBF24);
                        }
                    } else {
                        boolean peerUp = PocketHudVpnService.hasConnectedPeers();
                        updateStatusUi(
                                peerUp
                                        ? "已跨网握手成功，正在唤醒电脑桌面服务..."
                                        : "正在跨网寻址连接电脑 (" + round + "s)...",
                                0xFF38BDF8);
                    }
                }
                Thread.sleep(800);
            }

            if (!connecting.get()) return;

            if (winningHost == null) {
                updateStatusUi(
                        "未连上电脑：请确认电脑已打开 PocketHUD 且连接码一致",
                        0xFFF87171);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        setIdleUiState();
                    }
                });
                return;
            }

            // Ping Mac AutoPair broker so Mac UI immediately lights up 🟢 Connected
            pingMacBrokerVerifyAuth(winningHost, cfg.getAuthToken());

            // Optional Apple ARD remote loginwindow unlock if user configured Mac password in ⚙️
            android.content.SharedPreferences ardSp = getSharedPreferences("PocketHudPrefs", Context.MODE_PRIVATE);
            String ardUser = ardSp.getString("ard_mac_user", "").trim();
            String ardPass = ardSp.getString("ard_mac_pass", "");
            if (!ardUser.isEmpty() && !ardPass.isEmpty()) {
                MacArdCore ard = new MacArdCore();
                try {
                    ard.connect(winningHost, 5900, ardUser, ardPass);
                    ard.step(null);
                } catch (Throwable ignored) {
                } finally {
                    ard.close();
                }
            }

            // 3. Resilient 3-attempt Sunshine handshake + Zero-PIN Auto-Pair + Desktop App fetch
            //    (Avoid calling binder.addComputerBlocking BEFORE pairing so ComputerManagerService's
            //    background poller never contends with PairingManager on :47989 over 5G tunnels!)
            ComputerDetails savedComp = findMatchingComputer(dbMgr, binder, winningHost, null);
            ComputerDetails.AddressTuple activeAddr =
                    new ComputerDetails.AddressTuple(winningHost, NvHTTP.DEFAULT_HTTP_PORT);
            NvApp targetApp = null;
            IOException lastIoErr = null;

            for (int attempt = 1; attempt <= 3 && connecting.get(); attempt++) {
                try {
                    updateStatusUi(
                            attempt == 1
                                    ? "已连通电脑，正在免密认证..."
                                    : "正在稳定传输桌面配置 (" + attempt + "/3)...",
                            0xFF38BDF8);

                    X509Certificate existingCert = savedComp != null ? savedComp.serverCert : null;
                    int httpsPort = (savedComp != null && savedComp.httpsPort != 0) ? savedComp.httpsPort : 0;

                    NvHTTP httpConn = new NvHTTP(
                            activeAddr,
                            httpsPort,
                            binder.getUniqueId(),
                            existingCert,
                            PlatformBinding.getCryptoProvider(PocketHudHomeActivity.this));

                    ComputerDetails freshDetails = httpConn.getComputerDetails(true);
                    if (savedComp == null) {
                        savedComp = findMatchingComputer(dbMgr, binder, winningHost, freshDetails.uuid);
                    }
                    if (savedComp == null) {
                        savedComp = freshDetails;
                    }
                    savedComp.activeAddress = activeAddr;
                    savedComp.manualAddress = activeAddr;
                    savedComp.state = ComputerDetails.State.ONLINE;
                    if (freshDetails.httpsPort != 0) {
                        savedComp.httpsPort = freshDetails.httpsPort;
                    }

                    // 4. Zero-PIN Auto-Pairing if not yet paired
                    if (httpConn.getPairState() != PairingManager.PairState.PAIRED) {
                        updateStatusUi("首次连接，正在后台自动完成免 PIN 配对...", 0xFF38BDF8);
                        final String pinStr = PairingManager.generatePinString();
                        final String pairHost = winningHost;
                        final String authToken = cfg.getAuthToken();

                        Thread autoApproveThread = new Thread(new Runnable() {
                            @Override
                            public void run() {
                                int[] delaysMs = new int[] { 200, 700, 1500 };
                                for (int delay : delaysMs) {
                                    try {
                                        Thread.sleep(delay);
                                    } catch (InterruptedException e) {
                                        return;
                                    }
                                    if (requestMacAutoPair(pairHost, authToken, pinStr)) {
                                        return;
                                    }
                                }
                            }
                        }, "PocketHUD-AutoPairTrigger");
                        autoApproveThread.setDaemon(true);
                        autoApproveThread.start();

                        PairingManager pm = httpConn.getPairingManager();
                        PairingManager.PairState pairState = pm.pair(httpConn.getServerInfo(true), pinStr);
                        if (pairState != PairingManager.PairState.PAIRED) {
                            if (attempt < 3) {
                                Thread.sleep(700);
                                continue;
                            }
                            updateStatusUi("自动配对未完成 (" + pairState + ")，请确认连接码完整正确", 0xFFF87171);
                            runOnUiThread(new Runnable() {
                                @Override
                                public void run() {
                                    setIdleUiState();
                                }
                            });
                            return;
                        }

                        X509Certificate pairedCert = pm.getPairedCert();
                        savedComp.serverCert = pairedCert;
                        httpConn = new NvHTTP(
                                activeAddr,
                                savedComp.httpsPort,
                                binder.getUniqueId(),
                                pairedCert,
                                PlatformBinding.getCryptoProvider(PocketHudHomeActivity.this));
                    }

                    // 5. Fetch app list & prepare Desktop stream
                    updateStatusUi("正在打开电脑桌面...", 0xFF4ADE80);
                    LinkedList<NvApp> apps = httpConn.getAppList();
                    targetApp = pickDesktopApp(apps);
                    if (savedComp.httpsPort == 0) {
                        ComputerDetails refreshed = httpConn.getComputerDetails(true);
                        savedComp.httpsPort = refreshed.httpsPort != 0 ? refreshed.httpsPort : 47984;
                    }
                    lastIoErr = null;
                    break;
                } catch (IOException ioEx) {
                    lastIoErr = ioEx;
                    LimeLog.warning("PocketHUD NvHTTP attempt " + attempt + " transient IO error: " + ioEx);
                    if (attempt < 3 && connecting.get()) {
                        Thread.sleep(750L * attempt);
                    }
                }
            }

            if (lastIoErr != null) {
                throw lastIoErr;
            }

            if (targetApp == null || savedComp == null) {
                updateStatusUi("电脑端 Sunshine 未配置 Desktop 应用", 0xFFF87171);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        setIdleUiState();
                    }
                });
                return;
            }

            // Persist paired computer into Moonlight DB & ComputerManagerService right before launching Game
            dbMgr.updateComputer(savedComp);
            ComputerDetails binderComp = binder.getComputer(savedComp.uuid);
            if (binderComp == null) {
                binder.addComputerBlocking(savedComp);
                binderComp = binder.getComputer(savedComp.uuid);
            }
            if (binderComp != null) {
                binderComp.serverCert = savedComp.serverCert;
                binderComp.activeAddress = activeAddr;
                binderComp.manualAddress = activeAddr;
                binderComp.httpsPort = savedComp.httpsPort;
                binderComp.state = ComputerDetails.State.ONLINE;
                savedComp = binderComp;
            }

            final ComputerDetails launchComp = savedComp;
            final NvApp launchApp = targetApp;
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    setIdleUiState();
                    statusLabel.setVisibility(View.GONE);
                    Intent streamIntent = ServerHelper.createStartIntent(
                            PocketHudHomeActivity.this, launchApp, launchComp, binder);
                    startActivity(streamIntent);
                }
            });
        } catch (InterruptedException ignored) {
        } catch (final Throwable t) {
            LimeLog.severe("PocketHUD direct connect error: " + t);
            updateStatusUi("连接出错: " + t.getMessage(), 0xFFF87171);
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    setIdleUiState();
                }
            });
        }
    }

    private static ComputerDetails findMatchingComputer(
            ComputerDatabaseManager dbMgr,
            ComputerManagerService.ComputerManagerBinder binder,
            String host,
            String uuid) {
        if (uuid != null && !uuid.isEmpty()) {
            ComputerDetails c = binder.getComputer(uuid);
            if (c != null) return c;
            ComputerDetails dbC = dbMgr.getComputerByUUID(uuid);
            if (dbC != null) return dbC;
        }
        for (ComputerDetails c : dbMgr.getAllComputers()) {
            if (c.manualAddress != null && host.equalsIgnoreCase(c.manualAddress.address)) {
                return c;
            }
            if (c.localAddress != null && host.equalsIgnoreCase(c.localAddress.address)) {
                return c;
            }
        }
        return null;
    }

    private static NvApp pickDesktopApp(List<NvApp> apps) {
        if (apps == null || apps.isEmpty()) return null;
        for (NvApp app : apps) {
            String name = app.getAppName();
            if (name != null && (name.equalsIgnoreCase("Desktop") || name.contains("桌面"))) {
                return app;
            }
        }
        return apps.get(0);
    }

    private static boolean isTcpPortOpen(String host, int port, int timeoutMs) {
        Socket s = new Socket();
        try {
            s.connect(new InetSocketAddress(host, port), timeoutMs);
            return true;
        } catch (Throwable ignored) {
            return false;
        } finally {
            try { s.close(); } catch (Throwable ignored) {}
        }
    }

    private static String formatUrlHost(String host) {
        if (host.contains(":") && !host.startsWith("[")) {
            return "[" + host + "]";
        }
        return host;
    }

    private static List<String> discoverSameNetworkMacHosts(
            String roomId,
            String authToken,
            ComputerDatabaseManager dbMgr) {
        if (roomId == null || roomId.isEmpty()) {
            return Collections.emptyList();
        }
        Set<String> found = new LinkedHashSet<>();
        DatagramSocket sock = null;
        try {
            sock = new DatagramSocket();
            sock.setBroadcast(true);
            sock.setSoTimeout(260);
            byte[] payload = ("PHUD_DISCOVER:" + roomId.toUpperCase(Locale.US)).getBytes(StandardCharsets.UTF_8);

            Set<InetAddress> targets = new LinkedHashSet<>();
            try {
                targets.add(InetAddress.getByName("255.255.255.255"));
            } catch (Throwable ignored) {}

            try {
                Enumeration<NetworkInterface> ifs = NetworkInterface.getNetworkInterfaces();
                while (ifs != null && ifs.hasMoreElements()) {
                    NetworkInterface nif = ifs.nextElement();
                    if (!nif.isUp() || nif.isLoopback()) continue;
                    String ifName = nif.getName() != null ? nif.getName().toLowerCase(Locale.US) : "";
                    if (ifName.startsWith("tun") || ifName.startsWith("ppp") || ifName.startsWith("rmnet") || ifName.startsWith("ccmni")) {
                        continue;
                    }
                    for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                        InetAddress bcast = ia.getBroadcast();
                        if (bcast instanceof Inet4Address) {
                            targets.add(bcast);
                        }
                        InetAddress local = ia.getAddress();
                        if (local instanceof Inet4Address) {
                            String lip = local.getHostAddress();
                            if (lip != null && lip.startsWith("172.20.10.")) {
                                for (int hostIdx = 1; hostIdx <= 14; hostIdx++) {
                                    String cand = "172.20.10." + hostIdx;
                                    if (!cand.equals(lip)) {
                                        targets.add(InetAddress.getByName(cand));
                                    }
                                }
                            }
                        }
                    }
                }
            } catch (Throwable ignored) {}

            // Also include ARP table neighbors (e.g., when Android itself is the Wi-Fi Hotspot!)
            BufferedReader arpReader = null;
            try {
                arpReader = new BufferedReader(new FileReader("/proc/net/arp"));
                String line;
                while ((line = arpReader.readLine()) != null) {
                    String[] cols = line.trim().split("\\s+");
                    if (cols.length >= 4 && cols[0].matches("^\\d+\\.\\d+\\.\\d+\\.\\d+$") && !"00:00:00:00:00:00".equals(cols[3])) {
                        if (!cols[0].startsWith("10.144.144.")) {
                            targets.add(InetAddress.getByName(cols[0]));
                        }
                    }
                }
            } catch (Throwable ignored) {
            } finally {
                if (arpReader != null) {
                    try { arpReader.close(); } catch (Throwable ignored) {}
                }
            }

            for (InetAddress dst : targets) {
                try {
                    sock.send(new DatagramPacket(payload, payload.length, dst, PocketHudConfig.AUTO_PAIR_PORT));
                } catch (Throwable ignored) {}
            }

            long stopAt = System.currentTimeMillis() + 260L;
            byte[] rbuf = new byte[256];
            String expectedPrefix = "PHUD_HERE:" + roomId.toUpperCase(Locale.US);
            while (System.currentTimeMillis() < stopAt) {
                try {
                    DatagramPacket pkt = new DatagramPacket(rbuf, rbuf.length);
                    sock.receive(pkt);
                    String msg = new String(pkt.getData(), pkt.getOffset(), pkt.getLength(), StandardCharsets.UTF_8).trim();
                    if (msg.toUpperCase(Locale.US).startsWith(expectedPrefix) && pkt.getAddress() != null) {
                        String senderIp = pkt.getAddress().getHostAddress();
                        if (senderIp != null && !senderIp.isEmpty() && !senderIp.startsWith("10.144.144.")) {
                            if (pingMacBrokerVerifyAuth(senderIp, authToken)) {
                                found.add(senderIp);
                            }
                        }
                    }
                } catch (Throwable timeoutOrDone) {
                    break;
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (sock != null) {
                try { sock.close(); } catch (Throwable ignored) {}
            }
        }

        // Also check Moonlight mDNS discovered computers on local Wi-Fi
        if (found.isEmpty() && dbMgr != null) {
            try {
                for (ComputerDetails c : dbMgr.getAllComputers()) {
                    if (c.localAddress != null && c.localAddress.address != null) {
                        String lip = c.localAddress.address;
                        if (!lip.startsWith("10.144.144.") && pingMacBrokerVerifyAuth(lip, authToken)) {
                            found.add(lip);
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        return new ArrayList<>(found);
    }

    private static boolean pingMacBrokerVerifyAuth(String host, String authToken) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL("http://" + formatUrlHost(host) + ":" + PocketHudConfig.AUTO_PAIR_PORT + "/phud/ping");
            conn = (HttpURLConnection) url.openConnection();
            conn.setConnectTimeout(900);
            conn.setReadTimeout(900);
            conn.setRequestMethod("GET");
            if (authToken != null && !authToken.isEmpty()) {
                conn.setRequestProperty("X-PocketHUD-Auth", authToken);
            }
            if (conn.getResponseCode() == 200) {
                InputStream is = conn.getInputStream();
                byte[] buf = new byte[256];
                int n = is.read(buf);
                is.close();
                String resp = n > 0 ? new String(buf, 0, n, StandardCharsets.UTF_8) : "";
                return resp.contains("\"authenticated\":true") || resp.contains("\"authenticated\": true");
            }
        } catch (Throwable ignored) {
        } finally {
            if (conn != null) conn.disconnect();
        }
        return false;
    }

    private static boolean requestMacAutoPair(String host, String authToken, String pin) {
        if (authToken == null || authToken.isEmpty()) {
            return false;
        }
        HttpURLConnection conn = null;
        try {
            URL url = new URL("http://" + formatUrlHost(host) + ":" + PocketHudConfig.AUTO_PAIR_PORT + "/phud/autopair");
            conn = (HttpURLConnection) url.openConnection();
            conn.setConnectTimeout(2000);
            conn.setReadTimeout(3000);
            conn.setRequestMethod("POST");
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            conn.setRequestProperty("X-PocketHUD-Auth", authToken);

            String payload = "{\"pin\":\"" + pin + "\",\"name\":\"PocketHUD\"}";
            byte[] bytes = payload.getBytes(StandardCharsets.UTF_8);
            conn.setFixedLengthStreamingMode(bytes.length);
            OutputStream os = conn.getOutputStream();
            os.write(bytes);
            os.flush();
            os.close();

            int code = conn.getResponseCode();
            if (code == 200) {
                InputStream is = conn.getInputStream();
                byte[] buf = new byte[256];
                int n = is.read(buf);
                is.close();
                String resp = n > 0 ? new String(buf, 0, n, StandardCharsets.UTF_8) : "";
                return resp.contains("true");
            }
        } catch (Throwable t) {
            LimeLog.warning("AutoPair HTTP call to Mac failed: " + t);
        } finally {
            if (conn != null) conn.disconnect();
        }
        return false;
    }

    private void showSettingsDialog() {
        final PocketHudConfig current = PocketHudConfig.load(this);
        int pad = dp(18);

        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setPadding(pad, dp(10), pad, dp(6));

        final CheckBox autoMicCheck = new CheckBox(this);
        autoMicCheck.setText("实时把蓝牙耳机麦克风传给电脑 (BlackHole 2ch)");
        autoMicCheck.setChecked(current.autoMicEnabled);
        layout.addView(autoMicCheck);

        final CheckBox hudBarCheck = new CheckBox(this);
        hudBarCheck.setText("投屏顶部显示快捷唤醒栏 (⌥ 唤醒 / 双击 Esc)");
        hudBarCheck.setChecked(current.hudBarEnabled);
        layout.addView(hudBarCheck);

        TextView relayLbl = new TextView(this);
        relayLbl.setText("自定义异地节点（留空自动使用内置多路节点）：");
        relayLbl.setPadding(0, dp(10), 0, dp(4));
        layout.addView(relayLbl);

        final EditText relayInput = new EditText(this);
        relayInput.setSingleLine(true);
        relayInput.setHint("可选，如 tcp://x.x.x.x:11010");
        relayInput.setText(current.relayPeer);
        layout.addView(relayInput);

        final android.content.SharedPreferences ardSp = getSharedPreferences("PocketHudPrefs", Context.MODE_PRIVATE);
        TextView ardLbl = new TextView(this);
        ardLbl.setText("可选破锁屏账号密码（电脑锁屏时自动走 Apple ARD 解锁）：");
        ardLbl.setPadding(0, dp(10), 0, dp(4));
        layout.addView(ardLbl);

        final EditText ardUserInput = new EditText(this);
        ardUserInput.setSingleLine(true);
        ardUserInput.setHint("Mac 用户名（选填）");
        ardUserInput.setText(ardSp.getString("ard_mac_user", ""));
        layout.addView(ardUserInput);

        final EditText ardPassInput = new EditText(this);
        ardPassInput.setSingleLine(true);
        ardPassInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        ardPassInput.setHint("Mac 锁屏密码（选填，本机保存）");
        ardPassInput.setText(ardSp.getString("ard_mac_pass", ""));
        layout.addView(ardPassInput);

        LinearLayout navRow = new LinearLayout(this);
        navRow.setOrientation(LinearLayout.HORIZONTAL);
        navRow.setPadding(0, dp(10), 0, 0);

        Button streamSettingsBtn = new Button(this);
        streamSettingsBtn.setText("画质与帧率");
        streamSettingsBtn.setAllCaps(false);
        streamSettingsBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startActivity(new Intent(PocketHudHomeActivity.this, StreamSettings.class));
            }
        });
        navRow.addView(streamSettingsBtn);

        Button classicPcBtn = new Button(this);
        classicPcBtn.setText("高级主机列表");
        classicPcBtn.setAllCaps(false);
        classicPcBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startActivity(new Intent(PocketHudHomeActivity.this, PcView.class));
            }
        });
        navRow.addView(classicPcBtn);
        Button updateCheckBtn = new Button(this);
        updateCheckBtn.setText("🔄 检查更新");
        updateCheckBtn.setAllCaps(false);
        updateCheckBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                checkGithubUpdate(true);
            }
        });
        navRow.addView(updateCheckBtn);
        layout.addView(navRow);

        AlertDialog.Builder builder = new AlertDialog.Builder(this)
                .setTitle("⚙️ 设置")
                .setView(layout)
                .setPositiveButton("保存", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        ardSp.edit()
                                .putString("ard_mac_user", ardUserInput.getText().toString().trim())
                                .putString("ard_mac_pass", ardPassInput.getText().toString())
                                .apply();
                        PocketHudConfig.save(
                                PocketHudHomeActivity.this,
                                codeInput.getText().toString().trim(),
                                relayInput.getText().toString().trim(),
                                autoMicCheck.isChecked(),
                                hudBarCheck.isChecked());
                    }
                })
                .setNeutralButton("断开并清空", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        cancelConnectWorker();
                        for (String h : current.getCandidateStreamHosts()) {
                            PocketHudDisplayGuard.sendBrokerCommandAsync(h, current.getAuthToken(), "CLIENT_DISCONNECT");
                        }
                        PocketHudTunnelManager.stopTunnel(PocketHudHomeActivity.this);
                        PocketHudConfig.clear(PocketHudHomeActivity.this);
                        codeInput.setText("");
                        statusLabel.setVisibility(View.GONE);
                        setIdleUiState();
                    }
                })
                .setNegativeButton("取消", null);

        builder.create().show();
    }

    private void checkGithubUpdate(final boolean userInitiated) {
        if (userInitiated) {
            Toast.makeText(this, "正在检查 GitHub 最新版本...", Toast.LENGTH_SHORT).show();
        }
        AppUpdateManager.checkForUpdates(false, new AppUpdateManager.CheckCallback() {
            @Override
            public void onResult(AppUpdateManager.ReleaseInfo info, String error) {
                if (isFinishing()) return;
                if (info != null && info.hasUpdate) {
                    latestReleaseInfo = info;
                    if (updateBannerBtn != null) {
                        updateBannerBtn.setText("⬆️ 发现新版本 v" + info.latestVersion + " · 点击一键下载更新");
                        updateBannerBtn.setVisibility(View.VISIBLE);
                    }
                    if (userInitiated) {
                        triggerInPlaceUpdate();
                    }
                } else if (userInitiated) {
                    String tip = error != null
                            ? ("检查更新失败: " + error)
                            : ("当前已是最新版本 (v" + AppUpdateManager.CURRENT_VERSION + ")");
                    Toast.makeText(PocketHudHomeActivity.this, tip, Toast.LENGTH_LONG).show();
                }
            }
        });
    }

    private void triggerInPlaceUpdate() {
        if (latestReleaseInfo == null) return;
        if (updateBannerBtn != null) {
            updateBannerBtn.setEnabled(false);
            updateBannerBtn.setText("⏳ 正在下载 ARMux v" + latestReleaseInfo.latestVersion + " (0%)...");
        }
        AppUpdateManager.downloadAndInstall(
                this,
                latestReleaseInfo,
                getPackageName() + ".apkprovider",
                new AppUpdateManager.DownloadCallback() {
                    @Override
                    public void onProgress(int percent) {
                        if (updateBannerBtn != null) {
                            updateBannerBtn.setText("⏳ 正在下载 ARMux v" + latestReleaseInfo.latestVersion + " (" + percent + "%)...");
                        }
                    }

                    @Override
                    public void onFinished(boolean launchedInstaller, String message) {
                        if (updateBannerBtn != null) {
                            updateBannerBtn.setEnabled(true);
                            updateBannerBtn.setText("⬆️ 发现新版本 v" + latestReleaseInfo.latestVersion + " · 点击一键下载更新");
                        }
                        if (message != null && !message.isEmpty()) {
                            Toast.makeText(PocketHudHomeActivity.this, message, Toast.LENGTH_LONG).show();
                        }
                    }
                });
    }
}
