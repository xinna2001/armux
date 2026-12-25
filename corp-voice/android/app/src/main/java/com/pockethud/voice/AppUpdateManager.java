package com.pockethud.voice;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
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
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Multi-source OTA version checker & SHA-256 verified one-tap APK updater for ARMux:
 * 1) Intranet Mac `:48021/ota/latest.json` (when connected or paired on intranet)
 * 2) Official GitHub Releases API (`api.github.com`)
 * 3) Domestic-friendly jsDelivr package metadata mirror (`data.jsdelivr.com/v1/package/gh/xinna2001/armux`)
 */
public final class AppUpdateManager {
    public static final String CURRENT_VERSION = "1.7.3";
    private static final String RELEASES_API = "https://api.github.com/repos/xinna2001/armux/releases?per_page=30";
    private static final String JSDELIVR_API = "https://data.jsdelivr.com/v1/package/gh/xinna2001/armux";
    private static final String RELEASES_WEB = "https://github.com/xinna2001/armux/releases";
    private static final int INTRANET_OTA_PORT = 48021;

    private static final Pattern BODY_ANDROID_SHA256_PATTERN =
            Pattern.compile("(?i)\\b([0-9a-f]{64})\\s+([^\\r\\n]*?-android-arm64\\.apk)\\b");

    public static final class ReleaseInfo {
        public final boolean hasUpdate;
        public final String latestVersion;
        public final String apkDownloadUrl;
        public final String htmlReleaseUrl;
        public final String expectedSha256;
        public final List<String> fallbackApkUrls;

        public ReleaseInfo(boolean hasUpdate, String latestVersion, String apkDownloadUrl, String htmlReleaseUrl) {
            this(hasUpdate, latestVersion, apkDownloadUrl, htmlReleaseUrl, "", Collections.<String>emptyList());
        }

        public ReleaseInfo(
                boolean hasUpdate,
                String latestVersion,
                String apkDownloadUrl,
                String htmlReleaseUrl,
                String expectedSha256,
                List<String> fallbackApkUrls
        ) {
            this.hasUpdate = hasUpdate;
            this.latestVersion = latestVersion != null ? latestVersion : "";
            this.apkDownloadUrl = apkDownloadUrl != null ? apkDownloadUrl : "";
            this.htmlReleaseUrl = (htmlReleaseUrl != null && !htmlReleaseUrl.isEmpty()) ? htmlReleaseUrl : RELEASES_WEB;
            this.expectedSha256 = normalizeSha256(expectedSha256);
            this.fallbackApkUrls = fallbackApkUrls != null
                    ? Collections.unmodifiableList(new ArrayList<>(fallbackApkUrls))
                    : Collections.<String>emptyList();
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

    public static String normalizeSha256(String raw) {
        if (raw == null) return "";
        String clean = raw.trim().toLowerCase(Locale.US);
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
        String firstMatch = "";
        String exactSuffix = (version != null && !version.isEmpty())
                ? ("ARMux-Safe-" + version + "-android-arm64.apk")
                : "";
        while (m.find()) {
            String hash = normalizeSha256(m.group(1));
            String fileName = m.group(2) != null ? m.group(2).trim() : "";
            if (hash.isEmpty()) continue;
            if (!exactSuffix.isEmpty() && fileName.equalsIgnoreCase(exactSuffix)) {
                return hash;
            }
            if (firstMatch.isEmpty()) {
                firstMatch = hash;
            }
        }
        return firstMatch;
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

    public static boolean verifyFileSha256(File file, String expectedSha256) {
        String normExpected = normalizeSha256(expectedSha256);
        if (normExpected.isEmpty()) return true;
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

    public static int compareSemver(String a, String b) {
        if (a == null || b == null) return 0;
        String cleanA = a.trim().replaceFirst("^(?:voice-)?v", "").split("-")[0];
        String cleanB = b.trim().replaceFirst("^(?:voice-)?v", "").split("-")[0];
        String[] pa = cleanA.split("[^0-9]+");
        String[] pb = cleanB.split("[^0-9]+");
        int len = Math.max(pa.length, pb.length);
        for (int i = 0; i < len; i++) {
            int va = 0;
            int vb = 0;
            try { if (i < pa.length && !pa[i].isEmpty()) va = Integer.parseInt(pa[i]); } catch (Throwable ignored) {}
            try { if (i < pb.length && !pb[i].isEmpty()) vb = Integer.parseInt(pb[i]); } catch (Throwable ignored) {}
            if (va != vb) return va > vb ? 1 : -1;
        }
        return 0;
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
            int n;
            while ((n = is.read(buf)) > 0) {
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

    private static ReleaseInfo tryCheckIntranetMacOta(Context appCtx, boolean safeEdition) {
        Set<String> hosts = new LinkedHashSet<>();
        String activeHost = VoiceDuplexService.getActiveHost();
        if (activeHost != null && !activeHost.trim().isEmpty()) {
            hosts.add(activeHost.trim());
        }
        if (appCtx != null) {
            try {
                VoiceCodeConfig cfg = VoiceCodeConfig.load(appCtx);
                if (cfg != null && cfg.candidateHosts != null) {
                    for (String h : cfg.candidateHosts) {
                        if (h != null && !h.trim().isEmpty()) {
                            hosts.add(h.trim());
                        }
                        if (hosts.size() >= 3) break;
                    }
                }
            } catch (Throwable ignored) {}
        }
        for (String host : hosts) {
            try {
                String baseUrl = "http://" + host + ":" + INTRANET_OTA_PORT;
                String raw = httpGetUtf8(baseUrl + "/ota/latest.json", 1100, 1400, "application/json");
                JSONObject obj = new JSONObject(raw);
                String rawVer = obj.optString("version", obj.optString("latest_version", obj.optString("tag_name", ""))).trim();
                String ver = rawVer.replaceFirst("^(?:voice-)?v", "").trim();
                if (ver.isEmpty()) continue;

                String apkUrl = obj.optString("android_apk_url", obj.optString("apk_url", "")).trim();
                if (apkUrl.startsWith("/")) {
                    apkUrl = baseUrl + apkUrl;
                }
                String ghApk = defaultGithubApkUrl(safeEdition, ver);
                List<String> fallbacks = new ArrayList<>();
                if (apkUrl.isEmpty()) {
                    apkUrl = ghApk;
                } else if (!ghApk.isEmpty() && !ghApk.equals(apkUrl)) {
                    fallbacks.add(ghApk);
                }

                String sha = normalizeSha256(obj.optString("android_sha256",
                        obj.optString("apk_sha256", obj.optString("sha256_android", ""))));
                if (sha.isEmpty()) {
                    JSONObject shaObj = obj.optJSONObject("sha256");
                    if (shaObj != null) {
                        sha = normalizeSha256(shaObj.optString("android", shaObj.optString("apk", "")));
                    }
                }
                if (sha.isEmpty()) {
                    sha = extractAndroidSha256FromBody(obj.optString("body", obj.optString("notes", "")), ver);
                }
                String htmlUrl = obj.optString("html_url", defaultGithubReleasePage(safeEdition, ver));
                boolean newer = compareSemver(ver, CURRENT_VERSION) > 0;
                return new ReleaseInfo(newer, ver, apkUrl, htmlUrl, sha, fallbacks);
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private static ReleaseInfo tryCheckGithubReleasesApi(boolean safeEdition) throws Exception {
        String raw = httpGetUtf8(RELEASES_API, 5000, 6500, "application/vnd.github+json");
        JSONArray arr = new JSONArray(raw);
        for (int i = 0; i < arr.length(); i++) {
            JSONObject rel = arr.getJSONObject(i);
            if (rel.optBoolean("draft", false) || rel.optBoolean("prerelease", false)) continue;
            String tag = rel.optString("tag_name", "");
            String ver = null;
            if (safeEdition && tag.startsWith("voice-v")) {
                ver = tag.substring("voice-v".length());
            } else if (!safeEdition && tag.startsWith("v") && tag.length() > 1 && Character.isDigit(tag.charAt(1))) {
                ver = tag.substring(1);
            }
            if (ver == null || ver.isEmpty()) continue;

            String htmlUrl = rel.optString("html_url", defaultGithubReleasePage(safeEdition, ver));
            String apkUrl = "";
            JSONArray assets = rel.optJSONArray("assets");
            if (assets != null) {
                for (int j = 0; j < assets.length(); j++) {
                    JSONObject a = assets.getJSONObject(j);
                    String aname = a.optString("name", "");
                    if (aname.endsWith("-android-arm64.apk")) {
                        apkUrl = a.optString("browser_download_url", "");
                        break;
                    }
                }
            }
            if (apkUrl.isEmpty()) {
                apkUrl = defaultGithubApkUrl(safeEdition, ver);
            }
            String sha = extractAndroidSha256FromBody(rel.optString("body", ""), ver);
            boolean newer = compareSemver(ver, CURRENT_VERSION) > 0;
            return new ReleaseInfo(newer, ver, apkUrl, htmlUrl, sha, Collections.<String>emptyList());
        }
        return new ReleaseInfo(false, CURRENT_VERSION, "", RELEASES_WEB);
    }

    private static ReleaseInfo tryCheckJsDelivrMirror(boolean safeEdition) throws Exception {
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
            if (ver != null && !ver.isEmpty()) {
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
        String sha = "";
        try {
            String tagHtml = httpGetUtf8(htmlUrl, 3500, 4500, "text/html");
            sha = extractAndroidSha256FromBody(tagHtml, bestVer);
        } catch (Throwable ignored) {}

        boolean newer = compareSemver(bestVer, CURRENT_VERSION) > 0;
        return new ReleaseInfo(newer, bestVer, apkUrl, htmlUrl, sha, Collections.<String>emptyList());
    }

    public static void checkForUpdates(final boolean safeEdition, final CheckCallback cb) {
        checkForUpdates(null, safeEdition, cb);
    }

    public static void checkForUpdates(final Context context, final boolean safeEdition, final CheckCallback cb) {
        final Context appCtx = context != null ? context.getApplicationContext() : null;
        final Handler main = new Handler(Looper.getMainLooper());
        new Thread(new Runnable() {
            @Override
            public void run() {
                ReleaseInfo macInfo = tryCheckIntranetMacOta(appCtx, safeEdition);
                if (macInfo != null && macInfo.hasUpdate && !macInfo.apkDownloadUrl.isEmpty()) {
                    final ReleaseInfo hit = macInfo;
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (cb != null) cb.onResult(hit, null);
                        }
                    });
                    return;
                }

                Throwable lastErr = null;
                ReleaseInfo cloudInfo = null;
                try {
                    cloudInfo = tryCheckGithubReleasesApi(safeEdition);
                } catch (Throwable ghErr) {
                    lastErr = ghErr;
                    try {
                        cloudInfo = tryCheckJsDelivrMirror(safeEdition);
                    } catch (Throwable jsdErr) {
                        lastErr = jsdErr;
                    }
                }

                if (cloudInfo == null && macInfo != null) {
                    cloudInfo = macInfo;
                }

                if (cloudInfo != null) {
                    // If Mac intranet OTA serves the exact same latest version, prefer Mac intranet APK URL first for LAN speed
                    if (macInfo != null
                            && compareSemver(macInfo.latestVersion, cloudInfo.latestVersion) == 0
                            && !macInfo.apkDownloadUrl.isEmpty()) {
                        List<String> fb = new ArrayList<>();
                        if (!cloudInfo.apkDownloadUrl.isEmpty() && !cloudInfo.apkDownloadUrl.equals(macInfo.apkDownloadUrl)) {
                            fb.add(cloudInfo.apkDownloadUrl);
                        }
                        fb.addAll(macInfo.fallbackApkUrls);
                        String mergedSha = !cloudInfo.expectedSha256.isEmpty() ? cloudInfo.expectedSha256 : macInfo.expectedSha256;
                        cloudInfo = new ReleaseInfo(
                                cloudInfo.hasUpdate,
                                cloudInfo.latestVersion,
                                macInfo.apkDownloadUrl,
                                cloudInfo.htmlReleaseUrl,
                                mergedSha,
                                fb);
                    }
                    final ReleaseInfo finalRes = cloudInfo;
                    main.post(new Runnable() {
                        @Override
                        public void run() {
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
                            if (cb != null) cb.onResult(null, errMsg);
                        }
                    });
                }
            }
        }, "ARMux-UpdateCheck").start();
    }

    private static void streamApkWithDigest(
            String urlStr,
            File tmpFile,
            String expectedSha256,
            final Handler main,
            final DownloadCallback cb
    ) throws Exception {
        HttpURLConnection conn = null;
        InputStream is = null;
        FileOutputStream fos = null;
        try {
            conn = (HttpURLConnection) new URL(urlStr).openConnection();
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(8000);
            conn.setReadTimeout(20000);
            conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);
            int code = conn.getResponseCode();
            if (code != 200) throw new RuntimeException("HTTP " + code);

            int total = conn.getContentLength();
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            is = conn.getInputStream();
            fos = new FileOutputStream(tmpFile);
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

            String normExpected = normalizeSha256(expectedSha256);
            if (!normExpected.isEmpty()) {
                String actualSha = toHexLower(md.digest());
                if (!actualSha.equalsIgnoreCase(normExpected)) {
                    tmpFile.delete();
                    throw new SecurityException("安装包 SHA-256 校验未通过，已拦截损坏文件");
                }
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

        final Handler main = new Handler(Looper.getMainLooper());
        new Thread(new Runnable() {
            @Override
            public void run() {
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
                        streamApkWithDigest(candidateUrl, tmp, info.expectedSha256, main, cb);
                        downloadedOk = true;
                        break;
                    } catch (SecurityException secEx) {
                        lastFailure = secEx;
                        break;
                    } catch (Throwable netEx) {
                        lastFailure = netEx;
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
                                if (cb != null) cb.onFinished(false, "直连下载受限，已为您打开浏览器下载");
                            }
                        }
                    });
                    return;
                }

                if (out.exists()) out.delete();
                if (!tmp.renameTo(out)) {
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
                        try {
                            Uri uri = Uri.parse("content://" + providerAuthority + "/" + ApkUpdateProvider.FILE_NAME);
                            Intent install = new Intent(Intent.ACTION_VIEW);
                            install.setDataAndType(uri, "application/vnd.android.package-archive");
                            install.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
                            activity.startActivity(install);
                            if (cb != null) cb.onFinished(true, "已校验完整性并拉起系统安装器升级 v" + info.latestVersion);
                        } catch (Throwable ex) {
                            openBrowserFallback(activity, info.htmlReleaseUrl);
                            if (cb != null) cb.onFinished(false, "已跳转浏览器下载安装包");
                        }
                    }
                });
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
