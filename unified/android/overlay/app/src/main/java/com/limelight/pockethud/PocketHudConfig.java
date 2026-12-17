package com.limelight.pockethud;

import android.content.Context;
import android.content.SharedPreferences;

import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class PocketHudConfig {
    public static final String PREFS_NAME = "PocketHudPrefs";
    public static final String KEY_ROOM_INPUT = "room_input";
    public static final String KEY_RELAY_PEER = "relay_peer";
    public static final String KEY_AUTO_MIC = "auto_mic";
    public static final String KEY_HUD_BAR = "hud_bar";

    public static final String INSTANCE_NAME = "pockethud_android";
    public static final String ANDROID_VIRTUAL_IP = "10.144.144.2";
    public static final int VIRTUAL_PREFIX_LEN = 24;
    public static final String VIRTUAL_SUBNET_IP = "10.144.144.0";
    public static final String MAC_VIRTUAL_IP = "10.144.144.1";
    public static final String DEFAULT_RELAY_PEER = "tcp://public.easytier.top:11010";
    public static final int MIC_UDP_PORT = 48010;

    private static final Pattern ROOM_CODE_PATTERN =
            Pattern.compile("^PHUD-([A-Za-z0-9]{4,24})-([A-Za-z0-9]{4,32})$", Pattern.CASE_INSENSITIVE);

    public enum Mode {
        UNCONFIGURED,
        MESH_ROOM,
        DIRECT_HOST
    }

    public final Mode mode;
    public final String rawInput;
    public final String roomId;
    public final String roomSecret;
    public final String targetHost;
    public final String relayPeer;
    public final boolean autoMicEnabled;
    public final boolean hudBarEnabled;

    private PocketHudConfig(
            Mode mode,
            String rawInput,
            String roomId,
            String roomSecret,
            String targetHost,
            String relayPeer,
            boolean autoMicEnabled,
            boolean hudBarEnabled) {
        this.mode = mode;
        this.rawInput = rawInput;
        this.roomId = roomId;
        this.roomSecret = roomSecret;
        this.targetHost = targetHost;
        this.relayPeer = relayPeer;
        this.autoMicEnabled = autoMicEnabled;
        this.hudBarEnabled = hudBarEnabled;
    }

    public static PocketHudConfig parse(
            String input,
            String relayPeer,
            boolean autoMicEnabled,
            boolean hudBarEnabled) {
        String trimmed = input == null ? "" : input.trim();
        String peer = (relayPeer == null || relayPeer.trim().isEmpty())
                ? DEFAULT_RELAY_PEER
                : relayPeer.trim();

        if (trimmed.isEmpty()) {
            return new PocketHudConfig(
                    Mode.UNCONFIGURED, "", "", "", "", peer, autoMicEnabled, hudBarEnabled);
        }

        Matcher m = ROOM_CODE_PATTERN.matcher(trimmed);
        if (m.matches()) {
            String room = m.group(1).toUpperCase(Locale.US);
            String secret = m.group(2);
            String normalized = "PHUD-" + room + "-" + secret;
            return new PocketHudConfig(
                    Mode.MESH_ROOM,
                    normalized,
                    room,
                    secret,
                    MAC_VIRTUAL_IP,
                    peer,
                    autoMicEnabled,
                    hudBarEnabled);
        }

        return new PocketHudConfig(
                Mode.DIRECT_HOST,
                trimmed,
                "",
                "",
                trimmed,
                peer,
                autoMicEnabled,
                hudBarEnabled);
    }

    public static PocketHudConfig load(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        String raw = prefs.getString(KEY_ROOM_INPUT, "");
        String peer = prefs.getString(KEY_RELAY_PEER, DEFAULT_RELAY_PEER);
        boolean autoMic = prefs.getBoolean(KEY_AUTO_MIC, true);
        boolean hudBar = prefs.getBoolean(KEY_HUD_BAR, true);
        return parse(raw, peer, autoMic, hudBar);
    }

    public static void save(
            Context context,
            String rawInput,
            String relayPeer,
            boolean autoMic,
            boolean hudBar) {
        PocketHudConfig parsed = parse(rawInput, relayPeer, autoMic, hudBar);
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_ROOM_INPUT, parsed.rawInput)
                .putString(KEY_RELAY_PEER, parsed.relayPeer)
                .putBoolean(KEY_AUTO_MIC, parsed.autoMicEnabled)
                .putBoolean(KEY_HUD_BAR, parsed.hudBarEnabled)
                .apply();
    }

    public static void clear(Context context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .remove(KEY_ROOM_INPUT)
                .apply();
    }

    public String buildEasyTierToml() {
        if (mode != Mode.MESH_ROOM) {
            throw new IllegalStateException("EasyTier TOML requested for non-mesh config");
        }
        String escapedPeer = relayPeer.replace("\"", "");
        String networkName = "pockethud_" + roomId.toLowerCase(Locale.US);
        return "instance_name = \"" + INSTANCE_NAME + "\"\n"
                + "hostname = \"pockethud-android\"\n"
                + "ipv4 = \"" + ANDROID_VIRTUAL_IP + "/" + VIRTUAL_PREFIX_LEN + "\"\n"
                + "dhcp = false\n"
                + "listeners = [\"tcp://0.0.0.0:11010\", \"udp://0.0.0.0:11010\"]\n"
                + "\n"
                + "[network_identity]\n"
                + "network_name = \"" + networkName + "\"\n"
                + "network_secret = \"" + roomSecret + "\"\n"
                + "\n"
                + "[[peer]]\n"
                + "uri = \"" + escapedPeer + "\"\n"
                + "\n"
                + "[flags]\n"
                + "enable_encryption = true\n"
                + "enable_ipv6 = true\n"
                + "latency_first = false\n";
    }
}
