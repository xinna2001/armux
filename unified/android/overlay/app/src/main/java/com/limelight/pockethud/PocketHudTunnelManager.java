package com.limelight.pockethud;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.net.VpnService;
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
            return "🔗 输入连接码";
        }
        if (cfg.mode == PocketHudConfig.Mode.DIRECT_HOST) {
            return "直连 " + cfg.targetHost;
        }
        if (PocketHudVpnService.hasConnectedPeers()) {
            return "🟢 已连接 (" + cfg.roomId + ")";
        }
        if (PocketHudVpnService.isRunning()) {
            return "🟡 寻址中 (" + cfg.roomId + ")";
        }
        return "🔗 连接 (" + cfg.roomId + ")";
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
            Toast.makeText(activity, "未授予 VPN 权限，无法启动异地直连隧道", Toast.LENGTH_LONG).show();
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

        for (String host : cfg.getCandidateStreamHosts()) {
            registerHostAsync(activity, binder, host, onUiRefresh);
        }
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
                for (int attempt = 1; attempt <= 10; attempt++) {
                    try {
                        if (attempt == 1) {
                            Thread.sleep(600);
                        }
                        ComputerDetails details = new ComputerDetails();
                        details.manualAddress = new ComputerDetails.AddressTuple(
                                hostIp, NvHTTP.DEFAULT_HTTP_PORT);
                        boolean added = binder.addComputerBlocking(details);
                        if (onUiRefresh != null) {
                            activity.runOnUiThread(onUiRefresh);
                        }
                        if (added) {
                            return;
                        }
                        Thread.sleep(2000);
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                        return;
                    } catch (Throwable ignored) {}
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
        activity.startActivity(new Intent(activity, PocketHudHomeActivity.class));
    }
}
