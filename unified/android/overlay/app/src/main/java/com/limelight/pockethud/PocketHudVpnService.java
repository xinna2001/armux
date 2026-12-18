package com.limelight.pockethud;

import android.content.Intent;
import android.net.VpnService;
import android.os.Build;
import android.os.ParcelFileDescriptor;

import com.easytier.jni.EasyTierJNI;
import com.limelight.LimeLog;

import java.io.IOException;

public class PocketHudVpnService extends VpnService {
    public static final String ACTION_START = "com.pockethud.android.VPN_START";
    public static final String ACTION_STOP = "com.pockethud.android.VPN_STOP";
    public static final String EXTRA_TOML_CONFIG = "toml_config";

    private static volatile boolean running = false;
    private static volatile String activeSummary = "";
    private static volatile String activeToml = "";

    private ParcelFileDescriptor vpnInterface;

    public static boolean isRunning() {
        return running;
    }

    public static String getActiveSummary() {
        return activeSummary;
    }

    public static boolean hasConnectedPeers() {
        if (!running || !EasyTierJNI.isLoaded()) {
            return false;
        }
        try {
            String json = EasyTierJNI.collectNetworkInfos();
            if (json == null || json.isEmpty()) {
                return false;
            }
            return json.contains("\"10.144.144.1\"") || json.contains("pockethud-mac");
        } catch (Throwable ignored) {
            return false;
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            LimeLog.info("PocketHudVpnService stopping on request");
            teardown();
            stopSelf();
            return START_NOT_STICKY;
        }

        final String toml = intent != null ? intent.getStringExtra(EXTRA_TOML_CONFIG) : null;
        if (toml == null || toml.isEmpty()) {
            PocketHudConfig cfg = PocketHudConfig.load(this);
            if (cfg.mode != PocketHudConfig.Mode.MESH_ROOM) {
                stopSelf();
                return START_NOT_STICKY;
            }
            startTunnel(cfg.buildEasyTierToml());
        } else {
            startTunnel(toml);
        }
        return START_STICKY;
    }

    private synchronized void startTunnel(String tomlConfig) {
        if (!EasyTierJNI.isLoaded()) {
            activeSummary = "EasyTier JNI 未加载: " + EasyTierJNI.getLoadErrorMessage();
            LimeLog.severe(activeSummary);
            running = false;
            return;
        }

        try {
            if (running && vpnInterface != null && tomlConfig.equals(activeToml)) {
                LimeLog.info("PocketHudVpnService reusing active healthy mesh tunnel");
                return;
            }

            if (EasyTierJNI.parseConfig(tomlConfig) != 0) {
                activeSummary = "配置校验失败: " + EasyTierJNI.getLastError();
                LimeLog.severe(activeSummary);
                running = false;
                return;
            }

            if (vpnInterface != null) {
                try {
                    vpnInterface.close();
                } catch (IOException ignored) {}
                vpnInterface = null;
            }
            EasyTierJNI.stopAllInstances();
            try {
                Thread.sleep(120);
            } catch (InterruptedException ignored) {}

            if (EasyTierJNI.runNetworkInstance(tomlConfig) != 0) {
                activeSummary = "启动组网失败: " + EasyTierJNI.getLastError();
                LimeLog.severe(activeSummary);
                running = false;
                return;
            }

            // Use universal 5G / Personal Hotspot / 464XLAT safe MTU 1200 so outer encrypted UDP/WSS
            // frames stay strictly below 1280 bytes and large Sunshine /serverinfo & /pair certificates
            // never hit PMTUD blackholes or 'unexpected end of stream'.
            Builder builder = new Builder()
                    .setSession("PocketHUD Mesh")
                    .setMtu(1200)
                    .setBlocking(false)
                    .addAddress(PocketHudConfig.ANDROID_VIRTUAL_IP, PocketHudConfig.VIRTUAL_PREFIX_LEN)
                    .addRoute(PocketHudConfig.VIRTUAL_SUBNET_IP, PocketHudConfig.VIRTUAL_PREFIX_LEN);

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                builder.setMetered(false);
            }

            vpnInterface = builder.establish();
            if (vpnInterface == null) {
                activeSummary = "建立 Android VPN 接口失败（请授予 VPN 权限）";
                LimeLog.severe(activeSummary);
                EasyTierJNI.stopAllInstances();
                running = false;
                activeToml = "";
                return;
            }

            int fd = vpnInterface.getFd();
            int bindRes = EasyTierJNI.setTunFd(PocketHudConfig.INSTANCE_NAME, fd);
            if (bindRes != 0) {
                activeSummary = "绑定 TUN fd 失败: " + EasyTierJNI.getLastError();
                LimeLog.severe(activeSummary);
                running = false;
                activeToml = "";
                return;
            }

            activeToml = tomlConfig;
            running = true;
            activeSummary = PocketHudConfig.ANDROID_VIRTUAL_IP + " ⇄ " + PocketHudConfig.MAC_VIRTUAL_IP;
            LimeLog.info("PocketHudVpnService tunnel active (MTU=1200): " + activeSummary);
        } catch (Throwable t) {
            activeSummary = "隧道异常: " + t.getMessage();
            LimeLog.severe("PocketHudVpnService error: " + t);
            running = false;
            activeToml = "";
        }
    }

    private synchronized void teardown() {
        running = false;
        activeSummary = "";
        activeToml = "";
        try {
            EasyTierJNI.stopAllInstances();
        } catch (Throwable ignored) {}

        if (vpnInterface != null) {
            try {
                vpnInterface.close();
            } catch (IOException ignored) {}
            vpnInterface = null;
        }
    }

    @Override
    public void onRevoke() {
        LimeLog.warning("PocketHudVpnService revoked by Android OS");
        teardown();
        super.onRevoke();
    }

    @Override
    public void onDestroy() {
        teardown();
        super.onDestroy();
    }
}
