package com.pockethud.voice;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Strict SHA-256 fail-closed OTA version checker & bounded speed-probed APK updater for ARMux:
 * - Official GitHub Releases API (`api.github.com`) + jsDelivr tag index fallback (`data.jsdelivr.com/v1/package/gh/xinna2001/armux`)
 * - Bounded real GET/Range throughput probe between Official GitHub Release URL and optional configured verified HTTPS domestic mirror
 * - Strictly fail-closed SHA-256 verification before launching Android PackageInstaller (never accepts empty or mismatched digests)
 */
public final class AppUpdateManager {
    public static final String CURRENT_VERSION = "1.8.0";
    public static final String DEFAULT_DOMESTIC_MIRROR_BASE = "https://cnb.cool/xinna2001/armux/-";

    private static final String UPDATER_PREFS = "PocketHudUpdaterPrefs";
    private static final String KEY_DOMESTIC_MIRROR_BASE = "verified_domestic_mirror_base_v1";

    private static final String RELEASES_API = "https://api.github.com/repos/xinna2001/armux/releases?per_page=30";
    private static final String JSDELIVR_API = "https://data.jsdelivr.com/v1/package/gh/xinna2001/armux";
    private static final String RELEASES_WEB = "https://github.com/xinna2001/armux/releases";

    private static final int PROBE_MAX_BYTES = 65536;
    private static final int PROBE_CONNECT_TIMEOUT_MS = 2500;
    private static final int PROBE_READ_TIMEOUT_MS = 3000;
    private static final long ROUTE_CACHE_TTL_MS = 90000L;

    private static final AtomicBoolean DOWNLOAD_IN_FLIGHT = new AtomicBoolean(false);
    private static final AtomicLong CHECK_EPOCH = new AtomicLong(1L);
    private static final Object ROUTE_CACHE_LOCK = new Object();

    private static volatile String cachedChosenSourceUrl = "";
    private static volatile String cachedChosenVersion = "";
    private static volatile long cachedRouteAtMs = 0L;

    private static final Pattern BODY_ANDROID_SHA256_PATTERN =
            Pattern.compile("(?i)\\b([0-9a-f]{64})\\s+([^\\r\\n]*?-android-arm64\\.apk)\\b");

    private static final Pattern PRERELEASE_STAGE_PATTERN =
            Pattern.compile("^(rc|beta|alpha)[._-]?(\\d*)$");

    public static final class ReleaseInfo {
        public final boolean hasUpdate;
        public final String latestVersion;
        public final String apkDownloadUrl;
        public final String htmlReleaseUrl;
        public final String expectedSha256;
        public final List<String> fallbackApkUrls;
        public final String routeSummary;

        public ReleaseInfo(boolean hasUpdate, String latestVersion, String apkDownloadUrl, String htmlReleaseUrl) {
            this(hasUpdate, latestVersion, apkDownloadUrl, htmlReleaseUrl, "", Collections.<String>emptyList(), "优先 GitHub 官方源（不通或过慢自动切 CNB 国内镜像）");
        }

        public ReleaseInfo(
                boolean hasUpdate,
                String latestVersion,
                String apkDownloadUrl,
                String htmlReleaseUrl,
                String expectedSha256,
                List<String> fallbackApkUrls
        ) {
            this(hasUpdate, latestVersion, apkDownloadUrl, htmlReleaseUrl, expectedSha256, fallbackApkUrls, "优先 GitHub 官方源（不通或过慢自动切 CNB 国内镜像）");
        }

        public ReleaseInfo(
                boolean hasUpdate,
                String latestVersion,
                String apkDownloadUrl,
                String htmlReleaseUrl,
                String expectedSha256,
                List<String> fallbackApkUrls,
                String routeSummary
        ) {
            this.hasUpdate = hasUpdate;
            this.latestVersion = latestVersion != null ? latestVersion : "";
            this.apkDownloadUrl = apkDownloadUrl != null ? apkDownloadUrl : "";
            this.htmlReleaseUrl = (htmlReleaseUrl != null && !htmlReleaseUrl.isEmpty()) ? htmlReleaseUrl : RELEASES_WEB;
            this.expectedSha256 = normalizeSha256(expectedSha256);
            this.fallbackApkUrls = fallbackApkUrls != null
                    ? Collections.unmodifiableList(new ArrayList<>(fallbackApkUrls))
                    : Collections.<String>emptyList();
            this.routeSummary = (routeSummary != null && !routeSummary.isEmpty())
                    ? routeSummary
                    : "优先 GitHub 官方源（不通或过慢自动切 CNB 国内镜像）";
        }
    }

    private static final class ProbeMetrics {
        final boolean ok;
        final long ttfbMs;
        final double bytesPerSec;

        ProbeMetrics(boolean ok, long ttfbMs, double bytesPerSec) {
            this.ok = ok;
            this.ttfbMs = ttfbMs;
            this.bytesPerSec = bytesPerSec;
        }
    }

    public interface CheckCallback {
        void onResult(ReleaseInfo info, String error);
    }

    public interface DownloadCallback {
        void onProgress(int percent);
        void onFinished(boolean launchedInstaller, String message);
    }

    private AppUpdateManager() {}

    public static void invalidatePendingState() {
        synchronized (ROUTE_CACHE_LOCK) {
            CHECK_EPOCH.incrementAndGet();
            cachedChosenSourceUrl = "";
            cachedChosenVersion = "";
            cachedRouteAtMs = 0L;
        }
    }

    public static boolean isDownloadInFlight() {
        return DOWNLOAD_IN_FLIGHT.get();
    }

    public static String getConfiguredDomesticMirrorBaseUrl(Context ctx) {
        if (ctx == null) return DEFAULT_DOMESTIC_MIRROR_BASE;
        try {
            SharedPreferences sp = ctx.getSharedPreferences(UPDATER_PREFS, Context.MODE_PRIVATE);
            if (!sp.contains(KEY_DOMESTIC_MIRROR_BASE)) {
                return DEFAULT_DOMESTIC_MIRROR_BASE;
            }
            String raw = sp.getString(KEY_DOMESTIC_MIRROR_BASE, "");
            if (raw == null) return DEFAULT_DOMESTIC_MIRROR_BASE;
            return sanitizeHttpsMirrorBaseUrl(raw);
        } catch (Throwable ignored) {
            return DEFAULT_DOMESTIC_MIRROR_BASE;
        }
    }

    public static boolean setConfiguredDomesticMirrorBaseUrl(Context ctx, String baseUrl) {
        if (ctx == null) return false;
        String clean = sanitizeHttpsMirrorBaseUrl(baseUrl);
        if (baseUrl != null && !baseUrl.trim().isEmpty() && clean.isEmpty()) {
            return false;
        }
        ctx.getSharedPreferences(UPDATER_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_DOMESTIC_MIRROR_BASE, clean)
                .apply();
        invalidatePendingState();
        return true;
    }

    private static String sanitizeHttpsMirrorBaseUrl(String raw) {
        if (raw == null) return "";
        String t = raw.trim();
        while (t.endsWith("/")) {
            t = t.substring(0, t.length() - 1);
        }
        if (t.isEmpty()) return "";
        if (!t.toLowerCase(Locale.US).startsWith("https://")) return "";
        try {
            URL u = new URL(t);
            String host = u.getHost();
            if (host == null || host.isEmpty() || host.contains(" ")) return "";
            return t;
        } catch (Throwable ignored) {
            return "";
        }
    }

    public static String getUpdateSourceSummary(Context ctx) {
        String mirror = getConfiguredDomesticMirrorBaseUrl(ctx);
        if (mirror.isEmpty()) {
            return "GitHub 官方源（国内镜像未配置）";
        }
        return "优先 GitHub 官方源（不通或过慢自动切 CNB 国内镜像）";
    }

    private static String normalizeMirrorRootPrefix(String mirrorBase) {
        String cleanBase = sanitizeHttpsMirrorBaseUrl(mirrorBase);
        if (cleanBase.isEmpty()) return "";
        String lower = cleanBase.toLowerCase(Locale.US);
        if (lower.endsWith("/releases/download")) {
            return cleanBase.substring(0, cleanBase.length() - "/releases/download".length());
        }
        return cleanBase;
    }

    public static String buildMirrorApkUrl(String mirrorBase, boolean safeEdition, String ver) {
        String root = normalizeMirrorRootPrefix(mirrorBase);
        if (root.isEmpty() || ver == null || ver.isEmpty()) return "";
        String tag = safeEdition ? ("voice-v" + ver) : ("v" + ver);
        String asset = safeEdition
                ? ("ARMux-Safe-" + ver + "-android-arm64.apk")
                : ("ARMux-" + ver + "-android-arm64.apk");
        return root + "/releases/download/" + tag + "/" + asset;
    }

    private static String buildMirrorSumsUrl(String mirrorBase, boolean safeEdition, String ver) {
        String root = normalizeMirrorRootPrefix(mirrorBase);
        if (root.isEmpty() || ver == null || ver.isEmpty()) return "";
        String tag = safeEdition ? ("voice-v" + ver) : ("v" + ver);
        return root + "/releases/download/" + tag + "/SHA256SUMS.txt";
    }

    private static String buildMirrorTagPageUrl(String mirrorBase, boolean safeEdition, String ver) {
        String root = normalizeMirrorRootPrefix(mirrorBase);
        if (root.isEmpty() || ver == null || ver.isEmpty()) return "";
        String tag = safeEdition ? ("voice-v" + ver) : ("v" + ver);
        return root + "/releases/tag/" + tag;
    }

    private static String buildMirrorReleasesWebUrl(String mirrorBase) {
        String root = normalizeMirrorRootPrefix(mirrorBase);
        if (root.isEmpty()) return "";
        return root + "/releases";
    }

    public static boolean shouldPreferMirrorOverOfficial(
            boolean ghOk,
            long ghTtfbMs,
            double ghBytesPerSec,
            boolean mirrorOk,
            double mirrorBytesPerSec
    ) {
        boolean ghHealthy = ghOk && ghBytesPerSec >= (100.0 * 1024.0) && ghTtfbMs <= 2800L;
        if (ghHealthy) {
            return false;
        }
        if (!ghOk && mirrorOk) {
            return true;
        }
        return !ghHealthy && mirrorOk && mirrorBytesPerSec > Math.max(ghBytesPerSec * 1.25, 100.0 * 1024.0);
    }

    public static String normalizeSha256(String raw) {
        if (raw == null) return "";
        String clean = raw.trim().toLowerCase(Locale.US);
        if (clean.startsWith("sha256:")) {
            clean = clean.substring("sha256:".length()).trim();
        }
        if (clean.length() != 64) return "";
        for (int i = 0; i < 64; i++) {
            char c = clean.charAt(i);
            boolean hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            if (!hex) return "";
        }
        return clean;
    }

    public static String extractAndroidSha256FromBody(String body, String version) {
        if (body == null || body.isEmpty()) return "";
        Matcher m = BODY_ANDROID_SHA256_PATTERN.matcher(body);
        String cleanVer = version != null ? version.trim().replaceFirst("^(?:voice-)?v", "") : "";
        String exactSafeName = !cleanVer.isEmpty() ? ("ARMux-Safe-" + cleanVer + "-android-arm64.apk") : "";
        String exactStdName = !cleanVer.isEmpty() ? ("ARMux-" + cleanVer + "-android-arm64.apk") : "";
        String fallbackUnversionedMatch = "";

        while (m.find()) {
            String hash = normalizeSha256(m.group(1));
            String fileName = m.group(2) != null ? m.group(2).trim() : "";
            int slash = Math.max(fileName.lastIndexOf('/'), fileName.lastIndexOf('\\'));
            if (slash >= 0) {
                fileName = fileName.substring(slash + 1);
            }
            if (hash.isEmpty()) continue;
            if (!cleanVer.isEmpty()) {
                if (fileName.equalsIgnoreCase(exactSafeName) || fileName.equalsIgnoreCase(exactStdName)) {
                    return hash;
                }
            } else if (fallbackUnversionedMatch.isEmpty()) {
                fallbackUnversionedMatch = hash;
            }
        }
        return cleanVer.isEmpty() ? fallbackUnversionedMatch : "";
    }

    public static String sha256HexOfFile(File file) {
        if (file == null || !file.isFile()) return "";
        FileInputStream fis = null;
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            fis = new FileInputStream(file);
            byte[] buf = new byte[16384];
            int n;
            while ((n = fis.read(buf)) > 0) {
                md.update(buf, 0, n);
            }
            return toHexLower(md.digest());
        } catch (Throwable t) {
            return "";
        } finally {
            if (fis != null) {
                try { fis.close(); } catch (Throwable ignored) {}
            }
        }
    }

    /**
     * Strictly fail-closed SHA-256 verifier: empty, malformed, or mismatched expectedSha256 ALWAYS returns false.
     */
    public static boolean verifyFileSha256(File file, String expectedSha256) {
        String normExpected = normalizeSha256(expectedSha256);
        if (normExpected.isEmpty()) return false;
        String actual = sha256HexOfFile(file);
        return !actual.isEmpty() && actual.equalsIgnoreCase(normExpected);
    }

    private static String toHexLower(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(String.format(Locale.US, "%02x", b & 0xFF));
        }
        return sb.toString();
    }

    private static String stripVersionPrefixAndBuildMeta(String raw) {
        if (raw == null) return "";
        String s = raw.trim().replaceFirst("(?i)^(?:voice-)?v", "");
        int plus = s.indexOf('+');
        if (plus >= 0) {
            s = s.substring(0, plus);
        }
        return s.trim();
    }

    public static boolean isPrereleaseVersion(String raw) {
        String s = stripVersionPrefixAndBuildMeta(raw);
        int dash = s.indexOf('-');
        return dash >= 0 && dash + 1 < s.length();
    }

    private static int comparePrereleaseTag(String preA, String preB) {
        boolean emptyA = preA == null || preA.isEmpty();
        boolean emptyB = preB == null || preB.isEmpty();
        if (emptyA && emptyB) return 0;
        // Stable final release ranks strictly higher than any prerelease of the same X.Y.Z!
        if (emptyA) return 1;
        if (emptyB) return -1;

        String a = preA.trim().toLowerCase(Locale.US);
        String b = preB.trim().toLowerCase(Locale.US);
        if (a.equals(b)) return 0;

        Matcher ma = PRERELEASE_STAGE_PATTERN.matcher(a);
        Matcher mb = PRERELEASE_STAGE_PATTERN.matcher(b);
        int rankA = stageRank(ma.matches() ? ma.group(1) : "");
        int rankB = stageRank(mb.matches() ? mb.group(1) : "");
        if (rankA != rankB) {
            return rankA > rankB ? 1 : -1;
        }
        if (rankA > 0 && ma.matches() && mb.matches()) {
            int numA = parsePositiveOrDefault(ma.group(2), 0);
            int numB = parsePositiveOrDefault(mb.group(2), 0);
            if (numA != numB) {
                return numA > numB ? 1 : -1;
            }
            return 0;
        }
        int cmp = a.compareTo(b);
        return cmp == 0 ? 0 : (cmp > 0 ? 1 : -1);
    }

    private static int stageRank(String stage) {
        if ("rc".equals(stage)) return 3;
        if ("beta".equals(stage)) return 2;
        if ("alpha".equals(stage)) return 1;
        return 0;
    }

    private static int parsePositiveOrDefault(String s, int defVal) {
        if (s == null || s.isEmpty()) return defVal;
        try {
            return Integer.parseInt(s);
        } catch (Throwable ignored) {
            return defVal;
        }
    }

    public static int compareSemver(String a, String b) {
        if (a == null || b == null) return 0;
        String cleanA = stripVersionPrefixAndBuildMeta(a);
        String cleanB = stripVersionPrefixAndBuildMeta(b);
        int dashA = cleanA.indexOf('-');
        int dashB = cleanB.indexOf('-');
        String coreA = dashA >= 0 ? cleanA.substring(0, dashA) : cleanA;
        String coreB = dashB >= 0 ? cleanB.substring(0, dashB) : cleanB;
        String preA = dashA >= 0 ? cleanA.substring(dashA + 1) : "";
        String preB = dashB >= 0 ? cleanB.substring(dashB + 1) : "";

        String[] pa = coreA.split("\\.");
        String[] pb = coreB.split("\\.");
        int len = Math.max(pa.length, pb.length);
        for (int i = 0; i < len; i++) {
            int va = 0;
            int vb = 0;
            try { if (i < pa.length && !pa[i].isEmpty()) va = Integer.parseInt(pa[i].replaceAll("[^0-9]", "")); } catch (Throwable ignored) {}
            try { if (i < pb.length && !pb[i].isEmpty()) vb = Integer.parseInt(pb[i].replaceAll("[^0-9]", "")); } catch (Throwable ignored) {}
            if (va != vb) return va > vb ? 1 : -1;
        }
        return comparePrereleaseTag(preA, preB);
    }

    private static String httpGetUtf8(String urlStr, int connectTimeoutMs, int readTimeoutMs, String acceptHeader) throws Exception {
        HttpURLConnection conn = null;
        InputStream is = null;
        try {
            conn = (HttpURLConnection) new URL(urlStr).openConnection();
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(connectTimeoutMs);
            conn.setReadTimeout(readTimeoutMs);
            if (acceptHeader != null && !acceptHeader.isEmpty()) {
                conn.setRequestProperty("Accept", acceptHeader);
            }
            conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);
            int code = conn.getResponseCode();
            if (code != 200) {
                throw new RuntimeException("HTTP " + code);
            }
            is = conn.getInputStream();
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            int total = 0;
            int n;
            while ((n = is.read(buf)) > 0) {
                total += n;
                if (total > 2 * 1024 * 1024) {
                    throw new RuntimeException("Metadata response exceeded 2 MiB limit");
                }
                bos.write(buf, 0, n);
            }
            return new String(bos.toByteArray(), "UTF-8");
        } finally {
            if (is != null) {
                try { is.close(); } catch (Throwable ignored) {}
            }
            if (conn != null) {
                conn.disconnect();
            }
        }
    }

    private static ProbeMetrics probeBinarySource(String urlStr) {
        if (urlStr == null || !urlStr.toLowerCase(Locale.US).startsWith("https://")) {
            return new ProbeMetrics(false, Long.MAX_VALUE, 0.0);
        }
        HttpURLConnection conn = null;
        InputStream is = null;
        long startNs = System.nanoTime();
        try {
            conn = (HttpURLConnection) new URL(urlStr).openConnection();
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(PROBE_CONNECT_TIMEOUT_MS);
            conn.setReadTimeout(PROBE_READ_TIMEOUT_MS);
            conn.setRequestProperty("Range", "bytes=0-" + (PROBE_MAX_BYTES - 1));
            conn.setRequestProperty("Accept", "application/octet-stream");
            conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);

            int code = conn.getResponseCode();
            if (code != 200 && code != 206) {
                return new ProbeMetrics(false, Long.MAX_VALUE, 0.0);
            }
            String ctype = conn.getContentType();
            if (ctype != null && ctype.toLowerCase(Locale.US).contains("text/html")) {
                return new ProbeMetrics(false, Long.MAX_VALUE, 0.0);
            }

            is = conn.getInputStream();
            byte[] buf = new byte[8192];
            int totalRead = 0;
            long ttfbMs = -1L;
            long deadlineNs = startNs + 3500_000_000L;
            while (totalRead < PROBE_MAX_BYTES && System.nanoTime() < deadlineNs) {
                int want = Math.min(buf.length, PROBE_MAX_BYTES - totalRead);
                int n = is.read(buf, 0, want);
                if (n < 0) break;
                if (n > 0 && ttfbMs < 0L) {
                    ttfbMs = Math.max(1L, (System.nanoTime() - startNs) / 1_000_000L);
                }
                totalRead += n;
            }
            if (totalRead < 1024) {
                return new ProbeMetrics(false, Long.MAX_VALUE, 0.0);
            }
            long elapsedMs = Math.max(1L, (System.nanoTime() - startNs) / 1_000_000L);
            double bps = (totalRead * 1000.0) / elapsedMs;
            return new ProbeMetrics(true, ttfbMs > 0 ? ttfbMs : elapsedMs, bps);
        } catch (Throwable ignored) {
            return new ProbeMetrics(false, Long.MAX_VALUE, 0.0);
        } finally {
            if (is != null) {
                try { is.close(); } catch (Throwable ignored) {}
            }
            if (conn != null) {
                conn.disconnect();
            }
        }
    }

    private static ReleaseInfo selectDownloadRoute(Context appCtx, ReleaseInfo base, boolean safeEdition, long expectedEpoch) {
        if (base == null || !base.hasUpdate || base.apkDownloadUrl.isEmpty()) {
            return base;
        }
        if (CHECK_EPOCH.get() != expectedEpoch) {
            return null;
        }
        String mirrorBase = getConfiguredDomesticMirrorBaseUrl(appCtx);
        if (mirrorBase.isEmpty()) {
            return new ReleaseInfo(
                    base.hasUpdate,
                    base.latestVersion,
                    base.apkDownloadUrl,
                    base.htmlReleaseUrl,
                    base.expectedSha256,
                    Collections.<String>emptyList(),
                    "GitHub 官方源（国内镜像未配置）");
        }

        String mirrorApkUrl = buildMirrorApkUrl(mirrorBase, safeEdition, base.latestVersion);
        if (mirrorApkUrl.isEmpty() || mirrorApkUrl.equals(base.apkDownloadUrl)) {
            return base;
        }

        long now = System.currentTimeMillis();
        synchronized (ROUTE_CACHE_LOCK) {
            if (CHECK_EPOCH.get() != expectedEpoch) {
                return null;
            }
            if (base.latestVersion.equals(cachedChosenVersion)
                    && (now - cachedRouteAtMs) < ROUTE_CACHE_TTL_MS
                    && !cachedChosenSourceUrl.isEmpty()) {
                boolean mirrorCached = mirrorApkUrl.equals(cachedChosenSourceUrl);
                List<String> fb = Collections.singletonList(mirrorCached ? base.apkDownloadUrl : mirrorApkUrl);
                return new ReleaseInfo(
                        base.hasUpdate,
                        base.latestVersion,
                        cachedChosenSourceUrl,
                        base.htmlReleaseUrl,
                        base.expectedSha256,
                        fb,
                        mirrorCached ? "已选国内镜像源（自动回退官方源）" : "已选 GitHub 官方源（自动回退国内镜像）");
            }
        }

        ProbeMetrics ghProbe = probeBinarySource(base.apkDownloadUrl);
        ProbeMetrics mirrorProbe = probeBinarySource(mirrorApkUrl);

        boolean chooseMirror = shouldPreferMirrorOverOfficial(
                ghProbe.ok,
                ghProbe.ttfbMs,
                ghProbe.bytesPerSec,
                mirrorProbe.ok,
                mirrorProbe.bytesPerSec
        );

        String primary = chooseMirror ? mirrorApkUrl : base.apkDownloadUrl;
        String secondary = chooseMirror ? base.apkDownloadUrl : mirrorApkUrl;
        synchronized (ROUTE_CACHE_LOCK) {
            if (CHECK_EPOCH.get() != expectedEpoch) {
                return null;
            }
            cachedChosenVersion = base.latestVersion;
            cachedChosenSourceUrl = primary;
            cachedRouteAtMs = System.currentTimeMillis();
        }

        String summary = chooseMirror
                ? "GitHub 受限，已自动切 CNB 国内镜像（官方源保底）"
                : "优先使用 GitHub 官方源（CNB 国内镜像保底）";
        return new ReleaseInfo(
                base.hasUpdate,
                base.latestVersion,
                primary,
                base.htmlReleaseUrl,
                base.expectedSha256,
                Collections.singletonList(secondary),
                summary);
    }

    private static String defaultGithubApkUrl(boolean safeEdition, String ver) {
        if (ver == null || ver.isEmpty()) return "";
        if (safeEdition) {
            return "https://github.com/xinna2001/armux/releases/download/voice-v" + ver + "/ARMux-Safe-" + ver + "-android-arm64.apk";
        }
        return "https://github.com/xinna2001/armux/releases/download/v" + ver + "/ARMux-" + ver + "-android-arm64.apk";
    }

    private static String defaultGithubReleasePage(boolean safeEdition, String ver) {
        if (ver == null || ver.isEmpty()) return RELEASES_WEB;
        return "https://github.com/xinna2001/armux/releases/tag/" + (safeEdition ? ("voice-v" + ver) : ("v" + ver));
    }

    private static ReleaseInfo tryCheckGithubReleasesApi(boolean safeEdition) throws Exception {
        String raw = httpGetUtf8(RELEASES_API, 5000, 6500, "application/vnd.github+json");
        JSONArray arr = new JSONArray(raw);
        for (int i = 0; i < arr.length(); i++) {
            JSONObject rel = arr.getJSONObject(i);
            if (rel.optBoolean("draft", false) || rel.optBoolean("prerelease", false)) continue;
            String tag = rel.optString("tag_name", "").trim();
            String ver = null;
            if (safeEdition && tag.startsWith("voice-v")) {
                ver = tag.substring("voice-v".length()).trim();
            } else if (!safeEdition && tag.startsWith("v") && tag.length() > 1 && Character.isDigit(tag.charAt(1))) {
                ver = tag.substring(1).trim();
            }
            if (ver == null || ver.isEmpty() || isPrereleaseVersion(ver)) continue;

            String htmlUrl = rel.optString("html_url", defaultGithubReleasePage(safeEdition, ver));
            String expectedAssetName = safeEdition
                    ? ("ARMux-Safe-" + ver + "-android-arm64.apk")
                    : ("ARMux-" + ver + "-android-arm64.apk");
            String apkUrl = "";
            String assetDigestSha = "";
            JSONArray assets = rel.optJSONArray("assets");
            if (assets != null) {
                for (int j = 0; j < assets.length(); j++) {
                    JSONObject a = assets.getJSONObject(j);
                    String aname = a.optString("name", "");
                    if (aname.equalsIgnoreCase(expectedAssetName)) {
                        apkUrl = a.optString("browser_download_url", "");
                        assetDigestSha = normalizeSha256(a.optString("digest", ""));
                        break;
                    }
                }
            }
            if (apkUrl.isEmpty()) {
                apkUrl = defaultGithubApkUrl(safeEdition, ver);
            }
            String bodySha = extractAndroidSha256FromBody(rel.optString("body", ""), ver);
            String sha;
            if (!assetDigestSha.isEmpty() && !bodySha.isEmpty() && !assetDigestSha.equalsIgnoreCase(bodySha)) {
                // Conflicting hashes -> fail closed!
                sha = "";
            } else {
                sha = !assetDigestSha.isEmpty() ? assetDigestSha : bodySha;
            }
            boolean newer = compareSemver(ver, CURRENT_VERSION) > 0;
            return new ReleaseInfo(newer, ver, apkUrl, htmlUrl, sha, Collections.<String>emptyList());
        }
        return new ReleaseInfo(false, CURRENT_VERSION, "", RELEASES_WEB);
    }

    private static ReleaseInfo tryCheckJsDelivrMirror(boolean safeEdition, String mirrorBase) throws Exception {
        String raw = httpGetUtf8(JSDELIVR_API, 5000, 6500, "application/json");
        JSONObject pkg = new JSONObject(raw);
        List<String> candidates = new ArrayList<>();
        JSONArray versions = pkg.optJSONArray("versions");
        if (versions != null) {
            for (int i = 0; i < versions.length(); i++) {
                String v = versions.optString(i, "").trim();
                if (!v.isEmpty()) candidates.add(v);
            }
        }
        JSONObject tags = pkg.optJSONObject("tags");
        if (tags != null) {
            JSONArray names = tags.names();
            if (names != null) {
                for (int i = 0; i < names.length(); i++) {
                    String val = tags.optString(names.optString(i, ""), "").trim();
                    if (!val.isEmpty()) candidates.add(val);
                }
            }
        }

        String bestVer = "";
        for (String item : candidates) {
            String ver = null;
            if (safeEdition && item.startsWith("voice-v")) {
                ver = item.substring("voice-v".length()).trim();
            } else if (!safeEdition && !item.startsWith("voice-v")) {
                String stripped = item.startsWith("v") ? item.substring(1) : item;
                if (!stripped.isEmpty() && Character.isDigit(stripped.charAt(0))) {
                    ver = stripped;
                }
            }
            if (ver != null && !ver.isEmpty() && !isPrereleaseVersion(ver)) {
                if (bestVer.isEmpty() || compareSemver(ver, bestVer) > 0) {
                    bestVer = ver;
                }
            }
        }

        if (bestVer.isEmpty()) {
            return new ReleaseInfo(false, CURRENT_VERSION, "", RELEASES_WEB);
        }

        String apkUrl = defaultGithubApkUrl(safeEdition, bestVer);
        String htmlUrl = defaultGithubReleasePage(safeEdition, bestVer);
        String sha = fetchAndroidSha256WithMirrorFallback(bestVer, safeEdition, htmlUrl, mirrorBase);

        boolean newer = compareSemver(bestVer, CURRENT_VERSION) > 0;
        return new ReleaseInfo(newer, bestVer, apkUrl, htmlUrl, sha, Collections.<String>emptyList());
    }

    private static String fetchAndroidSha256WithMirrorFallback(
            String ver,
            boolean safeEdition,
            String ghTagPageUrl,
            String mirrorBase
    ) {
        if (ver == null || ver.isEmpty()) return "";
        List<String> sources = new ArrayList<>();
        if (ghTagPageUrl != null && !ghTagPageUrl.isEmpty()) {
            sources.add(ghTagPageUrl);
        }
        String sumsUrl = buildMirrorSumsUrl(mirrorBase, safeEdition, ver);
        if (!sumsUrl.isEmpty()) {
            sources.add(sumsUrl);
        }
        String mirrorTagUrl = buildMirrorTagPageUrl(mirrorBase, safeEdition, ver);
        if (!mirrorTagUrl.isEmpty()) {
            sources.add(mirrorTagUrl);
        }
        for (String u : sources) {
            try {
                String txt = httpGetUtf8(u, 3500, 4500, "text/plain, text/html");
                String sha = extractAndroidSha256FromBody(txt, ver);
                if (!sha.isEmpty()) {
                    return sha;
                }
            } catch (Throwable ignored) {}
        }
        return "";
    }

    private static ReleaseInfo tryCheckDomesticMirrorWeb(String mirrorBase, boolean safeEdition) throws Exception {
        String webUrl = buildMirrorReleasesWebUrl(mirrorBase);
        if (webUrl.isEmpty()) {
            throw new RuntimeException("国内镜像未配置");
        }
        String html = httpGetUtf8(webUrl, 4500, 5500, "text/html");
        Pattern pat = safeEdition
                ? Pattern.compile("voice-v(\\d+\\.\\d+\\.\\d+)(?![0-9A-Za-z._-])")
                : Pattern.compile("(?<![0-9A-Za-z._-])v(\\d+\\.\\d+\\.\\d+)(?![0-9A-Za-z._-])");
        Matcher m = pat.matcher(html);
        String bestVer = "";
        while (m.find()) {
            String v = m.group(1);
            if (v != null && !v.isEmpty() && !isPrereleaseVersion(v)) {
                if (bestVer.isEmpty() || compareSemver(v, bestVer) > 0) {
                    bestVer = v;
                }
            }
        }
        if (bestVer.isEmpty()) {
            return new ReleaseInfo(false, CURRENT_VERSION, "", webUrl);
        }
        String sha = extractAndroidSha256FromBody(html, bestVer);
        if (sha.isEmpty()) {
            sha = fetchAndroidSha256WithMirrorFallback(bestVer, safeEdition, "", mirrorBase);
        }
        String apkUrl = defaultGithubApkUrl(safeEdition, bestVer);
        String tagUrl = buildMirrorTagPageUrl(mirrorBase, safeEdition, bestVer);
        boolean newer = compareSemver(bestVer, CURRENT_VERSION) > 0;
        return new ReleaseInfo(newer, bestVer, apkUrl, !tagUrl.isEmpty() ? tagUrl : webUrl, sha, Collections.<String>emptyList());
    }

    public static void checkForUpdates(final boolean safeEdition, final CheckCallback cb) {
        checkForUpdates(null, safeEdition, cb);
    }

    public static void checkForUpdates(final Context context, final boolean safeEdition, final CheckCallback cb) {
        final Context appCtx = context != null ? context.getApplicationContext() : null;
        final String mirrorBase = getConfiguredDomesticMirrorBaseUrl(appCtx);
        final long reqEpoch = CHECK_EPOCH.get();
        final Handler main = new Handler(Looper.getMainLooper());
        Thread checkThread = new Thread(new Runnable() {
            @Override
            public void run() {
                Throwable lastErr = null;
                ReleaseInfo cloudInfo = null;
                try {
                    cloudInfo = tryCheckGithubReleasesApi(safeEdition);
                } catch (Throwable ghErr) {
                    lastErr = ghErr;
                    try {
                        cloudInfo = tryCheckJsDelivrMirror(safeEdition, mirrorBase);
                    } catch (Throwable jsdErr) {
                        lastErr = jsdErr;
                        if (!mirrorBase.isEmpty()) {
                            try {
                                cloudInfo = tryCheckDomesticMirrorWeb(mirrorBase, safeEdition);
                            } catch (Throwable cnbErr) {
                                lastErr = cnbErr;
                            }
                        }
                    }
                }

                if (CHECK_EPOCH.get() != reqEpoch) {
                    return;
                }

                if (cloudInfo != null) {
                    final ReleaseInfo finalRes = selectDownloadRoute(appCtx, cloudInfo, safeEdition, reqEpoch);
                    if (finalRes == null || CHECK_EPOCH.get() != reqEpoch) {
                        return;
                    }
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (CHECK_EPOCH.get() != reqEpoch) return;
                            if (cb != null) cb.onResult(finalRes, null);
                        }
                    });
                } else {
                    final String errMsg = (lastErr != null && lastErr.getMessage() != null)
                            ? lastErr.getMessage()
                            : "网络不可达";
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (CHECK_EPOCH.get() != reqEpoch) return;
                            if (cb != null) cb.onResult(null, errMsg);
                        }
                    });
                }
            }
        }, "ARMux-UpdateCheck");
        checkThread.setDaemon(true);
        checkThread.start();
    }

    private static void streamApkWithDigest(
            String urlStr,
            File tmpFile,
            String expectedSha256,
            final Handler main,
            final DownloadCallback cb
    ) throws Exception {
        String normExpected = normalizeSha256(expectedSha256);
        if (normExpected.isEmpty()) {
            if (tmpFile != null && tmpFile.exists()) tmpFile.delete();
            throw new SecurityException("缺少可信 SHA-256 校验值，已拒绝应用内静默安装");
        }
        if (urlStr == null || !urlStr.toLowerCase(Locale.US).startsWith("https://")) {
            if (tmpFile != null && tmpFile.exists()) tmpFile.delete();
            throw new SecurityException("拒绝通过非加密 HTTP 通道下载安装包");
        }

        HttpURLConnection conn = null;
        InputStream is = null;
        FileOutputStream fos = null;
        try {
            if (tmpFile.exists()) tmpFile.delete();
            conn = (HttpURLConnection) new URL(urlStr).openConnection();
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(8000);
            conn.setReadTimeout(20000);
            conn.setRequestProperty("Accept", "application/octet-stream");
            conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);
            int code = conn.getResponseCode();
            if (code != 200) throw new RuntimeException("HTTP " + code);
            String ctype = conn.getContentType();
            if (ctype != null && ctype.toLowerCase(Locale.US).contains("text/html")) {
                throw new RuntimeException("下载源返回了网页而非 APK 安装包");
            }

            int total = conn.getContentLength();
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            is = conn.getInputStream();
            fos = new FileOutputStream(tmpFile, false);
            byte[] buf = new byte[16384];
            long read = 0;
            int lastPct = -1;
            int n;
            while ((n = is.read(buf)) > 0) {
                fos.write(buf, 0, n);
                md.update(buf, 0, n);
                read += n;
                if (total > 0) {
                    final int pct = (int) Math.min(99L, (read * 100L) / total);
                    if (pct != lastPct) {
                        lastPct = pct;
                        main.post(new Runnable() {
                            @Override
                            public void run() {
                                if (cb != null) cb.onProgress(pct);
                            }
                        });
                    }
                }
            }
            fos.flush();
            fos.close();
            fos = null;
            is.close();
            is = null;

            if (tmpFile.length() < 15000) {
                tmpFile.delete();
                throw new RuntimeException("APK 下载不完整");
            }

            String actualSha = toHexLower(md.digest());
            if (!actualSha.equalsIgnoreCase(normExpected) || !verifyFileSha256(tmpFile, normExpected)) {
                tmpFile.delete();
                throw new SecurityException("安装包 SHA-256 校验未通过，已拦截损坏或被篡改文件");
            }
        } finally {
            if (fos != null) {
                try { fos.close(); } catch (Throwable ignored) {}
            }
            if (is != null) {
                try { is.close(); } catch (Throwable ignored) {}
            }
            if (conn != null) {
                conn.disconnect();
            }
        }
    }

    public static void downloadAndInstall(
            final Activity activity,
            final ReleaseInfo info,
            final String providerAuthority,
            final DownloadCallback cb
    ) {
        if (activity == null || info == null) return;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!activity.getPackageManager().canRequestPackageInstalls()) {
                Toast.makeText(activity, "请先开启「允许安装未知应用」权限，返回后再点一次即可升级", Toast.LENGTH_LONG).show();
                try {
                    Intent perm = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:" + activity.getPackageName()));
                    activity.startActivity(perm);
                } catch (Throwable ignored) {}
                if (cb != null) cb.onFinished(false, "授权后再次点击即可自动安装");
                return;
            }
        }

        if (info.apkDownloadUrl == null || info.apkDownloadUrl.isEmpty()) {
            openBrowserFallback(activity, info.htmlReleaseUrl);
            if (cb != null) cb.onFinished(false, "已打开浏览器下载新版本");
            return;
        }

        final String normExpectedSha = normalizeSha256(info.expectedSha256);
        if (normExpectedSha.isEmpty()) {
            openBrowserFallback(activity, info.htmlReleaseUrl);
            if (cb != null) cb.onFinished(false, "未能获取可信 SHA-256 校验值，已转至官方页面核验下载");
            return;
        }

        if (!DOWNLOAD_IN_FLIGHT.compareAndSet(false, true)) {
            if (cb != null) cb.onFinished(false, "安装包正在下载中，请勿重复点击");
            return;
        }

        final long downloadEpoch = CHECK_EPOCH.get();
        final Handler main = new Handler(Looper.getMainLooper());
        new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    File out = new File(activity.getCacheDir(), ApkUpdateProvider.FILE_NAME);
                    File tmp = new File(activity.getCacheDir(), ApkUpdateProvider.FILE_NAME + ".part");
                    List<String> urls = new ArrayList<>();
                    urls.add(info.apkDownloadUrl);
                    if (info.fallbackApkUrls != null) {
                        for (String u : info.fallbackApkUrls) {
                            if (u != null && !u.isEmpty() && !urls.contains(u)) {
                                urls.add(u);
                            }
                        }
                    }

                    Throwable lastFailure = null;
                    boolean downloadedOk = false;
                    for (String candidateUrl : urls) {
                        try {
                            streamApkWithDigest(candidateUrl, tmp, normExpectedSha, main, cb);
                            downloadedOk = true;
                            break;
                        } catch (Throwable attemptErr) {
                            if (tmp.exists()) tmp.delete();
                            lastFailure = attemptErr;
                            // Continue to next verified candidate (e.g. mirror -> official GitHub fallback)
                        }
                    }

                    if (!downloadedOk) {
                        final Throwable fail = lastFailure;
                        main.post(new Runnable() {
                            @Override
                            public void run() {
                                if (fail instanceof SecurityException) {
                                    if (cb != null) cb.onFinished(false, fail.getMessage());
                                } else {
                                    openBrowserFallback(activity, info.htmlReleaseUrl);
                                    if (cb != null) cb.onFinished(false, "直连下载受限，已为您打开官方发布页下载");
                                }
                            }
                        });
                        return;
                    }

                    if (!verifyFileSha256(tmp, normExpectedSha)) {
                        tmp.delete();
                        main.post(new Runnable() {
                            @Override
                            public void run() {
                                if (cb != null) cb.onFinished(false, "安装包二次 SHA-256 核验未通过，已拦截安装");
                            }
                        });
                        return;
                    }

                    if (out.exists()) out.delete();
                    if (!tmp.renameTo(out) || !verifyFileSha256(out, normExpectedSha)) {
                        if (tmp.exists()) tmp.delete();
                        if (out.exists()) out.delete();
                        main.post(new Runnable() {
                            @Override
                            public void run() {
                                if (cb != null) cb.onFinished(false, "保存安装包失败");
                            }
                        });
                        return;
                    }

                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (CHECK_EPOCH.get() != downloadEpoch || activity.isFinishing() || activity.isDestroyed()) {
                                if (out.exists()) out.delete();
                                if (cb != null) cb.onFinished(false, "更新状态已变更，已取消自动拉起安装");
                                return;
                            }
                            try {
                                Uri uri = Uri.parse("content://" + providerAuthority + "/" + ApkUpdateProvider.FILE_NAME);
                                Intent install = new Intent(Intent.ACTION_VIEW);
                                install.setDataAndType(uri, "application/vnd.android.package-archive");
                                install.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
                                activity.startActivity(install);
                                if (cb != null) cb.onFinished(true, "已校验 SHA-256 并拉起系统安装器升级 v" + info.latestVersion);
                            } catch (Throwable ex) {
                                openBrowserFallback(activity, info.htmlReleaseUrl);
                                if (cb != null) cb.onFinished(false, "已跳转浏览器下载安装包");
                            }
                        }
                    });
                } finally {
                    DOWNLOAD_IN_FLIGHT.set(false);
                }
            }
        }, "ARMux-ApkDownload").start();
    }

    private static void openBrowserFallback(Activity activity, String url) {
        try {
            String target = (url != null && !url.isEmpty()) ? url : RELEASES_WEB;
            activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(target)));
        } catch (Throwable ignored) {}
    }
}
