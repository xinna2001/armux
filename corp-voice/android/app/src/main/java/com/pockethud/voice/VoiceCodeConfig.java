package com.pockethud.voice;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;

import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.Mac;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

public final class VoiceCodeConfig {
    public static final String PREFS = "PocketHudVoicePrefs";
    public static final String KEY_RAW_INPUT = "raw_input";
    public static final String KEY_TARGET_SPEC = "target_spec_v2";
    public static final String KEY_MAC_USER = "mac_username";
    public static final String KEY_MAC_PASS_LEGACY = "mac_password";
    public static final String KEY_MAC_PASS_ENC = "mac_password_ks_v1";
    public static final String KEY_REMEMBER_PASS = "remember_mac_pass_v1";

    public static final int DEFAULT_PORT = 48020;
    public static final int MIN_VOICE_PORT = 1024;
    public static final int MAX_VOICE_PORT = 65534;
    public static final int MAX_VIDEO_PORT = 65535;

    private static final String KEYSTORE_ALIAS = "armux_safe_macpass_v1";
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
    public final boolean rememberPassword;

    private static volatile String transientSessionCode = "";
    private static volatile String transientTargetSpec = "";
    private static volatile String transientSessionPassword = "";
    private static volatile List<String> transientCandidateHosts = Collections.emptyList();
    private static volatile int transientSessionPort = DEFAULT_PORT;

    private VoiceCodeConfig(
            boolean valid,
            String rawInput,
            String secret,
            int port,
            List<String> candidateHosts,
            String macUsername,
            String macPassword,
            boolean rememberPassword
    ) {
        this.valid = valid;
        this.rawInput = rawInput != null ? rawInput : "";
        this.secret = secret != null ? secret : "";
        this.port = isValidVoicePort(port) ? port : DEFAULT_PORT;
        this.candidateHosts = candidateHosts != null
                ? Collections.unmodifiableList(new ArrayList<>(candidateHosts))
                : Collections.<String>emptyList();
        this.macUsername = macUsername != null ? macUsername : "bytedance";
        this.macPassword = macPassword != null ? macPassword : "";
        this.rememberPassword = rememberPassword;
    }

    public static boolean isValidVoicePort(int port) {
        return port >= MIN_VOICE_PORT && port <= MAX_VOICE_PORT && (port + 1) <= MAX_VIDEO_PORT;
    }

    public int getDerivedVideoPort() {
        return isValidVoicePort(port) ? (port + 1) : (DEFAULT_PORT + 1);
    }

    public String getDisplayShortCode() {
        if (!valid) return rawInput;
        if (!candidateHosts.isEmpty() && !secret.isEmpty()) {
            String ipTok = encodeIpv4(candidateHosts.get(0));
            if (ipTok != null) {
                return ipTok + "-" + secret.toUpperCase(Locale.US);
            }
        }
        return rawInput;
    }

    public String toCanonicalTargetSpec() {
        if (!valid || candidateHosts.isEmpty() || secret.isEmpty()) {
            return "";
        }
        String shortCode = getDisplayShortCode();
        if (shortCode.isEmpty()) return "";
        String joinedIps = joinValidHosts(candidateHosts);
        if (joinedIps.isEmpty()) return "";
        int effectivePort = isValidVoicePort(port) ? port : DEFAULT_PORT;
        return "phudvoice://" + shortCode + "?ips=" + joinedIps + "&port=" + effectivePort;
    }

    public VoiceCodeConfig withMacCredentials(String user, String pass, boolean remember) {
        String u = (user == null || user.trim().isEmpty()) ? "bytedance" : user.trim();
        String p = (pass == null) ? "" : pass;
        return new VoiceCodeConfig(valid, rawInput, secret, port, candidateHosts, u, p, remember);
    }

    public static void setTransientSessionPassword(String pass) {
        transientSessionPassword = (pass == null) ? "" : pass;
    }

    public static void clearTransientSessionState() {
        transientSessionCode = "";
        transientTargetSpec = "";
        transientSessionPassword = "";
        transientCandidateHosts = Collections.emptyList();
        transientSessionPort = DEFAULT_PORT;
    }

    public static boolean isSameTarget(VoiceCodeConfig a, VoiceCodeConfig b) {
        if (a == null || b == null || !a.valid || !b.valid) return false;
        if (a.secret == null || b.secret == null || a.secret.isEmpty() || !a.secret.equalsIgnoreCase(b.secret)) {
            return false;
        }
        if (a.port != b.port) return false;
        if (a.candidateHosts.isEmpty() || b.candidateHosts.isEmpty()) return false;
        return a.candidateHosts.size() == b.candidateHosts.size()
                && a.candidateHosts.containsAll(b.candidateHosts);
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

    public static boolean hasExplicitRouteMetadata(String raw) {
        if (raw == null) return false;
        String trimmed = raw.trim();
        if (trimmed.toLowerCase(Locale.US).startsWith("phudvoice://")) {
            return true;
        }
        Matcher mIp = IP_SECRET_PATTERN.matcher(trimmed.replaceAll("\\s+", ""));
        return mIp.matches() && mIp.group(2) != null && !mIp.group(2).isEmpty();
    }

    public static String formatCleanDisplayCodeWithoutPersist(String raw) {
        if (raw == null) return "";
        String trimmed = raw.trim();
        VoiceCodeConfig parsed = parseWithContext(null, trimmed, false);
        if (parsed.valid) {
            return parsed.getDisplayShortCode();
        }
        return trimmed.replaceAll("\\s+", "");
    }

    public static String cleanDisplayCode(Context ctx, String raw) {
        if (raw == null) return "";
        String trimmed = raw.trim();
        VoiceCodeConfig parsed = parseWithContext(ctx, trimmed, false);
        if (parsed.valid) {
            return parsed.getDisplayShortCode();
        }
        return trimmed.replaceAll("\\s+", "");
    }

    public static VoiceCodeConfig parse(String raw) {
        return parseWithContext(null, raw, false);
    }

    public static VoiceCodeConfig parseWithContext(Context ctx, String raw, boolean persistRouteMeta) {
        String trimmed = raw == null ? "" : raw.trim();
        if (trimmed.isEmpty()) {
            return new VoiceCodeConfig(false, "", "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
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
                boolean explicitPort = portStr != null && !portStr.trim().isEmpty();
                if (explicitPort) {
                    try {
                        port = Integer.parseInt(portStr.trim());
                        if (!isValidVoicePort(port)) {
                            return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
                        }
                    } catch (Throwable ex) {
                        return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
                    }
                }
                Matcher m = SHORT_CODE_PATTERN.matcher(auth);
                if (m.matches()) {
                    String sec = m.group(2).toUpperCase(Locale.US);
                    String decodedIp = decodeIpv4(m.group(1));
                    if (decodedIp != null && !"127.0.0.1".equals(decodedIp)) {
                        hosts.add(decodedIp);
                    }
                    String ipsParam = uri.getQueryParameter("ips");
                    boolean explicitIps = ipsParam != null && !ipsParam.trim().isEmpty();
                    if (explicitIps) {
                        for (String p : ipsParam.split("[,;\\s]+")) {
                            String h = p.trim();
                            if (!h.isEmpty() && encodeIpv4(h) != null && !"127.0.0.1".equals(h)) {
                                hosts.add(h);
                            }
                        }
                    }
                    if (!explicitPort && ctx != null) {
                        port = loadSavedPortForSecret(ctx, sec);
                    }
                    if (!explicitIps && ctx != null) {
                        hosts.addAll(loadSavedIpsForSecret(ctx, sec));
                    }
                    if (hosts.isEmpty()) {
                        return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
                    }
                    if (ctx != null && persistRouteMeta) {
                        saveRouteMetaForSecret(ctx, sec, hosts, port);
                    }
                    return new VoiceCodeConfig(
                            true,
                            m.group(1).toUpperCase(Locale.US) + "-" + sec,
                            sec,
                            port,
                            new ArrayList<>(hosts),
                            "bytedance",
                            "",
                            false);
                }
                return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
            } catch (Throwable ignored) {
                return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
            }
        }

        String compact = trimmed.replaceAll("\\s+", "");
        Matcher mShort = SHORT_CODE_PATTERN.matcher(compact);
        if (mShort.matches()) {
            String ipPart = mShort.group(1).toUpperCase(Locale.US);
            String secPart = mShort.group(2).toUpperCase(Locale.US);
            String decodedIp = decodeIpv4(ipPart);
            if (decodedIp != null && !"127.0.0.1".equals(decodedIp)) {
                hosts.add(decodedIp);
            }
            if (ctx != null) {
                hosts.addAll(loadSavedIpsForSecret(ctx, secPart));
                port = loadSavedPortForSecret(ctx, secPart);
            }
            if (hosts.isEmpty()) {
                return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
            }
            if (ctx != null && persistRouteMeta) {
                saveRouteMetaForSecret(ctx, secPart, hosts, port);
            }
            return new VoiceCodeConfig(
                    true,
                    ipPart + "-" + secPart,
                    secPart,
                    port,
                    new ArrayList<>(hosts),
                    "bytedance",
                    "",
                    false);
        }

        Matcher mIp = IP_SECRET_PATTERN.matcher(compact);
        if (mIp.matches()) {
            String ipAddr = mIp.group(1);
            String secPart = mIp.group(3).toUpperCase(Locale.US);
            String encodedTok = encodeIpv4(ipAddr);
            if (encodedTok == null || "127.0.0.1".equals(ipAddr)) {
                return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
            }
            hosts.add(ipAddr);
            if (mIp.group(2) != null && !mIp.group(2).isEmpty()) {
                try {
                    port = Integer.parseInt(mIp.group(2));
                    if (!isValidVoicePort(port)) {
                        return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
                    }
                } catch (Throwable ex) {
                    return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
                }
            } else if (ctx != null) {
                port = loadSavedPortForSecret(ctx, secPart);
            }
            if (ctx != null) {
                hosts.addAll(loadSavedIpsForSecret(ctx, secPart));
                if (persistRouteMeta) {
                    saveRouteMetaForSecret(ctx, secPart, hosts, port);
                }
            }
            return new VoiceCodeConfig(
                    true,
                    encodedTok + "-" + secPart,
                    secPart,
                    port,
                    new ArrayList<>(hosts),
                    "bytedance",
                    "",
                    false);
        }

        return new VoiceCodeConfig(false, trimmed, "", DEFAULT_PORT, new ArrayList<String>(), "bytedance", "", false);
    }

    private static String joinValidHosts(Iterable<String> ips) {
        if (ips == null) return "";
        StringBuilder sb = new StringBuilder();
        int cnt = 0;
        Set<String> seen = new LinkedHashSet<>();
        for (String ip : ips) {
            if (ip == null) continue;
            String clean = ip.trim();
            if (clean.isEmpty() || "127.0.0.1".equals(clean) || encodeIpv4(clean) == null) continue;
            if (!seen.add(clean)) continue;
            if (cnt >= 6) break;
            if (cnt > 0) sb.append(',');
            sb.append(clean);
            cnt++;
        }
        return sb.toString();
    }

    public static void saveRouteMetaForSecret(Context ctx, String secret, Set<String> ips, int port) {
        if (ctx == null || secret == null || secret.isEmpty()) return;
        String sec = secret.trim().toUpperCase(Locale.US);
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        Set<String> merged = new LinkedHashSet<>();
        if (ips != null) {
            for (String ip : ips) {
                if (ip != null && !ip.trim().isEmpty() && !"127.0.0.1".equals(ip.trim()) && encodeIpv4(ip.trim()) != null) {
                    merged.add(ip.trim());
                }
            }
        }
        merged.addAll(loadSavedIpsForSecret(ctx, sec));
        SharedPreferences.Editor ed = sp.edit();
        ed.putString("saved_ips_" + sec, joinValidHosts(merged));
        if (isValidVoicePort(port)) {
            ed.putInt("saved_port_" + sec, port);
        }
        ed.apply();
    }

    public static List<String> loadSavedIpsForSecret(Context ctx, String secret) {
        List<String> out = new ArrayList<>();
        if (ctx == null || secret == null || secret.isEmpty()) return out;
        String raw = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString("saved_ips_" + secret.trim().toUpperCase(Locale.US), "");
        if (raw != null && !raw.isEmpty()) {
            for (String p : raw.split(",")) {
                String clean = p.trim();
                if (!clean.isEmpty() && !"127.0.0.1".equals(clean) && encodeIpv4(clean) != null && !out.contains(clean)) {
                    out.add(clean);
                }
            }
        }
        return out;
    }

    public static int loadSavedPortForSecret(Context ctx, String secret) {
        if (ctx == null || secret == null || secret.isEmpty()) return DEFAULT_PORT;
        int p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getInt("saved_port_" + secret.trim().toUpperCase(Locale.US), DEFAULT_PORT);
        return isValidVoicePort(p) ? p : DEFAULT_PORT;
    }

    private static SecretKey getOrCreateKeystoreSecretKey() throws Exception {
        KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);
        KeyStore.Entry existing = ks.getEntry(KEYSTORE_ALIAS, null);
        if (existing instanceof KeyStore.SecretKeyEntry) {
            return ((KeyStore.SecretKeyEntry) existing).getSecretKey();
        }
        KeyGenerator kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        KeyGenParameterSpec spec = new KeyGenParameterSpec.Builder(
                KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build();
        kg.init(spec);
        return kg.generateKey();
    }

    private static String encryptWithKeystore(String plaintext) {
        if (plaintext == null || plaintext.isEmpty()) return "";
        try {
            SecretKey key = getOrCreateKeystoreSecretKey();
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key);
            byte[] iv = cipher.getIV();
            byte[] ct = cipher.doFinal(plaintext.getBytes(StandardCharsets.UTF_8));
            return Base64.encodeToString(iv, Base64.NO_WRAP) + ":" + Base64.encodeToString(ct, Base64.NO_WRAP);
        } catch (Throwable t) {
            return "";
        }
    }

    private static String decryptWithKeystore(String blob) {
        if (blob == null || blob.isEmpty()) return "";
        int colon = blob.indexOf(':');
        if (colon <= 0) return "";
        try {
            KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
            ks.load(null);
            KeyStore.Entry entry = ks.getEntry(KEYSTORE_ALIAS, null);
            if (!(entry instanceof KeyStore.SecretKeyEntry)) return "";
            byte[] iv = Base64.decode(blob.substring(0, colon), Base64.NO_WRAP);
            byte[] ct = Base64.decode(blob.substring(colon + 1), Base64.NO_WRAP);
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, ((KeyStore.SecretKeyEntry) entry).getSecretKey(), new GCMParameterSpec(128, iv));
            byte[] pt = cipher.doFinal(ct);
            return new String(pt, StandardCharsets.UTF_8);
        } catch (Throwable t) {
            return "";
        }
    }

    public static void clearSavedPassword(Context ctx) {
        clearTransientSessionState();
        try {
            KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
            ks.load(null);
            if (ks.containsAlias(KEYSTORE_ALIAS)) {
                ks.deleteEntry(KEYSTORE_ALIAS);
            }
        } catch (Throwable ignored) {}
        if (ctx == null) return;
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        SharedPreferences.Editor ed = sp.edit();
        ed.remove(KEY_RAW_INPUT);
        ed.remove(KEY_TARGET_SPEC);
        ed.remove(KEY_MAC_USER);
        ed.remove(KEY_MAC_PASS_LEGACY);
        ed.remove(KEY_MAC_PASS_ENC);
        for (String k : sp.getAll().keySet()) {
            if (k.startsWith("saved_ips_") || k.startsWith("saved_port_")) {
                ed.remove(k);
            }
        }
        ed.putBoolean(KEY_REMEMBER_PASS, false);
        ed.apply();
    }

    public static VoiceCodeConfig load(Context ctx) {
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        // Purge any legacy plaintext password from SharedPreferences into Android Keystore immediately
        if (sp.contains(KEY_MAC_PASS_LEGACY)) {
            String legacyPass = sp.getString(KEY_MAC_PASS_LEGACY, "");
            SharedPreferences.Editor mig = sp.edit().remove(KEY_MAC_PASS_LEGACY);
            if (legacyPass != null && !legacyPass.isEmpty()) {
                String enc = encryptWithKeystore(legacyPass);
                if (!enc.isEmpty()) {
                    mig.putString(KEY_MAC_PASS_ENC, enc);
                    mig.putBoolean(KEY_REMEMBER_PASS, true);
                }
            }
            mig.apply();
        }
        boolean remember = sp.contains(KEY_REMEMBER_PASS) ? sp.getBoolean(KEY_REMEMBER_PASS, true) : true;
        String storedSpec = "";
        if (remember) {
            storedSpec = sp.getString(KEY_TARGET_SPEC, "");
            if (storedSpec == null || storedSpec.trim().isEmpty()) {
                storedSpec = sp.getString(KEY_RAW_INPUT, "");
            }
        } else {
            storedSpec = !transientTargetSpec.isEmpty() ? transientTargetSpec : transientSessionCode;
        }
        VoiceCodeConfig base = parseWithContext(ctx, storedSpec, false);
        if (!remember && base.valid && !transientCandidateHosts.isEmpty()) {
            Set<String> merged = new LinkedHashSet<>(base.candidateHosts);
            merged.addAll(transientCandidateHosts);
            int p = isValidVoicePort(transientSessionPort) ? transientSessionPort : base.port;
            base = new VoiceCodeConfig(
                    base.valid,
                    base.getDisplayShortCode(),
                    base.secret,
                    p,
                    new ArrayList<>(merged),
                    base.macUsername,
                    base.macPassword,
                    false);
        }
        String u = sp.getString(KEY_MAC_USER, "bytedance");
        String p = "";
        if (remember) {
            p = decryptWithKeystore(sp.getString(KEY_MAC_PASS_ENC, ""));
        }
        if (p.isEmpty() && !transientSessionPassword.isEmpty()) {
            p = transientSessionPassword;
        }
        return base.withMacCredentials(u, p, remember);
    }

    public static void save(Context ctx, String rawInput) {
        VoiceCodeConfig parsed = parseWithContext(ctx, rawInput, false);
        String disp = parsed.valid ? parsed.getDisplayShortCode() : formatCleanDisplayCodeWithoutPersist(rawInput);
        String spec = parsed.valid ? parsed.toCanonicalTargetSpec() : "";
        transientSessionCode = disp;
        transientTargetSpec = spec;
        transientCandidateHosts = parsed.valid ? parsed.candidateHosts : Collections.<String>emptyList();
        transientSessionPort = parsed.valid ? parsed.port : DEFAULT_PORT;

        if (ctx == null) return;
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        if (!sp.contains(KEY_REMEMBER_PASS) || sp.getBoolean(KEY_REMEMBER_PASS, true)) {
            SharedPreferences.Editor ed = sp.edit();
            ed.putString(KEY_RAW_INPUT, disp);
            if (parsed.valid) {
                ed.putString(KEY_TARGET_SPEC, spec);
                ed.putString("saved_ips_" + parsed.secret, joinValidHosts(parsed.candidateHosts));
                ed.putInt("saved_port_" + parsed.secret, parsed.port);
            } else {
                ed.remove(KEY_TARGET_SPEC);
            }
            ed.apply();
        }
    }

    public static void saveAll(Context ctx, String rawInput, String macUser, String macPass, boolean rememberPass) {
        String cleanUser = (macUser == null || macUser.trim().isEmpty()) ? "bytedance" : macUser.trim();
        VoiceCodeConfig parsed = parseWithContext(ctx, rawInput, false);
        String disp = parsed.valid ? parsed.getDisplayShortCode() : formatCleanDisplayCodeWithoutPersist(rawInput);
        String spec = parsed.valid ? parsed.toCanonicalTargetSpec() : "";
        transientSessionCode = disp;
        transientTargetSpec = spec;
        transientSessionPassword = (macPass == null) ? "" : macPass;
        transientCandidateHosts = parsed.valid ? parsed.candidateHosts : Collections.<String>emptyList();
        transientSessionPort = parsed.valid ? parsed.port : DEFAULT_PORT;

        if (ctx == null) return;
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        SharedPreferences.Editor ed = sp.edit();
        ed.remove(KEY_MAC_PASS_LEGACY);
        ed.putBoolean(KEY_REMEMBER_PASS, rememberPass);
        if (rememberPass) {
            ed.putString(KEY_RAW_INPUT, disp);
            if (parsed.valid) {
                ed.putString(KEY_TARGET_SPEC, spec);
                ed.putString("saved_ips_" + parsed.secret, joinValidHosts(parsed.candidateHosts));
                ed.putInt("saved_port_" + parsed.secret, parsed.port);
            } else {
                ed.remove(KEY_TARGET_SPEC);
            }
            ed.putString(KEY_MAC_USER, cleanUser);
            if (macPass != null && !macPass.isEmpty()) {
                String enc = encryptWithKeystore(macPass);
                if (!enc.isEmpty()) {
                    ed.putString(KEY_MAC_PASS_ENC, enc);
                } else {
                    ed.remove(KEY_MAC_PASS_ENC);
                }
            } else {
                ed.remove(KEY_MAC_PASS_ENC);
            }
            for (String k : sp.getAll().keySet()) {
                if ((k.startsWith("saved_ips_") || k.startsWith("saved_port_"))
                        && (!parsed.valid || !k.endsWith("_" + parsed.secret))) {
                    ed.remove(k);
                }
            }
        } else {
            ed.remove(KEY_RAW_INPUT);
            ed.remove(KEY_TARGET_SPEC);
            ed.remove(KEY_MAC_PASS_ENC);
            for (String k : sp.getAll().keySet()) {
                if (k.startsWith("saved_ips_") || k.startsWith("saved_port_")) {
                    ed.remove(k);
                }
            }
        }
        ed.apply();
    }

    public static void saveAll(Context ctx, String rawInput, String macUser, String macPass) {
        boolean remember = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getBoolean(KEY_REMEMBER_PASS, false);
        saveAll(ctx, rawInput, macUser, macPass, remember);
    }

    public String getAuthTokenHex() {
        if (secret == null || secret.isEmpty()) return "";
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] d = md.digest(("PHUD-VOICE-V1:" + secret.toUpperCase(Locale.US)).getBytes(StandardCharsets.UTF_8));
            return toHexLower(d);
        } catch (Throwable t) {
            return "";
        }
    }

    public String getDiscoveryTag() {
        String hex = getAuthTokenHex();
        return hex.length() >= 12 ? hex.substring(0, 12).toUpperCase(Locale.US) : "PHUD";
    }

    private static String toHexLower(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(String.format(Locale.US, "%02x", b & 0xFF));
        }
        return sb.toString();
    }

    private static byte[] deriveSessionKey(String authHex) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        return md.digest(("PHUD-UNLOCK-KEY-V1:" + authHex.toLowerCase(Locale.US)).getBytes(StandardCharsets.UTF_8));
    }

    private static byte[] hmacSha256(byte[] key, byte[] msg) throws Exception {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(key, "HmacSHA256"));
        return mac.doFinal(msg);
    }

    public static String computeAuth2HmacHex(String authHex, String srvNonceHex) {
        if (authHex == null || srvNonceHex == null) return "";
        try {
            byte[] key = deriveSessionKey(authHex);
            byte[] tag = hmacSha256(key, ("AUTH2|" + srvNonceHex.toLowerCase(Locale.US)).getBytes(StandardCharsets.UTF_8));
            return toHexLower(tag);
        } catch (Throwable t) {
            return "";
        }
    }

    public static boolean verifyServerPubMac(String authHex, String srvNonceHex, String srvEphPubHex, String srvMacHex) {
        if (authHex == null || srvNonceHex == null || srvEphPubHex == null || srvMacHex == null) return false;
        if (srvNonceHex.length() != 32 || srvEphPubHex.length() != 64 || srvMacHex.length() != 64) return false;
        try {
            byte[] key = deriveSessionKey(authHex);
            String msg = "SRVPUB|" + srvNonceHex.toLowerCase(Locale.US) + "|" + srvEphPubHex.toLowerCase(Locale.US);
            String expected = toHexLower(hmacSha256(key, msg.getBytes(StandardCharsets.UTF_8)));
            String got = srvMacHex.toLowerCase(Locale.US);
            int diff = 0;
            for (int i = 0; i < 64; i++) {
                diff |= (expected.charAt(i) ^ got.charAt(i));
            }
            return diff == 0;
        } catch (Throwable t) {
            return false;
        }
    }

    private static void gfCar(long[] o) {
        for (int i = 0; i < 16; i++) {
            o[i] += (1L << 16);
            long c = o[i] >> 16;
            o[(i + 1) * (i < 15 ? 1 : 0)] += c - 1 + 37L * (c - 1) * (i == 15 ? 1 : 0);
            o[i] -= c << 16;
        }
    }

    private static void gfSel(long[] p, long[] q, int b) {
        long c = ~(long) (b - 1);
        for (int i = 0; i < 16; i++) {
            long t = c & (p[i] ^ q[i]);
            p[i] ^= t;
            q[i] ^= t;
        }
    }

    private static void gfAdd(long[] o, long[] a, long[] b) {
        for (int i = 0; i < 16; i++) o[i] = a[i] + b[i];
    }

    private static void gfSub(long[] o, long[] a, long[] b) {
        for (int i = 0; i < 16; i++) o[i] = a[i] - b[i];
    }

    private static void gfMul(long[] o, long[] a, long[] b) {
        long[] t = new long[31];
        for (int i = 0; i < 16; i++) {
            for (int j = 0; j < 16; j++) {
                t[i + j] += a[i] * b[j];
            }
        }
        for (int i = 0; i < 15; i++) t[i] += 38L * t[i + 16];
        System.arraycopy(t, 0, o, 0, 16);
        gfCar(o);
        gfCar(o);
    }

    private static void gfInv(long[] o, long[] inp) {
        long[] c = new long[16];
        System.arraycopy(inp, 0, c, 0, 16);
        for (int a = 253; a >= 0; a--) {
            gfMul(c, c, c);
            if (a != 2 && a != 4) gfMul(c, c, inp);
        }
        System.arraycopy(c, 0, o, 0, 16);
    }

    public static byte[] x25519ScalarMult(byte[] scalar, byte[] point) {
        byte[] z = new byte[32];
        System.arraycopy(scalar, 0, z, 0, 32);
        z[0] &= (byte) 248;
        z[31] = (byte) ((z[31] & 127) | 64);

        long[] x = new long[16], a = new long[16], b = new long[16], c = new long[16];
        long[] d = new long[16], e = new long[16], f = new long[16], k121665 = new long[16];
        k121665[0] = 0xDB41L;
        k121665[1] = 1L;

        for (int i = 0; i < 16; i++) {
            x[i] = (point[2 * i] & 0xFFL) + ((point[2 * i + 1] & 0xFFL) << 8);
        }
        x[15] &= 0x7FFFL;
        System.arraycopy(x, 0, b, 0, 16);
        a[0] = 1L;
        d[0] = 1L;

        for (int i = 254; i >= 0; --i) {
            int r = ((z[i >> 3] & 0xFF) >> (i & 7)) & 1;
            gfSel(a, b, r);
            gfSel(c, d, r);
            gfAdd(e, a, c);
            gfSub(a, a, c);
            gfAdd(c, b, d);
            gfSub(b, b, d);
            gfMul(d, e, e);
            gfMul(f, a, a);
            gfMul(a, c, a);
            gfMul(c, b, e);
            gfAdd(e, a, c);
            gfSub(a, a, c);
            gfMul(b, a, a);
            gfSub(c, d, f);
            gfMul(a, c, k121665);
            gfAdd(a, a, d);
            gfMul(c, c, a);
            gfMul(a, d, f);
            gfMul(d, b, x);
            gfMul(b, e, e);
            gfSel(a, b, r);
            gfSel(c, d, r);
        }

        gfInv(c, c);
        gfMul(a, a, c);
        gfCar(a);
        gfCar(a);
        gfCar(a);

        long[] m = new long[16];
        for (int j = 0; j < 2; j++) {
            m[0] = a[0] - 0xFFEDL;
            for (int i = 1; i < 15; i++) {
                m[i] = a[i] - 0xFFFFL - ((m[i - 1] >> 16) & 1L);
                m[i - 1] &= 0xFFFFL;
            }
            m[15] = a[15] - 0x7FFFL - ((m[14] >> 16) & 1L);
            int bflag = (int) ((m[15] >> 16) & 1L);
            m[14] &= 0xFFFFL;
            gfSel(a, m, 1 - bflag);
        }
        byte[] out = new byte[32];
        for (int i = 0; i < 16; i++) {
            out[2 * i] = (byte) (a[i] & 0xFFL);
            out[2 * i + 1] = (byte) ((a[i] >> 8) & 0xFFL);
        }
        return out;
    }

    private static byte[] decodeHex(String hex) {
        if (hex == null || (hex.length() & 1) != 0) return null;
        int n = hex.length() / 2;
        byte[] out = new byte[n];
        for (int i = 0; i < n; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    public static String sealUnlockEnvelope(String authHex, String srvNonceHex, String srvEphPubHex, String macUser, String macPass) {
        if (authHex == null || srvNonceHex == null || srvNonceHex.length() != 32
                || srvEphPubHex == null || srvEphPubHex.length() != 64
                || macPass == null || macPass.isEmpty()) {
            return "";
        }
        try {
            byte[] srvPub = decodeHex(srvEphPubHex);
            if (srvPub == null || srvPub.length != 32) return "";
            String u = (macUser == null || macUser.trim().isEmpty()) ? "bytedance" : macUser.trim();
            byte[] pt = (u + "\t" + macPass).getBytes(StandardCharsets.UTF_8);
            if (pt.length == 0 || pt.length > 224) return "";

            byte[] cliPriv = new byte[32];
            new SecureRandom().nextBytes(cliPriv);
            byte[] base9 = new byte[32];
            base9[0] = 9;
            byte[] cliPub = x25519ScalarMult(cliPriv, base9);
            byte[] shared = x25519ScalarMult(cliPriv, srvPub);
            int nz = 0;
            for (byte b : shared) nz |= (b & 0xFF);
            if (nz == 0) return "";

            String sn = srvNonceHex.toLowerCase(Locale.US);
            String cpubHex = toHexLower(cliPub);
            byte[] psk = deriveSessionKey(authHex);
            byte[] tail = ("|" + sn + "|" + cpubHex).getBytes(StandardCharsets.UTF_8);
            byte[] kdfMsg = new byte[32 + tail.length];
            System.arraycopy(shared, 0, kdfMsg, 0, 32);
            System.arraycopy(tail, 0, kdfMsg, 32, tail.length);
            byte[] fsKey = hmacSha256(psk, kdfMsg);

            byte[] ct = new byte[pt.length];
            byte[] ks = null;
            for (int i = 0; i < pt.length; i++) {
                if ((i % 32) == 0) {
                    int blk = i / 32;
                    ks = hmacSha256(fsKey, ("ENC|" + sn + "|" + cpubHex + "|" + blk).getBytes(StandardCharsets.UTF_8));
                }
                ct[i] = (byte) (pt[i] ^ ks[i % 32]);
            }
            String cipherHex = toHexLower(ct);
            byte[] tag = hmacSha256(fsKey, ("TAG|" + sn + "|" + cpubHex + "|" + cipherHex).getBytes(StandardCharsets.UTF_8));
            return "UNLOCK_MAC_ENC:" + cpubHex + ":" + cipherHex + ":" + toHexLower(tag);
        } catch (Throwable t) {
            return "";
        }
    }
}
