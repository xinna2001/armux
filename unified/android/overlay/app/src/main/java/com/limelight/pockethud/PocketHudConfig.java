package com.limelight.pockethud;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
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
    public static final int MIC_UDP_PORT = 48010;
    public static final int AUTO_PAIR_PORT = 48011;

    public static final List<String> DEFAULT_BOOTSTRAP_PEERS = Arrays.asList(
            "tcp://183.230.36.171:11010",
            "tcp://easytier.weiai.org.cn:11010",
            "wss://eo.w0m.top",
            "https://et.chinokou.cn",
            "tcp://225284.xyz:11010",
            "https://etnode.zkitefly.eu.org/node1",
            "wss://easytier-web-example.zkf.workers.dev"
    );

    private static final List<String> DEPRECATED_DEAD_PEERS = Arrays.asList(
            "tcp://public.easytier.top:11010",
            "udp://public.easytier.top:11010",
            "tcp://public.easytier.cn:11010",
            "tcp://public2.easytier.cn:54321"
    );

    private static final Pattern PREFIXED_CODE_PATTERN =
            Pattern.compile("^PHUD-([A-Za-z0-9]{4,24})-([A-Za-z0-9]{4,32})$", Pattern.CASE_INSENSITIVE);

    private static final Pattern SHORT_CODE_PATTERN =
            Pattern.compile("^([A-Za-z0-9]{6})-([A-Za-z0-9]{8})$", Pattern.CASE_INSENSITIVE);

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
    public final String lanHintIp;
    public final String ipv6Hint;
    public final String linkPeerHint;
    public final String relayPeer;
    public final boolean autoMicEnabled;
    public final boolean hudBarEnabled;

    private PocketHudConfig(
            Mode mode,
            String rawInput,
            String roomId,
            String roomSecret,
            String targetHost,
            String lanHintIp,
            String ipv6Hint,
            String linkPeerHint,
            String relayPeer,
            boolean autoMicEnabled,
            boolean hudBarEnabled) {
        this.mode = mode;
        this.rawInput = rawInput;
        this.roomId = roomId;
        this.roomSecret = roomSecret;
        this.targetHost = targetHost;
        this.lanHintIp = lanHintIp;
        this.ipv6Hint = ipv6Hint;
        this.linkPeerHint = linkPeerHint;
        this.relayPeer = relayPeer;
        this.autoMicEnabled = autoMicEnabled;
        this.hudBarEnabled = hudBarEnabled;
    }

    public static String sanitizeRelayPeers(String rawPeer) {
        if (rawPeer == null || rawPeer.trim().isEmpty()) {
            return "";
        }
        String[] parts = rawPeer.split("[;,\\n\\r]+");
        List<String> kept = new ArrayList<>();
        for (String p : parts) {
            String t = p.trim();
            if (t.isEmpty()) continue;
            boolean dead = false;
            for (String d : DEPRECATED_DEAD_PEERS) {
                if (d.equalsIgnoreCase(t)) {
                    dead = true;
                    break;
                }
            }
            if (!dead) {
                kept.add(t);
            }
        }
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < kept.size(); i++) {
            if (i > 0) sb.append(';');
            sb.append(kept.get(i));
        }
        return sb.toString();
    }

    public static boolean looksLikePocketHudClipboard(String clip) {
        if (clip == null) return false;
        String t = clip.trim();
        if (t.length() < 8 || t.length() > 320) return false;
        if (t.toLowerCase(Locale.US).startsWith("pockethud://")) return true;
        if (PREFIXED_CODE_PATTERN.matcher(t).matches()) return true;
        return SHORT_CODE_PATTERN.matcher(t).matches();
    }

    public static PocketHudConfig parse(
            String input,
            String relayPeer,
            boolean autoMicEnabled,
            boolean hudBarEnabled) {
        String trimmed = input == null ? "" : input.trim();
        String cleanedRelay = sanitizeRelayPeers(relayPeer);

        if (trimmed.isEmpty()) {
            return new PocketHudConfig(
                    Mode.UNCONFIGURED, "", "", "", "", "", "", "", cleanedRelay, autoMicEnabled, hudBarEnabled);
        }

        // 1. Smart link: pockethud://U62LQ9-2GZ9Q4U7?lan=172.20.10.2&v6=...&peer=...
        if (trimmed.toLowerCase(Locale.US).startsWith("pockethud://")) {
            try {
                Uri uri = Uri.parse(trimmed);
                String authority = uri.getAuthority();
                if (authority == null || authority.isEmpty()) {
                    authority = trimmed.substring("pockethud://".length());
                    int qIdx = authority.indexOf('?');
                    if (qIdx >= 0) {
                        authority = authority.substring(0, qIdx);
                    }
                }
                authority = authority.replace("/", "").trim();
                String lan = safeTrim(uri.getQueryParameter("lan"));
                String v6 = safeTrim(uri.getQueryParameter("v6"));
                String peerHint = sanitizeRelayPeers(uri.getQueryParameter("peer"));

                String[] codeParts = extractRoomAndSecret(authority);
                if (codeParts != null) {
                    return new PocketHudConfig(
                            Mode.MESH_ROOM,
                            trimmed,
                            codeParts[0],
                            codeParts[1],
                            MAC_VIRTUAL_IP,
                            lan,
                            v6,
                            peerHint,
                            cleanedRelay,
                            autoMicEnabled,
                            hudBarEnabled);
                }
            } catch (Throwable ignored) {}
        }

        // 2. PHUD-XXXXXX-YYYYYYYY or XXXXXX-YYYYYYYY (case-insensitive, normalized to UPPERCASE)
        String normalizedCandidate = trimmed.replaceAll("\\s+", "");
        String[] codeParts = extractRoomAndSecret(normalizedCandidate);
        if (codeParts != null) {
            String displayCode = codeParts[0] + "-" + codeParts[1];
            return new PocketHudConfig(
                    Mode.MESH_ROOM,
                    displayCode,
                    codeParts[0],
                    codeParts[1],
                    MAC_VIRTUAL_IP,
                    "",
                    "",
                    "",
                    cleanedRelay,
                    autoMicEnabled,
                    hudBarEnabled);
        }

        // 3. Direct LAN IP / Hostname
        return new PocketHudConfig(
                Mode.DIRECT_HOST,
                trimmed,
                "",
                "",
                trimmed,
                trimmed,
                "",
                "",
                cleanedRelay,
                autoMicEnabled,
                hudBarEnabled);
    }

    private static String safeTrim(String s) {
        return s == null ? "" : s.trim();
    }

    private static String[] extractRoomAndSecret(String token) {
        if (token == null || token.isEmpty()) return null;
        Matcher m1 = PREFIXED_CODE_PATTERN.matcher(token);
        if (m1.matches()) {
            return new String[] {
                    m1.group(1).toUpperCase(Locale.US),
                    m1.group(2).toUpperCase(Locale.US)
            };
        }
        Matcher m2 = SHORT_CODE_PATTERN.matcher(token);
        if (m2.matches()) {
            return new String[] {
                    m2.group(1).toUpperCase(Locale.US),
                    m2.group(2).toUpperCase(Locale.US)
            };
        }
        return null;
    }

    public static PocketHudConfig load(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        String raw = prefs.getString(KEY_ROOM_INPUT, "");
        String peer = prefs.getString(KEY_RELAY_PEER, "");
        boolean autoMic = prefs.getBoolean(KEY_AUTO_MIC, true);
        boolean hudBar = prefs.getBoolean(KEY_HUD_BAR, true);
        String cleanedPeer = sanitizeRelayPeers(peer);
        if (!cleanedPeer.equals(peer)) {
            prefs.edit().putString(KEY_RELAY_PEER, cleanedPeer).apply();
        }
        return parse(raw, cleanedPeer, autoMic, hudBar);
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

    public String getAuthToken() {
        if (roomSecret == null || roomSecret.isEmpty()) {
            return "";
        }
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] digest = md.digest(("PHUD-V1:" + roomSecret.toUpperCase(Locale.US)).getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(digest.length * 2);
            for (byte b : digest) {
                sb.append(String.format(Locale.US, "%02x", b & 0xFF));
            }
            return sb.toString();
        } catch (Throwable t) {
            return "";
        }
    }

    public List<String> getCandidateStreamHosts() {
        Set<String> hosts = new LinkedHashSet<>();
        if (mode == Mode.DIRECT_HOST) {
            if (!targetHost.isEmpty()) {
                hosts.add(targetHost);
            }
            return new ArrayList<>(hosts);
        }
        if (!lanHintIp.isEmpty()) {
            for (String part : lanHintIp.split("[,;\\s]+")) {
                String t = part.trim();
                if (!t.isEmpty()) {
                    hosts.add(t);
                }
            }
        }
        hosts.add(MAC_VIRTUAL_IP);
        if (!ipv6Hint.isEmpty()) {
            hosts.add(ipv6Hint);
        }
        return new ArrayList<>(hosts);
    }

    public List<String> getEffectiveEasyTierPeers() {
        Set<String> peers = new LinkedHashSet<>();
        if (!ipv6Hint.isEmpty()) {
            String cleanV6 = ipv6Hint.replace("[", "").replace("]", "");
            peers.add("tcp://[" + cleanV6 + "]:11012");
            peers.add("udp://[" + cleanV6 + "]:11012");
            peers.add("tcp://[" + cleanV6 + "]:11010");
            peers.add("udp://[" + cleanV6 + "]:11010");
        }
        if (!lanHintIp.isEmpty()) {
            for (String part : lanHintIp.split("[,;\\s]+")) {
                String t = part.trim();
                if (!t.isEmpty() && !t.contains(":")) {
                    peers.add("tcp://" + t + ":11010");
                    peers.add("udp://" + t + ":11010");
                }
            }
        }
        for (String src : new String[] { relayPeer, linkPeerHint }) {
            if (src != null && !src.isEmpty()) {
                for (String p : src.split(";")) {
                    String t = p.trim();
                    if (!t.isEmpty()) {
                        peers.add(t);
                    }
                }
            }
        }
        peers.addAll(DEFAULT_BOOTSTRAP_PEERS);
        return new ArrayList<>(peers);
    }

    public String buildEasyTierToml() {
        if (mode != Mode.MESH_ROOM) {
            throw new IllegalStateException("EasyTier TOML requested for non-mesh config");
        }
        String networkName = "pockethud_" + roomId.toLowerCase(Locale.US);
        StringBuilder sb = new StringBuilder();
        sb.append("instance_name = \"").append(INSTANCE_NAME).append("\"\n");
        sb.append("hostname = \"pockethud-android\"\n");
        sb.append("ipv4 = \"").append(ANDROID_VIRTUAL_IP).append("/").append(VIRTUAL_PREFIX_LEN).append("\"\n");
        sb.append("dhcp = false\n");
        sb.append("listeners = [\"tcp://0.0.0.0:0\", \"udp://0.0.0.0:0\"]\n\n");
        sb.append("[network_identity]\n");
        sb.append("network_name = \"").append(networkName).append("\"\n");
        sb.append("network_secret = \"").append(roomSecret.toUpperCase(Locale.US)).append("\"\n\n");
        for (String p : getEffectiveEasyTierPeers()) {
            String escaped = p.replace("\"", "");
            sb.append("[[peer]]\nuri = \"").append(escaped).append("\"\n\n");
        }
        sb.append("[flags]\n");
        sb.append("mtu = 1200\n");
        sb.append("enable_encryption = true\n");
        sb.append("enable_ipv6 = true\n");
        sb.append("latency_first = false\n");
        sb.append("enable_kcp_proxy = true\n");
        sb.append("enable_quic_proxy = true\n");
        sb.append("multi_thread = true\n");
        return sb.toString();
    }
}
