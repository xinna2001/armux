package com.pockethud.voice;

import android.app.Activity;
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
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;

/**
 * Built-in GitHub Releases version checker & one-tap in-place APK updater for ARMux.
 */
public final class AppUpdateManager {
    public static final String CURRENT_VERSION = "1.7.2";
    private static final String RELEASES_API = "https://api.github.com/repos/xinna2001/armux/releases?per_page=30";

    public static final class ReleaseInfo {
        public final boolean hasUpdate;
        public final String latestVersion;
        public final String apkDownloadUrl;
        public final String htmlReleaseUrl;

        public ReleaseInfo(boolean hasUpdate, String latestVersion, String apkDownloadUrl, String htmlReleaseUrl) {
            this.hasUpdate = hasUpdate;
            this.latestVersion = latestVersion;
            this.apkDownloadUrl = apkDownloadUrl;
            this.htmlReleaseUrl = htmlReleaseUrl;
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

    public static int compareSemver(String a, String b) {
        if (a == null || b == null) return 0;
        String cleanA = a.trim().replaceFirst("^v", "").split("-")[0];
        String cleanB = b.trim().replaceFirst("^v", "").split("-")[0];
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

    public static void checkForUpdates(final boolean safeEdition, final CheckCallback cb) {
        final Handler main = new Handler(Looper.getMainLooper());
        new Thread(new Runnable() {
            @Override
            public void run() {
                HttpURLConnection conn = null;
                try {
                    conn = (HttpURLConnection) new URL(RELEASES_API).openConnection();
                    conn.setConnectTimeout(6000);
                    conn.setReadTimeout(7000);
                    conn.setRequestProperty("Accept", "application/vnd.github+json");
                    conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);
                    int code = conn.getResponseCode();
                    if (code != 200) {
                        throw new RuntimeException("HTTP " + code);
                    }
                    InputStream is = conn.getInputStream();
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    byte[] buf = new byte[4096];
                    int n;
                    while ((n = is.read(buf)) > 0) {
                        bos.write(buf, 0, n);
                    }
                    is.close();

                    JSONArray arr = new JSONArray(new String(bos.toByteArray(), "UTF-8"));
                    ReleaseInfo best = null;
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

                        String htmlUrl = rel.optString("html_url", "https://github.com/xinna2001/armux/releases");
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
                        boolean newer = compareSemver(ver, CURRENT_VERSION) > 0;
                        best = new ReleaseInfo(newer, ver, apkUrl, htmlUrl);
                        break;
                    }

                    final ReleaseInfo finalRes = best != null
                            ? best
                            : new ReleaseInfo(false, CURRENT_VERSION, "", "https://github.com/xinna2001/armux/releases");
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (cb != null) cb.onResult(finalRes, null);
                        }
                    });
                } catch (final Throwable t) {
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (cb != null) cb.onResult(null, t.getMessage() != null ? t.getMessage() : "网络不可达");
                        }
                    });
                } finally {
                    if (conn != null) conn.disconnect();
                }
            }
        }, "ARMux-UpdateCheck").start();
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
                HttpURLConnection conn = null;
                try {
                    URL url = new URL(info.apkDownloadUrl);
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setInstanceFollowRedirects(true);
                    conn.setConnectTimeout(8000);
                    conn.setReadTimeout(20000);
                    conn.setRequestProperty("User-Agent", "ARMux-Updater/" + CURRENT_VERSION);
                    int code = conn.getResponseCode();
                    if (code != 200) throw new RuntimeException("HTTP " + code);

                    int total = conn.getContentLength();
                    File out = new File(activity.getCacheDir(), ApkUpdateProvider.FILE_NAME);
                    File tmp = new File(activity.getCacheDir(), ApkUpdateProvider.FILE_NAME + ".part");
                    InputStream is = conn.getInputStream();
                    FileOutputStream fos = new FileOutputStream(tmp);
                    byte[] buf = new byte[16384];
                    long read = 0;
                    int lastPct = -1;
                    int n;
                    while ((n = is.read(buf)) > 0) {
                        fos.write(buf, 0, n);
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
                    is.close();

                    if (tmp.length() < 15000) {
                        throw new RuntimeException("APK 下载不完整");
                    }
                    if (out.exists()) out.delete();
                    if (!tmp.renameTo(out)) {
                        throw new RuntimeException("保存安装包失败");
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
                                if (cb != null) cb.onFinished(true, "已拉起系统安装器升级 v" + info.latestVersion);
                            } catch (Throwable ex) {
                                openBrowserFallback(activity, info.apkDownloadUrl);
                                if (cb != null) cb.onFinished(false, "已跳转浏览器下载安装包");
                            }
                        }
                    });
                } catch (Throwable t) {
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            openBrowserFallback(activity, info.apkDownloadUrl);
                            if (cb != null) cb.onFinished(false, "直连 GitHub 较慢，已为您打开浏览器下载");
                        }
                    });
                } finally {
                    if (conn != null) conn.disconnect();
                }
            }
        }, "ARMux-ApkDownload").start();
    }

    private static void openBrowserFallback(Activity activity, String url) {
        try {
            String target = (url != null && !url.isEmpty()) ? url : "https://github.com/xinna2001/armux/releases";
            activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(target)));
        } catch (Throwable ignored) {}
    }
}
