package com.limelight.pockethud;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.graphics.Typeface;
import android.net.VpnService;
import android.text.InputType;
import android.view.Gravity;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.LimeLog;
import com.limelight.computers.ComputerManagerService;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.NvHTTP;

public final class PocketHudTunnelManager {
    public static final int VPN_PERMISSION_REQUEST_CODE = 19410;

    private PocketHudTunnelManager() {}

    public static String getBannerText(Context context) {
        PocketHudConfig cfg = PocketHudConfig.load(context);
        if (cfg.mode == PocketHudConfig.Mode.UNCONFIGURED) {
            return "🔗 配对 Mac";
        }
        if (cfg.mode == PocketHudConfig.Mode.DIRECT_HOST) {
            return "🟢 直连 " + cfg.targetHost;
        }
        if (PocketHudVpnService.isRunning()) {
            return "🟢 异地P2P (" + cfg.roomId + ")";
        }
        return "🟡 重连P2P (" + cfg.roomId + ")";
    }

    public static void ensureTunnelAndRegisterHost(
            final Activity activity,
            final ComputerManagerService.ComputerManagerBinder binder,
            final Runnable onUiRefresh) {
        final PocketHudConfig cfg = PocketHudConfig.load(activity);
        if (cfg.mode == PocketHudConfig.Mode.UNCONFIGURED) {
            return;
        }

        if (cfg.mode == PocketHudConfig.Mode.DIRECT_HOST) {
            registerHostAsync(activity, binder, cfg.targetHost, onUiRefresh);
            return;
        }

        Intent prepareIntent = VpnService.prepare(activity);
        if (prepareIntent != null) {
            activity.runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    try {
                        activity.startActivityForResult(prepareIntent, VPN_PERMISSION_REQUEST_CODE);
                    } catch (Throwable t) {
                        LimeLog.severe("Failed to launch VPN permission dialog: " + t);
                    }
                }
            });
            return;
        }

        startMeshServiceAndPollMac(activity, cfg, binder, onUiRefresh);
    }

    public static void onVpnPermissionResult(
            Activity activity,
            int resultCode,
            ComputerManagerService.ComputerManagerBinder binder,
            Runnable onUiRefresh) {
        if (resultCode == Activity.RESULT_OK) {
            PocketHudConfig cfg = PocketHudConfig.load(activity);
            if (cfg.mode == PocketHudConfig.Mode.MESH_ROOM) {
                startMeshServiceAndPollMac(activity, cfg, binder, onUiRefresh);
            }
        } else {
            Toast.makeText(activity, "未授予 VPN 权限，无法启动免配置异地直连隧道", Toast.LENGTH_LONG).show();
        }
    }

    private static void startMeshServiceAndPollMac(
            final Activity activity,
            final PocketHudConfig cfg,
            final ComputerManagerService.ComputerManagerBinder binder,
            final Runnable onUiRefresh) {
        Intent serviceIntent = new Intent(activity, PocketHudVpnService.class);
        serviceIntent.setAction(PocketHudVpnService.ACTION_START);
        serviceIntent.putExtra(PocketHudVpnService.EXTRA_TOML_CONFIG, cfg.buildEasyTierToml());
        activity.startService(serviceIntent);

        if (onUiRefresh != null) {
            activity.runOnUiThread(onUiRefresh);
        }

        registerHostAsync(activity, binder, PocketHudConfig.MAC_VIRTUAL_IP, onUiRefresh);
    }

    private static void registerHostAsync(
            final Activity activity,
            final ComputerManagerService.ComputerManagerBinder binder,
            final String hostIp,
            final Runnable onUiRefresh) {
        if (binder == null || hostIp == null || hostIp.isEmpty()) {
            return;
        }
        new Thread(new Runnable() {
            @Override
            public void run() {
                // Retry up to 6 times (~12s) while EasyTier P2P hole-punching establishes link
                for (int attempt = 1; attempt <= 6; attempt++) {
                    try {
                        if (attempt == 1) {
                            Thread.sleep(700);
                        }
                        ComputerDetails details = new ComputerDetails();
                        details.manualAddress = new ComputerDetails.AddressTuple(
                                hostIp, NvHTTP.DEFAULT_HTTP_PORT);
                        boolean added = binder.addComputerBlocking(details);
                        if (onUiRefresh != null) {
                            activity.runOnUiThread(onUiRefresh);
                        }
                        if (added) {
                            LimeLog.info("PocketHUD auto-registered Mac host at " + hostIp);
                            return;
                        }
                        Thread.sleep(2000);
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                        return;
                    } catch (Throwable t) {
                        LimeLog.warning("PocketHUD host probe attempt " + attempt + " failed: " + t);
                    }
                }
            }
        }, "PocketHUD-HostProbe").start();
    }

    public static void stopTunnel(Context context) {
        Intent stopIntent = new Intent(context, PocketHudVpnService.class);
        stopIntent.setAction(PocketHudVpnService.ACTION_STOP);
        context.startService(stopIntent);
    }

    public static void showPairDialog(
            final Activity activity,
            final ComputerManagerService.ComputerManagerBinder binder,
            final Runnable onUiRefresh) {
        final PocketHudConfig current = PocketHudConfig.load(activity);
        float density = activity.getResources().getDisplayMetrics().density;
        int pad = Math.round(18 * density);

        LinearLayout layout = new LinearLayout(activity);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setPadding(pad, pad / 2, pad, pad / 4);

        TextView statusView = new TextView(activity);
        String statusStr;
        if (current.mode == PocketHudConfig.Mode.MESH_ROOM) {
            statusStr = PocketHudVpnService.isRunning()
                    ? "当前状态：🟢 P2P 加密隧道已连通 (" + PocketHudVpnService.getActiveSummary() + ")"
                    : "当前状态：🟡 已保存房间码 " + current.rawInput + "（等待连接）";
        } else if (current.mode == PocketHudConfig.Mode.DIRECT_HOST) {
            statusStr = "当前状态：🟢 局域网/直连地址 " + current.targetHost;
        } else {
            statusStr = "当前状态：⚪ 尚未配对 Mac（请在电脑状态栏打开 PocketHUD 查看房间码）";
        }
        statusView.setText(statusStr);
        statusView.setPadding(0, 0, 0, Math.round(10 * density));
        layout.addView(statusView);

        TextView codeLabel = new TextView(activity);
        codeLabel.setText("电脑房间码 或 局域网 IP：");
        codeLabel.setTypeface(Typeface.DEFAULT_BOLD);
        layout.addView(codeLabel);

        final EditText roomInput = new EditText(activity);
        roomInput.setHint("PHUD-XXXXXX-YYYYYYYY 或 192.168.x.x");
        roomInput.setSingleLine(true);
        roomInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        roomInput.setText(current.rawInput);
        layout.addView(roomInput);

        TextView relayLabel = new TextView(activity);
        relayLabel.setText("异地打洞引导节点（默认免改）：");
        relayLabel.setPadding(0, Math.round(8 * density), 0, 0);
        layout.addView(relayLabel);

        final EditText relayInput = new EditText(activity);
        relayInput.setSingleLine(true);
        relayInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        relayInput.setText(current.relayPeer);
        layout.addView(relayInput);

        final CheckBox autoMicCheck = new CheckBox(activity);
        autoMicCheck.setText("🎙️ 串流时自动把蓝牙耳机麦克风实时回传给 Mac (BlackHole 2ch)");
        autoMicCheck.setChecked(current.autoMicEnabled);
        layout.addView(autoMicCheck);

        final CheckBox hudBarCheck = new CheckBox(activity);
        hudBarCheck.setText("⌨️ 画面顶部显示 Skydive 快捷栏（⌥ 唤醒 / 双击 Esc 急停）");
        hudBarCheck.setChecked(current.hudBarEnabled);
        layout.addView(hudBarCheck);

        AlertDialog.Builder builder = new AlertDialog.Builder(activity)
                .setTitle("🔗 配对房间码 (Pair Mac)")
                .setView(layout)
                .setPositiveButton("保存并连接", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        String code = roomInput.getText().toString().trim();
                        String relay = relayInput.getText().toString().trim();
                        if (code.isEmpty()) {
                            Toast.makeText(activity, "请输入 PHUD-... 房间码或 Mac IP", Toast.LENGTH_SHORT).show();
                            return;
                        }
                        PocketHudConfig.save(
                                activity,
                                code,
                                relay,
                                autoMicCheck.isChecked(),
                                hudBarCheck.isChecked());
                        PocketHudConfig updated = PocketHudConfig.load(activity);
                        if (updated.mode != PocketHudConfig.Mode.MESH_ROOM) {
                            stopTunnel(activity);
                        }
                        Toast.makeText(
                                activity,
                                updated.mode == PocketHudConfig.Mode.MESH_ROOM
                                        ? "正在启动 P2P 加密隧道并自动发现家里 Mac (10.144.144.1)..."
                                        : "正在直连 Mac (" + updated.targetHost + ")...",
                                Toast.LENGTH_LONG).show();
                        ensureTunnelAndRegisterHost(activity, binder, onUiRefresh);
                    }
                })
                .setNegativeButton("取消", null);

        if (current.mode != PocketHudConfig.Mode.UNCONFIGURED) {
            builder.setNeutralButton("断开解绑", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    stopTunnel(activity);
                    PocketHudConfig.clear(activity);
                    if (onUiRefresh != null) {
                        activity.runOnUiThread(onUiRefresh);
                    }
                    Toast.makeText(activity, "已断开隧道并清除房间码", Toast.LENGTH_SHORT).show();
                }
            });
        }

        AlertDialog dlg = builder.create();
        dlg.show();
    }
}
