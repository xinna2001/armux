package com.pockethud.voice;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class VoiceCodeConfig {
    public static final String PREFS = "PocketHudVoicePrefs";
    public static final String KEY_RAW_INPUT = "raw_input";
    public static final String KEY_MAC_USER = "mac_username";
    public static final String KEY_MAC_PASS = "mac_password";
    public static final int DEFAULT_PORT = 48020;

    private static final String ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

    private static final Pattern SHORT_CODE_PATTERN =
            Pattern.compile("^([A-Za-z0-9]{7})-([A-Za-z0-9]{4,16})$");

    private static final Pattern IP_SECRET_PATTERN =
            Pattern.compile("^(\\d+\\.\\d+\\.\\d+\\.\\d+)(?::(\\d+))?[-#]([A-Za-z0-9]{4,16})$");

    public final boolean valid;
    public final String rawInput;
    public final String secret;
    public final int port;
    public final List<String> candidateHosts;
    public final String macUsername;
    public final String macPassword;

    private VoiceCodeConfig(
            boolean valid,
            String rawInput,
            String secret,
            int port,
            List<String> candidateHosts,
            String macUsername,
            String macPassword
    ) {
        this.valid = valid;
        this.rawInput = rawInput;
        this.secret = secret;
        this.port = port;
        this.candidateHosts = candidateHosts;
        this.macUsername = macUsername != null ? macUsername : "bytedance";
        this.macPassword = macPassword != null ? macPassword : "";
    }

    public VoiceCodeConfig withMacCredentials(String user, String pass) {
        String u = (user == null || user.trim().isEmpty()) ? "bytedance" : user.trim();
        String p = (pass == null) ? "" : pass;
        return new VoiceCodeConfig(valid, rawInput, secret, port, candidateHosts, u, p);
    }

    public static String encodeIpv4(String ip) {
        if (ip == null) return null;
        String[] parts = ip.trim().split("\\.");
        if (parts.length != 4) return null;
        int[] oct = new int[4];
        try {
            for (int i = 0; i < 4; i++) {
                oct[i] = Integer.parseInt(parts[i]);
                if (oct[i] < 0 || oct[i] > 255) return null;
            }
        } catch (NumberFormatException e) {
            return null;
        }
        long ipVal = ((long) oct[0] << 24) | ((long) oct[1] << 16) | ((long) oct[2] << 8) | ((long) oct[3]);
        long chk = ((oct[0] ^ oct[1] ^ oct[2] ^ oct[3]) ^ 0x5A) & 0x07;
        long packed35 = (ipVal << 3) | chk;
        StringBuilder sb = new StringBuilder(7);
        for (int i = 0; i < 7; i++) {
            int shift = 30 - (i * 5);
            int idx = (int) ((packed35 >>> shift) & 0x1FL);
            sb.append(ALPHABET.charAt(idx));
        }
        return sb.toString();
    }

    public static String decodeIpv4(String token) {
        if (token == null) return null;
        String clean = token.trim().toUpperCase(Locale.US);
        if (clean.length() != 7) return null;
        long packed35 = 0L;
        for (int i = 0; i < 7; i++) {
            int idx = ALPHABET.indexOf(clean.charAt(i));
            if (idx < 0) return null;
            packed35 = (packed35 << 5) | idx;
        }
        int chk = (int) (packed35 & 0x07L);
        long ipVal = (packed35 >>> 3) & 0xFFFFFFFFL;
        int a = (int) ((ipVal >>> 24) & 0xFFL);
        int b = (int) ((ipVal >>> 16) & 0xFFL);
        int c = (int) ((ipVal >>> 8) & 0xFFL);
        int d = (int) (ipVal & 0xFFL);
        int expectedChk = ((a ^ b ^ c ^ d) ^ 0x5A) & 0x07;
        if (chk != expectedChk) return null;
        return a + "." + b + "." + c + "." + d;
    }

    public static boolean looksLikeVoiceClipboard(String text) {
        if (text == null) return false;
        String t = text.trim();
        if (t.length() < 10 || t.length() > 300) return false;
        if (t.toLowerCase(Locale.US).startsWith("phudvoice://")) return true;
        return SHORT_CODE_PATTERN.matcher(t).matches() || IP_SECRET_PATTERN.matcher(t).matches();
    }

    public static VoiceCodeConfig parse(String raw) {
        String trimmed = raw == null ? "" : raw.trim();
        if (trimmed.isEmpty()) {
            return new VoiceCodeConfig(false, "", "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "");
        }

        Set<String> hosts = new LinkedHashSet<>();
        int port = DEFAULT_PORT;

        if (trimmed.toLowerCase(Locale.US).startsWith("phudvoice://")) {
            try {
                Uri uri = Uri.parse(trimmed);
                String auth = uri.getAuthority();
                if (auth == null || auth.isEmpty()) {
                    auth = trimmed.substring("phudvoice://".length());
                    int q = auth.indexOf('?');
                    if (q >= 0) auth = auth.substring(0, q);
                }
                auth = auth.replace("/", "").trim();
                String portStr = uri.getQueryParameter("port");
                if (portStr != null && !portStr.isEmpty()) {
                    try { port = Integer.parseInt(portStr.trim()); } catch (Throwable ignored) {}
                }
                Matcher m = SHORT_CODE_PATTERN.matcher(auth);
                if (m.matches()) {
                    String decodedIp = decodeIpv4(m.group(1));
                    if (decodedIp != null) hosts.add(decodedIp);
                    String ipsParam = uri.getQueryParameter("ips");
                    if (ipsParam != null && !ipsParam.isEmpty()) {
                        for (String p : ipsParam.split("[,;\\s]+")) {
                            String h = p.trim();
                            if (!h.isEmpty()) hosts.add(h);
                        }
                    }
                    return new VoiceCodeConfig(
                            true,
                            trimmed,
                            m.group(2).toUpperCase(Locale.US),
                            port,
                            new ArrayList<>(hosts),
                            "bytedance",
                            "");
                }
            } catch (Throwable ignored) {}
        }

        String compact = trimmed.replaceAll("\\s+", "");
        Matcher mShort = SHORT_CODE_PATTERN.matcher(compact);
        if (mShort.matches()) {
            String ipPart = mShort.group(1).toUpperCase(Locale.US);
            String secPart = mShort.group(2).toUpperCase(Locale.US);
            String decodedIp = decodeIpv4(ipPart);
            if (decodedIp != null) {
                hosts.add(decodedIp);
            }
            return new VoiceCodeConfig(
                    true,
                    ipPart + "-" + secPart,
                    secPart,
                    DEFAULT_PORT,
                    new ArrayList<>(hosts),
                    "bytedance",
                    "");
        }

        Matcher mIp = IP_SECRET_PATTERN.matcher(compact);
        if (mIp.matches()) {
            hosts.add(mIp.group(1));
            if (mIp.group(2) != null && !mIp.group(2).isEmpty()) {
                try { port = Integer.parseInt(mIp.group(2)); } catch (Throwable ignored) {}
            }
            return new VoiceCodeConfig(
                    true,
                    compact,
                    mIp.group(3).toUpperCase(Locale.US),
                    port,
                    new ArrayList<>(hosts),
                    "bytedance",
                    "");
        }

        return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "");
    }

    public static VoiceCodeConfig load(Context ctx) {
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        VoiceCodeConfig base = parse(sp.getString(KEY_RAW_INPUT, ""));
        String u = sp.getString(KEY_MAC_USER, "bytedance");
        String p = sp.getString(KEY_MAC_PASS, "");
        return base.withMacCredentials(u, p);
    }

    public static void save(Context ctx, String rawInput) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_RAW_INPUT, rawInput == null ? "" : rawInput.trim())
                .apply();
    }

    public static void saveAll(Context ctx, String rawInput, String macUser, String macPass) {
        String cleanUser = (macUser == null || macUser.trim().isEmpty()) ? "bytedance" : macUser.trim();
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_RAW_INPUT, rawInput == null ? "" : rawInput.trim())
                .putString(KEY_MAC_USER, cleanUser)
                .putString(KEY_MAC_PASS, macPass == null ? "" : macPass)
                .apply();
    }

    public String getAuthTokenHex() {
        if (secret == null || secret.isEmpty()) return "";
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] d = md.digest(("PHUD-VOICE-V1:" + secret.toUpperCase(Locale.US)).getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(64);
            for (byte b : d) {
                sb.append(String.format(Locale.US, "%02x", b & 0xFF));
            }
            return sb.toString();
        } catch (Throwable t) {
            return "";
        }
    }

    public String getDiscoveryTag() {
        String hex = getAuthTokenHex();
        return hex.length() >= 12 ? hex.substring(0, 12).toUpperCase(Locale.US) : "PHUD";
    }
}
