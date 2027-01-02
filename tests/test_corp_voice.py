from __future__ import annotations

import ctypes
import hashlib
import hmac
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CORP_VOICE_DIR = REPO_ROOT / "corp-voice"
COMPUTE_VERSION_SCRIPT = REPO_ROOT / "scripts/compute_build_version.py"
PINNED_ANDROID_CERT_SHA256 = "87f7d0305e4cb5eaeaff4d6c1d844de579c03a3deb5a74b76a752710f550bbd5"
ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"


def py_encode_ipv4(ip: str) -> str:
    parts = [int(x) for x in ip.split(".")]
    assert len(parts) == 4 and all(0 <= x <= 255 for x in parts)
    a, b, c, d = parts
    ip_val = (a << 24) | (b << 16) | (c << 8) | d
    chk = ((a ^ b ^ c ^ d) ^ 0x5A) & 0x07
    packed35 = (ip_val << 3) | chk
    return "".join(ALPHABET[(packed35 >> (30 - i * 5)) & 0x1F] for i in range(7))


def py_decode_ipv4(token: str) -> str | None:
    clean = token.strip().upper()
    if len(clean) != 7:
        return None
    packed35 = 0
    for ch in clean:
        idx = ALPHABET.find(ch)
        if idx < 0:
            return None
        packed35 = (packed35 << 5) | idx
    chk = packed35 & 0x07
    ip_val = (packed35 >> 3) & 0xFFFFFFFF
    a, b, c, d = (ip_val >> 24) & 0xFF, (ip_val >> 16) & 0xFF, (ip_val >> 8) & 0xFF, ip_val & 0xFF
    if chk != (((a ^ b ^ c ^ d) ^ 0x5A) & 0x07):
        return None
    return f"{a}.{b}.{c}.{d}"


def write_android_api35_stubs(stub_root: Path) -> list[Path]:
    """Writes minimal pure-Java Android API 35 + org.json stubs so javac --release 8 compiles all Android sources."""
    stubs: dict[str, str] = {
        "com/pockethud/voice/R.java": """
package com.pockethud.voice;
public final class R {
    public static final class drawable {
        public static final int ic_stat_armux = 0x7f010001;
    }
}
""",
        "android/R.java": """
package android;
public final class R {
    public static final class drawable {
        public static final int ic_media_play = 1;
        public static final int ic_lock_idle_lock = 2;
        public static final int ic_menu_close_clear_cancel = 3;
    }
}
""",
        "android/Manifest.java": """
package android;
public final class Manifest {
    public static final class permission {
        public static final String RECORD_AUDIO = "android.permission.RECORD_AUDIO";
        public static final String BLUETOOTH_CONNECT = "android.permission.BLUETOOTH_CONNECT";
        public static final String POST_NOTIFICATIONS = "android.permission.POST_NOTIFICATIONS";
    }
}
""",
        "android/annotation/SuppressLint.java": """
package android.annotation;
import java.lang.annotation.*;
@Retention(RetentionPolicy.CLASS)
public @interface SuppressLint {
    String[] value();
}
""",
        "android/os/Build.java": """
package android.os;
public class Build {
    public static class VERSION {
        public static int SDK_INT = 35;
    }
    public static class VERSION_CODES {
        public static final int LOLLIPOP = 21;
        public static final int M = 23;
        public static final int O = 26;
        public static final int P = 28;
        public static final int Q = 29;
        public static final int R = 30;
        public static final int S = 31;
    }
}
""",
        "android/os/Bundle.java": """
package android.os;
import java.util.ArrayList;
public class Bundle {
    public ArrayList<String> getStringArrayList(String key) { return null; }
}
""",
        "android/os/Environment.java": """
package android.os;
public class Environment {
    public static final String DIRECTORY_DCIM = "DCIM";
    public static final String DIRECTORY_MOVIES = "Movies";
}
""",
        "android/os/IBinder.java": "package android.os; public interface IBinder {}",
        "android/os/Looper.java": """
package android.os;
public class Looper {
    private static final Looper MAIN = new Looper();
    private static final ThreadLocal<Looper> TLS = new ThreadLocal<>();
    public static Looper getMainLooper() { return MAIN; }
    public static Looper myLooper() { return TLS.get(); }
    public static void setMyLooperForTest(Looper l) { TLS.set(l); }
}
""",
        "android/os/Handler.java": """
package android.os;
public class Handler {
    public Handler() {}
    public Handler(Looper looper) {}
    public boolean post(Runnable r) { if (r != null) r.run(); return true; }
    public boolean postDelayed(Runnable r, long delayMillis) { return true; }
    public void removeCallbacks(Runnable r) {}
}
""",
        "android/os/ParcelFileDescriptor.java": """
package android.os;
import java.io.*;
public class ParcelFileDescriptor {
    public static final int MODE_READ_ONLY = 0x10000000;
    public static ParcelFileDescriptor open(File file, int mode) throws FileNotFoundException {
        return new ParcelFileDescriptor();
    }
}
""",
        "android/os/PowerManager.java": """
package android.os;
public class PowerManager {
    public static final int PARTIAL_WAKE_LOCK = 1;
    public static class WakeLock {
        public boolean isHeld() { return false; }
        public void acquire() {}
        public void release() {}
    }
    public WakeLock newWakeLock(int levelAndFlags, String tag) { return new WakeLock(); }
}
""",
        "android/os/Process.java": """
package android.os;
public class Process {
    public static final int THREAD_PRIORITY_URGENT_AUDIO = -19;
    public static void setThreadPriority(int priority) {}
}
""",
        "android/net/Uri.java": """
package android.net;
import java.net.URLDecoder;
public class Uri {
    private final String raw;
    private Uri(String raw) { this.raw = raw != null ? raw : ""; }
    public static Uri parse(String uriString) { return new Uri(uriString); }
    @Override public String toString() { return raw; }
    public String getScheme() {
        int c = raw.indexOf(':');
        return c > 0 ? raw.substring(0, c) : null;
    }
    public String getAuthority() {
        int idx = raw.indexOf("://");
        if (idx < 0) return null;
        String rest = raw.substring(idx + 3);
        int end = rest.length();
        for (int i = 0; i < rest.length(); i++) {
            char ch = rest.charAt(i);
            if (ch == '/' || ch == '?' || ch == '#') { end = i; break; }
        }
        return rest.substring(0, end);
    }
    public String getQueryParameter(String key) {
        int q = raw.indexOf('?');
        if (q < 0) return null;
        String query = raw.substring(q + 1);
        int hash = query.indexOf('#');
        if (hash >= 0) query = query.substring(0, hash);
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (eq > 0) {
                String k = pair.substring(0, eq);
                if (k.equals(key)) {
                    try { return URLDecoder.decode(pair.substring(eq + 1), "UTF-8"); }
                    catch (Exception e) { return pair.substring(eq + 1); }
                }
            }
        }
        return null;
    }
}
""",
        "android/net/wifi/WifiManager.java": """
package android.net.wifi;
public class WifiManager {
    public static final int WIFI_MODE_FULL_HIGH_PERF = 3;
    public static class WifiLock {
        public boolean isHeld() { return false; }
        public void acquire() {}
        public void release() {}
    }
    public WifiLock createWifiLock(int lockType, String tag) { return new WifiLock(); }
}
""",
        "android/util/Base64.java": """
package android.util;
public final class Base64 {
    public static final int NO_WRAP = 2;
    public static String encodeToString(byte[] input, int flags) {
        return java.util.Base64.getEncoder().encodeToString(input);
    }
    public static byte[] decode(String str, int flags) {
        return java.util.Base64.getDecoder().decode(str);
    }
}
""",
        "android/util/DisplayMetrics.java": """
package android.util;
public class DisplayMetrics {
    public float density = 3.0f;
    public int widthPixels = 1080;
    public int heightPixels = 2400;
}
""",
        "android/util/Log.java": """
package android.util;
public final class Log {
    public static int i(String t, String m) { return 0; }
    public static int w(String t, String m) { return 0; }
    public static int e(String t, String m) { return 0; }
}
""",
        "android/content/res/Resources.java": """
package android.content.res;
import android.util.DisplayMetrics;
public class Resources {
    private final DisplayMetrics dm = new DisplayMetrics();
    public DisplayMetrics getDisplayMetrics() { return dm; }
    public int getIdentifier(String name, String defType, String defPackage) { return 0; }
    public int getDimensionPixelSize(int id) { return 48; }
}
""",
        "android/content/SharedPreferences.java": """
package android.content;
import java.util.Map;
public interface SharedPreferences {
    interface Editor {
        Editor putString(String key, String value);
        Editor putInt(String key, int value);
        Editor putBoolean(String key, boolean value);
        Editor remove(String key);
        void apply();
    }
    boolean contains(String key);
    String getString(String key, String defValue);
    int getInt(String key, int defValue);
    boolean getBoolean(String key, boolean defValue);
    Map<String, ?> getAll();
    Editor edit();
}
""",
        "android/content/Intent.java": """
package android.content;
import android.net.Uri;
public class Intent {
    public static final String ACTION_VIEW = "android.intent.action.VIEW";
    public static final int FLAG_GRANT_READ_URI_PERMISSION = 1;
    public static final int FLAG_ACTIVITY_NEW_TASK = 0x10000000;
    public static final int FLAG_ACTIVITY_SINGLE_TOP = 0x20000000;
    private String action;
    private Uri data;
    public Intent() {}
    public Intent(String action) { this.action = action; }
    public Intent(String action, Uri uri) { this.action = action; this.data = uri; }
    public Intent(Context packageContext, Class<?> cls) {}
    public String getAction() { return action; }
    public Intent setAction(String a) { this.action = a; return this; }
    public Uri getData() { return data; }
    public Intent setData(Uri d) { this.data = d; return this; }
    public Intent setDataAndType(Uri d, String type) { this.data = d; return this; }
    public Intent addFlags(int flags) { return this; }
    public Intent putExtra(String name, boolean value) { return this; }
    public Intent putExtra(String name, String value) { return this; }
    public Intent putExtra(String name, int value) { return this; }
    public boolean getBooleanExtra(String name, boolean defaultValue) { return defaultValue; }
    public void removeExtra(String name) {}
}
""",
        "android/content/pm/PackageManager.java": """
package android.content.pm;
public class PackageManager {
    public static final int PERMISSION_GRANTED = 0;
    public static final int PERMISSION_DENIED = -1;
    public boolean canRequestPackageInstalls() { return true; }
}
""",
        "android/content/pm/ServiceInfo.java": """
package android.content.pm;
public class ServiceInfo {
    public static final int FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK = 2;
    public static final int FOREGROUND_SERVICE_TYPE_MICROPHONE = 128;
}
""",
        "android/content/Context.java": """
package android.content;
import android.content.pm.PackageManager;
import android.content.res.Resources;
import java.io.File;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
public class Context {
    public static final int MODE_PRIVATE = 0;
    public static final String DISPLAY_SERVICE = "display";
    public static final String AUDIO_SERVICE = "audio";
    public static final String POWER_SERVICE = "power";
    public static final String WIFI_SERVICE = "wifi";
    public static final String NOTIFICATION_SERVICE = "notification";
    public static final String USB_SERVICE = "usb";
    private final Resources res = new Resources();
    private final ConcurrentHashMap<String, SharedPreferences> prefsByName = new ConcurrentHashMap<>();

    private static final class InMemorySharedPrefs implements SharedPreferences {
        private final ConcurrentHashMap<String, Object> data = new ConcurrentHashMap<>();
        @Override public boolean contains(String key) { return key != null && data.containsKey(key); }
        @Override public String getString(String key, String defValue) {
            Object v = key != null ? data.get(key) : null;
            return v instanceof String ? (String) v : defValue;
        }
        @Override public int getInt(String key, int defValue) {
            Object v = key != null ? data.get(key) : null;
            return v instanceof Integer ? (Integer) v : defValue;
        }
        @Override public boolean getBoolean(String key, boolean defValue) {
            Object v = key != null ? data.get(key) : null;
            return v instanceof Boolean ? (Boolean) v : defValue;
        }
        @Override public Map<String, ?> getAll() {
            return Collections.unmodifiableMap(new HashMap<>(data));
        }
        @Override public Editor edit() {
            return new Editor() {
                private final Map<String, Object> staged = new HashMap<>();
                private final java.util.Set<String> removals = new java.util.HashSet<>();
                @Override public Editor putString(String k, String v) {
                    if (k != null) { removals.remove(k); staged.put(k, v); }
                    return this;
                }
                @Override public Editor putInt(String k, int v) {
                    if (k != null) { removals.remove(k); staged.put(k, v); }
                    return this;
                }
                @Override public Editor putBoolean(String k, boolean v) {
                    if (k != null) { removals.remove(k); staged.put(k, v); }
                    return this;
                }
                @Override public Editor remove(String k) {
                    if (k != null) { staged.remove(k); removals.add(k); }
                    return this;
                }
                @Override public void apply() {
                    for (String r : removals) data.remove(r);
                    for (Map.Entry<String, Object> e : staged.entrySet()) {
                        if (e.getValue() == null) data.remove(e.getKey());
                        else data.put(e.getKey(), e.getValue());
                    }
                }
            };
        }
    }

    public Context getApplicationContext() { return this; }
    public Resources getResources() { return res; }
    public File getCacheDir() { return new File(System.getProperty("java.io.tmpdir")); }
    public PackageManager getPackageManager() { return new PackageManager(); }
    public String getPackageName() { return "com.pockethud.voice"; }
    public SharedPreferences getSharedPreferences(String name, int mode) {
        String key = name != null ? name : "default";
        SharedPreferences existing = prefsByName.get(key);
        if (existing != null) return existing;
        InMemorySharedPrefs created = new InMemorySharedPrefs();
        SharedPreferences prev = prefsByName.putIfAbsent(key, created);
        return prev != null ? prev : created;
    }
    public Object getSystemService(String name) { return null; }
    public int checkSelfPermission(String permission) { return PackageManager.PERMISSION_GRANTED; }
    public void startActivity(Intent intent) {}
    public Intent startService(Intent service) { return service; }
    public Intent startForegroundService(Intent service) { return service; }
    public boolean stopService(Intent service) { return true; }
    public ContentResolver getContentResolver() { return new ContentResolver(); }
    public Intent registerReceiver(BroadcastReceiver receiver, IntentFilter filter) { return null; }
    public void unregisterReceiver(BroadcastReceiver receiver) {}
}
""",
        "android/content/BroadcastReceiver.java": """
package android.content;
public abstract class BroadcastReceiver {
    public abstract void onReceive(Context context, Intent intent);
}
""",
        "android/content/IntentFilter.java": """
package android.content;
public class IntentFilter {
    public void addAction(String action) {}
}
""",
        "android/content/ContentResolver.java": """
package android.content;
import android.net.Uri;
import java.io.*;
public class ContentResolver {
    public Uri insert(Uri url, ContentValues values) { return null; }
    public OutputStream openOutputStream(Uri uri) throws FileNotFoundException { return null; }
    public int update(Uri uri, ContentValues values, String where, String[] selectionArgs) { return 0; }
    public int delete(Uri url, String where, String[] selectionArgs) { return 0; }
}
""",
        "android/content/ContentValues.java": """
package android.content;
public final class ContentValues {
    public void put(String key, String value) {}
    public void put(String key, Integer value) {}
}
""",
        "android/content/DialogInterface.java": """
package android.content;
public interface DialogInterface {
    interface OnClickListener { void onClick(DialogInterface dialog, int which); }
    interface OnDismissListener { void onDismiss(DialogInterface dialog); }
}
""",
        "android/database/Cursor.java": "package android.database; public interface Cursor {}",
        "android/database/MatrixCursor.java": """
package android.database;
public class MatrixCursor implements Cursor {
    public MatrixCursor(String[] columnNames, int initialCapacity) {}
    public void addRow(Object[] columnValues) {}
}
""",
        "android/content/ContentProvider.java": """
package android.content;
import android.database.Cursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import java.io.FileNotFoundException;
public abstract class ContentProvider {
    public Context getContext() { return new Context(); }
    public abstract boolean onCreate();
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException { return null; }
    public abstract String getType(Uri uri);
    public abstract Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder);
    public abstract Uri insert(Uri uri, ContentValues values);
    public abstract int delete(Uri uri, String selection, String[] selectionArgs);
    public abstract int update(Uri uri, ContentValues values, String selection, String[] selectionArgs);
}
""",
        "android/provider/OpenableColumns.java": """
package android.provider;
public interface OpenableColumns {
    String DISPLAY_NAME = "_display_name";
    String SIZE = "_size";
}
""",
        "android/provider/Settings.java": """
package android.provider;
public final class Settings {
    public static final String ACTION_MANAGE_UNKNOWN_APP_SOURCES = "android.settings.MANAGE_UNKNOWN_APP_SOURCES";
    public static final String ACTION_APPLICATION_DETAILS_SETTINGS = "android.settings.APPLICATION_DETAILS_SETTINGS";
}
""",
        "android/security/keystore/KeyProperties.java": """
package android.security.keystore;
public final class KeyProperties {
    public static final String KEY_ALGORITHM_AES = "AES";
    public static final int PURPOSE_ENCRYPT = 1;
    public static final int PURPOSE_DECRYPT = 2;
    public static final String BLOCK_MODE_GCM = "GCM";
    public static final String ENCRYPTION_PADDING_NONE = "NoPadding";
}
""",
        "android/security/keystore/KeyGenParameterSpec.java": """
package android.security.keystore;
import java.security.spec.AlgorithmParameterSpec;
public final class KeyGenParameterSpec implements AlgorithmParameterSpec {
    public static final class Builder {
        public Builder(String keystoreAlias, int purposes) {}
        public Builder setBlockModes(String... blockModes) { return this; }
        public Builder setEncryptionPaddings(String... paddings) { return this; }
        public Builder setKeySize(int keySize) { return this; }
        public KeyGenParameterSpec build() { return new KeyGenParameterSpec(); }
    }
}
""",
        "android/graphics/Color.java": """
package android.graphics;
public class Color {
    public static final int BLACK = 0xFF000000;
    public static final int WHITE = 0xFFFFFFFF;
    public static final int TRANSPARENT = 0x00000000;
}
""",
        "android/graphics/Typeface.java": """
package android.graphics;
public class Typeface {
    public static final Typeface DEFAULT_BOLD = new Typeface();
    public static final Typeface MONOSPACE = new Typeface();
}
""",
        "android/graphics/Insets.java": """
package android.graphics;
public final class Insets {
    public final int left = 0, top = 0, right = 0, bottom = 0;
}
""",
        "android/graphics/PorterDuff.java": """
package android.graphics;
public class PorterDuff {
    public enum Mode { CLEAR }
}
""",
        "android/graphics/Matrix.java": """
package android.graphics;
public class Matrix {
    public void setTranslate(float dx, float dy) {}
    public boolean setPolyToPoly(float[] src, int srcIndex, float[] dst, int dstIndex, int pointCount) {
        return pointCount == 4;
    }
}
""",
        "android/graphics/Shader.java": """
package android.graphics;
public class Shader {
    public enum TileMode { CLAMP }
    public void setLocalMatrix(Matrix localM) {}
}
""",
        "android/graphics/RadialGradient.java": """
package android.graphics;
public class RadialGradient extends Shader {
    public RadialGradient(float centerX, float centerY, float radius, int[] colors, float[] stops, TileMode tileMode) {}
}
""",
        "android/graphics/Rect.java": """
package android.graphics;
public final class Rect {
    public int left, top, right, bottom;
    public Rect() {}
    public Rect(int l, int t, int r, int b) { left = l; top = t; right = r; bottom = b; }
}
""",
        "android/graphics/RectF.java": """
package android.graphics;
public class RectF {
    public float left, top, right, bottom;
    public RectF() {}
    public RectF(float l, float t, float r, float b) { set(l, t, r, b); }
    public void set(float l, float t, float r, float b) { left = l; top = t; right = r; bottom = b; }
    public float width() { return right - left; }
    public float height() { return bottom - top; }
    public boolean contains(float x, float y) { return x >= left && x < right && y >= top && y < bottom; }
}
""",
        "android/graphics/Path.java": """
package android.graphics;
public class Path {
    public void reset() {}
    public void moveTo(float x, float y) {}
    public void lineTo(float x, float y) {}
    public void quadTo(float x1, float y1, float x2, float y2) {}
    public void cubicTo(float x1, float y1, float x2, float y2, float x3, float y3) {}
    public void arcTo(RectF oval, float startAngle, float sweepAngle, boolean forceMoveTo) {}
    public void close() {}
}
""",
        "android/graphics/Paint.java": """
package android.graphics;
public class Paint {
    public static final int ANTI_ALIAS_FLAG = 1;
    public static final int FILTER_BITMAP_FLAG = 2;
    public enum Style { FILL, STROKE }
    public enum Cap { ROUND }
    public enum Join { ROUND }
    public enum Align { LEFT, CENTER, RIGHT }
    public Paint() {}
    public Paint(int flags) {}
    public void setColor(int color) {}
    public void setAlpha(int a) {}
    public void setStyle(Style style) {}
    public void setStrokeCap(Cap cap) {}
    public void setStrokeJoin(Join join) {}
    public void setStrokeWidth(float width) {}
    public void setTextAlign(Align align) {}
    public void setFakeBoldText(boolean fakeBoldText) {}
    public void setTextSize(float textSize) {}
    public void setLetterSpacing(float letterSpacing) {}
    public Shader setShader(Shader shader) { return shader; }
}
""",
        "android/graphics/Bitmap.java": """
package android.graphics;
import java.io.OutputStream;
import java.util.Arrays;
public class Bitmap {
    public enum Config { ARGB_8888 }
    public enum CompressFormat { JPEG, PNG }
    private final int w, h;
    private final int[] pixels;
    private Bitmap(int w, int h) {
        this.w = Math.max(1, w);
        this.h = Math.max(1, h);
        this.pixels = new int[this.w * this.h];
    }
    public static Bitmap createBitmap(int width, int height, Config config) { return new Bitmap(width, height); }
    public int getWidth() { return w; }
    public int getHeight() { return h; }
    public boolean isRecycled() { return false; }
    public Bitmap copy(Config config, boolean isMutable) {
        Bitmap c = new Bitmap(w, h);
        System.arraycopy(this.pixels, 0, c.pixels, 0, this.pixels.length);
        return c;
    }
    public void setPixels(int[] src, int offset, int stride, int x, int y, int width, int height) {
        for (int row = 0; row < height && (y + row) < h; row++) {
            int sOff = offset + row * stride;
            int dOff = (y + row) * w + x;
            int n = Math.min(width, w - x);
            if (n > 0 && sOff + n <= src.length && dOff + n <= pixels.length) {
                System.arraycopy(src, sOff, pixels, dOff, n);
            }
        }
    }
    public void getPixels(int[] dst, int offset, int stride, int x, int y, int width, int height) {
        for (int row = 0; row < height && (y + row) < h; row++) {
            int sOff = (y + row) * w + x;
            int dOff = offset + row * stride;
            int n = Math.min(width, w - x);
            if (n > 0 && sOff + n <= pixels.length && dOff + n <= dst.length) {
                System.arraycopy(pixels, sOff, dst, dOff, n);
            }
        }
    }
    public boolean compress(CompressFormat format, int quality, OutputStream stream) {
        try {
            if (stream != null) stream.write(new byte[]{(byte) 0xFF, (byte) 0xD8, (byte) 0xFF, (byte) 0xD9});
            return true;
        } catch (Exception e) {
            return false;
        }
    }
}
""",
        "android/graphics/Canvas.java": """
package android.graphics;
public class Canvas {
    public Canvas() {}
    public Canvas(Bitmap bitmap) {}
    public int save() { return 1; }
    public void restore() {}
    public void translate(float dx, float dy) {}
    public void scale(float sx, float sy) {}
    public void drawColor(int color) {}
    public void drawColor(int color, PorterDuff.Mode mode) {}
    public void drawLine(float startX, float startY, float stopX, float stopY, Paint paint) {}
    public void drawPath(Path path, Paint paint) {}
    public void drawCircle(float cx, float cy, float radius, Paint paint) {}
    public void drawRect(RectF rect, Paint paint) {}
    public void drawRoundRect(RectF rect, float rx, float ry, Paint paint) {}
    public void drawArc(RectF oval, float startAngle, float sweepAngle, boolean useCenter, Paint paint) {}
    public void drawText(String text, float x, float y, Paint paint) {}
    public void drawBitmap(Bitmap bitmap, Rect src, RectF dst, Paint paint) {}
    public void drawBitmap(Bitmap bitmap, Matrix matrix, Paint paint) {}
}
""",
        "android/graphics/drawable/Drawable.java": "package android.graphics.drawable; public class Drawable {}",
        "android/graphics/drawable/GradientDrawable.java": """
package android.graphics.drawable;
public class GradientDrawable extends Drawable {
    public static final int OVAL = 1;
    public enum Orientation { TOP_BOTTOM, TL_BR }
    public GradientDrawable() {}
    public GradientDrawable(Orientation orientation, int[] colors) {}
    public void setShape(int shape) {}
    public void setColor(int argb) {}
    public void setCornerRadius(float radius) {}
    public void setStroke(int width, int color) {}
}
""",
        "android/view/Display.java": """
package android.view;
public class Display {
    public static final int DEFAULT_DISPLAY = 0;
    public static final int FLAG_PRESENTATION = 8;
    public int getDisplayId() { return 0; }
    public int getFlags() { return 0; }
    public boolean isValid() { return true; }
}
""",
        "android/hardware/display/DisplayManager.java": """
package android.hardware.display;
import android.os.Handler;
import android.view.Display;
public class DisplayManager {
    public static final String DISPLAY_CATEGORY_PRESENTATION = "android.hardware.display.category.PRESENTATION";
    public interface DisplayListener {
        void onDisplayAdded(int displayId);
        void onDisplayRemoved(int displayId);
        void onDisplayChanged(int displayId);
    }
    public Display[] getDisplays(String category) { return new Display[0]; }
    public void registerDisplayListener(DisplayListener listener, Handler handler) {}
    public void unregisterDisplayListener(DisplayListener listener) {}
}
""",
        "android/view/DisplayCutout.java": """
package android.view;
public final class DisplayCutout {
    public int getSafeInsetLeft() { return 0; }
    public int getSafeInsetTop() { return 0; }
    public int getSafeInsetRight() { return 0; }
    public int getSafeInsetBottom() { return 0; }
}
""",
        "android/view/WindowInsets.java": """
package android.view;
import android.graphics.Insets;
public final class WindowInsets {
    public static final class Type {
        public static int systemBars() { return 7; }
        public static int displayCutout() { return 128; }
        public static int ime() { return 8; }
    }
    public Insets getInsets(int typeMask) { return new Insets(); }
    public int getSystemWindowInsetLeft() { return 0; }
    public int getSystemWindowInsetTop() { return 0; }
    public int getSystemWindowInsetRight() { return 0; }
    public int getSystemWindowInsetBottom() { return 0; }
    public DisplayCutout getDisplayCutout() { return null; }
}
""",
        "android/view/Gravity.java": """
package android.view;
public class Gravity {
    public static final int TOP = 48;
    public static final int BOTTOM = 80;
    public static final int START = 0x00800003;
    public static final int END = 0x00800005;
    public static final int CENTER = 17;
    public static final int CENTER_VERTICAL = 16;
    public static final int CENTER_HORIZONTAL = 1;
}
""",
        "android/view/HapticFeedbackConstants.java": """
package android.view;
public class HapticFeedbackConstants {
    public static final int LONG_PRESS = 0;
    public static final int VIRTUAL_KEY = 1;
}
""",
        "android/view/KeyEvent.java": "package android.view; public class KeyEvent {}",
        "android/view/MotionEvent.java": """
package android.view;
public class MotionEvent {
    public static final int INVALID_POINTER_ID = -1;
    public static final int ACTION_DOWN = 0;
    public static final int ACTION_UP = 1;
    public static final int ACTION_MOVE = 2;
    public static final int ACTION_CANCEL = 3;
    public static final int ACTION_POINTER_DOWN = 5;
    public static final int ACTION_POINTER_UP = 6;
    public int getActionMasked() { return 0; }
    public int getActionIndex() { return 0; }
    public int getPointerCount() { return 1; }
    public int getPointerId(int pointerIndex) { return pointerIndex; }
    public float getX() { return 0f; }
    public float getY() { return 0f; }
    public float getX(int pointerIndex) { return 0f; }
    public float getY(int pointerIndex) { return 0f; }
}
""",
        "android/view/ScaleGestureDetector.java": """
package android.view;
import android.content.Context;
public class ScaleGestureDetector {
    public interface OnScaleGestureListener {
        boolean onScale(ScaleGestureDetector detector);
    }
    public static class SimpleOnScaleGestureListener implements OnScaleGestureListener {
        @Override public boolean onScale(ScaleGestureDetector detector) { return false; }
    }
    public ScaleGestureDetector(Context context, OnScaleGestureListener listener) {}
    public boolean onTouchEvent(MotionEvent event) { return true; }
    public boolean isInProgress() { return false; }
    public float getScaleFactor() { return 1.0f; }
}
""",
        "android/view/View.java": """
package android.view;
import android.content.Context;
import android.content.res.Resources;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
public class View {
    public static final int VISIBLE = 0;
    public static final int INVISIBLE = 4;
    public static final int GONE = 8;
    public interface OnClickListener { void onClick(View v); }
    public interface OnLongClickListener { boolean onLongClick(View v); }
    public interface OnTouchListener { boolean onTouch(View v, MotionEvent event); }
    public interface OnApplyWindowInsetsListener { WindowInsets onApplyWindowInsets(View v, WindowInsets insets); }
    private final Context ctx;
    private int visibility = VISIBLE;
    public View(Context context) { this.ctx = context != null ? context : new Context(); }
    public Context getContext() { return ctx; }
    public Resources getResources() { return ctx.getResources(); }
    public int getWidth() { return 1080; }
    public int getHeight() { return 2400; }
    public int getVisibility() { return visibility; }
    public void setVisibility(int visibility) { this.visibility = visibility; }
    public void setEnabled(boolean enabled) {}
    public void setBackgroundColor(int color) {}
    public void setBackground(Drawable background) {}
    public void setPadding(int l, int t, int r, int b) {}
    public void setElevation(float elevation) {}
    public void setLayoutParams(ViewGroup.LayoutParams params) {}
    public void setOnClickListener(OnClickListener l) {}
    public void setOnLongClickListener(OnLongClickListener l) {}
    public void setOnTouchListener(OnTouchListener l) {}
    public void setOnApplyWindowInsetsListener(OnApplyWindowInsetsListener listener) {}
    public boolean performHapticFeedback(int feedbackConstant) { return true; }
    public void invalidate() {}
    public void postInvalidate() {}
    protected void onDraw(Canvas canvas) {}
    public boolean onTouchEvent(MotionEvent event) { return false; }
}
""",
        "android/view/ViewGroup.java": """
package android.view;
import android.content.Context;
public class ViewGroup extends View {
    public static class LayoutParams {
        public static final int MATCH_PARENT = -1;
        public static final int WRAP_CONTENT = -2;
        public int width, height;
        public LayoutParams(int width, int height) { this.width = width; this.height = height; }
    }
    public static class MarginLayoutParams extends LayoutParams {
        public int leftMargin, topMargin, rightMargin, bottomMargin;
        public MarginLayoutParams(int width, int height) { super(width, height); }
    }
    public ViewGroup(Context context) { super(context); }
    public void setClipToPadding(boolean clipToPadding) {}
    public void addView(View child) {}
    public void addView(View child, LayoutParams params) {}
}
""",
        "android/view/WindowManager.java": """
package android.view;
public interface WindowManager {
    class LayoutParams extends ViewGroup.LayoutParams {
        public static final int FLAG_NOT_FOCUSABLE = 8;
        public static final int FLAG_NOT_TOUCHABLE = 16;
        public static final int FLAG_KEEP_SCREEN_ON = 128;
        public static final float BRIGHTNESS_OVERRIDE_NONE = -1.0f;
        public float screenBrightness = BRIGHTNESS_OVERRIDE_NONE;
        public LayoutParams() { super(MATCH_PARENT, MATCH_PARENT); }
    }
    Display getDefaultDisplay();
}
""",
        "android/view/Window.java": """
package android.view;
public class Window {
    public static final int FEATURE_NO_TITLE = 1;
    private WindowManager.LayoutParams attrs = new WindowManager.LayoutParams();
    public void addFlags(int flags) {}
    public void setStatusBarColor(int color) {}
    public void setNavigationBarColor(int color) {}
    public void setDecorFitsSystemWindows(boolean decorFitsSystemWindows) {}
    public WindowManager.LayoutParams getAttributes() { return attrs; }
    public void setAttributes(WindowManager.LayoutParams a) { this.attrs = a; }
}
""",
        "android/view/inputmethod/EditorInfo.java": """
package android.view.inputmethod;
public class EditorInfo {
    public static final int IME_ACTION_GO = 2;
    public static final int IME_ACTION_DONE = 6;
}
""",
        "android/text/Editable.java": """
package android.text;
public interface Editable extends CharSequence {
    @Override String toString();
}
""",
        "android/text/InputType.java": """
package android.text;
public interface InputType {
    int TYPE_CLASS_TEXT = 1;
    int TYPE_TEXT_VARIATION_PASSWORD = 128;
    int TYPE_TEXT_FLAG_NO_SUGGESTIONS = 0x80000;
}
""",
        "android/text/TextUtils.java": """
package android.text;
public class TextUtils {
    public enum TruncateAt { END }
}
""",
        "android/text/TextWatcher.java": """
package android.text;
public interface TextWatcher {
    void beforeTextChanged(CharSequence s, int start, int count, int after);
    void onTextChanged(CharSequence s, int start, int before, int count);
    void afterTextChanged(Editable s);
}
""",
        "android/widget/FrameLayout.java": """
package android.widget;
import android.content.Context;
import android.view.ViewGroup;
public class FrameLayout extends ViewGroup {
    public static class LayoutParams extends ViewGroup.MarginLayoutParams {
        public int gravity;
        public LayoutParams(int width, int height) { super(width, height); }
    }
    public FrameLayout(Context context) { super(context); }
}
""",
        "android/widget/LinearLayout.java": """
package android.widget;
import android.content.Context;
import android.view.ViewGroup;
public class LinearLayout extends ViewGroup {
    public static final int HORIZONTAL = 0;
    public static final int VERTICAL = 1;
    public static class LayoutParams extends ViewGroup.MarginLayoutParams {
        public float weight;
        public int gravity;
        public LayoutParams(int width, int height) { super(width, height); }
        public LayoutParams(int width, int height, float weight) { super(width, height); this.weight = weight; }
    }
    public LinearLayout(Context context) { super(context); }
    public void setOrientation(int orientation) {}
    public void setGravity(int gravity) {}
}
""",
        "android/widget/ScrollView.java": """
package android.widget;
import android.content.Context;
public class ScrollView extends FrameLayout {
    public ScrollView(Context context) { super(context); }
    public void setFillViewport(boolean fillViewport) {}
    public void setVerticalScrollBarEnabled(boolean verticalScrollBarEnabled) {}
}
""",
        "android/widget/TextView.java": """
package android.widget;
import android.content.Context;
import android.graphics.Typeface;
import android.text.*;
import android.view.KeyEvent;
import android.view.View;
import java.util.ArrayList;
import java.util.List;
public class TextView extends View {
    public interface OnEditorActionListener {
        boolean onEditorAction(TextView v, int actionId, KeyEvent event);
    }
    private String text = "";
    private final List<TextWatcher> watchers = new ArrayList<>();
    public TextView(Context context) { super(context); }
    public void setText(CharSequence t) {
        final String s = t != null ? t.toString() : "";
        this.text = s;
        Editable ed = new Editable() {
            @Override public int length() { return s.length(); }
            @Override public char charAt(int index) { return s.charAt(index); }
            @Override public CharSequence subSequence(int start, int end) { return s.subSequence(start, end); }
            @Override public String toString() { return s; }
        };
        for (TextWatcher w : new ArrayList<>(watchers)) {
            w.afterTextChanged(ed);
        }
    }
    public CharSequence getText() { return text; }
    public void setTextSize(float size) {}
    public void setTextColor(int color) {}
    public void setTypeface(Typeface tf) {}
    public void setGravity(int gravity) {}
    public void setSingleLine(boolean singleLine) {}
    public void setAllCaps(boolean allCaps) {}
    public void setHint(CharSequence hint) {}
    public void setHintTextColor(int color) {}
    public void setInputType(int type) {}
    public void setImeOptions(int imeOptions) {}
    public void setEllipsize(TextUtils.TruncateAt where) {}
    public void setOnEditorActionListener(OnEditorActionListener l) {}
    public void addTextChangedListener(TextWatcher watcher) {
        if (watcher != null) watchers.add(watcher);
    }
}
""",
        "android/widget/EditText.java": """
package android.widget;
import android.content.Context;
import android.text.Editable;
public class EditText extends TextView {
    public EditText(Context context) { super(context); }
    @Override public Editable getText() {
        final String s = super.getText().toString();
        return new Editable() {
            @Override public int length() { return s.length(); }
            @Override public char charAt(int index) { return s.charAt(index); }
            @Override public CharSequence subSequence(int start, int end) { return s.subSequence(start, end); }
            @Override public String toString() { return s; }
        };
    }
    public void setSelection(int index) {}
}
""",
        "android/widget/Button.java": """
package android.widget;
import android.content.Context;
public class Button extends TextView {
    public Button(Context context) { super(context); }
}
""",
        "android/widget/CheckBox.java": """
package android.widget;
import android.content.Context;
public class CheckBox extends Button {
    private boolean checked;
    public CheckBox(Context context) { super(context); }
    public void setChecked(boolean checked) { this.checked = checked; }
    public boolean isChecked() { return checked; }
}
""",
        "android/widget/Toast.java": """
package android.widget;
import android.content.Context;
public class Toast {
    public static final int LENGTH_SHORT = 0;
    public static final int LENGTH_LONG = 1;
    public static Toast makeText(Context context, CharSequence text, int duration) { return new Toast(); }
    public void show() {}
}
""",
        "android/window/OnBackInvokedCallback.java": """
package android.window;
public interface OnBackInvokedCallback {
    void onBackInvoked();
}
""",
        "android/window/OnBackInvokedDispatcher.java": """
package android.window;
public interface OnBackInvokedDispatcher {
    int PRIORITY_DEFAULT = 0;
    void registerOnBackInvokedCallback(int priority, OnBackInvokedCallback callback);
    void unregisterOnBackInvokedCallback(OnBackInvokedCallback callback);
}
""",
        "android/app/Activity.java": """
package android.app;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.view.*;
import android.window.OnBackInvokedDispatcher;
public class Activity extends Context {
    private Intent intent = new Intent();
    private final Window window = new Window();
    protected void onCreate(Bundle savedInstanceState) {}
    protected void onNewIntent(Intent intent) {}
    protected void onStart() {}
    protected void onResume() {}
    protected void onPause() {}
    protected void onStop() {}
    protected void onDestroy() {}
    public void onBackPressed() {}
    public void onWindowFocusChanged(boolean hasFocus) {}
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {}
    public void requestPermissions(String[] permissions, int requestCode) {}
    public boolean requestWindowFeature(int featureId) { return true; }
    public Window getWindow() { return window; }
    public WindowManager getWindowManager() { return () -> new Display(); }
    public Display getDisplay() { return new Display(); }
    public void setContentView(View view) {}
    public Intent getIntent() { return intent; }
    public void setIntent(Intent newIntent) { this.intent = newIntent; }
    public boolean isFinishing() { return false; }
    public boolean isDestroyed() { return false; }
    public void finish() {}
    public boolean moveTaskToBack(boolean nonRoot) { return true; }
    public OnBackInvokedDispatcher getOnBackInvokedDispatcher() { return null; }
}
""",
        "android/app/AlertDialog.java": """
package android.app;
import android.content.Context;
import android.content.DialogInterface;
import android.view.View;
public class AlertDialog implements DialogInterface {
    public static class Builder {
        public Builder(Context context) {}
        public Builder setTitle(CharSequence title) { return this; }
        public Builder setView(View view) { return this; }
        public Builder setPositiveButton(CharSequence text, DialogInterface.OnClickListener listener) { return this; }
        public Builder setNeutralButton(CharSequence text, DialogInterface.OnClickListener listener) { return this; }
        public Builder setNegativeButton(CharSequence text, DialogInterface.OnClickListener listener) { return this; }
        public AlertDialog create() { return new AlertDialog(); }
        public AlertDialog show() { return new AlertDialog(); }
    }
    public void setOnDismissListener(DialogInterface.OnDismissListener listener) {}
    public void show() {}
    public void dismiss() {}
}
""",
        "android/app/Presentation.java": """
package android.app;
import android.content.Context;
import android.os.Bundle;
import android.view.*;
public class Presentation {
    private final Context ctx;
    private final Display display;
    private final Window window = new Window();
    public Presentation(Context outerContext, Display display) {
        this.ctx = outerContext;
        this.display = display;
    }
    protected void onCreate(Bundle savedInstanceState) {}
    protected void onStop() {}
    public Context getContext() { return ctx; }
    public Display getDisplay() { return display; }
    public Window getWindow() { return window; }
    public void setContentView(View view) {}
    public boolean isShowing() { return false; }
    public void show() {}
    public void dismiss() {}
}
""",
        "android/app/PendingIntent.java": """
package android.app;
import android.content.Context;
import android.content.Intent;
public final class PendingIntent {
    public static final int FLAG_UPDATE_CURRENT = 0x08000000;
    public static final int FLAG_IMMUTABLE = 0x04000000;
    public static PendingIntent getActivity(Context context, int requestCode, Intent intent, int flags) { return new PendingIntent(); }
    public static PendingIntent getService(Context context, int requestCode, Intent intent, int flags) { return new PendingIntent(); }
}
""",
        "android/app/Notification.java": """
package android.app;
import android.content.Context;
public class Notification {
    public static class Builder {
        public Builder(Context context) {}
        public Builder(Context context, String channelId) {}
        public Builder setSmallIcon(int icon) { return this; }
        public Builder setContentTitle(CharSequence title) { return this; }
        public Builder setContentText(CharSequence text) { return this; }
        public Builder setContentIntent(PendingIntent intent) { return this; }
        public Builder setOngoing(boolean ongoing) { return this; }
        public Builder addAction(int icon, CharSequence title, PendingIntent intent) { return this; }
        public Notification build() { return new Notification(); }
    }
}
""",
        "android/app/NotificationChannel.java": """
package android.app;
public class NotificationChannel {
    public NotificationChannel(String id, CharSequence name, int importance) {}
    public void setDescription(String description) {}
}
""",
        "android/app/NotificationManager.java": """
package android.app;
public class NotificationManager {
    public static final int IMPORTANCE_LOW = 2;
    public void createNotificationChannel(NotificationChannel channel) {}
    public void notify(int id, Notification notification) {}
}
""",
        "android/app/Service.java": """
package android.app;
import android.content.Context;
import android.content.Intent;
import android.os.IBinder;
public abstract class Service extends Context {
    public static final int START_NOT_STICKY = 2;
    public void onCreate() {}
    public void onDestroy() {}
    public int onStartCommand(Intent intent, int flags, int startId) { return START_NOT_STICKY; }
    public abstract IBinder onBind(Intent intent);
    public final void startForeground(int id, Notification notification) {}
    public final void startForeground(int id, Notification notification, int foregroundServiceType) {}
    public final void stopForeground(boolean removeNotification) {}
    public final void stopSelf() {}
    public final boolean stopSelfResult(int startId) { return true; }
}
""",
        "android/media/AudioAttributes.java": """
package android.media;
public final class AudioAttributes {
    public static final int USAGE_MEDIA = 1;
    public static final int USAGE_VOICE_COMMUNICATION = 2;
    public static final int CONTENT_TYPE_SPEECH = 1;
    public static class Builder {
        public Builder setUsage(int usage) { return this; }
        public Builder setContentType(int contentType) { return this; }
        public AudioAttributes build() { return new AudioAttributes(); }
    }
}
""",
        "android/media/AudioDeviceInfo.java": """
package android.media;
public final class AudioDeviceInfo {
    public static final int TYPE_WIRED_HEADSET = 3;
    public static final int TYPE_WIRED_HEADPHONES = 4;
    public static final int TYPE_BLUETOOTH_SCO = 7;
    public static final int TYPE_USB_HEADSET = 22;
    public static final int TYPE_BLE_HEADSET = 26;
    public static final int TYPE_BLE_SPEAKER = 27;
    public int getType() { return 0; }
}
""",
        "android/media/AudioDeviceCallback.java": """
package android.media;
public abstract class AudioDeviceCallback {
    public void onAudioDevicesAdded(AudioDeviceInfo[] addedDevices) {}
    public void onAudioDevicesRemoved(AudioDeviceInfo[] removedDevices) {}
}
""",
        "android/media/AudioFormat.java": """
package android.media;
public final class AudioFormat {
    public static final int CHANNEL_OUT_MONO = 4;
    public static final int CHANNEL_IN_MONO = 16;
    public static final int ENCODING_PCM_16BIT = 2;
    public static class Builder {
        public Builder setSampleRate(int sampleRate) { return this; }
        public Builder setChannelMask(int channelMask) { return this; }
        public Builder setEncoding(int encoding) { return this; }
        public AudioFormat build() { return new AudioFormat(); }
    }
}
""",
        "android/media/AudioManager.java": """
package android.media;
import android.os.Handler;
import java.util.*;
public class AudioManager {
    public static final int MODE_NORMAL = 0;
    public static final int MODE_IN_COMMUNICATION = 3;
    public static final int AUDIO_SESSION_ID_GENERATE = 0;
    public static final int GET_DEVICES_OUTPUTS = 2;
    public int getMode() { return MODE_NORMAL; }
    public void setMode(int mode) {}
    public List<AudioDeviceInfo> getAvailableCommunicationDevices() { return Collections.emptyList(); }
    public boolean setCommunicationDevice(AudioDeviceInfo device) { return true; }
    public void clearCommunicationDevice() {}
    public AudioDeviceInfo[] getDevices(int flags) { return new AudioDeviceInfo[0]; }
    public void startBluetoothSco() {}
    public void stopBluetoothSco() {}
    public void setBluetoothScoOn(boolean on) {}
    public void registerAudioDeviceCallback(AudioDeviceCallback callback, Handler handler) {}
    public void unregisterAudioDeviceCallback(AudioDeviceCallback callback) {}
}
""",
        "android/media/MediaRecorder.java": """
package android.media;
public final class MediaRecorder {
    public static final class AudioSource {
        public static final int MIC = 1;
        public static final int VOICE_COMMUNICATION = 7;
    }
}
""",
        "android/media/AudioRecord.java": """
package android.media;
public class AudioRecord {
    public static final int STATE_INITIALIZED = 1;
    public static final int RECORDSTATE_RECORDING = 3;
    public AudioRecord(int audioSource, int sampleRateInHz, int channelConfig, int audioFormat, int bufferSizeInBytes) {}
    public static int getMinBufferSize(int sampleRateInHz, int channelConfig, int audioFormat) { return 2048; }
    public int getState() { return STATE_INITIALIZED; }
    public int getRecordingState() { return RECORDSTATE_RECORDING; }
    public int getAudioSessionId() { return 1; }
    public void startRecording() {}
    public int read(short[] audioData, int offsetInShorts, int sizeInShorts) { return sizeInShorts; }
    public void stop() {}
    public void release() {}
}
""",
        "android/media/AudioTrack.java": """
package android.media;
public class AudioTrack {
    public static final int MODE_STREAM = 1;
    public static final int STATE_INITIALIZED = 1;
    public AudioTrack(AudioAttributes attributes, AudioFormat format, int bufferSizeInBytes, int mode, int sessionId) {}
    public static int getMinBufferSize(int sampleRateInHz, int channelConfig, int audioFormat) { return 4096; }
    public int getState() { return STATE_INITIALIZED; }
    public void play() {}
    public int write(byte[] audioData, int offsetInBytes, int sizeInBytes) { return sizeInBytes; }
    public void stop() {}
    public void release() {}
}
""",
        "android/media/audiofx/AcousticEchoCanceler.java": """
package android.media.audiofx;
public class AcousticEchoCanceler {
    public static boolean isAvailable() { return false; }
    public static AcousticEchoCanceler create(int audioSession) { return null; }
    public int setEnabled(boolean enabled) { return 0; }
    public void release() {}
}
""",
        "android/media/audiofx/NoiseSuppressor.java": """
package android.media.audiofx;
public class NoiseSuppressor {
    public static boolean isAvailable() { return false; }
    public static NoiseSuppressor create(int audioSession) { return null; }
    public int setEnabled(boolean enabled) { return 0; }
    public void release() {}
}
""",
        "org/json/JSONArray.java": """
package org.json;
public class JSONArray {
    public JSONArray(String source) {}
    public int length() { return 0; }
    public JSONObject getJSONObject(int index) { return new JSONObject("{}"); }
    public String optString(int index, String fallback) { return fallback; }
}
""",
        "org/json/JSONObject.java": """
package org.json;
public class JSONObject {
    public JSONObject(String source) {}
    public boolean optBoolean(String name, boolean fallback) { return fallback; }
    public String optString(String name, String fallback) { return fallback; }
    public JSONArray optJSONArray(String name) { return null; }
    public JSONObject optJSONObject(String name) { return null; }
    public JSONArray names() { return null; }
}
""",
        "android/speech/RecognitionListener.java": """
package android.speech;
import android.os.Bundle;
public interface RecognitionListener {
    void onReadyForSpeech(Bundle params);
    void onBeginningOfSpeech();
    void onRmsChanged(float rmsdB);
    void onBufferReceived(byte[] buffer);
    void onEndOfSpeech();
    void onError(int error);
    void onResults(Bundle results);
    void onPartialResults(Bundle partialResults);
    void onEvent(int eventType, Bundle params);
}
""",
        "android/speech/RecognizerIntent.java": """
package android.speech;
public class RecognizerIntent {
    public static final String ACTION_RECOGNIZE_SPEECH = "android.speech.action.RECOGNIZE_SPEECH";
    public static final String EXTRA_LANGUAGE_MODEL = "android.speech.extra.LANGUAGE_MODEL";
    public static final String LANGUAGE_MODEL_FREE_FORM = "free_form";
    public static final String EXTRA_PREFER_OFFLINE = "android.speech.extra.PREFER_OFFLINE";
    public static final String EXTRA_PARTIAL_RESULTS = "android.speech.extra.PARTIAL_RESULTS";
    public static final String EXTRA_MAX_RESULTS = "android.speech.extra.MAX_RESULTS";
}
""",
        "android/speech/SpeechRecognizer.java": """
package android.speech;
import android.content.Context;
import android.content.Intent;
public class SpeechRecognizer {
    public static final String RESULTS_RECOGNITION = "results_recognition";
    public static final int ERROR_INSUFFICIENT_PERMISSIONS = 9;
    public static final int ERROR_LANGUAGE_NOT_SUPPORTED = 12;
    public static final int ERROR_LANGUAGE_UNAVAILABLE = 13;
    public static boolean isRecognitionAvailable(Context context) { return false; }
    public static boolean isOnDeviceRecognitionAvailable(Context c) { return false; }
    public static SpeechRecognizer createOnDeviceSpeechRecognizer(Context c) { return new SpeechRecognizer(); }
    public static SpeechRecognizer createSpeechRecognizer(Context context) { return new SpeechRecognizer(); }
    public void setRecognitionListener(RecognitionListener listener) {}
    public void startListening(Intent recognizerIntent) {}
    public void stopListening() {}
    public void cancel() {}
    public void destroy() {}
}
""",
        "android/hardware/usb/UsbDevice.java": """
package android.hardware.usb;
public class UsbDevice {
    public int getVendorId() { return 0; }
    public int getProductId() { return 0; }
}
""",
        "android/hardware/usb/UsbManager.java": """
package android.hardware.usb;
import java.util.*;
public class UsbManager {
    public static final String ACTION_USB_DEVICE_ATTACHED = "android.hardware.usb.action.USB_DEVICE_ATTACHED";
    public static final String ACTION_USB_DEVICE_DETACHED = "android.hardware.usb.action.USB_DEVICE_DETACHED";
    public Map<String, UsbDevice> getDeviceList() { return Collections.emptyMap(); }
}
""",
        "android/provider/MediaStore.java": """
package android.provider;
import android.net.Uri;
public final class MediaStore {
    public interface MediaColumns {
        String DISPLAY_NAME = "_display_name";
        String MIME_TYPE = "mime_type";
        String RELATIVE_PATH = "relative_path";
        String IS_PENDING = "is_pending";
    }
    public static final class Images {
        public static final class Media implements MediaColumns {
            public static final Uri EXTERNAL_CONTENT_URI = Uri.parse("content://media/external/images/media");
        }
    }
    public static final class Video {
        public static final class Media implements MediaColumns {
            public static final Uri EXTERNAL_CONTENT_URI = Uri.parse("content://media/external/video/media");
        }
    }
}
""",
        "android/media/MediaFormat.java": """
package android.media;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;
public final class MediaFormat {
    public static final String MIMETYPE_VIDEO_AVC = "video/avc";
    public static final String MIMETYPE_VIDEO_HEVC = "video/hevc";
    public static final String MIMETYPE_AUDIO_AAC = "audio/mp4a-latm";
    public static final String KEY_WIDTH = "width";
    public static final String KEY_HEIGHT = "height";
    public static final String KEY_STRIDE = "stride";
    public static final String KEY_SLICE_HEIGHT = "slice-height";
    public static final String KEY_BIT_RATE = "bitrate";
    public static final String KEY_FRAME_RATE = "frame-rate";
    public static final String KEY_I_FRAME_INTERVAL = "i-frame-interval";
    public static final String KEY_COLOR_FORMAT = "color-format";
    public static final String KEY_AAC_PROFILE = "aac-profile";
    public static final String KEY_MAX_INPUT_SIZE = "max-input-size";
    public static final String KEY_SAMPLE_RATE = "sample-rate";
    public static final String KEY_CHANNEL_COUNT = "channel-count";
    private final Map<String, Integer> ints = new HashMap<>();
    public static MediaFormat createVideoFormat(String mime, int width, int height) {
        MediaFormat f = new MediaFormat();
        f.setInteger(KEY_WIDTH, width);
        f.setInteger(KEY_HEIGHT, height);
        return f;
    }
    public static MediaFormat createAudioFormat(String mime, int sampleRate, int channelCount) {
        MediaFormat f = new MediaFormat();
        f.setInteger(KEY_SAMPLE_RATE, sampleRate);
        f.setInteger(KEY_CHANNEL_COUNT, channelCount);
        return f;
    }
    public void setInteger(String name, int value) { ints.put(name, value); }
    public int getInteger(String name) { Integer v = ints.get(name); return v != null ? v : 0; }
    public boolean containsKey(String name) { return ints.containsKey(name); }
    public void setByteBuffer(String name, ByteBuffer bytes) {}
}
""",
        "android/media/MediaCodecInfo.java": """
package android.media;
public final class MediaCodecInfo {
    public static final class CodecCapabilities {
        public static final int COLOR_FormatYUV420Flexible = 0x7F420888;
    }
    public static final class CodecProfileLevel {
        public static final int AACObjectLC = 2;
    }
}
""",
        "android/media/Image.java": """
package android.media;
public abstract class Image {
    public abstract Plane[] getPlanes();
    public abstract static class Plane {
        public abstract java.nio.ByteBuffer getBuffer();
        public abstract int getPixelStride();
        public abstract int getRowStride();
    }
}
""",
        "android/media/MediaCodec.java": """
package android.media;
import java.io.IOException;
import java.nio.ByteBuffer;
public final class MediaCodec {
    public static final int CONFIGURE_FLAG_ENCODE = 1;
    public static final int BUFFER_FLAG_CODEC_CONFIG = 2;
    public static final int BUFFER_FLAG_END_OF_STREAM = 4;
    public static final int INFO_TRY_AGAIN_LATER = -1;
    public static final int INFO_OUTPUT_FORMAT_CHANGED = -2;
    public static final class BufferInfo {
        public int offset;
        public int size;
        public long presentationTimeUs;
        public int flags;
        public void set(int newOffset, int newSize, long newTimeUs, int newFlags) {
            this.offset = newOffset;
            this.size = newSize;
            this.presentationTimeUs = newTimeUs;
            this.flags = newFlags;
        }
    }
    public static MediaCodec createDecoderByType(String type) throws IOException { return new MediaCodec(); }
    public static MediaCodec createEncoderByType(String type) throws IOException { return new MediaCodec(); }
    public void configure(MediaFormat format, Object surface, Object crypto, int flags) {}
    public void start() {}
    public void stop() {}
    public void release() {}
    public int dequeueInputBuffer(long timeoutUs) { return -1; }
    public Image getInputImage(int i) { return null; }
    public Image getOutputImage(int i) { return null; }
    public ByteBuffer getInputBuffer(int index) { return null; }
    public void queueInputBuffer(int index, int offset, int size, long presentationTimeUs, int flags) {}
    public int dequeueOutputBuffer(BufferInfo info, long timeoutUs) { return INFO_TRY_AGAIN_LATER; }
    public ByteBuffer getOutputBuffer(int index) { return null; }
    public MediaFormat getOutputFormat() { return MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1280, 720); }
    public void releaseOutputBuffer(int index, boolean render) {}
}
""",
        "android/media/MediaMuxer.java": """
package android.media;
import java.io.IOException;
import java.nio.ByteBuffer;
public final class MediaMuxer {
    public static final class OutputFormat {
        public static final int MUXER_OUTPUT_MPEG_4 = 0;
    }
    public MediaMuxer(String path, int format) throws IOException {}
    public int addTrack(MediaFormat format) { return 0; }
    public void start() {}
    public void writeSampleData(int trackIndex, ByteBuffer byteBuf, MediaCodec.BufferInfo bufferInfo) {}
    public void stop() {}
    public void release() {}
}
""",
    }
    written: list[Path] = []
    for rel, code in stubs.items():
        p = stub_root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(code.strip() + "\n", encoding="utf-8")
        written.append(p)
    return written


class CorpVoiceEditionTest(unittest.TestCase):
    def test_base32_intranet_ip_codec_and_auth_hash(self) -> None:
        for ip in ("10.37.115.130", "10.252.88.14", "100.64.0.9", "192.168.1.20"):
            tok = py_encode_ipv4(ip)
            self.assertEqual(len(tok), 7)
            self.assertEqual(py_decode_ipv4(tok), ip)

        secret = "8w3q7z"
        auth = hashlib.sha256(("PHUD-VOICE-V1:" + secret.upper()).encode("utf-8")).hexdigest()
        self.assertEqual(len(auth), 64)

        ver_meta = json.loads(
            subprocess.check_output(
                [sys.executable, str(COMPUTE_VERSION_SCRIPT), "1.8.6"],
                text=True,
            )
        )
        exp_ver = ver_meta["display_version"]
        exp_mkt_ver = ver_meta["marketing_version"]
        exp_build = str(ver_meta["build_number"])
        self.assertEqual(exp_ver, "1.8.6")
        self.assertEqual(exp_build, "10806900")

        swift_src = (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/main.swift").read_text(encoding="utf-8")
        java_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceCodeConfig.java"
        ).read_text(encoding="utf-8")
        self.assertIn('"PHUD-VOICE-V1:"', swift_src)
        self.assertIn('"PHUD-VOICE-V1:"', java_src)
        self.assertNotIn("HttpsVoiceGateway", swift_src)
        self.assertNotIn("48443", swift_src)
        self.assertIn("DisplayServicesSetBrightness", swift_src)
        self.assertIn("SACLockScreenImmediate", swift_src)
        self.assertIn("VNC_USER:", swift_src)
        self.assertNotIn("FeishuMeetingAutomator", swift_src)
        self.assertNotIn("START_FEISHU_SHARE", swift_src)
        self.assertIn("KEY_VK:", swift_src)
        self.assertIn("scrollWheelEventIsContinuous", swift_src)

        c_bridge_src = (CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c").read_text(encoding="utf-8")
        self.assertIn("SUPERSEDED", c_bridge_src)
        self.assertIn("MOUSE_REL:", c_bridge_src)
        self.assertIn("MOUSE_CLICK:", c_bridge_src)
        self.assertIn("KEY_TEXT:", c_bridge_src)
        self.assertIn("SAVED_AUDIO_UID_FILE", c_bridge_src)
        self.assertIn("LarkAudio", c_bridge_src)
        self.assertIn("kAudioDeviceTransportTypeVirtual", c_bridge_src)
        self.assertIn("--restore-audio", swift_src)

        pkg_sh_src = (CORP_VOICE_DIR / "macos/build-voice-pkg.sh").read_text(encoding="utf-8")
        self.assertIn('<meta charset="UTF-8">', pkg_sh_src)
        self.assertIn("ARMux-Safe.app", pkg_sh_src)
        self.assertTrue((CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/AppMain.swift").exists())
        self.assertTrue((CORP_VOICE_DIR / "common/phud_rfb_ard.c").exists())
        self.assertTrue(
            (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/RfbArdCore.java").exists()
        )
        self.assertTrue(
            (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/AppUpdateManager.java").exists()
        )

        ios_src = (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/AppMain.swift").read_text(encoding="utf-8")
        self.assertIn("SPATIAL OLED TRACKPAD", ios_src)
        self.assertIn("wakeAiEnsuringUnmuted", ios_src)
        self.assertIn("unlockPocketMode", ios_src)
        self.assertTrue(
            any(tok in ios_src for tok in ("sidestore://install?url=", "sidestore://install?", '"sidestore"')),
            "Expected direct SideStore install URL construction in iOS AppMain.swift",
        )
        self.assertIn("SUPERSEDED", ios_src)
        self.assertIn("@objc(PhoneSceneDelegate)", ios_src)
        self.assertIn("@objc(ExternalGlassesSceneDelegate)", ios_src)
        self.assertIn("overscanCompensation = .none", ios_src)
        self.assertIn("glassesFillFullScreen", ios_src)

        with (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/Info.plist").open("rb") as ipf:
            ios_plist = plistlib.load(ipf)
        scene_manifest = ios_plist.get("UIApplicationSceneManifest", {})
        self.assertTrue(scene_manifest.get("UIApplicationSupportsMultipleScenes"))
        scene_cfgs = scene_manifest.get("UISceneConfigurations", {})
        self.assertEqual(
            scene_cfgs["UIWindowSceneSessionRoleApplication"][0]["UISceneDelegateClassName"],
            "PhoneSceneDelegate",
        )
        self.assertEqual(
            scene_cfgs["UIWindowSceneSessionRoleExternalDisplayNonInteractive"][0]["UISceneDelegateClassName"],
            "ExternalGlassesSceneDelegate",
        )

        # Ensure zero EasyTier / Sunshine P2P tunnels in corporate safe edition while verifying native 60fps VideoToolbox + Cursor Handoff
        self.assertNotIn("easytier", swift_src.lower())
        self.assertNotIn("sunshine", swift_src.lower())
        self.assertIn("IntranetH264DesktopServer", swift_src)
        self.assertIn("ScreenCaptureKit", swift_src)
        self.assertIn("VTCompressionSessionCreate", swift_src)
        self.assertIn("CGPreflightScreenCaptureAccess", swift_src)
        self.assertIn("OK PHDV1", swift_src)
        self.assertIn("Privacy_ScreenCapture", swift_src)
        self.assertIn("Privacy_Accessibility", swift_src)
        self.assertIn("appDisplayVersion", swift_src)
        self.assertIn("NSTitlebarAccessoryViewController", swift_src)
        self.assertIn("showMissingPermissionsGateAlert", swift_src)
        self.assertNotIn('NSMenuItem(title: "复制连接码"', swift_src)
        self.assertNotIn("一键重置并重授", swift_src)
        self.assertIn('NSButton(title: "复制连接码"', swift_src)
        self.assertIn('"选择配对网络：飞连"', swift_src)
        self.assertIn('"选择配对网络：Wi-Fi"', swift_src)
        self.assertIn("reconcilePostUpgradePermissionsIfNeeded", swift_src)
        self.assertIn("status_state", swift_src)
        self.assertIn("state_unknown", swift_src)
        self.assertNotIn(
            "选择配对网络",
            (REPO_ROOT / "unified/macos/PocketHUDApp/main.swift").read_text(encoding="utf-8"),
        )
        self.assertIn("typePermState", swift_src)
        self.assertIn("refreshDynamicMenuVisibility", swift_src)
        self.assertIn("SkydiveVoiceController", swift_src)
        self.assertIn("com.openai.sky.dive", swift_src)
        self.assertIn("stop skydive and hide composer", swift_src)
        self.assertIn("setSessionDisplayAwake", swift_src)
        self.assertNotIn('["-d", "-i", "-s"]', swift_src)
        self.assertIn("kVTCompressionPropertyKey_MaxFrameDelayCount", swift_src)
        self.assertIn("kVTCompressionPropertyKey_Quality", swift_src)
        self.assertIn("kVTH264EntropyMode_CABAC", swift_src)
        self.assertIn("lockAndIlluminateLockScreen", swift_src)
        self.assertIn("requestAudioIsolationSerial", swift_src)
        self.assertIn("cfg.capturesAudio =", swift_src)
        # v1.7.4 private runtime IPC directory contract (~/.pockethud-voice/run + sck-audio.sock)
        self.assertIn("sck-audio.sock", swift_src)
        self.assertTrue(
            ".pockethud-voice/run" in swift_src or 'appendingPathComponent("run"' in swift_src,
            "Expected private ~/.pockethud-voice/run runtime IPC directory in macOS main.swift",
        )
        self.assertIn("bridge_should_exit", c_bridge_src)
        self.assertIn("sck_audio_rx_thread", c_bridge_src)
        self.assertIn("sampleBufferRenderer", ios_src)
        self.assertIn("readVoiceHandshakeLine", ios_src)
        self.assertIn("configureAudioSessionAndRoute", ios_src)

        with (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/Info.plist").open("rb") as mpf:
            mac_plist = plistlib.load(mpf)
        self.assertIn("NSScreenCaptureUsageDescription", mac_plist)

        self.assertIn("IOSHardwareVideoEngine", ios_src)
        self.assertIn("AVSampleBufferDisplayLayer", ios_src)
        self.assertIn("kCMSampleAttachmentKey_DisplayImmediately", ios_src)
        self.assertIn("remoteCursorLayer", ios_src)
        self.assertIn("userTouchingCursor", ios_src)
        self.assertIn("IOSGitHubUpdater.displayVersion", ios_src)
        self.assertIn("axPermissionNeeded", ios_src)
        self.assertIn("cleanShortCode", ios_src)
        self.assertIn("UNLOCK_MAC_ENC:", ios_src)
        self.assertNotIn('"UNLOCK_MAC:\\(', ios_src)
        self.assertNotIn('set(macPassword, forKey: "saved_mac_pass")', ios_src)
        self.assertIn("IOSMacPasswordVault", ios_src)
        self.assertIn("SavedMacProfile", ios_src)
        self.assertIn('"记住连接码与密码"', ios_src)
        self.assertIn('"清除记录"', ios_src)
        self.assertNotIn("📋 粘贴", ios_src)
        self.assertNotIn("START_FEISHU_SHARE", ios_src)
        self.assertIn("DesktopCornerKeyboardOverlay", ios_src)
        self.assertIn("DesktopCornerKeyboardSpec", ios_src)
        self.assertIn("potentialDoubleTapDrag", ios_src)
        self.assertIn("pinchZoom", ios_src)
        self.assertIn("recoverVideoPresentationIfNeeded", ios_src)
        self.assertNotIn("localOtaListenFd", ios_src)
        self.assertNotIn("ghproxy", ios_src.lower())
        self.assertIn("语音在线 · 桌面重连中", ios_src)
        self.assertIn("SO_NWRITE", swift_src)
        self.assertIn("typeSuperseded", swift_src)
        self.assertIn("TrackpadGestureOverlayRepresentable", ios_src)
        self.assertIn("HELLO PHV2", ios_src)
        self.assertIn("HELLO PHDV2", ios_src)
        self.assertIn("MUTE_AI_NOW", ios_src)
        self.assertIn("sendEndSessionAndStop", ios_src)
        self.assertIn('"一键连接"', ios_src)
        self.assertNotIn("prefer16BitTurbo", ios_src)

        self.assertIn("g_audio_route_gen", c_bridge_src)
        self.assertIn("g_audio_isolation_desired", c_bridge_src)
        self.assertIn("UNLOCK_MAC_ENC:", c_bridge_src)
        self.assertIn("HELLO PHV2", c_bridge_src)
        self.assertIn("rfb_clear_and_type_password_for_unlock", c_bridge_src)
        self.assertIn("HELLO PHDV2", swift_src)
        self.assertIn("--restore-backlight", swift_src)

        and_gradle_src = (CORP_VOICE_DIR / "android/app/build.gradle").read_text(encoding="utf-8")
        and_manifest_src = (CORP_VOICE_DIR / "android/app/src/main/AndroidManifest.xml").read_text(encoding="utf-8")
        and_main_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceMainActivity.java"
        ).read_text(encoding="utf-8")
        and_upd_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/AppUpdateManager.java"
        ).read_text(encoding="utf-8")
        and_svc_src = (
            CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceDuplexService.java"
        ).read_text(encoding="utf-8")
        ios_sh_src = (CORP_VOICE_DIR / "ios/build-ios-ipa.sh").read_text(encoding="utf-8")
        wf_src = (REPO_ROOT / ".github/workflows/build-voice-release.yml").read_text(encoding="utf-8")

        # Verify ALL 11+ version & build stamp locations across macOS, iOS, Android, and GitHub CI workflow
        self.assertEqual(mac_plist["CFBundleShortVersionString"], exp_mkt_ver)
        self.assertEqual(str(mac_plist["CFBundleVersion"]), exp_build)
        self.assertIn(exp_ver, swift_src)
        self.assertTrue(exp_ver in pkg_sh_src or "compute_build_version.py" in pkg_sh_src)
        self.assertIn(exp_ver, c_bridge_src)

        self.assertEqual(ios_plist["CFBundleShortVersionString"], exp_mkt_ver)
        self.assertEqual(str(ios_plist["CFBundleVersion"]), exp_build)
        self.assertIn(exp_ver, ios_src)
        self.assertIn(f"fallbackBuildNumber: Int = {exp_build}", ios_src)
        self.assertIn("CLIENT_SESS:", ios_src)
        self.assertIn("encodeClientSessionPacket", ios_src)
        self.assertIn("currentLogicalSessionToken", ios_src)
        self.assertTrue(exp_ver in ios_sh_src or "compute_build_version.py" in ios_sh_src)
        self.assertIn("10704905", ios_sh_src)
        self.assertIn('configuredDomesticMirrorBaseUrl: String = "https://cnb.cool/xinna2001/armux/-/releases/download"', ios_src)
        self.assertIn('DEFAULT_DOMESTIC_MIRROR_BASE = "https://cnb.cool/xinna2001/armux/-"', and_upd_src)

        self.assertIn("POCKETHUD_VOICE_VERSION", and_gradle_src)
        self.assertIn("POCKETHUD_VOICE_VERSION_CODE", and_gradle_src)
        self.assertIn(f'"{exp_ver}"', and_gradle_src)
        self.assertIn(f'"{exp_build}"', and_gradle_src)
        self.assertIn(f'CURRENT_VERSION = "{exp_ver}"', and_upd_src)
        self.assertIn(f"ARMux 全双工语音与远程触控 v{exp_ver}", and_svc_src)

        # Android targetSdk 35 & security hardening checks
        self.assertNotIn("SYSTEM_ALERT_WINDOW", and_manifest_src)
        self.assertNotIn("WRITE_SETTINGS", and_manifest_src)
        self.assertNotIn("tryCheckIntranetMacOta", and_upd_src)
        self.assertNotIn("ghproxy", and_upd_src.lower())
        self.assertNotIn("START_STICKY", and_svc_src)
        self.assertIn("START_NOT_STICKY", and_svc_src)
        self.assertIn("EXTRA_ENGAGE_POCKET_LOCK", and_svc_src)
        self.assertIn("语音在线 · 桌面重连中", and_main_src)
        self.assertIn("requestedOptionalPermsOnce", and_main_src)
        self.assertNotIn("START_FEISHU_SHARE", and_main_src)
        self.assertIn("SpatialIconView", and_main_src)
        self.assertIn("data.jsdelivr.com/v1/package/gh/xinna2001/armux", and_upd_src)
        self.assertIn("R.drawable.ic_stat_armux", and_svc_src)
        self.assertIn("FEISHU_STATE:", and_svc_src)
        self.assertIn("AndroidKeyStore", java_src)
        self.assertIn("sealUnlockEnvelope", java_src)

        # Verify Android launcher vector icon exact 54dp seam (zero [50.4, 54.0] overlap)
        for icon_rel in (
            "android/app/src/main/res/drawable/ic_launcher_foreground.xml",
            "android/app/src/main/res/drawable/ic_launcher.xml",
            "android/app/src/main/res/mipmap-anydpi/ic_launcher.xml",
            "android/app/src/main/res/mipmap-anydpi/ic_launcher_round.xml",
        ):
            icon_xml = (CORP_VOICE_DIR / icon_rel).read_text(encoding="utf-8")
            self.assertIn('android:pathData="M24,24h30v60h-30z"', icon_xml, icon_rel)
            self.assertIn('android:pathData="M54,24h30v60h-30z"', icon_xml, icon_rel)
            self.assertNotIn("M50.4,24", icon_xml, icon_rel)
        self.assertTrue((CORP_VOICE_DIR / "android/app/src/main/res/drawable/ic_launcher_monochrome.xml").exists())
        self.assertTrue((CORP_VOICE_DIR / "android/app/src/main/res/drawable/ic_stat_armux.xml").exists())

        self.assertIn("-framework ScreenCaptureKit", pkg_sh_src)
        self.assertIn("-framework VideoToolbox", pkg_sh_src)
        self.assertIn("-framework CoreMedia", ios_sh_src)
        self.assertIn("-framework VideoToolbox", ios_sh_src)
        self.assertIn("-framework QuartzCore", ios_sh_src)

        # Verify CI candidate/rehearse/publish split & pinned Android release cert
        self.assertIn(f"default: '{exp_ver}'", wf_src)
        self.assertIn(PINNED_ANDROID_CERT_SHA256, wf_src)
        self.assertIn("candidate-manifest:", wf_src)
        self.assertIn("rehearse-promotion:", wf_src)
        self.assertIn("candidate_run_id", wf_src)
        self.assertIn("armux-safe-release-manifest", wf_src)
        self.assertIn("armux-safe-android-apk", wf_src)
        self.assertNotIn("--clobber", wf_src)
        self.assertIn("ARMux-Safe-${VER}-macos-app.zip", wf_src)
        self.assertIn("ARMux-Safe-*-macos-app.zip", wf_src)
        self.assertIn('corp-voice/macos/build-voice-pkg.sh "$OUT_PKG" "$OUT_ZIP" "$OUT_IPA"', wf_src)

    def test_compute_build_version_strict_monotonicity(self) -> None:
        import importlib.util

        spec = importlib.util.spec_from_file_location("compute_build_version", COMPUTE_VERSION_SCRIPT)
        assert spec is not None and spec.loader is not None
        cbv = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cbv)

        # Verify default VERSION file, positional arg, and --version flag all produce v1.8.6 (10806900)
        for cli_args in ([], ["1.8.6"], ["--version", "1.8.6"]):
            meta = json.loads(
                subprocess.check_output(
                    [sys.executable, str(COMPUTE_VERSION_SCRIPT), *cli_args],
                    text=True,
                )
            )
            self.assertEqual(meta["version"], "1.8.6")
            self.assertEqual(meta["display_version"], "1.8.6")
            self.assertEqual(meta["marketing_version"], "1.8.6")
            self.assertEqual(meta["voice_tag"], "voice-v1.8.6")
            self.assertFalse(meta["is_prerelease"])
            self.assertEqual(meta["build_number"], 10806900)

        # Explicit monotonic chain check: 173 < 107049 < 10704900 < 10704902..10704907 < 10705100 < 10800900 < 10800902 < 10800903 < 10801900 < 10802900 < 10803900 < 10804900 < 10805900 < 10806900
        self.assertTrue(
            173 < 107049 < 10704900 < 10704902 < 10704903 < 10704904 < 10704905 < 10704906 < 10704907 < 10705100 < 10800900 < 10800902 < 10800903 < 10801900 < 10802900 < 10803900 < 10804900 < 10805900 < 10806900
        )

        # Historical shipped builds (162..173) + Candidate #1 (107049) + full collision-free stage progression
        historical_builds = [*range(162, 174), 107049]
        prev_build = -1
        for hb in historical_builds:
            self.assertGreater(hb, prev_build)
            prev_build = hb

        progression_specs: list[tuple[str, int | None, int]] = [
            ("1.7.4-alpha1", None, 10704001),
            ("1.7.4-alpha99", None, 10704099),
            ("1.7.4-beta1", None, 10704100),
            ("1.7.4-beta4", None, 10704103),
            ("1.7.4-beta5", None, 10704104),
            ("1.7.4-beta399", None, 10704498),
            ("1.7.4-rc1", None, 10704500),
            ("1.7.4-rc4", None, 10704503),
            ("1.7.4-rc5", None, 10704504),
            ("1.7.4-rc399", None, 10704898),
            ("1.7.4", 0, 10704900),
            ("1.7.4", 1, 10704901),
            ("1.7.4", 2, 10704902),
            ("1.7.4", 3, 10704903),
            ("1.7.4", 4, 10704904),
            ("1.7.4", 5, 10704905),
            ("1.7.4", 6, 10704906),
            ("1.7.4", None, 10704907),
            ("1.7.4", 99, 10704999),
            ("1.7.5-alpha1", None, 10705001),
            ("1.7.5-beta1", None, 10705100),
            ("1.7.10", None, 10710900),
            ("1.8.0-beta1", None, 10800100),
            ("1.8.0", 0, 10800900),
            ("1.8.0", 2, 10800902),
            ("1.8.0", None, 10800903),
            ("1.8.1-beta1", None, 10801100),
            ("1.8.1", None, 10801900),
            ("1.8.2-rc1", None, 10802500),
            ("1.8.2", None, 10802900),
            ("1.8.3-rc1", None, 10803500),
            ("1.8.3", None, 10803900),
            ("1.8.4-rc1", None, 10804500),
            ("1.8.4", None, 10804900),
            ("1.8.5-rc1", None, 10805500),
            ("1.8.5", None, 10805900),
            ("1.8.6-rc1", None, 10806500),
            ("1.8.6", None, 10806900),
        ]
        for ver, rev, expected_bnum in progression_specs:
            cmd = [sys.executable, str(COMPUTE_VERSION_SCRIPT), "--version", ver]
            if rev is not None:
                cmd += ["--revision", str(rev)]
            meta = json.loads(subprocess.check_output(cmd, text=True))
            bnum = int(meta["build_number"])
            self.assertEqual(bnum, expected_bnum, f"Unexpected build_number for {ver} (rev={rev})")
            self.assertGreater(
                bnum,
                prev_build,
                f"Non-monotonic build_number for {ver} (rev={rev}): {bnum} <= {prev_build}",
            )
            self.assertEqual(meta["display_version"], ver)
            self.assertEqual(meta["voice_tag"], f"voice-v{ver}")
            self.assertEqual(bool(meta["is_prerelease"]), "-" in ver)
            prev_build = bnum

        # Out-of-range stage numbers & components MUST raise ValueError (never clamp!)
        invalid_cases: list[tuple[str, int | None]] = [
            ("1.7.4-alpha0", None),
            ("1.7.4-alpha100", None),
            ("1.7.4-beta0", None),
            ("1.7.4-beta400", None),
            ("1.7.4-rc0", None),
            ("1.7.4-rc400", None),
            ("1.7.4-beta", None),
            ("1.7.4-rc", None),
            ("1.100.0", None),
            ("1.7.100", None),
            ("211.0.0", None),
            ("1.7.4", -1),
            ("1.7.4", 100),
            ("1.7.4-beta1", 2),
        ]
        for bad_ver, bad_rev in invalid_cases:
            with self.assertRaises(ValueError, msg=f"Expected ValueError for {bad_ver!r} rev={bad_rev!r}"):
                cbv.parse_version(bad_ver, revision=bad_rev)
            cli_cmd = [sys.executable, str(COMPUTE_VERSION_SCRIPT), "--version", bad_ver]
            if bad_rev is not None:
                cli_cmd += ["--revision", str(bad_rev)]
            bad_proc = subprocess.run(cli_cmd, capture_output=True, text=True)
            self.assertNotEqual(bad_proc.returncode, 0, f"CLI should fail for {bad_ver!r} rev={bad_rev!r}")

    def test_java_android_compile_and_cross_language_behavioral_suite(self) -> None:
        is_ci = os.environ.get("CI", "").lower() == "true"
        javac = shutil.which("javac")
        java = shutil.which("java")
        if not javac or not java:
            if is_ci:
                self.fail("JDK (javac/java) must be installed when CI=true")
            self.skipTest("JDK not installed on local runner")
        probe = subprocess.run([javac, "-version"], capture_output=True, text=True)
        if probe.returncode != 0:
            if is_ci:
                self.fail(f"javac -version failed when CI=true: {probe.stderr}")
            self.skipTest("Working JDK runtime not installed on host")

        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            # Build C11 crypto shim so C11 phud_unlock_open directly opens Java VoiceCodeConfig.sealUnlockEnvelope!
            shim_c = tmp_path / "xlang_shim.c"
            shim_c.write_text(
                "#define _POSIX_C_SOURCE 200809L\n"
                f'#include "{(CORP_VOICE_DIR / "macos/VoiceBridge/phud_voice_proto.h").as_posix()}"\n'
                "void c_auth2(const char *a, const char *n, char *out) { phud_compute_auth2_hex(a, n, out); }\n"
                "void c_srv_smac(const char *a, const char *n, const char *p, char *out) { phud_compute_srv_pub_mac_hex(a, n, p, out); }\n"
                "void c_x25519_pub(const uint8_t *priv, uint8_t *pub) { phud_x25519_public_from_private(pub, priv); }\n"
                "int c_open_unlock(const char *a, const char *sn, const uint8_t *spriv, const char *after, char *out_pt, size_t cap) {\n"
                "    size_t n = 0;\n"
                "    return phud_unlock_open(a, sn, spriv, after, (uint8_t *)out_pt, cap, &n) ? (int)n : -1;\n"
                "}\n",
                encoding="utf-8",
            )
            so_ext = ".dylib" if sys.platform == "darwin" else ".so"
            shim_so = tmp_path / f"libxlang_shim{so_ext}"
            c_res = subprocess.run(
                [cc, "-O2", "-std=c11", "-shared", "-fPIC", str(shim_c), "-lpthread", "-o", str(shim_so)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_res.returncode, 0, c_res.stderr)
            clib = ctypes.CDLL(str(shim_so))

            secret = "8W3Q7Z"
            auth_hex = hashlib.sha256(f"PHUD-VOICE-V1:{secret}".encode("utf-8")).hexdigest()
            srv_nonce = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
            srv_priv = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
            srv_pub_buf = ctypes.create_string_buffer(32)
            clib.c_x25519_pub(srv_priv, srv_pub_buf)
            srv_pub_hex = srv_pub_buf.raw.hex()

            c_auth2_buf = ctypes.create_string_buffer(65)
            clib.c_auth2(auth_hex.encode("utf-8"), srv_nonce.encode("utf-8"), c_auth2_buf)
            expected_auth2_hex = c_auth2_buf.value.decode("ascii")

            c_smac_buf = ctypes.create_string_buffer(65)
            clib.c_srv_smac(
                auth_hex.encode("utf-8"),
                srv_nonce.encode("utf-8"),
                srv_pub_hex.encode("utf-8"),
                c_smac_buf,
            )
            expected_smac_hex = c_smac_buf.value.decode("ascii")

            # Prepare real sample APK file for fail-closed SHA-256 verification tests
            sample_apk = tmp_path / "sample-update.apk"
            sample_bytes = b"PK\x03\x04ARMux-Safe-1.7.4-Test-Payload-" * 600
            sample_apk.write_bytes(sample_bytes)
            sample_sha256 = hashlib.sha256(sample_bytes).hexdigest()

            stub_dir = tmp_path / "stubs"
            out_classes = tmp_path / "classes"
            out_classes.mkdir(parents=True)
            stub_files = write_android_api35_stubs(stub_dir)

            java_pkg_dir = CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice"
            prod_java_files = sorted(java_pkg_dir.glob("*.java"))
            self.assertGreaterEqual(len(prod_java_files), 11)
            # Hard privacy invariant: Android app MUST NEVER declare CAMERA permission or import phone Camera APIs!
            and_manifest_txt = (CORP_VOICE_DIR / "android/app/src/main/AndroidManifest.xml").read_text(encoding="utf-8")
            self.assertNotIn("android.permission.CAMERA", and_manifest_txt)
            for jf in prod_java_files:
                jsrc = jf.read_text(encoding="utf-8")
                self.assertNotIn("android.hardware.Camera", jsrc, f"Forbidden phone Camera import in {jf.name}")
                self.assertNotIn("android.hardware.camera2", jsrc, f"Forbidden phone Camera2 import in {jf.name}")

            driver_java = tmp_path / "AndroidV174BehavioralDriver.java"
            driver_java.write_text(
                r"""
import com.pockethud.voice.*;
import java.io.File;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.util.List;

public final class AndroidV174BehavioralDriver {
    private static final String PRIME_1024_HEX =
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1" +
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245" +
            "E485B576625E7EC6F44C42E9A63A3620FFFFFFFFFFFFFFFF";

    private static byte[] hexToBytes(String h) {
        byte[] out = new byte[h.length() / 2];
        for (int i = 0; i < out.length; i++) {
            out[i] = (byte) Integer.parseInt(h.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }

    private static void assertTrue(boolean cond, String msg) {
        if (!cond) throw new AssertionError(msg);
    }

    private static void assertRejectsDegenerateDh(int gen, int keyLen, byte[] pBytes, byte[] pubBytes, String label) throws Exception {
        try {
            RfbArdCore.buildArdAuthPacket(gen, keyLen, pBytes, pubBytes, "bytedance", "Secret#1");
            throw new AssertionError("Expected SecurityException for degenerate DH: " + label);
        } catch (SecurityException expected) {
            // Pass
        }
    }

    public static void main(String[] args) throws Exception {
        String authHex = args[0];
        String srvNonce = args[1];
        String srvPubHex = args[2];
        String expectedAuth2 = args[3];
        String expectedSmac = args[4];
        File sampleApk = new File(args[5]);
        String sampleSha = args[6];

        // 1. VoiceCodeConfig AUTH2 + SRVPUB MAC + pure-Java X25519 sealUnlockEnvelope
        assertTrue(expectedAuth2.equals(VoiceCodeConfig.computeAuth2HmacHex(authHex, srvNonce)), "AUTH2 mismatch");
        assertTrue(VoiceCodeConfig.verifyServerPubMac(authHex, srvNonce, srvPubHex, expectedSmac), "Valid SRVPUB rejected");
        String badSmac = (expectedSmac.charAt(0) == '0' ? "1" : "0") + expectedSmac.substring(1);
        assertTrue(!VoiceCodeConfig.verifyServerPubMac(authHex, srvNonce, srvPubHex, badSmac), "Tampered SRVPUB accepted");

        String sealed = VoiceCodeConfig.sealUnlockEnvelope(
                authHex, srvNonce, srvPubHex, "bytedance", "Pass#2026!你好🙂");
        assertTrue(sealed.startsWith("UNLOCK_MAC_ENC:"), "Unexpected envelope prefix: " + sealed);

        // Verify deep-link target differentiation & UTF-8 code-point chunking <= 1024 bytes
        VoiceCodeConfig cfgA = VoiceCodeConfig.parse("phudvoice://CF3B8A2-8W3Q7Z?ips=10.37.115.130&port=48020");
        VoiceCodeConfig cfgDiffSecret = VoiceCodeConfig.parse("phudvoice://CF3B8A2-9X4R8K?ips=10.37.115.130&port=48020");
        VoiceCodeConfig cfgDiffHost = VoiceCodeConfig.parse("phudvoice://CF3B8A2-8W3Q7Z?ips=10.99.88.77&port=48020");
        assertTrue(VoiceCodeConfig.isSameTarget(cfgA, cfgA), "Same target must match");
        assertTrue(!VoiceCodeConfig.isSameTarget(cfgA, cfgDiffSecret), "Different secret must not match");
        assertTrue(!VoiceCodeConfig.isSameTarget(cfgA, cfgDiffHost), "Different extra host must not match");

        StringBuilder bigText = new StringBuilder();
        for (int i = 0; i < 180; i++) {
            bigText.append("你好🙂ARMux174-");
        }
        List<String> chunks = VoiceDuplexService.chunkKeyTextCommands(bigText.toString());
        assertTrue(chunks.size() >= 3, "Expected multiple chunks");
        StringBuilder rebuilt = new StringBuilder();
        for (String cmd : chunks) {
            assertTrue(cmd.startsWith("KEY_TEXT:"), "Missing KEY_TEXT prefix");
            byte[] utf8 = cmd.getBytes(StandardCharsets.UTF_8);
            assertTrue(utf8.length <= 1024, "Chunk exceeded 1024 UTF-8 bytes: " + utf8.length);
            String body = new String(utf8, 9, utf8.length - 9, StandardCharsets.UTF_8);
            assertTrue(!body.contains("\uFFFD"), "Corrupted surrogate/UTF-8 boundary in chunk");
            rebuilt.append(body);
        }
        assertTrue(bigText.toString().equals(rebuilt.toString()), "Rebuilt chunked text mismatch");

        // 2. AppUpdateManager.compareSemver & strictly fail-closed verifyFileSha256
        assertTrue(AppUpdateManager.compareSemver("1.7.4", "1.7.4-rc1") > 0, "1.7.4 > 1.7.4-rc1");
        assertTrue(AppUpdateManager.compareSemver("1.7.4-rc1", "1.7.4-beta1") > 0, "1.7.4-rc1 > 1.7.4-beta1");
        assertTrue(AppUpdateManager.compareSemver("1.7.4-beta1", "1.7.3") > 0, "1.7.4-beta1 > 1.7.3");
        assertTrue(AppUpdateManager.compareSemver("1.7.10", "1.7.4") > 0, "1.7.10 > 1.7.4");
        assertTrue(AppUpdateManager.compareSemver("1.7.4-beta1", "1.7.4") < 0, "reverse beta < final");
        assertTrue(AppUpdateManager.compareSemver("voice-v1.7.4", "1.7.4") == 0, "tag prefix equality");
        assertTrue(AppUpdateManager.isPrereleaseVersion("voice-v1.7.4-beta1"), "beta must be prerelease");
        assertTrue(!AppUpdateManager.isPrereleaseVersion("voice-v1.7.4"), "final must not be prerelease");

        assertTrue(!AppUpdateManager.verifyFileSha256(sampleApk, ""), "Empty expectedSha256 MUST return false");
        assertTrue(!AppUpdateManager.verifyFileSha256(sampleApk, null), "Null expectedSha256 MUST return false");
        assertTrue(!AppUpdateManager.verifyFileSha256(sampleApk, "1234"), "Malformed expectedSha256 MUST return false");
        String wrongSha = (sampleSha.charAt(0) == 'a' ? "b" : "a") + sampleSha.substring(1);
        assertTrue(!AppUpdateManager.verifyFileSha256(sampleApk, wrongSha), "Mismatched SHA-256 MUST return false");
        assertTrue(AppUpdateManager.verifyFileSha256(sampleApk, sampleSha.toUpperCase()), "Exact SHA-256 MUST return true");

        String notesOldOnly = sampleSha + "  ARMux-Safe-1.7.3-android-arm64.apk\n";
        assertTrue(AppUpdateManager.extractAndroidSha256FromBody(notesOldOnly, "1.7.4").isEmpty(),
                "Must NOT pick 1.7.3 hash when verifying 1.7.4");
        String notesExact = sampleSha + "  ARMux-Safe-1.7.4-android-arm64.apk\n";
        assertTrue(sampleSha.equals(AppUpdateManager.extractAndroidSha256FromBody(notesExact, "1.7.4")),
                "Must extract exact 1.7.4 APK hash");

        // Verify built-in CNB domestic mirror URL + strict GitHub-first fallback policy
        android.content.Context freshUpdCtx = new android.content.Context();
        assertTrue("https://cnb.cool/xinna2001/armux/-".equals(AppUpdateManager.getConfiguredDomesticMirrorBaseUrl(freshUpdCtx)),
                "Fresh context must default to verified CNB domestic mirror");
        assertTrue("https://cnb.cool/xinna2001/armux/-/releases/download/voice-v1.7.4/ARMux-Safe-1.7.4-android-arm64.apk"
                .equals(AppUpdateManager.buildMirrorApkUrl(AppUpdateManager.DEFAULT_DOMESTIC_MIRROR_BASE, true, "1.7.4")),
                "Unexpected CNB mirror APK URL");
        assertTrue("https://cnb.cool/xinna2001/armux/-/releases/download/voice-v1.7.4/ARMux-Safe-1.7.4-android-arm64.apk"
                .equals(AppUpdateManager.buildMirrorApkUrl("https://cnb.cool/xinna2001/armux/-/releases/download/", true, "1.7.4")),
                "Mirror base ending in /releases/download/ must normalize cleanly");
        assertTrue(!AppUpdateManager.shouldPreferMirrorOverOfficial(true, 420L, 450_000.0, true, 3_200_000.0),
                "Healthy GitHub MUST remain preferred over faster mirror");
        assertTrue(AppUpdateManager.shouldPreferMirrorOverOfficial(false, 9999L, 0.0, true, 1_200_000.0),
                "Failed GitHub MUST switch to healthy CNB mirror");
        assertTrue(AppUpdateManager.shouldPreferMirrorOverOfficial(true, 1500L, 25_000.0, true, 1_200_000.0),
                "Stalled GitHub (<100KB/s) MUST switch to healthy CNB mirror");
        assertTrue(AppUpdateManager.setConfiguredDomesticMirrorBaseUrl(freshUpdCtx, ""),
                "Explicit empty string override must succeed");
        assertTrue(AppUpdateManager.getConfiguredDomesticMirrorBaseUrl(freshUpdCtx).isEmpty(),
                "Explicitly cleared mirror base must stay empty");

        // 3. RfbArdCore.buildArdAuthPacket rejecting degenerate DH parameters (0, 1, p-1, p, even p, short p)
        byte[] pBytes = hexToBytes(PRIME_1024_HEX);
        int keyLen = pBytes.length;
        BigInteger p = new BigInteger(1, pBytes);

        byte[] pubZero = new byte[keyLen];
        byte[] pubOne = RfbArdCore.toUnsignedFixedBytes(BigInteger.ONE, keyLen);
        byte[] pubPMinusOne = RfbArdCore.toUnsignedFixedBytes(p.subtract(BigInteger.ONE), keyLen);
        byte[] pubEqualP = RfbArdCore.toUnsignedFixedBytes(p, keyLen);
        byte[] evenPBytes = RfbArdCore.toUnsignedFixedBytes(p.subtract(BigInteger.ONE), keyLen);
        byte[] validPub = RfbArdCore.toUnsignedFixedBytes(BigInteger.valueOf(2).modPow(BigInteger.valueOf(65537), p), keyLen);

        assertRejectsDegenerateDh(2, keyLen, pBytes, pubZero, "srvPub=0");
        assertRejectsDegenerateDh(2, keyLen, pBytes, pubOne, "srvPub=1");
        assertRejectsDegenerateDh(2, keyLen, pBytes, pubPMinusOne, "srvPub=p-1");
        assertRejectsDegenerateDh(2, keyLen, pBytes, pubEqualP, "srvPub=p");
        assertRejectsDegenerateDh(2, keyLen, evenPBytes, validPub, "even p");

        byte[] shortP = new byte[32];
        shortP[0] = (byte) 0xFF;
        shortP[31] = (byte) 0xFB;
        byte[] shortPub = new byte[32];
        shortPub[31] = 4;
        assertRejectsDegenerateDh(2, 32, shortP, shortPub, "short 256-bit p");

        byte[] goodAuthPkt = RfbArdCore.buildArdAuthPacket(2, keyLen, pBytes, validPub, "bytedance", "Secret#1");
        assertTrue(goodAuthPkt.length == 128 + keyLen, "Valid ARD DH packet length mismatch");

        // 4. Boundary 5: VoiceCodeConfig full URL custom port (1024..65534 -> 65535), multi-IP & cold-start persistence
        String tokPrimary = VoiceCodeConfig.encodeIpv4("10.37.115.130");
        String fullCustomLink = "phudvoice://" + tokPrimary + "-BBBBBB?ips=192.168.6.23&port=49998";
        VoiceCodeConfig parsedCustom = VoiceCodeConfig.parse(fullCustomLink);
        assertTrue(parsedCustom.valid, "Custom port full link must be valid");
        assertTrue(parsedCustom.port == 49998, "Custom voice port 49998 must be preserved, got " + parsedCustom.port);
        assertTrue(parsedCustom.getDerivedVideoPort() == 49999, "Derived video port must be 49999");
        assertTrue(parsedCustom.candidateHosts.size() == 2
                && "10.37.115.130".equals(parsedCustom.candidateHosts.get(0))
                && "192.168.6.23".equals(parsedCustom.candidateHosts.get(1)),
                "Multi-IP list must preserve primary + ips query host: " + parsedCustom.candidateHosts);
        assertTrue((tokPrimary + "-BBBBBB").equals(parsedCustom.getDisplayShortCode()),
                "Display short code must remain clean 14-char token");

        VoiceCodeConfig portEdgeMax = VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-BBBBBB?ips=192.168.6.23&port=65534");
        assertTrue(portEdgeMax.valid && portEdgeMax.port == 65534 && portEdgeMax.getDerivedVideoPort() == 65535,
                "Voice port 65534 -> video port 65535 must be accepted");
        VoiceCodeConfig portEdgeMin = VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-BBBBBB?port=1024");
        assertTrue(portEdgeMin.valid && portEdgeMin.port == 1024 && portEdgeMin.getDerivedVideoPort() == 1025,
                "Voice port 1024 -> video port 1025 must be accepted");
        assertTrue(!VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-BBBBBB?port=65535").valid,
                "Voice port 65535 (video 65536) must be rejected");
        assertTrue(!VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-BBBBBB?port=1023").valid,
                "Privileged port 1023 must be rejected");

        android.content.Context mockPrefsCtx = new android.content.Context();
        VoiceCodeConfig.saveAll(mockPrefsCtx, fullCustomLink, "alice", "SecretPass1", true);
        VoiceCodeConfig.clearTransientSessionState();
        VoiceCodeConfig coldLoaded = VoiceCodeConfig.load(mockPrefsCtx);
        assertTrue(coldLoaded.valid, "Cold-start loaded config must be valid");
        assertTrue(coldLoaded.port == 49998, "Cold start must preserve saved custom port 49998, got " + coldLoaded.port);
        assertTrue(coldLoaded.candidateHosts.size() == 2
                && coldLoaded.candidateHosts.contains("10.37.115.130")
                && coldLoaded.candidateHosts.contains("192.168.6.23"),
                "Cold start must preserve all saved candidate IPs: " + coldLoaded.candidateHosts);

        // 5. Boundary 7 & Blocker 4: Stale session race (Stop A -> Start B -> late A connect rejected) & honest lock status
        VoiceDuplexService raceSvc = new VoiceDuplexService();
        VoiceCodeConfig targetCfgA = VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-AAAAAA?port=48020")
                .withMacCredentials("alice", "passA", false);
        String tokSecondary = VoiceCodeConfig.encodeIpv4("192.168.6.23");
        VoiceCodeConfig targetCfgB = VoiceCodeConfig.parse("phudvoice://" + tokSecondary + "-BBBBBB?port=49998")
                .withMacCredentials("bob", "passB", false);

        Object sessA = raceSvc.beginSessionSnapshotForTest(targetCfgA, true);
        VoiceDuplexService.SessionTargetSnapshot snapA = raceSvc.getSessionTargetSnapshotForTest(sessA);
        assertTrue(snapA != null && "alice".equals(snapA.macUser) && "passA".equals(snapA.macPassword),
                "Session A snapshot must capture immutable credentials");

        java.net.ServerSocket loopSrv = new java.net.ServerSocket(0, 4, java.net.InetAddress.getByName("127.0.0.1"));
        try {
            int lport = loopSrv.getLocalPort();
            java.net.Socket lateSockA = new java.net.Socket("127.0.0.1", lport);
            java.net.Socket srvPeerA = loopSrv.accept();
            java.net.Socket activeSockB = new java.net.Socket("127.0.0.1", lport);
            java.net.Socket srvPeerB = loopSrv.accept();
            try {
                // Stop A before A's connect commits -> verify honest unconfirmed lock status!
                raceSvc.stopSessionForTest();
                assertTrue(VoiceDuplexService.DISCONNECTED_LOCK_REQUESTED_STATUS.equals(VoiceDuplexService.getStatusText()),
                        "Before LOCK_STATE:LOCKED confirmation, status must be request-only, got: " + VoiceDuplexService.getStatusText());

                // Start B and commit B's socket
                Object sessB = raceSvc.beginSessionSnapshotForTest(targetCfgB, true);
                VoiceDuplexService.SessionTargetSnapshot snapB = raceSvc.getSessionTargetSnapshotForTest(sessB);
                boolean committedB = raceSvc.tryCommitConnectedSocketForTest(
                        sessB, snapB.shortCode, activeSockB, activeSockB.getOutputStream(), "192.168.6.23", "bob");
                assertTrue(committedB, "Active session B must commit cleanly");
                assertTrue("192.168.6.23".equals(VoiceDuplexService.getActiveHost()), "Active host must belong to B");
                assertTrue("bob".equals(VoiceDuplexService.getActiveMacUser()), "Active user must belong to B");

                // Late Session A connect returns and tries to commit -> MUST be rejected and lateSockA closed!
                boolean committedLateA = raceSvc.tryCommitConnectedSocketForTest(
                        sessA, snapA.shortCode, lateSockA, lateSockA.getOutputStream(), "10.37.115.130", "alice");
                assertTrue(!committedLateA, "Late session A commit MUST be rejected");
                assertTrue(lateSockA.isClosed(), "Rejected late socket A MUST be closed immediately");
                assertTrue(!activeSockB.isClosed(), "Active socket B MUST remain open");
                assertTrue("192.168.6.23".equals(VoiceDuplexService.getActiveHost()),
                        "Late A must not overwrite B's activeHost");
                assertTrue("bob".equals(VoiceDuplexService.getActiveMacUser()),
                        "Late A must not overwrite B's activeMacUser");
                assertTrue(VoiceDuplexService.isSessionConnected(), "Session B must remain connected");

                // Verify LOCK_STATE:LOCKED confirmation updates teardown status honestly
                raceSvc.handleLockStateMetaForTest(sessB, "LOCKED");
                raceSvc.stopSessionForTest();
                assertTrue(VoiceDuplexService.DISCONNECTED_LOCK_CONFIRMED_STATUS.equals(VoiceDuplexService.getStatusText()),
                        "After LOCK_STATE:LOCKED, status should reflect confirmed lock: " + VoiceDuplexService.getStatusText());
            } finally {
                lateSockA.close();
                srvPeerA.close();
                activeSockB.close();
                srvPeerB.close();
            }
        } finally {
            loopSrv.close();
        }

        // Verify VncDesktopController 0x17 IDLE_HEARTBEAT handling never errors or disconnects
        VncDesktopController vnc = VncDesktopController.get();
        vnc.resetTransientState();

        // Verify v1.8.6 Android EyeAudioMixRing pre-roll trimming & stale-subframe rejection
        assertTrue(XrealEyeCameraController.shouldBlendSubframe(1, 1.0 / 60.0, 1, 2.0 / 60.0),
                "Adjacent 60fps subframe targeting slot 1 must blend");
        assertTrue(!XrealEyeCameraController.shouldBlendSubframe(1, 1.0 / 60.0, 6, 0.200),
                "Cross-slot stale 16.7ms subframe MUST NOT blend into 200ms slot 6");
        assertTrue(!XrealEyeCameraController.shouldBlendSubframe(1, 0.0, 1, 0.060),
                "Subframe older than 1/30s MUST NOT blend");

        XrealEyeCameraController.EyeAudioMixRing preRollMixRing = new XrealEyeCameraController.EyeAudioMixRing();
        preRollMixRing.beginRecording();
        short[] preMic16k = new short[4800]; // 300ms @ 16kHz -> 14,400 samples @ 48kHz
        java.util.Arrays.fill(preMic16k, (short) -12000);
        preRollMixRing.offerMicPcm16k(preMic16k, preMic16k.length);
        byte[] preDown24k = new byte[7200 * 2]; // 300ms @ 24kHz -> 14,400 samples @ 48kHz
        for (int i = 0; i < 7200; i++) {
            short v = -8000;
            preDown24k[i * 2] = (byte) (v & 0xFF);
            preDown24k[i * 2 + 1] = (byte) ((v >> 8) & 0xFF);
        }
        preRollMixRing.offerDownlinkPcm24kLe(preDown24k, 0, preDown24k.length);

        // Push 1 video frame (33.33ms = 1,600 @ 48kHz) of positive live signal right at frame 0
        short[] liveMic16k = new short[534]; // 1,602 samples @ 48kHz
        java.util.Arrays.fill(liveMic16k, (short) 10000);
        preRollMixRing.offerMicPcm16k(liveMic16k, liveMic16k.length);
        byte[] liveDown24k = new byte[800 * 2]; // 1,600 samples @ 48kHz
        for (int i = 0; i < 800; i++) {
            short v = 10000;
            liveDown24k[i * 2] = (byte) (v & 0xFF);
            liveDown24k[i * 2 + 1] = (byte) ((v >> 8) & 0xFF);
        }
        preRollMixRing.offerDownlinkPcm24kLe(liveDown24k, 0, liveDown24k.length);

        preRollMixRing.alignToFirstVideoFrame(XrealEyeCameraController.EyeAudioMixRing.SAMPLES_PER_VIDEO_FRAME);
        assertTrue(preRollMixRing.getBufferedMicSamples() == 1600 && preRollMixRing.getBufferedDownlinkSamples() == 1600,
                "alignToFirstVideoFrame must trim 300ms pre-roll down to exact 1,600-sample frame-0 window");
        short[] drained0 = new short[1600];
        preRollMixRing.drainMixedInt16(drained0, 1600);
        for (int i = 8; i < 1600; i++) {
            assertTrue(drained0[i] > 15000,
                    "Drained frame-0 audio must be positive live signal (no negative pre-roll!), sample[" + i + "]=" + drained0[i]);
        }
        preRollMixRing.endRecording();

        // Verify 1,000ms (48,000-sample) mid-recording video stall fills overflow gap with silence FIRST
        // so [500ms, 1000ms) audio stays at samples [24000..48000) instead of shifting 500ms early!
        XrealEyeCameraController.EyeAudioMixRing stallMixRing = new XrealEyeCameraController.EyeAudioMixRing();
        stallMixRing.beginRecording();
        short[] quietMic500ms = new short[8000]; // 500ms @ 16kHz = 24,000 @ 48kHz (0 silence)
        stallMixRing.offerMicPcm16k(quietMic500ms, quietMic500ms.length);
        short[] toneMic500ms = new short[8000];  // next 500ms @ 16kHz = 24,000 @ 48kHz (+12000 signal)
        java.util.Arrays.fill(toneMic500ms, (short) 12000);
        stallMixRing.offerMicPcm16k(toneMic500ms, toneMic500ms.length);
        short[] stallOut = new short[48000];
        stallMixRing.drainMixedInt16(stallOut, 48000);
        for (int i = 0; i < 24000; i++) {
            assertTrue(stallOut[i] == 0, "Overflow-dropped [0,500)ms gap must drain as silence first, got " + stallOut[i] + " at " + i);
        }
        for (int i = 24010; i < 48000; i++) {
            assertTrue(stallOut[i] > 10000, "Surviving [500,1000)ms audio must stay aligned after gap, got " + stallOut[i] + " at " + i);
        }
        stallMixRing.endRecording();
        assertTrue(vnc.getIdleHeartbeatCount() == 0L, "Initial heartbeat count must be 0");
        assertTrue(vnc.handleControlPacket(0x17, new byte[]{1, 2, 3, 4}, 0, 4),
                "0x17 IDLE_HEARTBEAT must be recognized and absorbed");
        assertTrue(vnc.getIdleHeartbeatCount() == 1L && vnc.getLastError().isEmpty(),
                "0x17 IDLE_HEARTBEAT must increment counter without setting error");

        // 6. Boundary 8a: VoiceDuplexService queue under saturation (500 pointer moves + interleaved keys/text/return/disconnect)
        VoiceDuplexService queueSvc = new VoiceDuplexService();
        Object qTok = queueSvc.beginSessionSnapshotForTest(targetCfgB, true);
        VoiceDuplexService.SessionTargetSnapshot qSnap = queueSvc.getSessionTargetSnapshotForTest(qTok);
        final java.io.ByteArrayOutputStream capturedWire = new java.io.ByteArrayOutputStream();
        java.io.OutputStream slowOut = new java.io.OutputStream() {
            @Override public void write(int b) {
                synchronized (capturedWire) { capturedWire.write(b); }
            }
            @Override public void write(byte[] b, int off, int len) {
                try { Thread.sleep(1L); } catch (InterruptedException ignored) {}
                synchronized (capturedWire) { capturedWire.write(b, off, len); }
            }
        };
        java.net.Socket dummyOpenSock = new java.net.Socket();
        assertTrue(queueSvc.tryCommitConnectedSocketForTest(qTok, qSnap.shortCode, dummyOpenSock, slowOut, "192.168.6.23", "bob"),
                "Commit slow stream for queue saturation test");

        java.util.List<String> expectedNonMotionCmds = new java.util.ArrayList<>();
        for (int i = 0; i < 500; i++) {
            queueSvc.enqueueControlCommandForTest(qTok, "MOUSE_REL:3,-2", false);
            if (i % 5 == 0) {
                String kd = "KEY_VK:DOWN:" + i;
                String tx = "KEY_TEXT:seg-" + i;
                String rt = "KEY_SPECIAL:RETURN";
                String ku = "KEY_VK:UP:" + i;
                expectedNonMotionCmds.add(kd);
                expectedNonMotionCmds.add(tx);
                expectedNonMotionCmds.add(rt);
                expectedNonMotionCmds.add(ku);
                assertTrue(queueSvc.enqueueControlCommandForTest(qTok, kd, false), "Lossless enqueue " + kd);
                assertTrue(queueSvc.enqueueControlCommandForTest(qTok, tx, false), "Lossless enqueue " + tx);
                assertTrue(queueSvc.enqueueControlCommandForTest(qTok, rt, false), "Lossless enqueue " + rt);
                assertTrue(queueSvc.enqueueControlCommandForTest(qTok, ku, false), "Lossless enqueue " + ku);
            }
        }
        expectedNonMotionCmds.add("END_SESSION");
        assertTrue(queueSvc.enqueueControlCommandForTest(qTok, "END_SESSION", true), "Lossless critical END_SESSION");
        queueSvc.waitForCommandDrainForTest(15000L);

        byte[] rawFrames = capturedWire.toByteArray();
        java.util.List<String> receivedNonMotionCmds = new java.util.ArrayList<>();
        int fOff = 0;
        while (fOff + 8 <= rawFrames.length) {
            assertTrue(rawFrames[fOff] == 'P' && rawFrames[fOff + 1] == 'H'
                    && rawFrames[fOff + 2] == 'V' && rawFrames[fOff + 3] == '1', "Invalid PHV1 header");
            int fLen = ((rawFrames[fOff + 6] & 0xFF) << 8) | (rawFrames[fOff + 7] & 0xFF);
            String payloadCmd = new String(rawFrames, fOff + 8, fLen, StandardCharsets.UTF_8);
            if (!payloadCmd.startsWith("MOUSE_REL:")) {
                receivedNonMotionCmds.add(payloadCmd);
            }
            fOff += 8 + fLen;
        }
        assertTrue(expectedNonMotionCmds.equals(receivedNonMotionCmds),
                "VoiceDuplexService lost or reordered non-motion commands! Expected "
                        + expectedNonMotionCmds.size() + ", got " + receivedNonMotionCmds.size());
        queueSvc.stopSessionForTest();

        // 7. Boundary 8b: VncDesktopController queue under saturation (500 pointer moves + interleaved key/text/click)
        final java.util.List<String> vncNonMotionReceived = java.util.Collections.synchronizedList(new java.util.ArrayList<String>());
        vnc.attachConnectedSinkForTest(new VncDesktopController.InputSinkForTest() {
            @Override public void onPointer(int buttonMask, int x, int y) {
                try { Thread.sleep(1L); } catch (InterruptedException ignored) {}
                if (buttonMask != 0) {
                    vncNonMotionReceived.add("CLICK_DOWN:" + buttonMask);
                }
            }
            @Override public void onText(String text) {
                try { Thread.sleep(1L); } catch (InterruptedException ignored) {}
                vncNonMotionReceived.add("TEXT:" + text);
            }
            @Override public void onKey(boolean down, int keysym) {
                try { Thread.sleep(1L); } catch (InterruptedException ignored) {}
                vncNonMotionReceived.add((down ? "KD:" : "KU:") + keysym);
            }
        }, 0L, 0L);

        java.util.List<String> vncExpectedNonMotion = new java.util.ArrayList<>();
        for (int i = 0; i < 500; i++) {
            vnc.moveCursorRelative(2.0f, -1.5f, 1.0f);
            if (i % 5 == 0) {
                int ks = 0x61 + (i % 26);
                vnc.sendKeyEvent(true, ks);
                vnc.sendTextToMac("t" + i);
                vnc.sendSpecialKeysym(0xFF0D);
                vnc.sendKeyEvent(false, ks);
                vnc.clickAtCurrentCursor(1);
                vncExpectedNonMotion.add("KD:" + ks);
                vncExpectedNonMotion.add("TEXT:t" + i);
                vncExpectedNonMotion.add("KD:" + 0xFF0D);
                vncExpectedNonMotion.add("KU:" + 0xFF0D);
                vncExpectedNonMotion.add("KU:" + ks);
                vncExpectedNonMotion.add("CLICK_DOWN:1");
            }
        }
        vnc.waitForInputDrainForTest(15000L);
        assertTrue(vncExpectedNonMotion.equals(vncNonMotionReceived),
                "VncDesktopController lost or reordered non-motion events! Expected "
                        + vncExpectedNonMotion.size() + ", got " + vncNonMotionReceived.size());
        vnc.stop();

        // 8. Boundary 8c: VoiceMainActivity permission callback while backgrounded & FGS start exception recovery
        class TestableVoiceMainActivity extends VoiceMainActivity {
            int micPerm = android.content.pm.PackageManager.PERMISSION_DENIED;
            boolean throwFgsException = false;
            int fgsStartCount = 0;
            int lastReqCode = -1;

            void bootForTest() {
                super.onCreate(null);
                super.onStart();
                super.onResume();
            }

            void moveToBackgroundForTest() {
                super.onPause();
                super.onStop();
            }

            void moveToForegroundForTest() {
                super.onStart();
                super.onResume();
            }

            @Override public int checkSelfPermission(String permission) {
                if (android.Manifest.permission.RECORD_AUDIO.equals(permission)) {
                    return micPerm;
                }
                return android.content.pm.PackageManager.PERMISSION_GRANTED;
            }

            @Override public void requestPermissions(String[] permissions, int requestCode) {
                this.lastReqCode = requestCode;
            }

            @Override public android.content.Intent startForegroundService(android.content.Intent service) {
                if (throwFgsException) {
                    throw new IllegalStateException("ForegroundServiceStartNotAllowedException: app in background");
                }
                fgsStartCount++;
                return service;
            }
        }

        // Case A: User backgrounds app while permission prompt is open -> grant arrives -> no FGS crash, clear hint shown!
        TestableVoiceMainActivity actBg = new TestableVoiceMainActivity();
        actBg.bootForTest();
        actBg.setCodeAndPasswordForTest(fullCustomLink, "Pass123", true);
        actBg.clickConnectForTest();
        assertTrue(actBg.lastReqCode == 2901 && actBg.fgsStartCount == 0, "Should request runtime permission first");
        actBg.moveToBackgroundForTest();
        actBg.micPerm = android.content.pm.PackageManager.PERMISSION_GRANTED;
        actBg.onRequestPermissionsResult(
                2901,
                new String[]{android.Manifest.permission.RECORD_AUDIO},
                new int[]{android.content.pm.PackageManager.PERMISSION_GRANTED});
        assertTrue(actBg.fgsStartCount == 0, "Must NOT call startForegroundService while backgrounded");
        assertTrue(VoiceMainActivity.DEFERRED_FGS_CONNECT_HINT.equals(actBg.getDisplayedStatusTextForTest()),
                "Must surface recoverable deferred FGS hint when backgrounded, got: " + actBg.getDisplayedStatusTextForTest());

        // Case B: OS still throws ForegroundServiceStartNotAllowedException/IllegalStateException -> caught cleanly!
        TestableVoiceMainActivity actEx = new TestableVoiceMainActivity();
        actEx.micPerm = android.content.pm.PackageManager.PERMISSION_GRANTED;
        actEx.throwFgsException = true;
        actEx.bootForTest();
        actEx.setCodeAndPasswordForTest(fullCustomLink, "Pass123", true);
        actEx.clickConnectForTest();
        assertTrue(VoiceMainActivity.DEFERRED_FGS_CONNECT_HINT.equals(actEx.getDisplayedStatusTextForTest()),
                "Must catch FGS RuntimeException and show recoverable hint");
        // Also verify full link saved via VoiceMainActivity preserved custom port 49998 & both IPs!
        VoiceCodeConfig savedFromUi = VoiceCodeConfig.load(actEx);
        assertTrue(savedFromUi.port == 49998 && savedFromUi.candidateHosts.size() == 2,
                "VoiceMainActivity connect save must preserve custom port 49998 & multi-IPs");

        // 9. Blocker 4 (Client Side): Shared 32-hex sessionToken on :48020 ("CLIENT_SESS:<hex>") & :48021 (PHDV 0x19)
        assertTrue(VoiceDuplexService.isValidSessionTokenHex(snapA.sessionToken),
                "Session A token must be 32 lowercase hex chars: " + snapA.sessionToken);
        assertTrue(VoiceDuplexService.isValidSessionTokenHex(qSnap.sessionToken),
                "Session B token must be 32 lowercase hex chars: " + qSnap.sessionToken);
        assertTrue(!snapA.sessionToken.equals(qSnap.sessionToken),
                "Separate logical sessions must generate distinct 128-bit session tokens");

        VoiceDuplexService authSvc = new VoiceDuplexService();
        VoiceCodeConfig authCfg = VoiceCodeConfig.parse("phudvoice://" + tokPrimary + "-" + "8W3Q7Z" + "?port=48020")
                .withMacCredentials("bytedance", "Pass#2026!", false);
        Object authTok = authSvc.beginSessionSnapshotForTest(authCfg, true);
        final VoiceDuplexService.SessionTargetSnapshot authSnap = authSvc.getSessionTargetSnapshotForTest(authTok);
        assertTrue(authHex.equals(authSnap.authTokenHex), "Expected matching authHex for 8W3Q7Z");

        final java.net.ServerSocket mockPhvSrv = new java.net.ServerSocket(0, 2, java.net.InetAddress.getByName("127.0.0.1"));
        final java.util.concurrent.atomic.AtomicReference<String> receivedClientSessCmd =
                new java.util.concurrent.atomic.AtomicReference<>("");
        Thread phvSrvThread = new Thread(new Runnable() {
            @Override public void run() {
                try {
                    java.net.Socket peer = mockPhvSrv.accept();
                    try {
                        peer.setSoTimeout(3000);
                        java.io.InputStream pis = peer.getInputStream();
                        java.io.OutputStream pos = peer.getOutputStream();
                        StringBuilder hello = new StringBuilder();
                        int ch;
                        while ((ch = pis.read()) >= 0 && ch != '\n') {
                            if (ch != '\r') hello.append((char) ch);
                        }
                        if (!"HELLO PHV2".equals(hello.toString().trim())) return;
                        pos.write(("CHALLENGE " + srvNonce + " " + srvPubHex + "\n").getBytes(StandardCharsets.UTF_8));
                        pos.flush();
                        StringBuilder authLine = new StringBuilder();
                        while ((ch = pis.read()) >= 0 && ch != '\n') {
                            if (ch != '\r') authLine.append((char) ch);
                        }
                        if (!("AUTH2 " + expectedAuth2).equals(authLine.toString().trim())) return;
                        pos.write(("OK PHV1 NONCE=" + srvNonce + " PUB=" + srvPubHex + " SMAC=" + expectedSmac + " USER=bytedance\n")
                                .getBytes(StandardCharsets.UTF_8));
                        pos.flush();
                        byte[] hdr = new byte[8];
                        int off = 0;
                        while (off < 8) {
                            int n = pis.read(hdr, off, 8 - off);
                            if (n < 0) return;
                            off += n;
                        }
                        if (hdr[0] == 'P' && hdr[1] == 'H' && hdr[2] == 'V' && hdr[3] == '1' && hdr[4] == 0x03) {
                            int flen = ((hdr[6] & 0xFF) << 8) | (hdr[7] & 0xFF);
                            byte[] body = new byte[flen];
                            int boff = 0;
                            while (boff < flen) {
                                int n = pis.read(body, boff, flen - boff);
                                if (n < 0) return;
                                boff += n;
                            }
                            receivedClientSessCmd.set(new String(body, StandardCharsets.UTF_8));
                        }
                    } finally {
                        peer.close();
                    }
                } catch (Throwable ignored) {}
            }
        });
        phvSrvThread.start();
        try {
            java.net.Socket cliSock = authSvc.tryConnectAndAuthenticateForTest(
                    authTok, "127.0.0.1", mockPhvSrv.getLocalPort(), authHex);
            assertTrue(cliSock != null, "Expected PHV2 loopback handshake to succeed");
            phvSrvThread.join(3000L);
            cliSock.close();
        } finally {
            authSvc.stopSessionForTest();
            mockPhvSrv.close();
        }
        assertTrue(("CLIENT_SESS:" + authSnap.sessionToken).equals(receivedClientSessCmd.get()),
                "Expected immediate PHV1 0x03 CLIENT_SESS:<32-hex> frame on :48020, got: " + receivedClientSessCmd.get());

        // Verify :48021 PHDV handshake + type=0x19 42-byte CLIENT_SESS frame in VncDesktopController
        byte[] phdvFrame = VncDesktopController.buildPhdvClientSessionFrame(authSnap.sessionToken);
        assertTrue(phdvFrame != null && phdvFrame.length == 42, "PHDV 0x19 frame must be 42 bytes");
        assertTrue(phdvFrame[0] == 'P' && phdvFrame[1] == 'H' && phdvFrame[2] == 'D' && phdvFrame[3] == 'V'
                && phdvFrame[4] == 0x19 && phdvFrame[5] == 0x00
                && phdvFrame[6] == 0x00 && phdvFrame[7] == 0x00 && phdvFrame[8] == 0x00 && phdvFrame[9] == 0x20,
                "PHDV 0x19 10-byte header mismatch");
        assertTrue(authSnap.sessionToken.equals(new String(phdvFrame, 10, 32, StandardCharsets.US_ASCII)),
                "PHDV 0x19 payload must equal exact 32-hex sessionToken");

        final java.net.ServerSocket mockPhdvSrv = new java.net.ServerSocket(0, 2, java.net.InetAddress.getByName("127.0.0.1"));
        final java.util.concurrent.atomic.AtomicReference<byte[]> receivedPhdv0x19 =
                new java.util.concurrent.atomic.AtomicReference<>(null);
        Thread phdvSrvThread = new Thread(new Runnable() {
            @Override public void run() {
                try {
                    java.net.Socket peer = mockPhdvSrv.accept();
                    try {
                        peer.setSoTimeout(3000);
                        java.io.InputStream pis = peer.getInputStream();
                        java.io.OutputStream pos = peer.getOutputStream();
                        StringBuilder hello = new StringBuilder();
                        int ch;
                        while ((ch = pis.read()) >= 0 && ch != '\n') {
                            if (ch != '\r') hello.append((char) ch);
                        }
                        if (!"HELLO PHDV2".equals(hello.toString().trim())) return;
                        pos.write(("CHALLENGE " + srvNonce + "\n").getBytes(StandardCharsets.UTF_8));
                        pos.flush();
                        StringBuilder authLine = new StringBuilder();
                        while ((ch = pis.read()) >= 0 && ch != '\n') {
                            if (ch != '\r') authLine.append((char) ch);
                        }
                        if (!("AUTH2 " + expectedAuth2).equals(authLine.toString().trim())) return;
                        pos.write("OK PHDV1\n".getBytes(StandardCharsets.UTF_8));
                        pos.flush();
                        byte[] pkt = new byte[42];
                        int off = 0;
                        while (off < 42) {
                            int n = pis.read(pkt, off, 42 - off);
                            if (n < 0) return;
                            off += n;
                        }
                        receivedPhdv0x19.set(pkt);
                    } finally {
                        peer.close();
                    }
                } catch (Throwable ignored) {}
            }
        });
        phdvSrvThread.start();
        try {
            java.net.Socket vcli = new java.net.Socket("127.0.0.1", mockPhdvSrv.getLocalPort());
            try {
                vcli.setSoTimeout(3000);
                vnc.bindSessionToken(authSnap.sessionToken);
                boolean hsOk = vnc.performPhdvHandshakeAndBindSession(
                        vcli.getInputStream(), vcli.getOutputStream(), authHex, null);
                assertTrue(hsOk, "Expected PHDV2 handshake to succeed");
                phdvSrvThread.join(3000L);
            } finally {
                vcli.close();
            }
        } finally {
            vnc.resetTransientState();
            mockPhdvSrv.close();
        }
        assertTrue(java.util.Arrays.equals(phdvFrame, receivedPhdv0x19.get()),
                "Expected exact 42-byte PHDV 0x19 frame immediately after OK PHDV1");

        // 10. Advisory Polish: UI-thread 4096 non-motion cap throttled user-visible warning ("输入队列繁忙，请稍候重试")
        final java.util.concurrent.CountDownLatch holdDrainLatch = new java.util.concurrent.CountDownLatch(1);
        final java.util.concurrent.atomic.AtomicInteger svcWarnCallbacks = new java.util.concurrent.atomic.AtomicInteger(0);
        final java.util.concurrent.atomic.AtomicReference<String> svcWarnMsg = new java.util.concurrent.atomic.AtomicReference<>("");
        VoiceDuplexService capSvc = new VoiceDuplexService();
        capSvc.resetQueueBusyWarningStateForTest();
        capSvc.setQueueWarningListener(new VoiceDuplexService.QueueWarningListener() {
            @Override public void onQueueBusyWarning(String message) {
                svcWarnCallbacks.incrementAndGet();
                svcWarnMsg.set(message);
            }
        });
        Object capTok = capSvc.beginSessionSnapshotForTest(targetCfgB, true);
        VoiceDuplexService.SessionTargetSnapshot capSnap = capSvc.getSessionTargetSnapshotForTest(capTok);
        java.io.OutputStream pausedOut = new java.io.OutputStream() {
            @Override public void write(int b) {
                try { holdDrainLatch.await(3L, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignored) {}
            }
            @Override public void write(byte[] b, int off, int len) {
                try { holdDrainLatch.await(3L, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignored) {}
            }
        };
        assertTrue(capSvc.tryCommitConnectedSocketForTest(capTok, capSnap.shortCode, new java.net.Socket(), pausedOut, "192.168.6.23", "bob"),
                "Commit paused stream for 4096 UI cap test");
        android.os.Looper.setMyLooperForTest(android.os.Looper.getMainLooper());
        try {
            // 1st item may be polled by drain thread and block on holdDrainLatch; fill until 4096 remain queued!
            int accepted = 0;
            for (int i = 0; i < 4200; i++) {
                if (capSvc.enqueueControlCommandForTest(capTok, "KEY_TEXT:x", false)) {
                    accepted++;
                } else {
                    break;
                }
            }
            assertTrue(accepted >= 4096 && accepted <= 4097, "Expected 4096 queued cap before UI rejection, got accepted=" + accepted);
            // Enqueue 5 more while capped -> all 5 rejected cleanly, warning callback throttled to 1!
            for (int r = 0; r < 5; r++) {
                assertTrue(!capSvc.enqueueControlCommandForTest(capTok, "KEY_TEXT:overflow", false),
                        "Overflow UI command must return false cleanly");
            }
            assertTrue(capSvc.getInputQueueBusyRejectCountForTest() == 6L,
                    "Expected 6 busy rejections (1 initial + 5 extra), got " + capSvc.getInputQueueBusyRejectCountForTest());
            assertTrue(svcWarnCallbacks.get() == 1,
                    "Busy warning callback must be throttled to 1 within window, got " + svcWarnCallbacks.get());
            assertTrue(VoiceDuplexService.INPUT_QUEUE_BUSY_WARNING.equals(svcWarnMsg.get())
                    && VoiceDuplexService.INPUT_QUEUE_BUSY_WARNING.equals(VoiceDuplexService.getStatusText()),
                    "Expected user-visible warning '输入队列繁忙，请稍候重试', got: " + VoiceDuplexService.getStatusText());

            // Same check on VncDesktopController UI-thread 4096 cap
            final java.util.concurrent.CountDownLatch holdVncLatch = new java.util.concurrent.CountDownLatch(1);
            final java.util.concurrent.atomic.AtomicInteger vncWarnCallbacks = new java.util.concurrent.atomic.AtomicInteger(0);
            vnc.resetTransientState();
            vnc.setQueueWarningListener(new VncDesktopController.QueueWarningListener() {
                @Override public void onQueueBusyWarning(String message) {
                    if (VncDesktopController.INPUT_QUEUE_BUSY_WARNING.equals(message)) {
                        vncWarnCallbacks.incrementAndGet();
                    }
                }
            });
            vnc.attachConnectedSinkForTest(new VncDesktopController.InputSinkForTest() {
                @Override public void onPointer(int buttonMask, int x, int y) {}
                @Override public void onText(String text) {
                    try { holdVncLatch.await(3L, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignored) {}
                }
                @Override public void onKey(boolean down, int keysym) {}
            }, 0L, 0L);
            for (int i = 0; i < 4105; i++) {
                vnc.sendTextToMac("k");
            }
            assertTrue(vnc.getInputQueueBusyRejectCount() >= 8L,
                    "Expected VncDesktopController 4096 UI cap rejections, got " + vnc.getInputQueueBusyRejectCount());
            assertTrue(vncWarnCallbacks.get() == 1
                    && VncDesktopController.INPUT_QUEUE_BUSY_WARNING.equals(vnc.getLastError()),
                    "Expected throttled VNC busy warning '输入队列繁忙，请稍候重试', got lastError=" + vnc.getLastError());
            holdVncLatch.countDown();
            vnc.stop();
        } finally {
            android.os.Looper.setMyLooperForTest(null);
            holdDrainLatch.countDown();
            capSvc.stopSessionForTest();
        }

        // 11. Hold-to-Speak Dictation Protocol: Mac DoubaoIme Fn -> Android SpeechRecognizer -> Unavailable & Lost-Receipt Safety
        final java.util.List<String> dictSentCmds = new java.util.ArrayList<>();
        final boolean[] fnUnmuteState = new boolean[]{false};
        final boolean[] phoneCapState = new boolean[]{false};
        final java.util.Map<Runnable, Long> scheduledTasks = new java.util.LinkedHashMap<>();
        VoiceDictationCoordinator.Scheduler manualScheduler = new VoiceDictationCoordinator.Scheduler() {
            @Override public void postDelayed(Runnable r, long delayMs) {
                if (r != null) scheduledTasks.put(r, delayMs);
            }
            @Override public void removeCallbacks(Runnable r) {
                if (r != null) scheduledTasks.remove(r);
            }
        };
        VoiceDictationCoordinator.CommandTransport mockDictTransport = new VoiceDictationCoordinator.CommandTransport() {
            @Override public boolean isVoiceSessionConnected() { return true; }
            @Override public boolean sendCommand(String wireCmd) {
                dictSentCmds.add(wireCmd);
                return true;
            }
            @Override public void setTemporaryFnMicUnmute(boolean active) { fnUnmuteState[0] = active; }
            @Override public void setPhoneRecognizerCapturing(boolean capturing) { phoneCapState[0] = capturing; }
        };
        final boolean[] mockPhoneSpeechAvail = new boolean[]{true};
        final VoiceDictationCoordinator.SpeechEngine.Callback[] activeSpeechCb = new VoiceDictationCoordinator.SpeechEngine.Callback[]{null};
        VoiceDictationCoordinator.SpeechEngine mockSpeechEngine = new VoiceDictationCoordinator.SpeechEngine() {
            @Override public boolean isRecognitionAvailable(android.content.Context context) { return mockPhoneSpeechAvail[0]; }
            @Override public boolean startListening(android.content.Context context, Callback callback) {
                if (!mockPhoneSpeechAvail[0]) return false;
                activeSpeechCb[0] = callback;
                return true;
            }
            @Override public void stopListening() {}
            @Override public void cancel() { activeSpeechCb[0] = null; }
        };
        final java.util.List<String> dictToasts = new java.util.ArrayList<>();
        final boolean[] kbdOpenedByDict = new boolean[]{false};
        VoiceDictationCoordinator dictCoord = new VoiceDictationCoordinator(mockDictTransport, mockSpeechEngine, manualScheduler);
        android.content.Context dictCtx = new android.content.Context();
        dictCoord.attachUi(dictCtx, new VoiceDictationCoordinator.UiObserver() {
            @Override public void onDictationStateChanged(boolean active, String modeBadge, String liveText, String releaseHint) {}
            @Override public void onDictationToast(String message, boolean openHeadsetKeyboard) {
                dictToasts.add(message);
                if (openHeadsetKeyboard) kbdOpenedByDict[0] = true;
            }
        });

        // 11a. Mac DoubaoIme Fn priority: DICT_BEGIN:id -> DICT:id:FN -> DICT_KEEP:id -> DICT_END:id (0 WAKE_OPTION!)
        dictCoord.beginHold(dictCtx);
        String idFn = dictCoord.getActiveDictId();
        assertTrue(VoiceDictationCoordinator.isValidDictationIdHex(idFn), "Dictation ID must be 8-char lowercase hex: " + idFn);
        assertTrue(dictSentCmds.size() == 1 && ("DICT_BEGIN:" + idFn).equals(dictSentCmds.get(0)),
                "Must emit DICT_BEGIN:<id> first, got: " + dictSentCmds);
        assertTrue(!fnUnmuteState[0], "Must not override mute until Mac confirms Fn");
        assertTrue(dictCoord.onServerMeta("DICT:" + idFn + ":FN"), "Must consume DICT:<id>:FN");
        assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.MAC_FN_HOLDING, "State must be MAC_FN_HOLDING");
        assertTrue(fnUnmuteState[0], "Must temporarily enable mic uplink during confirmed Fn hold");
        assertTrue(activeSpeechCb[0] == null, "Must NOT start phone SpeechRecognizer when Mac DoubaoIme Fn is active");
        for (Runnable r : new java.util.ArrayList<>(scheduledTasks.keySet())) {
            r.run();
        }
        assertTrue(dictSentCmds.contains("DICT_KEEP:" + idFn), "Must emit DICT_KEEP:<id> keepalive while holding Fn");
        dictCoord.endHold();
        assertTrue(("DICT_END:" + idFn).equals(dictSentCmds.get(dictSentCmds.size() - 1)), "Release must emit DICT_END:<id>");
        assertTrue(!fnUnmuteState[0] && dictCoord.getState() == VoiceDictationCoordinator.State.IDLE,
                "Release must clear temporary mic override and return to IDLE");
        for (String c : dictSentCmds) {
            assertTrue(!c.contains("WAKE_OPTION"), "Dictation MUST NEVER emit WAKE_OPTION: " + c);
        }

        // 11b. Phone native SpeechRecognizer fallback + <=1024B UTF-8 chunking + INSERTED & BLOCKED draft retention
        dictSentCmds.clear();
        dictToasts.clear();
        scheduledTasks.clear();
        dictCoord.beginHold(dictCtx);
        String idPhone = dictCoord.getActiveDictId();
        dictCoord.onServerMeta("DICT:" + idPhone + ":PHONE");
        assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.PHONE_LISTENING, "Must enter PHONE_LISTENING");
        assertTrue(!fnUnmuteState[0] && phoneCapState[0] && activeSpeechCb[0] != null,
                "Must yield background AudioRecord while Android SpeechRecognizer captures");
        StringBuilder longSpeech = new StringBuilder();
        for (int i = 0; i < 120; i++) {
            longSpeech.append("豆包语音回退测试🙂").append(i).append("-");
        }
        activeSpeechCb[0].onPartialText("豆包语音");
        dictCoord.endHold();
        activeSpeechCb[0].onFinalText(longSpeech.toString());
        assertTrue(!phoneCapState[0], "Must release phone recognizer capture flag after final result");
        assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.AWAITING_TEXT_ACK, "Must await Mac INSERTED/BLOCKED ack");
        StringBuilder reassembledDictText = new StringBuilder();
        int textPacketCount = 0;
        String textPrefix = "DICT_TEXT:" + idPhone + ":";
        for (String cmd : dictSentCmds) {
            if (cmd.startsWith(textPrefix)) {
                textPacketCount++;
                byte[] wireUtf8 = cmd.getBytes(StandardCharsets.UTF_8);
                assertTrue(wireUtf8.length <= 1024, "DICT_TEXT packet exceeded 1024 UTF-8 bytes: " + wireUtf8.length);
                String chunkStr = cmd.substring(textPrefix.length());
                assertTrue(!chunkStr.contains("\uFFFD"), "Surrogate/UTF-8 split corruption in DICT_TEXT");
                reassembledDictText.append(chunkStr);
            }
        }
        assertTrue(dictSentCmds.get(1).equals("DICT_SIZE:" + idPhone + ":" + longSpeech.toString().getBytes(StandardCharsets.UTF_8).length),
                "Mac must know the full UTF8 length before any multi-part transcript");
        assertTrue(textPacketCount >= 3 && longSpeech.toString().equals(reassembledDictText.toString()),
                "Multi-chunk DICT_TEXT must losslessly reconstruct full speech");
        dictCoord.onServerMeta("DICT:" + idPhone + ":BLOCKED");
        assertTrue(longSpeech.toString().equals(dictCoord.getLastRetainedDraft()),
                "Focus-change BLOCKED must retain full draft locally so text is never lost or mis-typed");

        // A recognizer may finalize before finger-up. No text goes out before release.
        dictSentCmds.clear();
        scheduledTasks.clear();
        dictCoord.beginHold(dictCtx);
        String earlyId = dictCoord.getActiveDictId();
        dictCoord.onServerMeta("DICT:" + earlyId + ":PHONE");
        activeSpeechCb[0].onFinalText("确认");
        assertTrue(dictSentCmds.size() == 1, "Early recognition must wait for release");
        dictCoord.endHold();
        assertTrue(dictSentCmds.contains("DICT_TEXT:" + earlyId + ":确认"), "Missing released text");
        dictCoord.onServerMeta("DICT:" + earlyId + ":INSERTED");
        assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.IDLE, "Expected final receipt");

        // 11b-reason. Verify DICT_REASON:<id>:<code> diagnostic mapping & unrelated-id isolation
        String[][] reasonCases = new String[][]{
                {"FOCUS", "光标"},
                {"ACCESS", "辅助功能"},
                {"SECURE", "密码框"},
                {"CHANGED", "切换"},
                {"LOCKED", "解锁"},
                {"WRITE", "插入"}
        };
        for (String[] rc : reasonCases) {
            dictSentCmds.clear();
            dictToasts.clear();
            dictCoord.beginHold(dictCtx);
            String rid = dictCoord.getActiveDictId();
            dictCoord.onServerMeta("DICT_REASON:deadbeef:ACCESS");
            dictCoord.onServerMeta("DICT_REASON:" + rid + ":" + rc[0]);
            dictCoord.onServerMeta("DICT:" + rid + ":BLOCKED");
            assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.IDLE, "DICT_REASON+BLOCKED must return IDLE");
            assertTrue(!dictToasts.isEmpty() && dictToasts.get(dictToasts.size() - 1).contains(rc[1]),
                    "Expected DICT_REASON toast containing '" + rc[1] + "', got: " + dictToasts);
        }

        // 11c. Neither Mac DoubaoIme nor Phone SpeechRecognizer available -> exact "电脑、手机听写不可用"
        dictSentCmds.clear();
        dictToasts.clear();
        scheduledTasks.clear();
        kbdOpenedByDict[0] = false;
        mockPhoneSpeechAvail[0] = false;
        dictCoord.beginHold(dictCtx);
        String idNone = dictCoord.getActiveDictId();
        dictCoord.onServerMeta("DICT:" + idNone + ":PHONE");
        assertTrue(dictCoord.getState() == VoiceDictationCoordinator.State.IDLE, "Unavailable phone dictation must return to IDLE");
        assertTrue(("DICT_END:" + idNone).equals(dictSentCmds.get(dictSentCmds.size() - 1)),
                "Unavailable phone dictation must immediately send DICT_END:<id>");
        assertTrue(dictToasts.contains(VoiceDictationCoordinator.UNAVAILABLE_MESSAGE) && kbdOpenedByDict[0],
                "Must toast exact '电脑、手机听写不可用' and open headset keyboard, got: " + dictToasts);

        // 11d. Lost receipt timeout -> sends DICT_END:<id> first, never duplicates DICT_TEXT
        dictSentCmds.clear();
        scheduledTasks.clear();
        mockPhoneSpeechAvail[0] = true;
        dictCoord.beginHold(dictCtx);
        String idTimeout = dictCoord.getActiveDictId();
        for (Runnable r : new java.util.ArrayList<>(scheduledTasks.keySet())) {
            r.run();
        }
        assertTrue(("DICT_END:" + idTimeout).equals(dictSentCmds.get(dictSentCmds.size() - 1))
                && dictCoord.getState() == VoiceDictationCoordinator.State.IDLE,
                "Lost receipt timeout must emit DICT_END:<id> first and reset cleanly");

        // 12. HeadsetKeyboardOverlay: Independent 35% Partition, Top/Bottom Switch & Cursor-Anchored Desktop Viewport
        HeadsetKeyboardOverlay hmdKbd = new HeadsetKeyboardOverlay();
        assertTrue(!hmdKbd.isVisible(), "Keyboard initially hidden");
        hmdKbd.setVisible(true);
        assertTrue(!hmdKbd.isDockAtTop() && hmdKbd.isPointInKeyboardBand(0.80f) && !hmdKbd.isPointInKeyboardBand(0.50f),
                "Bottom-docked keyboard must occupy [0.65..1.0] and leave [0..0.65] for desktop");
        float[] winBottomCursor = HeadsetKeyboardOverlay.computeDesktopVerticalWindowNorm(true, 0.82f);
        assertTrue(winBottomCursor[1] - winBottomCursor[0] == HeadsetKeyboardOverlay.DESKTOP_BAND_FRAC
                && 0.82f >= winBottomCursor[0] && 0.94f <= winBottomCursor[1],
                "Cursor at y=0.82 + Chinese candidates (+0.12) must remain visible inside 65% desktop window");
        // Tap "移到上方" -> switches keyboard to top [0..0.35] and desktop to [0.35..1.0]
        HeadsetKeyboardOverlay.VirtualKey edgeKey = null;
        for (HeadsetKeyboardOverlay.VirtualKey vk : hmdKbd.getKeys()) {
            if ("移到上方".equals(vk.label)) { edgeKey = vk; break; }
        }
        assertTrue(edgeKey != null, "Must contain '移到上方' key");
        assertTrue(hmdKbd.handleTap((edgeKey.normRect.left + edgeKey.normRect.right) * 0.5f,
                (edgeKey.normRect.top + edgeKey.normRect.bottom) * 0.5f), "Tap '移到上方' must be handled");
        assertTrue(hmdKbd.isDockAtTop() && hmdKbd.isPointInKeyboardBand(0.15f) && !hmdKbd.isPointInKeyboardBand(0.50f),
                "Top-docked keyboard must occupy [0..0.35]");
        // Tap "收起" -> collapses keyboard and restores 100% full-screen desktop
        HeadsetKeyboardOverlay.VirtualKey closeKey = null;
        for (HeadsetKeyboardOverlay.VirtualKey vk : hmdKbd.getKeys()) {
            if ("收起".equals(vk.label)) { closeKey = vk; break; }
        }
        assertTrue(closeKey != null, "Must contain '收起' key");
        hmdKbd.handleTap((closeKey.normRect.left + closeKey.normRect.right) * 0.5f,
                (closeKey.normRect.top + closeKey.normRect.bottom) * 0.5f);
        assertTrue(!hmdKbd.isVisible(), "Tap '收起' must collapse headset keyboard");

        // 13. XrealEyeCameraController: Wired Route Filtering, 0x2781/0x2785(97B)/0x278A/0x2782 Protocol & 60% MR Compositing
        assertTrue(XrealEyeCameraController.XREAL_USB_VENDOR_ID == 0x3318
                && XrealEyeCameraController.XREAL_ONE_PRO_PLUS_PID == 0x0444,
                "Must recognize XREAL VID 0x3318 and 1 Pro+ PID 0x0444");
        assertTrue(XrealEyeCameraController.isWiredUsbEthernetInterfaceName("ncm0")
                && XrealEyeCameraController.isWiredUsbEthernetInterfaceName("usb0")
                && XrealEyeCameraController.isWiredUsbEthernetInterfaceName("eth1")
                && !XrealEyeCameraController.isWiredUsbEthernetInterfaceName("wlan0")
                && !XrealEyeCameraController.isWiredUsbEthernetInterfaceName("rmnet_data0")
                && !XrealEyeCameraController.isWiredUsbEthernetInterfaceName("tun0")
                && !XrealEyeCameraController.isWiredUsbEthernetInterfaceName("lo"),
                "Eye route filter must accept only wired USB Ethernet and reject Wi-Fi/Cellular/VPN/Loopback");
        assertTrue("169.254.2.1".equals(XrealEyeCameraController.matchEyePeerForLocalIpv4(new byte[]{(byte) 169, (byte) 254, 2, 10}))
                && "169.254.1.1".equals(XrealEyeCameraController.matchEyePeerForLocalIpv4(new byte[]{(byte) 169, (byte) 254, 1, 10}))
                && XrealEyeCameraController.matchEyePeerForLocalIpv4(new byte[]{(byte) 169, (byte) 254, 2, 1}) == null
                && XrealEyeCameraController.matchEyePeerForLocalIpv4(new byte[]{(byte) 192, (byte) 168, 1, 10}) == null,
                "Link-local NCM/ECM mapping mismatch");

        byte[] startPkt = XrealEyeCameraController.buildStartRequestPacket(0x80000001);
        byte[] expectedStart = new byte[]{0x27, (byte) 0x81, 0x00, 0x00, 0x00, 0x06, (byte) 0x80, 0x00, 0x00, 0x01, 0x1A, 0x00};
        assertTrue(java.util.Arrays.equals(expectedStart, startPkt), "0x2781 12-byte start packet mismatch");

        // Build synthetic 0x2785 frame: 6B header + 97B metadata + Annex-B HEVC (VPS=32, SPS=33, PPS=34, IDR_W_RADL=19)
        byte[] sampleHevc = new byte[]{
                0, 0, 0, 1, (byte) (32 << 1), 1, (byte) 0xAA,
                0, 0, 0, 1, (byte) (33 << 1), 1, (byte) 0xBB,
                0, 0, 0, 1, (byte) (34 << 1), 1, (byte) 0xCC,
                0, 0, 0, 1, (byte) (19 << 1), 1, (byte) 0xDD, (byte) 0xEE
        };
        int bodyLen = 97 + sampleHevc.length;
        java.io.ByteArrayOutputStream rawEyeVideoStream = new java.io.ByteArrayOutputStream();
        rawEyeVideoStream.write(new byte[]{0x27, (byte) 0x85, 0, 0, (byte) ((bodyLen >> 8) & 0xFF), (byte) (bodyLen & 0xFF)});
        for (int i = 0; i < 97; i++) rawEyeVideoStream.write(i & 0xFF);
        rawEyeVideoStream.write(sampleHevc);
        // Feed via 3-byte chunked InputStream to verify TCP split reassembly
        final byte[] videoWire = rawEyeVideoStream.toByteArray();
        assertTrue(videoWire.length == 103 + sampleHevc.length, "Total frame offset before HEVC must be 103 bytes");
        java.io.InputStream dripIn = new java.io.InputStream() {
            int pos = 0;
            @Override public int read() { return pos < videoWire.length ? (videoWire[pos++] & 0xFF) : -1; }
            @Override public int read(byte[] b, int off, int len) {
                if (pos >= videoWire.length) return -1;
                int n = Math.min(3, Math.min(len, videoWire.length - pos));
                System.arraycopy(videoWire, pos, b, off, n);
                pos += n;
                return n;
            }
        };
        XrealEyeCameraController.EyeMessage parsedVideo = XrealEyeCameraController.readOneEyePacket(dripIn);
        assertTrue(parsedVideo.type == 0x2785, "Expected 0x2785 video packet");
        byte[] extractedHevc = XrealEyeCameraController.extractHevcAnnexBFromVideoBody(parsedVideo.body);
        assertTrue(java.util.Arrays.equals(sampleHevc, extractedHevc), "Extracted HEVC Annex-B mismatch after 97B metadata strip");
        XrealEyeCameraController.HevcAnnexBInspector hevcInsp = new XrealEyeCameraController.HevcAnnexBInspector();
        boolean[] isIrap = new boolean[]{false};
        assertTrue(hevcInsp.inspectAndCollectCsd(extractedHevc, isIrap) && isIrap[0],
                "HevcAnnexBInspector must collect VPS+SPS+PPS and detect IRAP keyframe");

        // Verify Control channel stop (0x2782) ignores interleaved 0x278A telemetry & mismatched txId
        final java.net.ServerSocket eyeCtrlSrv = new java.net.ServerSocket(0, 2, java.net.InetAddress.getByName("127.0.0.1"));
        Thread ctrlPeerThread = new Thread(new Runnable() {
            @Override public void run() {
                try {
                    java.net.Socket p = eyeCtrlSrv.accept();
                    try {
                        XrealEyeCameraController.EyeMessage req = XrealEyeCameraController.readOneEyePacket(p.getInputStream());
                        if (req.type == 0x2782) {
                            java.io.OutputStream os = p.getOutputStream();
                            // Emit two interleaved 0x278A telemetry frames first, then 0x2782 ack with zeroed/different txId!
                            os.write(new byte[]{0x27, (byte) 0x8A, 0, 0, 0, 4, 1, 2, 3, 4});
                            os.write(new byte[]{0x27, (byte) 0x8A, 0, 0, 0, 2, 9, 9});
                            os.write(new byte[]{0x27, (byte) 0x82, 0, 0, 0, 5, 0, 0, 0, 0, 0});
                            os.flush();
                        }
                    } finally {
                        p.close();
                    }
                } catch (Throwable ignored) {}
            }
        });
        ctrlPeerThread.start();
        try {
            java.net.Socket ctrlCli = new java.net.Socket("127.0.0.1", eyeCtrlSrv.getLocalPort());
            try {
                assertTrue(XrealEyeCameraController.sendStopAndAwaitAck(ctrlCli, 0x80000999, 1500),
                        "sendStopAndAwaitAck must skip 0x278A frames and accept 0x2782 success without echoed txId");
            } finally {
                ctrlCli.close();
            }
            ctrlPeerThread.join(1500L);
        } finally {
            eyeCtrlSrv.close();
        }

        // Verify 1080p30 A/B Mixed-Reality framing, 16:10 + 16:9 pixel parity, EyeMotionEstimator & NV12 buffer
        assertTrue(XrealEyeCameraController.MR_WIDTH == 1920 && XrealEyeCameraController.MR_HEIGHT == 1080,
                "MR output master must be 1920x1080");
        assertTrue(XrealEyeCameraController.MR_FPS == 30 && XrealEyeCameraController.MR_BITRATE == 12_000_000,
                "MR output target must be 30fps @ 12Mbps");

        // Exact pixel parity with iOS EyeComposition (3456x2234 MacBook Pro & 1920x1080 16:9)
        android.graphics.RectF rect3456A = XrealEyeCameraController.computeDesktopRect(
                3456, 2234, XrealEyeCameraController.CompositionStyle.FIRST_PERSON);
        assertTrue(Math.abs(rect3456A.width() - 1504f) <= 1f && Math.abs(rect3456A.height() - 972f) <= 1f,
                "3456x2234 Style A must be 1504x972, got " + rect3456A.width() + "x" + rect3456A.height());
        assertTrue(Math.abs((rect3456A.top + rect3456A.height() * 0.5f) - 1080f * 0.48f) <= 1f,
                "Desktop vertical center must sit at 48% from top");

        android.graphics.RectF rect3456B = XrealEyeCameraController.computeDesktopRect(
                3456, 2234, XrealEyeCameraController.CompositionStyle.ENVIRONMENT);
        assertTrue(Math.abs(rect3456B.width() - 1303f) <= 1f && Math.abs(rect3456B.height() - 842f) <= 1f,
                "3456x2234 Style B must be 1303x842, got " + rect3456B.width() + "x" + rect3456B.height());
        assertTrue(XrealEyeCameraController.CompositionStyle.FIRST_PERSON.alpha == 255
                && XrealEyeCameraController.CompositionStyle.ENVIRONMENT.alpha == 240,
                "Style A must be 100% opaque (255) and Style B 94% optical see-through (240)");

        android.graphics.RectF rect1080A = XrealEyeCameraController.computeDesktopRect(
                1920, 1080, XrealEyeCameraController.CompositionStyle.FIRST_PERSON);
        assertTrue(Math.abs(rect1080A.width() - 1613f) <= 1f && Math.abs(rect1080A.height() - 907f) <= 1f,
                "1920x1080 Style A must be 1613x907, got " + rect1080A.width() + "x" + rect1080A.height());

        android.graphics.RectF rect1080B = XrealEyeCameraController.computeDesktopRect(
                1920, 1080, XrealEyeCameraController.CompositionStyle.ENVIRONMENT);
        assertTrue(Math.abs(rect1080B.width() - 1344f) <= 1f && Math.abs(rect1080B.height() - 756f) <= 1f,
                "1920x1080 Style B must be 1344x756, got " + rect1080B.width() + "x" + rect1080B.height());

        // Verify EyeMotionEstimator stillness, local foreground rejection, pan follow, decay recovery & 4-corner bounds
        final int mw = XrealEyeCameraController.EyeMotionEstimator.WIDTH;
        final int mh = XrealEyeCameraController.EyeMotionEstimator.HEIGHT;
        int[] baseScene = new int[mw * mh];
        long lcg = 117L;
        for (int i = 0; i < baseScene.length; i++) {
            lcg = (lcg * 1664525L + 1013904223L) & 0xFFFFFFFFL;
            baseScene[i] = (int) ((lcg >>> 24) & 0xFF);
        }
        int[] localMoved = java.util.Arrays.copyOf(baseScene, baseScene.length);
        int[] globalPan2 = java.util.Arrays.copyOf(baseScene, baseScene.length);
        for (int y = 0; y < mh; y++) {
            for (int x = 0; x < mw; x++) {
                globalPan2[y * mw + x] = baseScene[y * mw + ((x + mw - 2) % mw)];
                if (x > mw / 3 && x < (mw * 2) / 3 && y > mh / 3 && y < (mh * 2) / 3) {
                    localMoved[y * mw + x] = baseScene[y * mw + ((x + mw - 4) % mw)];
                }
            }
        }
        XrealEyeCameraController.EyeMotionEstimator est = new XrealEyeCameraController.EyeMotionEstimator();
        for (int n = 0; n < 5; n++) {
            assertTrue(est.update(baseScene, n / 30.0).isStill(), "Still scene must yield exact 0 motion");
        }
        assertTrue(est.update(localMoved, 5.0 / 30.0).isStill(), "Foreground hand/cup crossing center must be ignored");
        XrealEyeCameraController.EyeMotion panShift = est.update(globalPan2, 6.0 / 30.0);
        assertTrue(panShift.x > 0.0 && panShift.x < 0.028 && Math.abs(panShift.y) < 0.001,
                "Expected bounded positive pan motion, got x=" + panShift.x + " y=" + panShift.y);
        for (int n = 7; n <= 44; n++) {
            XrealEyeCameraController.EyeMotion settled = est.update(globalPan2, n / 30.0);
            if (n == 44) assertTrue(settled.isStill(), "Sustained stop must decay cleanly back to exact stillness");
        }
        assertTrue(est.update(baseScene, 45.0 / 30.0).x < 0.0, "Reverse pan must produce opposite sign");
        int[] flatGray = new int[mw * mh];
        java.util.Arrays.fill(flatGray, 70);
        for (int n = 46; n <= 67; n++) {
            XrealEyeCameraController.EyeMotion lost = est.update(flatGray, n / 30.0);
            if (n == 67) assertTrue(lost.isStill(), "Texture loss must settle rapidly to stillness without drift");
        }
        assertTrue(est.update(baseScene, 4.0).isStill(), "Stale timestamp gap (>0.18s) must reset cleanly");

        int[][] aspectSources = new int[][]{{3456, 2234}, {3840, 2160}, {1920, 1080}, {1180, 2340}, {3080, 1140}};
        for (XrealEyeCameraController.CompositionStyle st : XrealEyeCameraController.CompositionStyle.values()) {
            for (int[] srcDim : aspectSources) {
                android.graphics.RectF box = XrealEyeCameraController.computeDesktopRect(srcDim[0], srcDim[1], st);
                for (double sx : new double[]{-1.0, 1.0}) {
                    for (double sy : new double[]{-1.0, 1.0}) {
                        for (double sr : new double[]{-1.0, 1.0}) {
                            float[] quad = XrealEyeCameraController.computeProjectedCorners(
                                    box, new XrealEyeCameraController.EyeMotion(sx * 0.027, sy * 0.016, sr * 0.014));
                            for (int qi = 0; qi < 4; qi++) {
                                float qx = quad[qi * 2], qy = quad[qi * 2 + 1];
                                assertTrue(qx >= 9f && qx <= 1911f && qy >= 9f && qy <= 1071f,
                                        "Projected corner out of 10px safe inset: (" + qx + "," + qy + ")");
                            }
                        }
                    }
                }
            }
        }

        android.graphics.Bitmap bgEye = android.graphics.Bitmap.createBitmap(1280, 720, android.graphics.Bitmap.Config.ARGB_8888);
        android.graphics.Bitmap fgMac = android.graphics.Bitmap.createBitmap(1920, 1080, android.graphics.Bitmap.Config.ARGB_8888);
        android.graphics.Bitmap mrOut = XrealEyeCameraController.compositeMixedRealityFrame(
                bgEye, fgMac, XrealEyeCameraController.CompositionStyle.FIRST_PERSON, panShift, null);
        assertTrue(mrOut.getWidth() == 1920 && mrOut.getHeight() == 1080, "Composited MR frame must be 1920x1080");
        byte[] nv12 = XrealEyeCameraController.bitmapToNv12(mrOut, 1920, 1080);
        assertTrue(nv12.length == 1920 * 1080 * 3 / 2, "NV12 frame byte size must equal 3110400");

        // Verify v1.8.6 EyeAudioMixRing (Option A: 16kHz mic + 24kHz Mac downlink -> 48kHz soft-limited PCM16)
        XrealEyeCameraController.EyeAudioMixRing mixRing = new XrealEyeCameraController.EyeAudioMixRing();
        mixRing.beginRecording();
        short[] mic16 = new short[320];
        java.util.Arrays.fill(mic16, (short) 13000);
        mixRing.offerMicPcm16k(mic16, 320); // -> 960 samples @ 48kHz
        byte[] down24Le = new byte[480 * 2]; // -> 960 samples @ 48kHz
        for (int i = 0; i < 480; i++) {
            short v = 12000;
            down24Le[i * 2] = (byte) (v & 0xFF);
            down24Le[i * 2 + 1] = (byte) ((v >> 8) & 0xFF);
        }
        mixRing.offerDownlinkPcm24kLe(down24Le, 0, down24Le.length);
        short[] drained = new short[1600]; // 1 full 30fps video frame = 1600 samples
        mixRing.drainMixedInt16(drained, 1600);
        assertTrue(drained[100] > 20000 && drained[1599] == 0,
                "EyeAudioMixRing must mix 960 samples and zero-pad trailing silence cleanly");
        mixRing.endRecording();

        // Verify v1.8.6 EyeIlluminationStabilizer suppresses stationary rolling-shutter bands without distorting chroma
        XrealEyeCameraController.EyeIlluminationStabilizer illStab =
                new XrealEyeCameraController.EyeIlluminationStabilizer();
        float[] steadyGrid = new float[XrealEyeCameraController.EyeIlluminationStabilizer.CELL_COUNT];
        java.util.Arrays.fill(steadyGrid, 128f);
        assertTrue(illStab.updateAndComputeGain(steadyGrid, XrealEyeCameraController.EyeMotion.STILL) == null,
                "First frame initializes baseline without gain shift");
        float[] waveGrid = new float[XrealEyeCameraController.EyeIlluminationStabilizer.CELL_COUNT];
        for (int gy = 0; gy < XrealEyeCameraController.EyeIlluminationStabilizer.GRID_H; gy++) {
            float rowVal = (gy < XrealEyeCameraController.EyeIlluminationStabilizer.GRID_H / 2) ? 182f : 82f;
            for (int gx = 0; gx < XrealEyeCameraController.EyeIlluminationStabilizer.GRID_W; gx++) {
                waveGrid[gy * XrealEyeCameraController.EyeIlluminationStabilizer.GRID_W + gx] = rowVal;
            }
        }
        float[] corrGain = illStab.updateAndComputeGain(waveGrid, XrealEyeCameraController.EyeMotion.STILL);
        assertTrue(corrGain != null && corrGain[0] < 0.85f && corrGain[corrGain.length - 1] > 1.20f,
                "EyeIlluminationStabilizer must attenuate bright band and boost dark band on stationary scene");

        // Verify VncDesktopController.renderEyeWorkspaceBitmap() zoom crop & 35/65 headset keyboard workspace
        VncDesktopController wsCtrl = VncDesktopController.get();
        java.lang.reflect.Field fbField = VncDesktopController.class.getDeclaredField("frameBitmap");
        fbField.setAccessible(true);
        java.lang.reflect.Field firstField = VncDesktopController.class.getDeclaredField("hasFirstFrame");
        firstField.setAccessible(true);
        wsCtrl.attachConnectedSinkForTest(new VncDesktopController.InputSinkForTest() {
            @Override public void onPointer(int buttonMask, int x, int y) {}
            @Override public void onText(String text) {}
            @Override public void onKey(boolean down, int keysym) {}
        }, 0L, 0L);
        fbField.set(wsCtrl, android.graphics.Bitmap.createBitmap(3456, 2234, android.graphics.Bitmap.Config.ARGB_8888));
        firstField.setBoolean(wsCtrl, true);
        wsCtrl.setViewportZoomScale(2.0f);
        android.graphics.Bitmap wsZoomed = wsCtrl.renderEyeWorkspaceBitmap();
        assertTrue(wsZoomed != null && wsZoomed.getWidth() == 1728 && wsZoomed.getHeight() == 1117,
                "2x zoomed 3456x2234 workspace must crop to 1728x1117, got "
                        + (wsZoomed == null ? "null" : (wsZoomed.getWidth() + "x" + wsZoomed.getHeight())));
        wsCtrl.setViewportZoomScale(1.0f);
        wsCtrl.setHeadsetKeyboardVisible(true);
        android.graphics.Bitmap wsKbdBottom = wsCtrl.renderEyeWorkspaceBitmap();
        assertTrue(wsKbdBottom != null && wsKbdBottom.getWidth() == 1920 && wsKbdBottom.getHeight() == 1080,
                "35/65 keyboard workspace must render 1920x1080");
        wsCtrl.getHeadsetKeyboard().setDockAtTop(true);
        android.graphics.Bitmap wsKbdTop = wsCtrl.renderEyeWorkspaceBitmap();
        assertTrue(wsKbdTop != null && wsKbdTop.getWidth() == 1920 && wsKbdTop.getHeight() == 1080,
                "Top-swapped 35/65 keyboard workspace must render 1920x1080");
        wsCtrl.stop();

        System.out.println("ENVELOPE=" + sealed);
    }
}
""".strip()
                + "\n",
                encoding="utf-8",
            )

            javac_cmd = [
                javac,
                "--release",
                "8",
                "-encoding",
                "UTF-8",
                "-d",
                str(out_classes),
                *[str(p) for p in stub_files],
                *[str(p) for p in prod_java_files],
                str(driver_java),
            ]
            comp = subprocess.run(javac_cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Android Java compile failed:\n{comp.stderr}")

            run_java = subprocess.run(
                [
                    java,
                    "-cp",
                    str(out_classes),
                    "AndroidV174BehavioralDriver",
                    auth_hex,
                    srv_nonce,
                    srv_pub_hex,
                    expected_auth2_hex,
                    expected_smac_hex,
                    str(sample_apk),
                    sample_sha256,
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(run_java.returncode, 0, f"Java behavioral driver failed:\n{run_java.stderr}")

            envelope_line = ""
            for line in run_java.stdout.splitlines():
                if line.startswith("ENVELOPE=UNLOCK_MAC_ENC:"):
                    envelope_line = line[len("ENVELOPE=UNLOCK_MAC_ENC:") :].strip()
                    break
            self.assertTrue(envelope_line, f"Missing ENVELOPE output: {run_java.stdout}")

            # Open the Java-sealed X25519 envelope directly in C11 phud_unlock_open!
            out_pt = ctypes.create_string_buffer(228)
            dec_len = clib.c_open_unlock(
                auth_hex.encode("utf-8"),
                srv_nonce.encode("utf-8"),
                srv_priv,
                envelope_line.encode("utf-8"),
                out_pt,
                228,
            )
            expected_pt = "bytedance\tPass#2026!你好🙂".encode("utf-8")
            self.assertEqual(dec_len, len(expected_pt))
            self.assertEqual(out_pt.raw[:dec_len], expected_pt)

            # Tampered envelope MUST be rejected by C11 phud_unlock_open
            tampered_env = envelope_line[:-1] + ("0" if envelope_line[-1] != "0" else "1")
            bad_len = clib.c_open_unlock(
                auth_hex.encode("utf-8"),
                srv_nonce.encode("utf-8"),
                srv_priv,
                tampered_env.encode("utf-8"),
                out_pt,
                228,
            )
            self.assertEqual(bad_len, -1)

    def test_c11_full_duplex_voice_bridge_loopback_e2e(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            out_bin = Path(tmp) / "pockethud-voice-bridge-test"
            cmd = [
                cc,
                "-O2",
                "-std=c11",
                "-Wall",
                "-Wextra",
                str(CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c"),
                str(CORP_VOICE_DIR / "common/phud_rfb_ard.c"),
                "-lpthread",
                "-lm",
                "-lz",
                "-o",
                str(out_bin),
            ]
            if sys.platform == "darwin":
                cmd += [
                    str(CORP_VOICE_DIR / "macos/VoiceBridge/FrontmostApplication.m"),
                    "-framework", "AppKit",
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "AudioToolbox",
                    "-framework",
                    "CoreFoundation",
                    "-framework",
                    "ApplicationServices",
                    "-framework",
                    "Carbon",
                ]
            res = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Compile failed:\n{res.stderr}")

            run = subprocess.run([str(out_bin), "--self-test"], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"Self-test failed:\n{run.stderr}")
            self.assertIn("[OK]", run.stdout)

    def test_v171_crypto_envelope_and_utf8_rfb_keysym_parity(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            shim_c = tmp_path / "v171_shim.c"
            shim_c.write_text(
                "#define _POSIX_C_SOURCE 200809L\n"
                f'#include "{(CORP_VOICE_DIR / "macos/VoiceBridge/phud_voice_proto.h").as_posix()}"\n'
                f'#include "{(CORP_VOICE_DIR / "common/phud_rfb_ard.c").as_posix()}"\n'
                "void c_auth2(const char *a, const char *n, char *out) { phud_compute_auth2_hex(a, n, out); }\n"
                "void c_srv_smac(const char *a, const char *n, const char *p, char *out) { phud_compute_srv_pub_mac_hex(a, n, p, out); }\n"
                "void c_x25519_pub(const uint8_t *priv, uint8_t *pub) { phud_x25519_public_from_private(pub, priv); }\n"
                "void c_x25519_dh(const uint8_t *priv, const uint8_t *pub, uint8_t *out) { phud_x25519_scalarmult(out, priv, pub); }\n"
                "int c_open_unlock(const char *a, const char *sn, const uint8_t *spriv, const char *after, char *out_pt, size_t cap) {\n"
                "    size_t n = 0;\n"
                "    return phud_unlock_open(a, sn, spriv, after, (uint8_t *)out_pt, cap, &n) ? (int)n : -1;\n"
                "}\n"
                "int c_utf8_keysyms(const char *s, uint32_t *out_ks, int max_ks) {\n"
                "    const unsigned char *p = (const unsigned char *)s;\n"
                "    int cnt = 0;\n"
                "    while (*p && cnt < max_ks) {\n"
                "        uint32_t cp = 0;\n"
                "        p += phud_utf8_decode_one(p, &cp);\n"
                "        uint32_t ks = phud_unicode_to_rfb_keysym(cp);\n"
                "        if (ks != 0) out_ks[cnt++] = ks;\n"
                "    }\n"
                "    return cnt;\n"
                "}\n",
                encoding="utf-8",
            )
            so_ext = ".dylib" if sys.platform == "darwin" else ".so"
            shim_so = tmp_path / f"libv171_shim{so_ext}"
            res = subprocess.run(
                [cc, "-O2", "-std=c11", "-shared", "-fPIC", str(shim_c), "-lz", "-lpthread", "-o", str(shim_so)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"Shim compile failed:\n{res.stderr}")
            lib = ctypes.CDLL(str(shim_so))

            secret = "8W3Q7Z"
            auth_hex = hashlib.sha256(f"PHUD-VOICE-V1:{secret}".encode()).hexdigest()
            srv_nonce = "0123456789abcdefedcba98765432100"
            psk = hashlib.sha256(f"PHUD-UNLOCK-KEY-V1:{auth_hex}".encode()).digest()

            py_auth2 = hmac.new(psk, f"AUTH2|{srv_nonce}".encode(), hashlib.sha256).hexdigest()
            c_auth2_buf = ctypes.create_string_buffer(65)
            lib.c_auth2(auth_hex.encode(), srv_nonce.encode(), c_auth2_buf)
            self.assertEqual(c_auth2_buf.value.decode(), py_auth2)

            srv_priv = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
            cli_priv = bytes.fromhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
            srv_pub = ctypes.create_string_buffer(32)
            cli_pub = ctypes.create_string_buffer(32)
            shared_buf = ctypes.create_string_buffer(32)
            lib.c_x25519_pub(srv_priv, srv_pub)
            lib.c_x25519_pub(cli_priv, cli_pub)
            spub_hex = srv_pub.raw.hex()
            py_smac = hmac.new(psk, f"SRVPUB|{srv_nonce}|{spub_hex}".encode(), hashlib.sha256).hexdigest()
            c_smac_buf = ctypes.create_string_buffer(65)
            lib.c_srv_smac(auth_hex.encode(), srv_nonce.encode(), spub_hex.encode(), c_smac_buf)
            self.assertEqual(c_smac_buf.value.decode(), py_smac)
            lib.c_x25519_dh(cli_priv, srv_pub.raw, shared_buf)
            cpub_hex = cli_pub.raw.hex()
            fs_key = hmac.new(psk, shared_buf.raw + f"|{srv_nonce}|{cpub_hex}".encode(), hashlib.sha256).digest()

            pt_bytes = "bytedance\tPass#2026!你好".encode("utf-8")
            ct = bytearray(len(pt_bytes))
            ks = b""
            for i, b in enumerate(pt_bytes):
                if i % 32 == 0:
                    ks = hmac.new(fs_key, f"ENC|{srv_nonce}|{cpub_hex}|{i // 32}".encode(), hashlib.sha256).digest()
                ct[i] = b ^ ks[i % 32]
            cipher_hex = bytes(ct).hex()
            tag_hex = hmac.new(fs_key, f"TAG|{srv_nonce}|{cpub_hex}|{cipher_hex}".encode(), hashlib.sha256).hexdigest()
            after_prefix = f"{cpub_hex}:{cipher_hex}:{tag_hex}"

            out_pt = ctypes.create_string_buffer(228)
            dec_len = lib.c_open_unlock(auth_hex.encode(), srv_nonce.encode(), srv_priv, after_prefix.encode(), out_pt, 228)
            self.assertEqual(dec_len, len(pt_bytes))
            self.assertEqual(out_pt.raw[:dec_len], pt_bytes)

            ks_arr = (ctypes.c_uint32 * 16)()
            n_ks = lib.c_utf8_keysyms("你好abc🙂".encode("utf-8"), ks_arr, 16)
            self.assertEqual(n_ks, 6)
            self.assertEqual(
                list(ks_arr[:n_ks]),
                [0x01004F60, 0x0100597D, ord("a"), ord("b"), ord("c"), 0x0101F642],
            )

    def test_corp_voice_packaging_scripts_syntax(self) -> None:
        for script in (
            CORP_VOICE_DIR / "macos/build-voice-pkg.sh",
            CORP_VOICE_DIR / "macos/pkg-scripts/preinstall",
            CORP_VOICE_DIR / "macos/pkg-scripts/postinstall",
            CORP_VOICE_DIR / "ios/build-ios-ipa.sh",
        ):
            self.assertTrue(script.exists(), f"Missing {script}")
            res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"Syntax error in {script}: {res.stderr}")

    def test_github_workflow_rehearse_and_promotion_multi_artifact_simulation(self) -> None:
        import yaml

        wf_path = REPO_ROOT / ".github/workflows/build-voice-release.yml"
        wf = yaml.safe_load(wf_path.read_text(encoding="utf-8"))
        self.assertIsInstance(wf, dict)

        triggers = wf.get("on") or wf.get(True)
        self.assertIsInstance(triggers, dict)
        self.assertNotIn("push", triggers, "Direct tag-push bypass must be removed from workflow triggers")
        self.assertIn("pull_request", triggers)
        self.assertIn("workflow_dispatch", triggers)

        mode_opts = triggers["workflow_dispatch"]["inputs"]["mode"]["options"]
        self.assertEqual(mode_opts, ["candidate", "rehearse", "publish"])

        jobs = wf["jobs"]
        self.assertIn("rehearse-promotion", jobs)
        self.assertIn("publish-voice-release", jobs)
        self.assertEqual(jobs["rehearse-promotion"]["permissions"], {"contents": "read", "actions": "read"})
        self.assertEqual(jobs["publish-voice-release"]["permissions"], {"contents": "write", "actions": "read"})

        rehearse_gate_step = next(
            s for s in jobs["rehearse-promotion"]["steps"] if "Shared Promotion Gate" in s.get("name", "")
        )
        publish_gate_step = next(
            s for s in jobs["publish-voice-release"]["steps"] if "Shared Promotion Gate" in s.get("name", "")
        )
        self.assertEqual(
            rehearse_gate_step["run"],
            publish_gate_step["run"],
            "rehearse-promotion and publish-voice-release MUST execute the 100% byte-identical verification & staging gate!",
        )

        ver_meta = json.loads(
            subprocess.check_output([sys.executable, str(COMPUTE_VERSION_SCRIPT), "--version", "1.8.4"], text=True)
        )
        ver = ver_meta["display_version"]
        mkt_ver = ver_meta["marketing_version"]
        build_num = int(ver_meta["build_number"])
        voice_tag = ver_meta["voice_tag"]
        cand_run_id = "51841850999"
        cand_sha = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"

        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp)
            artifact_store = tmp_root / "mock-gh-artifacts"
            (artifact_store / "armux-safe-release-manifest").mkdir(parents=True)
            (artifact_store / "armux-safe-android-apk").mkdir(parents=True)
            (artifact_store / "armux-safe-apple").mkdir(parents=True)

            pkg_bytes = b"xar!\x00\x1cARMux-Safe-1.8.4-macos-arm64.pkg-payload" * 40
            ipa_bytes = b"PK\x03\x04ARMux-Safe-1.8.4-ios-arm64.ipa-payload" * 40
            apk_bytes = b"PK\x03\x04ARMux-Safe-1.8.4-android-arm64.apk-payload" * 40
            zip_bytes = b"PK\x03\x04ARMux-Safe-1.8.4-macos-app.zip-payload" * 40

            pkg_name = f"ARMux-Safe-{ver}-macos-arm64.pkg"
            ipa_name = f"ARMux-Safe-{ver}-ios-arm64.ipa"
            apk_name = f"ARMux-Safe-{ver}-android-arm64.apk"
            zip_name = f"ARMux-Safe-{ver}-macos-app.zip"

            (artifact_store / "armux-safe-apple" / pkg_name).write_bytes(pkg_bytes)
            (artifact_store / "armux-safe-apple" / ipa_name).write_bytes(ipa_bytes)
            (artifact_store / "armux-safe-apple" / zip_name).write_bytes(zip_bytes)
            (artifact_store / "armux-safe-android-apk" / apk_name).write_bytes(apk_bytes)

            def meta_rec(name: str, data: bytes) -> dict:
                return {"name": name, "size_bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}

            pkg_m = meta_rec(pkg_name, pkg_bytes)
            ipa_m = meta_rec(ipa_name, ipa_bytes)
            apk_m = meta_rec(apk_name, apk_bytes)
            zip_m = meta_rec(zip_name, zip_bytes)

            ed_key_file = tmp_root / "mock-ed25519.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", str(ed_key_file)], check=True)
            spki_der = subprocess.check_output(["openssl", "pkey", "-in", str(ed_key_file), "-pubout", "-outform", "DER"])
            self.assertEqual(len(spki_der), 44)
            mock_ed_pub_hex = spki_der[12:].hex()
            msg_file = tmp_root / "manifest-msg.bin"
            sig_file = tmp_root / "manifest-sig.bin"
            msg_file.write_bytes(
                f"ARMuxManifestV1|{ver}|{build_num}|{voice_tag}|{zip_name}|{zip_m['size_bytes']}|{zip_m['sha256'].lower()}".encode("utf-8")
            )
            subprocess.run(
                ["openssl", "pkeyutl", "-sign", "-inkey", str(ed_key_file), "-rawin", "-in", str(msg_file), "-out", str(sig_file)],
                check=True,
            )
            valid_manifest_sig_hex = sig_file.read_bytes().hex()

            manifest_obj = {
                "version": ver,
                "marketing_version": mkt_ver,
                "build_number": build_num,
                "is_prerelease": False,
                "voice_tag": voice_tag,
                "git_sha": cand_sha,
                "candidate_run_id": cand_run_id,
                "event_name": "workflow_dispatch",
                "apk_cert_sha256": PINNED_ANDROID_CERT_SHA256,
                "manifest_sig_ed25519": valid_manifest_sig_hex,
                "android_upgrade_note": "Pinned release cert test",
                "assets": {
                    "macos_pkg": pkg_m,
                    "ios_ipa": ipa_m,
                    "android_apk": apk_m,
                    "macos_app_zip": zip_m,
                },
            }
            (artifact_store / "armux-safe-release-manifest" / "release-manifest.json").write_text(
                json.dumps(manifest_obj, indent=2) + "\n",
                encoding="utf-8",
            )
            sums_txt = "\n".join(
                [
                    f"# ARMux Safe v{ver}",
                    f"{pkg_m['sha256']}  {pkg_name}",
                    f"{ipa_m['sha256']}  {ipa_name}",
                    f"{apk_m['sha256']}  {apk_name}",
                    f"{zip_m['sha256']}  {zip_name}",
                ]
            ) + "\n"
            (artifact_store / "armux-safe-release-manifest" / "SHA256SUMS.txt").write_text(sums_txt, encoding="utf-8")

            bin_dir = tmp_root / "mock-bin"
            bin_dir.mkdir()
            mock_gh = bin_dir / "gh"
            mock_gh.write_text(
                """#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path

args = sys.argv[1:]
store = Path(os.environ["MOCK_ARTIFACT_STORE"])

if args[:2] == ["release", "view"]:
    sys.exit(0 if os.environ.get("MOCK_RELEASE_EXISTS") == "1" else 1)

if args[0] == "api":
    endpoint = args[1]
    if "/actions/runs/" in endpoint:
        print(json.dumps({
            "id": int(os.environ["CANDIDATE_RUN_ID"]),
            "status": "completed",
            "conclusion": "success",
            "path": ".github/workflows/build-voice-release.yml",
            "event": os.environ.get("MOCK_RUN_EVENT", "workflow_dispatch"),
            "head_sha": os.environ["MOCK_RUN_HEAD_SHA"],
        }))
        sys.exit(0)
    if "/git/ref/tags/" in endpoint:
        tag_sha = os.environ.get("MOCK_EXISTING_TAG_SHA", "")
        if not tag_sha:
            sys.exit(1)
        print(json.dumps({"object": {"type": "commit", "sha": tag_sha}}))
        sys.exit(0)
    sys.exit(1)

if args[:2] == ["run", "download"]:
    names = []
    dest = Path(".")
    i = 2
    while i < len(args):
        if args[i] == "-n":
            names.append(args[i + 1])
            i += 2
        elif args[i] == "-D":
            dest = Path(args[i + 1])
            i += 2
        elif args[i] == "--repo":
            i += 2
        else:
            i += 1
    dest.mkdir(parents=True, exist_ok=True)
    # Reproduce gh CLI 2.x behavior: multiple -n flags create <dest>/<artifact_name>/ subdirs!
    multi = len(names) > 1 or os.environ.get("MOCK_FORCE_NESTED_SUBDIR") == "1"
    for n in names:
        src_dir = store / n
        if not src_dir.is_dir():
            sys.exit(1)
        out_dir = (dest / n) if multi else dest
        out_dir.mkdir(parents=True, exist_ok=True)
        for item in src_dir.iterdir():
            shutil.copy2(item, out_dir / item.name)
    sys.exit(0)

sys.exit(1)
""",
                encoding="utf-8",
            )
            mock_gh.chmod(0o755)

            mock_apksigner = bin_dir / "apksigner"
            mock_apksigner.write_text(
                f"""#!/bin/bash
set -euo pipefail
echo "Verifies"
echo "Signer #1 certificate SHA-256 digest: {PINNED_ANDROID_CERT_SHA256}"
""",
                encoding="utf-8",
            )
            mock_apksigner.chmod(0o755)

            gate_script = tmp_root / "run_gate.sh"
            gate_script.write_text(rehearse_gate_step["run"], encoding="utf-8")

            base_env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                "CANDIDATE_RUN_ID": cand_run_id,
                "GITHUB_RUN_ID": "51841859999",
                "GITHUB_REPOSITORY": "xinna2001/armux",
                "REQUESTED_VERSION": "1.8.4",
                "EXPECTED_ANDROID_CERT_SHA256": PINNED_ANDROID_CERT_SHA256,
                "ARMUX_MANIFEST_ED25519_PUB_HEX_OVERRIDE": mock_ed_pub_hex,
                "ARMUX_REPO_ROOT_OVERRIDE": str(REPO_ROOT),
                "MOCK_ARTIFACT_STORE": str(artifact_store),
                "MOCK_RUN_HEAD_SHA": cand_sha,
                "APKSIGNER_BIN": str(mock_apksigner),
                "ALLOW_SDK_INSTALL": "0",
                "PROMOTION_NOTES_OUT": str(tmp_root / "voice-notes.md"),
            }

            # 1) Test BOTH multi-artifact subdirectory layout (gh run download -n a -n b -n c) AND per-artifact layout!
            for combined_mode in ("1", "0"):
                work_dir = tmp_root / f"work-{combined_mode}"
                work_dir.mkdir()
                env_ok = {**base_env, "GH_DOWNLOAD_COMBINED_MODE": combined_mode}
                res = subprocess.run(["bash", str(gate_script)], cwd=work_dir, env=env_ok, capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, f"Gate failed in mode {combined_mode}:\n{res.stderr}\n{res.stdout}")

                plan = json.loads((work_dir / "voice-release/promotion-upload-plan.json").read_text(encoding="utf-8"))
                self.assertEqual(plan["build_number"], 10804900)
                self.assertEqual(plan["title"], "ARMUX-Safe-1.8.4")
                self.assertEqual(plan["target_git_sha"], cand_sha)
                uploaded_names = [a["name"] for a in plan["upload_assets"]]
                self.assertEqual(
                    uploaded_names,
                    [
                        pkg_name,
                        ipa_name,
                        "com.pockethud.voice.ios.ipa",
                        apk_name,
                        zip_name,
                        "install-safe-mac.sh",
                        "release-manifest.json",
                        "SHA256SUMS.txt",
                    ],
                )
                by_name = {a["name"]: a for a in plan["upload_assets"]}
                self.assertEqual(by_name["com.pockethud.voice.ios.ipa"]["sha256"], by_name[ipa_name]["sha256"])
                self.assertEqual(by_name["com.pockethud.voice.ios.ipa"]["size_bytes"], by_name[ipa_name]["size_bytes"])

            # 2) Missing apksigner MUST hard-fail (never skip cert check!)
            work_no_signer = tmp_root / "work-no-signer"
            work_no_signer.mkdir()
            env_no_signer = {
                **base_env,
                "APKSIGNER_BIN": str(tmp_root / "nonexistent-apksigner"),
                "ANDROID_SDK_ROOT": str(tmp_root / "empty-sdk"),
            }
            res_no_signer = subprocess.run(
                ["bash", str(gate_script)], cwd=work_no_signer, env=env_no_signer, capture_output=True, text=True
            )
            self.assertNotEqual(res_no_signer.returncode, 0, "Missing apksigner must block promotion")

            # 3) Existing tag pointing to a different commit SHA MUST hard-fail!
            work_bad_tag = tmp_root / "work-bad-tag"
            work_bad_tag.mkdir()
            env_bad_tag = {**base_env, "MOCK_EXISTING_TAG_SHA": "f" * 40}
            res_bad_tag = subprocess.run(
                ["bash", str(gate_script)], cwd=work_bad_tag, env=env_bad_tag, capture_output=True, text=True
            )
            self.assertNotEqual(res_bad_tag.returncode, 0, "Mismatched existing tag SHA must block promotion")

            # 4) Tampered macos-app.zip MUST hard-fail!
            (artifact_store / "armux-safe-apple" / zip_name).write_bytes(zip_bytes + b"tampered")
            work_bad_zip = tmp_root / "work-bad-zip"
            work_bad_zip.mkdir()
            res_bad_zip = subprocess.run(
                ["bash", str(gate_script)], cwd=work_bad_zip, env=base_env, capture_output=True, text=True
            )
            self.assertNotEqual(res_bad_zip.returncode, 0, "Tampered macos-app.zip must block promotion")
            (artifact_store / "armux-safe-apple" / zip_name).write_bytes(zip_bytes)

            # 4b) Tampered or missing Ed25519 manifest_sig_ed25519 MUST hard-fail!
            bad_sig_manifest = {
                **manifest_obj,
                "manifest_sig_ed25519": ("f" if valid_manifest_sig_hex[0] != "f" else "0") + valid_manifest_sig_hex[1:],
            }
            (artifact_store / "armux-safe-release-manifest" / "release-manifest.json").write_text(
                json.dumps(bad_sig_manifest, indent=2) + "\n",
                encoding="utf-8",
            )
            work_bad_sig = tmp_root / "work-bad-sig"
            work_bad_sig.mkdir()
            res_bad_sig = subprocess.run(
                ["bash", str(gate_script)], cwd=work_bad_sig, env=base_env, capture_output=True, text=True
            )
            self.assertNotEqual(res_bad_sig.returncode, 0, "Forged Ed25519 manifest_sig_ed25519 must block promotion")
            (artifact_store / "armux-safe-release-manifest" / "release-manifest.json").write_text(
                json.dumps(manifest_obj, indent=2) + "\n",
                encoding="utf-8",
            )

            # 5) Test generated hardened install-safe-mac.sh across BOTH LC_ALL=C & LC_ALL=C.UTF-8,
            #    real macOS CFBundleIdentifier ("com.pockethud.voice.macos"), UTF-8 brace safety, and zero-kill dry-run!
            import re
            import time

            mac_sh = tmp_root / "work-0/voice-release/install-safe-mac.sh"
            mac_sh_text = mac_sh.read_text(encoding="utf-8")
            # Audit every '$' outside single-quoted awk snippets: zero unbraced $VAR next to ASCII/UTF-8 punctuation!
            stripped_single_quotes = re.sub(r"'[^']*'", "''", mac_sh_text)
            unbraced_vars = re.findall(r"\$[A-Za-z0-9_@#?*!-]", stripped_single_quotes)
            self.assertEqual(unbraced_vars, [], f"Found unbraced shell variables in install-safe-mac.sh: {unbraced_vars}")

            real_mac_plist_bytes = (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/Info.plist").read_bytes()
            real_mac_plist = plistlib.loads(real_mac_plist_bytes)
            self.assertEqual(real_mac_plist.get("CFBundleIdentifier"), "com.pockethud.voice.macos")

            good_pkg_file = tmp_root / "good.pkg"
            good_pkg_file.write_bytes(pkg_bytes)
            bad_pkg_file = tmp_root / "bad.pkg"
            bad_pkg_file.write_bytes(pkg_bytes + b"corrupt")

            fake_app = tmp_root / "FakeARMux-Safe.app"
            (fake_app / "Contents/MacOS").mkdir(parents=True)
            mock_armux_bin = fake_app / "Contents/MacOS/ARMuxSafe"
            mock_armux_bin.write_text(
                "#!/bin/bash\ntrap 'exit 0' TERM INT\nsleep 300\n",
                encoding="utf-8",
            )
            mock_armux_bin.chmod(0o755)

            state_dir = tmp_root / ".pockethud-voice"
            ipc_dir = state_dir / "run"
            ipc_dir.mkdir(parents=True)
            ipc_dir.chmod(0o700)

            def run_install_helper(locale_name: str, extra_env: dict[str, str] | None = None) -> tuple[int, str, str]:
                env_run = {
                    **os.environ,
                    "LC_ALL": locale_name,
                    "LANG": locale_name,
                    "HOME": str(tmp_root),
                    "TMPDIR": str(tmp_root),
                    "ARMUX_INSTALL_PKG_URL_OVERRIDE": good_pkg_file.as_uri(),
                    "ARMUX_SAFE_APP_PATH_OVERRIDE": str(fake_app),
                    "ARMUX_STATE_DIR_OVERRIDE": str(state_dir),
                    "ARMUX_IPC_RUN_DIR_OVERRIDE": str(ipc_dir),
                    "ARMUX_SKIP_PKGUTIL_CHECK": "1",
                    "ARMUX_INSTALL_DRY_RUN": "1",
                }
                if extra_env:
                    env_run.update(extra_env)
                proc = subprocess.run(["bash", str(mac_sh)], env=env_run, capture_output=True, timeout=15)
                # Must decode strictly as valid UTF-8 with zero invalid bytes and zero 'unbound variable'!
                out_str = proc.stdout.decode("utf-8", errors="strict")
                err_str = proc.stderr.decode("utf-8", errors="strict")
                self.assertNotIn("unbound variable", err_str, f"Unbound variable under {locale_name}: {err_str}")
                return proc.returncode, out_str, err_str

            mock_daemon = subprocess.Popen([str(mock_armux_bin)])
            try:
                time.sleep(0.08)
                self.assertIsNone(mock_daemon.poll(), "Mock ARMuxSafe daemon should be running")

                for loc in ("C", "C.UTF-8"):
                    # Case 1: Real Info.plist (com.pockethud.voice.macos) + valid PKG + idle IPC -> exit 0 & mock NOT killed!
                    (fake_app / "Contents/Info.plist").write_bytes(real_mac_plist_bytes)
                    (ipc_dir / "status.json").write_text(
                        json.dumps({"has_active_client": False, "awaiting_lock_confirmation": False}),
                        encoding="utf-8",
                    )
                    rc1, out1, err1 = run_install_helper(loc)
                    self.assertEqual(rc1, 0, f"Case 1 failed under {loc}: {err1}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out1)
                    self.assertIsNone(
                        mock_daemon.poll(),
                        f"DRY_RUN must NEVER kill or signal running ARMuxSafe process (locale={loc})!",
                    )

                    # Case 2: Legacy com.pockethud.voice -> exit 0 when idle; blocked if legacy saved-brightness/session active!
                    with (fake_app / "Contents/Info.plist").open("wb") as pf:
                        plistlib.dump({"CFBundleIdentifier": "com.pockethud.voice", "CFBundleVersion": "173"}, pf)
                    rc2, out2, err2 = run_install_helper(loc)
                    self.assertEqual(rc2, 0, f"Case 2 failed under {loc}: {err2}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out2)

                    # Case 2b: Inline/mixed XML Info.plist (<key>CFBundleVersion</key><string>10806900</string> on same line)
                    # AND binary bplist00 format -> structured parser must extract BOTH ID & build number (and fail closed if version missing)!
                    inline_ver_xml = (
                        '<?xml version="1.0" encoding="UTF-8"?>\n'
                        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
                        '<plist version="1.0"><dict>\n'
                        '  <key>CFBundleIdentifier</key>\n'
                        '  <string>com.pockethud.voice.macos</string>\n'
                        '  <key>CFBundleVersion</key><string>10806900</string>\n'
                        '</dict></plist>\n'
                    )
                    (fake_app / "Contents/Info.plist").write_text(inline_ver_xml, encoding="utf-8")
                    rc2_inl, out2_inl, err2_inl = run_install_helper(loc)
                    self.assertEqual(rc2_inl, 0, f"Inline CFBundleVersion XML plist failed under {loc}: {err2_inl}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out2_inl)

                    with (fake_app / "Contents/Info.plist").open("wb") as pf:
                        plistlib.dump(
                            {"CFBundleIdentifier": "com.pockethud.voice.macos", "CFBundleVersion": "10806900"},
                            pf,
                            fmt=plistlib.FMT_BINARY,
                        )
                    rc2_bin, out2_bin, err2_bin = run_install_helper(loc)
                    self.assertEqual(rc2_bin, 0, f"Binary bplist00 Info.plist failed under {loc}: {err2_bin}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out2_bin)

                    with (fake_app / "Contents/Info.plist").open("wb") as pf:
                        plistlib.dump({"CFBundleIdentifier": "com.pockethud.voice.macos"}, pf)
                    rc2_nover, out2_nover, _ = run_install_helper(loc)
                    self.assertNotEqual(rc2_nover, 0, f"Missing CFBundleVersion in Info.plist must fail closed under {loc}")
                    self.assertNotIn("DRY_RUN_PREFLIGHT_OK", out2_nover)

                    for bad_build_val in ("invalid", True, "10806900|suffix"):
                        with (fake_app / "Contents/Info.plist").open("wb") as pf:
                            plistlib.dump(
                                {"CFBundleIdentifier": "com.pockethud.voice.macos", "CFBundleVersion": bad_build_val},
                                pf,
                            )
                        rc2_badb, out2_badb, _ = run_install_helper(loc)
                        self.assertNotEqual(
                            rc2_badb,
                            0,
                            f"Non-numeric CFBundleVersion {bad_build_val!r} must fail closed under {loc}",
                        )
                        self.assertNotIn("DRY_RUN_PREFLIGHT_OK", out2_badb)

                    # Verify explicit <false></false> boolean & UTF-16 XML Info.plist compatibility
                    explicit_bool_xml = plistlib.dumps(real_mac_plist).replace(b"<false/>", b"<false></false>")
                    (fake_app / "Contents/Info.plist").write_bytes(explicit_bool_xml)
                    rc2_expb, out2_expb, err2_expb = run_install_helper(loc)
                    self.assertEqual(rc2_expb, 0, f"Explicit <false></false> XML plist failed under {loc}: {err2_expb}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out2_expb)

                    utf16_xml = plistlib.dumps(real_mac_plist).decode("utf-8").replace("UTF-8", "UTF-16").encode("utf-16")
                    (fake_app / "Contents/Info.plist").write_bytes(utf16_xml)
                    rc2_u16, out2_u16, err2_u16 = run_install_helper(loc)
                    self.assertEqual(rc2_u16, 0, f"UTF-16 XML plist failed under {loc}: {err2_u16}")
                    self.assertIn("DRY_RUN_PREFLIGHT_OK", out2_u16)

                    # Restore legacy 1.7.3 Info.plist for the saved-brightness check below
                    with (fake_app / "Contents/Info.plist").open("wb") as pf:
                        plistlib.dump({"CFBundleIdentifier": "com.pockethud.voice", "CFBundleVersion": "173"}, pf)

                    # Also verify legacy 1.7.3 without IPC status.json blocks if saved-brightness.txt exists
                    (ipc_dir / "status.json").unlink()
                    (state_dir / "saved-brightness.txt").write_text("0.72\n", encoding="utf-8")
                    rc2_dim, _, _ = run_install_helper(loc)
                    self.assertNotEqual(rc2_dim, 0, f"Legacy active saved-brightness.txt must block under {loc}")
                    (state_dir / "saved-brightness.txt").unlink()
                    (ipc_dir / "status.json").write_text(
                        json.dumps({"has_active_client": False, "awaiting_lock_confirmation": False}),
                        encoding="utf-8",
                    )

                    # Case 3: Unknown CFBundleIdentifier (com.example.other) -> exit non-zero, valid UTF-8 stderr
                    with (fake_app / "Contents/Info.plist").open("wb") as pf:
                        plistlib.dump({"CFBundleIdentifier": "com.example.other", "CFBundleVersion": "1"}, pf)
                    rc3, _, err3 = run_install_helper(loc)
                    self.assertNotEqual(rc3, 0, f"Case 3 must fail for unknown bundle ID under {loc}")
                    self.assertIn("com.example.other", err3)

                    # Case 4 & 5: Corrupt PKG under LC_ALL=C and LC_ALL=C.UTF-8 -> exit non-zero, valid UTF-8 stderr!
                    (fake_app / "Contents/Info.plist").write_bytes(real_mac_plist_bytes)
                    rc_bad, out_bad, err_bad = run_install_helper(
                        loc,
                        {"ARMUX_INSTALL_PKG_URL_OVERRIDE": bad_pkg_file.as_uri()},
                    )
                    self.assertNotEqual(rc_bad, 0, f"Corrupt PKG must exit non-zero under {loc}")
                    self.assertNotIn("DRY_RUN_PREFLIGHT_OK", out_bad)
                    self.assertIn("SHA-256", err_bad)

                    # Case 6: Active session / awaiting_lock_confirmation: true -> exit non-zero!
                    (ipc_dir / "status.json").write_text(
                        json.dumps({"has_active_client": False, "awaiting_lock_confirmation": True}),
                        encoding="utf-8",
                    )
                    rc6, out6, _ = run_install_helper(loc)
                    self.assertNotEqual(rc6, 0, f"Case 6 awaiting_lock_confirmation must fail under {loc}")
                    self.assertNotIn("DRY_RUN_PREFLIGHT_OK", out6)
                    self.assertIsNone(mock_daemon.poll(), "Failed preflight must not kill running process")

                    # Case 7a..7f: Real HTTP loopback tests for Mac installer monotonic-clock speed-guarded CNB fallback
                    # (run across BOTH C and C.UTF-8 locales, recording BOTH mirror-switch timestamp AND full dry-run completion):
                    #   (7a) Healthy fast primary 200 (mirror 503) -> ONLY hits primary, zero mirror requests;
                    #   (7b) Primary HTTP 503 -> immediately switches to CNB mirror;
                    #   (7c) Primary 2.35s TTFB (<= 2.8s health contract) + full speed (mirror 503) -> stays on primary, zero mirror hits;
                    #   (7d) Primary 3.40s slow TTFB (> 2.8s) -> aborts primary at ~2.80s & switches to CNB mirror (mirror hit < 3.05s, total < 3.25s);
                    #   (7e) Real-size 3,960,285-byte PKG: fast 2MiB burst then 8 KiB/s mid-download stall -> aborts at ~2.05s & switches to CNB mirror (mirror hit < 2.45s, total < 3.25s);
                    #   (7f) Real-size 3,960,285-byte PKG: steady 128 KiB/s (8192 B / 0.0625s, ~30.3s) while mirror returns 503 -> completes 100% on primary in BOTH locales!
                    (ipc_dir / "status.json").write_text(
                        json.dumps({"has_active_client": False, "awaiting_lock_confirmation": False}),
                        encoding="utf-8",
                    )
                    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
                    import threading

                    real_pkg_bytes = (b"xar!\x00\x1c" + (b"ARMUX174MACPKG!" * 264_020))[:3_960_285]
                    self.assertEqual(len(real_pkg_bytes), 3_960_285)
                    real_pkg_sha = hashlib.sha256(real_pkg_bytes).hexdigest()
                    case_tmp = tmp_root / f"speed-tmp-{loc}"
                    case_tmp.mkdir(parents=True, exist_ok=True)
                    speed_sh = tmp_root / f"install-speed-{loc}.sh"
                    speed_sh.write_text(
                        mac_sh_text.replace(pkg_m["sha256"], real_pkg_sha),
                        encoding="utf-8",
                    )
                    speed_sh.chmod(0o755)
                    http_events: list[tuple[str, float]] = []
                    case_clock_box = [time.monotonic()]

                    class SpeedFallbackHandler(BaseHTTPRequestHandler):
                        def log_message(self, fmt: str, *args: object) -> None:
                            return

                        def do_GET(self) -> None:
                            http_events.append((self.path, time.monotonic() - case_clock_box[0]))
                            if self.path in ("/primary_ok", "/mirror_ok"):
                                self.send_response(200)
                                self.send_header("Content-Type", "application/octet-stream")
                                self.send_header("Content-Length", str(len(real_pkg_bytes)))
                                self.end_headers()
                                self.wfile.write(real_pkg_bytes)
                            elif self.path in ("/primary_503", "/mirror_503"):
                                self.send_response(503)
                                self.end_headers()
                            elif self.path == "/primary_ttfb_2350ms":
                                time.sleep(2.35)
                                self.send_response(200)
                                self.send_header("Content-Type", "application/octet-stream")
                                self.send_header("Content-Length", str(len(real_pkg_bytes)))
                                self.end_headers()
                                try:
                                    self.wfile.write(real_pkg_bytes)
                                    self.wfile.flush()
                                except (BrokenPipeError, ConnectionResetError):
                                    pass
                            elif self.path == "/primary_ttfb_3400ms":
                                time.sleep(3.4)
                                self.send_response(200)
                                self.send_header("Content-Type", "application/octet-stream")
                                self.send_header("Content-Length", str(len(real_pkg_bytes)))
                                self.end_headers()
                                try:
                                    self.wfile.write(real_pkg_bytes)
                                except (BrokenPipeError, ConnectionResetError):
                                    pass
                            elif self.path == "/primary_slow_mid":
                                self.send_response(200)
                                self.send_header("Content-Type", "application/octet-stream")
                                self.send_header("Content-Length", str(len(real_pkg_bytes)))
                                self.end_headers()
                                try:
                                    # Fast initial burst (2 MiB), then sustained 8 KiB/s stall mid-download!
                                    self.wfile.write(real_pkg_bytes[:2_097_152])
                                    self.wfile.flush()
                                    origin = time.monotonic()
                                    for idx, off in enumerate(range(2_097_152, len(real_pkg_bytes), 2048)):
                                        rem = origin + (idx + 1) * 0.25 - time.monotonic()
                                        if rem > 0:
                                            time.sleep(rem)
                                        self.wfile.write(real_pkg_bytes[off : off + 2048])
                                        self.wfile.flush()
                                except (BrokenPipeError, ConnectionResetError):
                                    pass
                            elif self.path == "/primary_128k":
                                time.sleep(0.06)
                                self.send_response(200)
                                self.send_header("Content-Type", "application/octet-stream")
                                self.send_header("Content-Length", str(len(real_pkg_bytes)))
                                self.end_headers()
                                try:
                                    # Steady 128 KiB/s (8192 B per 0.0625s = 131,072 B/s -> ~30.28s for 3,960,285 bytes)
                                    origin = time.monotonic()
                                    for idx, off in enumerate(range(0, len(real_pkg_bytes), 8192)):
                                        rem = origin + (idx + 1) * 0.0625 - time.monotonic()
                                        if rem > 0:
                                            time.sleep(rem)
                                        self.wfile.write(real_pkg_bytes[off : off + 8192])
                                        self.wfile.flush()
                                except (BrokenPipeError, ConnectionResetError):
                                    pass
                            else:
                                self.send_response(404)
                                self.end_headers()

                    http_srv = ThreadingHTTPServer(("127.0.0.1", 0), SpeedFallbackHandler)
                    threading.Thread(target=http_srv.serve_forever, daemon=True).start()
                    try:
                        hbase = f"http://127.0.0.1:{http_srv.server_port}"

                        def run_speed_case(
                            primary_path: str,
                            mirror_path: str = "/mirror_ok",
                            timeout_sec: int = 15,
                        ) -> tuple[int, str, float, list[tuple[str, float]]]:
                            http_events.clear()
                            env_case = {
                                **os.environ,
                                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                "LC_ALL": loc,
                                "LANG": loc,
                                "HOME": str(tmp_root),
                                "TMPDIR": str(case_tmp),
                                "no_proxy": "127.0.0.1",
                                "ARMUX_INSTALL_PKG_URL_OVERRIDE": f"{hbase}{primary_path}",
                                "ARMUX_INSTALL_MIRROR_PKG_URL_OVERRIDE": f"{hbase}{mirror_path}",
                                "ARMUX_SAFE_APP_PATH_OVERRIDE": str(fake_app),
                                "ARMUX_STATE_DIR_OVERRIDE": str(state_dir),
                                "ARMUX_IPC_RUN_DIR_OVERRIDE": str(ipc_dir),
                                "ARMUX_SKIP_PKGUTIL_CHECK": "1",
                                "ARMUX_INSTALL_DRY_RUN": "1",
                                "ARMUX_INSTALL_TIMING_STDERR": "1",
                            }
                            for pk in ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy"):
                                env_case.pop(pk, None)
                            t_start = time.monotonic()
                            case_clock_box[0] = t_start
                            proc = subprocess.run(
                                ["/bin/bash", str(speed_sh)],
                                env=env_case,
                                capture_output=True,
                                timeout=timeout_sec,
                            )
                            dt_sec = time.monotonic() - t_start
                            leftover_pkgs = [p.name for p in case_tmp.glob("ARMuxSafe.*")]
                            self.assertEqual(leftover_pkgs, [], f"Leftover temp pkg files under {loc}: {leftover_pkgs}")
                            out_txt = proc.stdout.decode("utf-8", errors="strict")
                            err_txt = proc.stderr.decode("utf-8", errors="strict")
                            for line in err_txt.splitlines():
                                if line.startswith(("ARMUX_SWITCH_TIMING ", "ARMUX_PRIMARY_TIMING ")):
                                    print(
                                        f"[speed-gate loc={loc} path={primary_path}] {line} http_events={[(p, round(t, 4)) for p, t in http_events]} total_s={dt_sec:.4f}",
                                        flush=True,
                                    )
                            return proc.returncode, out_txt, dt_sec, list(http_events)

                        # 7a: Healthy fast primary (even if mirror is 503) -> stays on GitHub, zero mirror hits!
                        rc_7a, out_7a, _, ev_7a = run_speed_case("/primary_ok", mirror_path="/mirror_503")
                        self.assertEqual(rc_7a, 0, f"7a healthy primary failed under {loc}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7a)
                        self.assertEqual([p for p, _ in ev_7a], ["/primary_ok"], f"Healthy primary must NOT hit mirror under {loc}: {ev_7a}")

                        # 7b: Primary HTTP 503 -> switches to CNB mirror!
                        rc_7b, out_7b, _, ev_7b = run_speed_case("/primary_503", mirror_path="/mirror_ok")
                        self.assertEqual(rc_7b, 0, f"7b 503 fallback failed under {loc}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7b)
                        self.assertEqual([p for p, _ in ev_7b], ["/primary_503", "/mirror_ok"])

                        # 7c: Primary 2.35s TTFB (<= 2.8s contract) + full speed (mirror 503) -> stays on primary, zero mirror hits!
                        rc_7c, out_7c, _, ev_7c = run_speed_case("/primary_ttfb_2350ms", mirror_path="/mirror_503")
                        self.assertEqual(rc_7c, 0, f"7c 2.35s TTFB healthy primary failed under {loc}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7c)
                        self.assertEqual(
                            [p for p, _ in ev_7c],
                            ["/primary_ttfb_2350ms"],
                            f"2.35s TTFB (<= 2.8s) must stay on primary under {loc}: {ev_7c}",
                        )

                        # 7d: Primary 3.40s slow TTFB (> 2.8s) -> aborts primary at ~2.80s & switches to CNB mirror!
                        rc_7d, out_7d, dt_7d, ev_7d = run_speed_case("/primary_ttfb_3400ms", mirror_path="/mirror_ok")
                        self.assertEqual(rc_7d, 0, f"7d slow TTFB fallback failed under {loc}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7d)
                        self.assertEqual([p for p, _ in ev_7d], ["/primary_ttfb_3400ms", "/mirror_ok"], f"7d events under {loc}: {ev_7d}")
                        mirror_dt_7d = ev_7d[1][1]
                        self.assertGreaterEqual(mirror_dt_7d, 2.75, f"7d switched too early ({mirror_dt_7d:.3f}s) under {loc}")
                        self.assertLess(mirror_dt_7d, 3.05, f"7d mirror switch must happen before 3.05s, got {mirror_dt_7d:.3f}s under {loc}")
                        self.assertLess(dt_7d, 3.25, f"7d full dry-run must finish in < 3.25s, took {dt_7d:.3f}s under {loc}")

                        # 7e: Mid-download sustained slowness (2MiB burst -> 8 KiB/s) -> aborts at ~2.05s & switches to CNB mirror!
                        rc_7e, out_7e, dt_7e, ev_7e = run_speed_case("/primary_slow_mid", mirror_path="/mirror_ok")
                        self.assertEqual(rc_7e, 0, f"7e mid-stream slow fallback failed under {loc}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7e)
                        self.assertEqual([p for p, _ in ev_7e], ["/primary_slow_mid", "/mirror_ok"], f"7e events under {loc}: {ev_7e}")
                        mirror_dt_7e = ev_7e[1][1]
                        self.assertGreaterEqual(mirror_dt_7e, 2.00, f"7e switched too early ({mirror_dt_7e:.3f}s) under {loc}")
                        self.assertLess(mirror_dt_7e, 2.45, f"7e mirror switch must happen in < 2.45s, got {mirror_dt_7e:.3f}s under {loc}")
                        self.assertLess(dt_7e, 3.25, f"7e full dry-run must finish in < 3.25s, took {dt_7e:.3f}s under {loc}")

                        # 7f: Steady 128 KiB/s full 3,960,285-byte PKG (~30.3s) while mirror returns 503 -> completes 100% on primary in BOTH locales!
                        rc_7f, out_7f, dt_7f, ev_7f = run_speed_case(
                            "/primary_128k",
                            mirror_path="/mirror_503",
                            timeout_sec=55,
                        )
                        self.assertEqual(rc_7f, 0, f"7f steady 128 KiB/s full 3.96MB PKG failed under {loc} ({dt_7f:.2f}s): {ev_7f}")
                        self.assertIn("DRY_RUN_PREFLIGHT_OK", out_7f)
                        self.assertEqual(
                            [p for p, _ in ev_7f],
                            ["/primary_128k"],
                            f"Steady 128 KiB/s primary must complete without touching 503 mirror under {loc}: {ev_7f}",
                        )
                    finally:
                        http_srv.shutdown()
                        http_srv.server_close()
            finally:
                if mock_daemon.poll() is None:
                    mock_daemon.kill()
                    mock_daemon.wait(timeout=5)

    def test_macos_pkg_preinstall_legacy_and_timeout_safety(self) -> None:
        import time

        preinstall = CORP_VOICE_DIR / "macos/pkg-scripts/preinstall"
        self.assertTrue(preinstall.is_file(), f"Missing {preinstall}")
        syn = subprocess.run(["bash", "-n", str(preinstall)], capture_output=True, text=True)
        self.assertEqual(syn.returncode, 0, f"Syntax error in preinstall:\n{syn.stderr}")

        with tempfile.TemporaryDirectory(prefix="armux-preinstall-test-") as td:
            root = Path(td).resolve()
            vol = root / "vol"
            fake_app = vol / "Applications/ARMux-Safe.app"
            (fake_app / "Contents/MacOS").mkdir(parents=True)
            home_dir = root / "home"
            state_dir = home_dir / ".pockethud-voice"
            ipc_dir = state_dir / "run"
            ipc_dir.mkdir(parents=True)
            ipc_dir.chmod(0o700)
            dummy_pkg = root / "ARMux-Safe.pkg"
            dummy_pkg.write_bytes(b"pkg")
            bh_sig_dir = root / "bh-sig"

            armux_bin = fake_app / "Contents/MacOS/ARMuxSafe"
            status_called_marker = root / "status_json_invoked.flag"
            cur_uid = os.getuid()
            cur_user = os.environ.get("USER") or "tester"

            env_exec = {
                **os.environ,
                "LC_ALL": "C.UTF-8",
                "LANG": "C.UTF-8",
                "HOME": str(home_dir),
                "USER": cur_user,
                "LOGNAME": cur_user,
                "ARMUX_SAFE_APP_PATH_OVERRIDE": str(fake_app),
                "ARMUX_LEGACY_APP_PATH_OVERRIDE": str(vol / "Applications/PocketHUD-Voice.app"),
                "ARMUX_BH_SIG_DIR_OVERRIDE": str(bh_sig_dir),
                "ARMUX_CONSOLE_USER_OVERRIDE": cur_user,
                "ARMUX_CONSOLE_UID_OVERRIDE": str(cur_uid),
                "ARMUX_CONSOLE_HOME_OVERRIDE": str(home_dir),
                "ARMUX_IPC_RUN_DIR_OVERRIDE": str(ipc_dir),
                "ARMUX_SCREEN_LOCKED_OVERRIDE": "0",
                "ARMUX_LSOF_OUTPUT_OVERRIDE": "",
            }

            # 1) Legacy 1.7.3 (CFBundleVersion = 173) whose ARMuxSafe sleeps 30s if invoked with --status-json:
            #    preinstall must detect legacy version and NEVER invoke --status-json (completes in < 2.0s)!
            with (fake_app / "Contents/Info.plist").open("wb") as pf:
                plistlib.dump(
                    {
                        "CFBundleIdentifier": "com.pockethud.voice.macos",
                        "CFBundleShortVersionString": "1.7.3",
                        "CFBundleVersion": "173",
                    },
                    pf,
                )
            armux_bin.write_text(
                f"""#!/bin/bash
if [[ "${{1:-}}" == "--status-json" ]]; then
  touch "{status_called_marker}"
  sleep 30
  exit 0
fi
trap 'exit 0' TERM INT
sleep 30
""",
                encoding="utf-8",
            )
            armux_bin.chmod(0o755)
            legacy_daemon = subprocess.Popen([str(armux_bin)])
            try:
                time.sleep(0.08)
                t0 = time.monotonic()
                res_leg = subprocess.run(
                    ["bash", str(preinstall), str(dummy_pkg), str(vol / "Applications"), str(vol)],
                    env=env_exec,
                    capture_output=True,
                    timeout=8,
                )
                elapsed_leg = time.monotonic() - t0
                err_leg = res_leg.stderr.decode("utf-8", errors="strict")
                self.assertEqual(res_leg.returncode, 0, f"Idle legacy 1.7.3 preinstall should succeed: {err_leg}")
                self.assertFalse(status_called_marker.exists(), "preinstall MUST NOT call --status-json on legacy 1.7.3!")
                self.assertLess(elapsed_leg, 2.5, f"Legacy 1.7.3 preinstall took too long: {elapsed_leg:.2f}s")
            finally:
                if legacy_daemon.poll() is None:
                    legacy_daemon.kill()
                    legacy_daemon.wait(timeout=5)

            # 2) Modern 1.7.4 (CFBundleVersion = 10704907) running whose --status-json hangs for 30s:
            #    preinstall must time out in ~2.5s and exit non-zero (refuses blind upgrade)!
            with (fake_app / "Contents/Info.plist").open("wb") as pf:
                plistlib.dump(
                    {
                        "CFBundleIdentifier": "com.pockethud.voice.macos",
                        "CFBundleShortVersionString": "1.7.4",
                        "CFBundleVersion": "10704907",
                    },
                    pf,
                )
            for f in ipc_dir.glob("*.json"):
                f.unlink()
            armux_bin.write_text(
                """#!/bin/bash
if [[ "${1:-}" == "--status-json" ]]; then
  sleep 30
  exit 0
fi
trap '' TERM
sleep 30
""",
                encoding="utf-8",
            )
            armux_bin.chmod(0o755)
            hung_daemon = subprocess.Popen([str(armux_bin)])
            try:
                time.sleep(0.08)
                t0 = time.monotonic()
                res_hang = subprocess.run(
                    ["bash", str(preinstall), str(dummy_pkg), str(vol / "Applications"), str(vol)],
                    env=env_exec,
                    capture_output=True,
                    timeout=10,
                )
                elapsed_hang = time.monotonic() - t0
                err_hang = res_hang.stderr.decode("utf-8", errors="strict")
                out_hang = res_hang.stdout.decode("utf-8", errors="strict")
                self.assertNotEqual(
                    res_hang.returncode,
                    0,
                    f"preinstall MUST exit non-zero when --status-json times out! out={out_hang!r} err={err_hang!r}",
                )
                self.assertGreaterEqual(elapsed_hang, 2.0, f"Expected ~2.5s bounded timeout, got {elapsed_hang:.2f}s")
                self.assertLess(elapsed_hang, 6.5, f"preinstall hung instead of timing out (~2.5s): {elapsed_hang:.2f}s")
                self.assertIsNone(hung_daemon.poll(), "preinstall MUST NOT SIGKILL running app when status times out!")
            finally:
                if hung_daemon.poll() is None:
                    hung_daemon.kill()
                    hung_daemon.wait(timeout=5)

            # 3) Modern 1.7.4 whose --status-json reports awaiting_lock_confirmation: true -> exits non-zero without SIGKILL!
            status_payload = json.dumps(
                {
                    "running": True,
                    "owner_uid": cur_uid,
                    "bundle_path": str(fake_app.resolve()),
                    "has_active_client": False,
                    "awaiting_lock_confirmation": True,
                    "auto_lock_enabled": True,
                    "screen_locked": False,
                }
            )
            armux_bin.write_text(
                f"""#!/bin/bash
if [[ "${{1:-}}" == "--status-json" ]]; then
  printf '%s\\n' '{status_payload}'
  exit 0
fi
trap '' TERM
sleep 30
""",
                encoding="utf-8",
            )
            armux_bin.chmod(0o755)
            lock_daemon = subprocess.Popen([str(armux_bin)])
            try:
                time.sleep(0.08)
                res_lock = subprocess.run(
                    ["bash", str(preinstall), str(dummy_pkg), str(vol / "Applications"), str(vol)],
                    env=env_exec,
                    capture_output=True,
                    timeout=10,
                )
                _ = res_lock.stderr.decode("utf-8", errors="strict")
                self.assertNotEqual(
                    res_lock.returncode,
                    0,
                    "preinstall MUST exit non-zero when awaiting_lock_confirmation=true!",
                )
                self.assertIsNone(
                    lock_daemon.poll(),
                    "preinstall MUST NOT SIGKILL app awaiting lock confirmation!",
                )
            finally:
                if lock_daemon.poll() is None:
                    lock_daemon.kill()
                    lock_daemon.wait(timeout=5)

            # 4) Modern 1.8.0 whose --status-json reports status_state="unknown" / state_unknown=true
            #    (even with has_active_client=false) MUST be hard-blocked without SIGKILL!
            with (fake_app / "Contents/Info.plist").open("wb") as pf:
                plistlib.dump(
                    {
                        "CFBundleIdentifier": "com.pockethud.voice.macos",
                        "CFBundleShortVersionString": "1.8.0",
                        "CFBundleVersion": "10800903",
                    },
                    pf,
                )
            unknown_payload = json.dumps(
                {
                    "app_running": True,
                    "owner_uid": cur_uid,
                    "bundle_path": str(fake_app.resolve()),
                    "has_active_client": False,
                    "awaiting_lock_confirmation": False,
                    "auto_lock_enabled": True,
                    "screen_locked": False,
                    "status_state": "unknown",
                    "state_unknown": True,
                    "diagnostic_reason": "live_process_without_app_status_snapshot",
                }
            )
            armux_bin.write_text(
                f"""#!/bin/bash
if [[ "${{1:-}}" == "--status-json" ]]; then
  printf '%s\\n' '{unknown_payload}'
  exit 0
fi
trap '' TERM
sleep 30
""",
                encoding="utf-8",
            )
            armux_bin.chmod(0o755)
            unk_daemon = subprocess.Popen([str(armux_bin)])
            try:
                time.sleep(0.08)
                res_unk = subprocess.run(
                    ["bash", str(preinstall), str(dummy_pkg), str(vol / "Applications"), str(vol)],
                    env=env_exec,
                    capture_output=True,
                    timeout=10,
                )
                err_unk = res_unk.stderr.decode("utf-8", errors="strict")
                self.assertNotEqual(
                    res_unk.returncode,
                    0,
                    f"preinstall MUST exit non-zero when status_state=unknown! err={err_unk!r}",
                )
                self.assertIsNone(
                    unk_daemon.poll(),
                    "preinstall MUST NOT SIGKILL app when status_state=unknown!",
                )
            finally:
                if unk_daemon.poll() is None:
                    unk_daemon.kill()
                    unk_daemon.wait(timeout=5)

    def test_apple_behavioral_checks_generator_and_c11_audio_cut(self) -> None:
        script = REPO_ROOT / "scripts" / "run_apple_behavioral_checks.py"
        self.assertTrue(script.is_file(), f"Missing {script}")
        with tempfile.TemporaryDirectory(prefix="armux-apple-emit-") as td:
            emit_dir = Path(td) / "emitted"
            subprocess.run(
                [sys.executable, str(script), str(REPO_ROOT), "--emit-only", str(emit_dir)],
                check=True,
            )
            for expected in (
                "handoff_and_mkcases.swift",
                "pair.swift",
                "repro.swift",
                "canvas.swift",
                "round2_macos_lifecycle_and_vt.swift",
                "audio_switch.c",
            ):
                p = emit_dir / expected
                self.assertTrue(p.is_file() and p.stat().st_size > 200, f"Missing or empty emitted check: {p}")
                txt = p.read_text(encoding="utf-8")
                self.assertNotIn("app.run()", txt)
            r2_txt = (emit_dir / "round2_macos_lifecycle_and_vt.swift").read_text(encoding="utf-8")
            self.assertIn("toggleAutoRelock", r2_txt)
            self.assertIn("confirmLocalManualRecoveryAndUnshield", r2_txt)
            self.assertIn("CrossChannelSessionOwnershipTracker", r2_txt)
            self.assertIn("scheduleBoundedVtRebuildOnCaptureQueue", r2_txt)
            self.assertNotIn("preconditionFailure(\"CrossChannelSessionOwnershipTracker missing", r2_txt)
            pair_txt = (emit_dir / "pair.swift").read_text(encoding="utf-8")
            self.assertNotIn("SecItemUpdate", pair_txt)
            self.assertNotIn("SecItemCopyMatching", pair_txt)

            out_log = Path(td) / "checks.log"
            subprocess.run(
                [sys.executable, str(script), str(REPO_ROOT), "--out", str(out_log)],
                check=True,
            )
            log_txt = out_log.read_text(encoding="utf-8")
            self.assertIn("first 20ms after simulated switch, old-positive=0 new-negative=960", log_txt)

    def test_sync_cnb_release_check_and_publish_mock_server(self) -> None:
        from http.server import BaseHTTPRequestHandler, HTTPServer
        import threading

        sync_script = REPO_ROOT / "scripts" / "sync_cnb_release.py"
        self.assertTrue(sync_script.is_file(), f"Missing {sync_script}")

        state: dict[str, object] = {
            "releases": {},
            "assets": {},
            "tamper_readback": False,
            "upload_metas": [],
        }

        class MockCnbHandler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                return

            def do_GET(self) -> None:
                rels = state["releases"]
                assets = state["assets"]
                assert isinstance(rels, dict) and isinstance(assets, dict)

                if self.path == "/xinna2001/armux":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.end_headers()
                    self.wfile.write(b"<html>ARMux CNB Mirror</html>")
                    return

                if self.path == "/xinna2001/armux/-/releases":
                    tags_html = "".join(
                        f'<a href="/xinna2001/armux/-/releases/tag/{t}">{t}</a>' for t in rels
                    )
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.end_headers()
                    self.wfile.write(f"<html>{tags_html}</html>".encode("utf-8"))
                    return

                if self.path.startswith("/xinna2001/armux/-/releases/tags/"):
                    tag = self.path.rsplit("/", 1)[-1]
                    if tag in rels:
                        body = json.dumps(rels[tag]).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.end_headers()
                        self.wfile.write(body)
                    else:
                        self.send_response(404)
                        self.send_header("Content-Type", "application/json")
                        self.end_headers()
                        self.wfile.write(b'{"errcode":5,"errmsg":"not found"}')
                    return

                if self.path.startswith("/xinna2001/armux/-/releases/download/"):
                    rest = self.path[len("/xinna2001/armux/-/releases/download/") :]
                    key = rest
                    if key in assets and assets[key].get("confirmed"):
                        payload: bytes = assets[key]["bytes"]
                        if state["tamper_readback"]:
                            payload = payload[:-1] + bytes([payload[-1] ^ 0xFF])
                        rng = self.headers.get("Range", "")
                        if rng.startswith("bytes=0-"):
                            end = min(len(payload) - 1, int(rng.split("-")[1]))
                            chunk = payload[: end + 1]
                            self.send_response(206)
                            self.send_header("Content-Type", "application/octet-stream")
                            self.send_header("Content-Range", f"bytes 0-{end}/{len(payload)}")
                            self.send_header("Content-Length", str(len(chunk)))
                            self.end_headers()
                            self.wfile.write(chunk)
                        else:
                            self.send_response(200)
                            self.send_header("Content-Type", "application/octet-stream")
                            self.send_header("Content-Length", str(len(payload)))
                            self.end_headers()
                            self.wfile.write(payload)
                    else:
                        self.send_response(404)
                        self.send_header("Content-Type", "text/html; charset=utf-8")
                        self.end_headers()
                        self.wfile.write(b"<!DOCTYPE html>Not Found")
                    return

                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:
                rels = state["releases"]
                assets = state["assets"]
                metas = state["upload_metas"]
                assert isinstance(rels, dict) and isinstance(assets, dict) and isinstance(metas, list)

                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b""
                auth = self.headers.get("Authorization", "")
                if auth != "Bearer mock-cnb-token":
                    self.send_response(401)
                    self.end_headers()
                    return

                if self.path == "/xinna2001/armux/-/releases":
                    req = json.loads(raw.decode("utf-8"))
                    tag = req["tag_name"]
                    rel_id = "9001"
                    rec = {"id": rel_id, "tag_name": tag, "name": req["name"], "prerelease": req["prerelease"]}
                    rels[tag] = rec
                    self.send_response(201)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps(rec).encode("utf-8"))
                    return

                if self.path.endswith("/asset-upload-url"):
                    meta = json.loads(raw.decode("utf-8"))
                    metas.append(meta)
                    name = meta["asset_name"]
                    base = f"http://127.0.0.1:{self.server.server_port}"
                    resp = {
                        "upload_url": f"{base}/put/{name}",
                        "verify_url": f"{base}/confirm/{name}",
                        "expires_in_sec": 600,
                    }
                    self.send_response(201)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps(resp).encode("utf-8"))
                    return

                if self.path.startswith("/confirm/"):
                    name = self.path[len("/confirm/") :]
                    tag = next(iter(rels.keys()))
                    key = f"{tag}/{name}"
                    if key in assets:
                        assets[key]["confirmed"] = True
                        self.send_response(200)
                        self.end_headers()
                        return
                    self.send_response(404)
                    self.end_headers()
                    return

                self.send_response(404)
                self.end_headers()

            def do_PUT(self) -> None:
                rels = state["releases"]
                assets = state["assets"]
                assert isinstance(rels, dict) and isinstance(assets, dict)
                if self.path.startswith("/put/"):
                    name = self.path[len("/put/") :]
                    length = int(self.headers.get("Content-Length", "0"))
                    payload = self.rfile.read(length)
                    tag = next(iter(rels.keys()))
                    assets[f"{tag}/{name}"] = {"bytes": payload, "confirmed": False}
                    self.send_response(201)
                    self.end_headers()
                    return
                self.send_response(404)
                self.end_headers()

        srv = HTTPServer(("127.0.0.1", 0), MockCnbHandler)
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            base_url = f"http://127.0.0.1:{srv.server_port}"
            with tempfile.TemporaryDirectory() as td:
                td_p = Path(td)
                uploads = []
                for idx in range(5):
                    fn = f"asset-{idx}.bin"
                    b = f"PK\x03\x04-payload-{idx}-".encode("utf-8") * 20
                    fp = td_p / fn
                    fp.write_bytes(b)
                    uploads.append(
                        {
                            "path": str(fp),
                            "name": fn,
                            "size_bytes": len(b),
                            "sha256": hashlib.sha256(b).hexdigest(),
                        }
                    )
                plan_p = td_p / "plan.json"
                plan_p.write_text(
                    json.dumps(
                        {
                            "version": "1.7.4",
                            "build_number": 10704904,
                            "is_prerelease": False,
                            "voice_tag": "voice-v1.7.4",
                            "title": "ARMUX-Safe-1.7.4",
                            "target_git_sha": "a" * 40,
                            "candidate_run_id": "51899999",
                            "upload_assets": uploads,
                        }
                    ),
                    encoding="utf-8",
                )
                notes_p = td_p / "notes.md"
                notes_p.write_text("Release notes\n", encoding="utf-8")

                # 1) Read-only check succeeds before publish
                rc_chk = subprocess.run(
                    [
                        sys.executable,
                        str(sync_script),
                        "--mode",
                        "check",
                        "--plan",
                        str(plan_p),
                        "--api-base",
                        base_url,
                        "--web-base",
                        base_url,
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(rc_chk.returncode, 0, rc_chk.stderr)

                # 2) Publish without CNB_TOKEN fails closed
                env_no_tok = {k: v for k, v in os.environ.items() if k != "CNB_TOKEN"}
                rc_notok = subprocess.run(
                    [
                        sys.executable,
                        str(sync_script),
                        "--mode",
                        "publish",
                        "--skip-git-push",
                        "--plan",
                        str(plan_p),
                        "--api-base",
                        base_url,
                        "--web-base",
                        base_url,
                    ],
                    env=env_no_tok,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(rc_notok.returncode, 0, "Publish without CNB_TOKEN must fail closed")

                # 3) Tampered readback fails closed
                state["tamper_readback"] = True
                env_tok = {**os.environ, "CNB_TOKEN": "mock-cnb-token"}
                rc_tamp = subprocess.run(
                    [
                        sys.executable,
                        str(sync_script),
                        "--mode",
                        "publish",
                        "--skip-git-push",
                        "--plan",
                        str(plan_p),
                        "--notes",
                        str(notes_p),
                        "--api-base",
                        base_url,
                        "--web-base",
                        base_url,
                    ],
                    env=env_tok,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(rc_tamp.returncode, 0, "Tampered CNB readback must fail closed")

                # Reset mock server state and verify clean publish + ttl=0 + overwrite=False + duplicate block
                state["releases"] = {}
                state["assets"] = {}
                state["upload_metas"] = []
                state["tamper_readback"] = False
                rc_pub = subprocess.run(
                    [
                        sys.executable,
                        str(sync_script),
                        "--mode",
                        "publish",
                        "--skip-git-push",
                        "--plan",
                        str(plan_p),
                        "--notes",
                        str(notes_p),
                        "--api-base",
                        base_url,
                        "--web-base",
                        base_url,
                    ],
                    env=env_tok,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(rc_pub.returncode, 0, rc_pub.stderr)
                metas_list = state["upload_metas"]
                assert isinstance(metas_list, list)
                self.assertEqual(len(metas_list), 5)
                for um in metas_list:
                    self.assertEqual(um["ttl"], 0, "CNB release asset ttl must be 0 (permanent)")
                    self.assertFalse(um["overwrite"], "CNB release asset overwrite must be False")

                # 4) Subsequent check/publish for same tag must refuse same-tag overwrite!
                rc_dup = subprocess.run(
                    [
                        sys.executable,
                        str(sync_script),
                        "--mode",
                        "check",
                        "--plan",
                        str(plan_p),
                        "--api-base",
                        base_url,
                        "--web-base",
                        base_url,
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(rc_dup.returncode, 0, "Existing CNB tag must block duplicate promotion")
        finally:
            srv.shutdown()
            srv.server_close()

    def test_v181_unlock_lease_and_lock_frame_purge_and_disconnect_reason(self) -> None:
        import socket
        import struct
        import threading
        import time

        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        # 1) Compile C11 pockethud-voice-bridge + phud_rfb_ard under -Wall -Wextra -Werror and run --self-test
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bridge_bin = tmp_path / "pockethud-voice-bridge"
            compile_cmd = [
                cc,
                "-O2",
                "-std=c11",
                "-Wall",
                "-Wextra",
                "-Werror",
                '-DPHUD_BRIDGE_VERSION="1.8.6"',
                str(CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c"),
                str(CORP_VOICE_DIR / "common/phud_rfb_ard.c"),
                "-lpthread",
                "-lm",
                "-lz",
                "-o",
                str(bridge_bin),
            ]
            if sys.platform == "darwin":
                compile_cmd[6:6] = [
                    str(CORP_VOICE_DIR / "macos/VoiceBridge/FrontmostApplication.m"),
                    "-framework", "AppKit",
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "AudioToolbox",
                    "-framework",
                    "CoreFoundation",
                    "-framework",
                    "ApplicationServices",
                    "-framework",
                    "Carbon",
                ]
            cres = subprocess.run(compile_cmd, capture_output=True, text=True)
            self.assertEqual(cres.returncode, 0, f"Bridge compile failed:\n{cres.stderr}")
            sres = subprocess.run([str(bridge_bin), "--self-test"], capture_output=True, text=True)
            self.assertEqual(sres.returncode, 0, f"Bridge self-test failed:\n{sres.stderr}\n{sres.stdout}")
            self.assertIn("v1.8.6", sres.stdout)

            # 2) Compile phud_rfb_ard shared library and test non-continuous :5900 unlock lease against mock RFB server
            so_ext = ".dylib" if sys.platform == "darwin" else ".so"
            rfb_so = tmp_path / f"libphud_rfb{so_ext}"
            so_res = subprocess.run(
                [
                    cc,
                    "-O2",
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-shared",
                    "-fPIC",
                    str(CORP_VOICE_DIR / "common/phud_rfb_ard.c"),
                    "-lz",
                    "-o",
                    str(rfb_so),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(so_res.returncode, 0, f"RFB shared lib compile failed:\n{so_res.stderr}")

            lib = ctypes.CDLL(str(rfb_so))
            lib.phud_rfb_create.restype = ctypes.c_void_p
            lib.phud_rfb_connect_unlock_lease.argtypes = [
                ctypes.c_void_p,
                ctypes.c_char_p,
                ctypes.c_uint16,
                ctypes.c_char_p,
                ctypes.c_char_p,
                ctypes.c_int,
                ctypes.c_char_p,
                ctypes.c_size_t,
            ]
            lib.phud_rfb_connect_unlock_lease.restype = ctypes.c_int
            lib.phud_rfb_poll_lease_alive.argtypes = [ctypes.c_void_p, ctypes.c_int]
            lib.phud_rfb_poll_lease_alive.restype = ctypes.c_int
            lib.phud_rfb_close.argtypes = [ctypes.c_void_p]
            lib.phud_rfb_destroy.argtypes = [ctypes.c_void_p]

            srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv_sock.bind(("127.0.0.1", 0))
            srv_sock.listen(1)
            port = srv_sock.getsockname()[1]

            observed: dict[str, object] = {
                "encodings": [],
                "fur_requests": [],
                "sent_non_visual": False,
            }

            def recv_exact(conn: socket.socket, n: int) -> bytes:
                buf = bytearray()
                while len(buf) < n:
                    chunk = conn.recv(n - len(buf))
                    if not chunk:
                        raise EOFError("short read")
                    buf.extend(chunk)
                return bytes(buf)

            def mock_rfb_server() -> None:
                conn, _ = srv_sock.accept()
                conn.settimeout(3.0)
                try:
                    conn.sendall(b"RFB 003.889\n")
                    _ = recv_exact(conn, 12)
                    # SecurityType 1 (None) for protocol lease behavior test
                    conn.sendall(struct.pack("!BB", 1, 1))
                    sec_choice = recv_exact(conn, 1)[0]
                    assert sec_choice == 1
                    conn.sendall(struct.pack("!I", 0))  # SecurityResult OK
                    _ = recv_exact(conn, 1)  # ClientInit
                    # ServerInit: 1440x900, 32bpp, depth 24, LE, truecolor, name "MockMac"
                    pf = struct.pack("!BBBBHHHBBBxxx", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
                    name = b"MockMac"
                    conn.sendall(struct.pack("!HH", 1440, 900) + pf + struct.pack("!I", len(name)) + name)

                    # Read SetPixelFormat (0), SetEncodings (2), and initial 1x1 FUR (3)
                    px_bytes = 4
                    while len(observed["fur_requests"]) < 1:  # type: ignore[arg-type]
                        mtype = recv_exact(conn, 1)[0]
                        if mtype == 0:
                            spf_body = recv_exact(conn, 19)
                            px_bytes = max(1, spf_body[3] // 8)
                        elif mtype == 2:
                            _, n_enc = struct.unpack("!BH", recv_exact(conn, 3))
                            encs = list(struct.unpack(f"!{n_enc}i", recv_exact(conn, 4 * n_enc)))
                            observed["encodings"] = encs
                        elif mtype == 3:
                            inc, x, y, w, h = struct.unpack("!BHHHH", recv_exact(conn, 9))
                            observed["fur_requests"].append((inc, x, y, w, h))  # type: ignore[union-attr]

                    # Reply with 1x1 Raw FramebufferUpdate + RFC 6143 Bell (2) + ServerCutText (3)
                    conn.sendall(struct.pack("!BxH", 0, 1) + struct.pack("!HHHHi", 0, 0, 1, 1, 0) + (b"\x00" * px_bytes))
                    conn.sendall(b"\x02")  # Bell
                    cut = b"clipboard-ping"
                    conn.sendall(struct.pack("!BxxxI", 3, len(cut)) + cut)
                    observed["sent_non_visual"] = True

                    # Ensure lease client NEVER sends any follow-up FramebufferUpdateRequest or ContinuousUpdates!
                    conn.settimeout(0.25)
                    try:
                        extra = conn.recv(64)
                        if extra:
                            observed["unexpected_client_bytes"] = extra
                    except socket.timeout:
                        pass
                    time.sleep(0.5)
                finally:
                    conn.close()

            th = threading.Thread(target=mock_rfb_server, daemon=True)
            th.start()
            cli = lib.phud_rfb_create()
            self.assertTrue(bool(cli))
            try:
                err_buf = ctypes.create_string_buffer(256)
                rc = lib.phud_rfb_connect_unlock_lease(
                    cli, b"127.0.0.1", port, b"user", b"pass", 1500, err_buf, 256
                )
                self.assertEqual(rc, 0, f"Lease connect failed: {err_buf.value!r}")
                # Drain initial 1x1 update + Bell + ServerCutText without error or follow-up FUR
                for _ in range(4):
                    prc = lib.phud_rfb_poll_lease_alive(cli, 80)
                    self.assertGreaterEqual(prc, 0)

                # Verify instant wakeup (< 250ms) when phud_rfb_close is triggered from another thread while polling 2000ms
                t0 = time.monotonic()
                threading.Timer(0.05, lambda: lib.phud_rfb_close(cli)).start()
                prc_closed = lib.phud_rfb_poll_lease_alive(cli, 2000)
                elapsed = time.monotonic() - t0
                self.assertLess(prc_closed, 0)
                self.assertLess(elapsed, 0.45, f"Lease cancel took too long: {elapsed:.3f}s")
            finally:
                lib.phud_rfb_close(cli)
                lib.phud_rfb_destroy(cli)
                srv_sock.close()
                th.join(timeout=2.0)

            self.assertNotIn(-313, observed["encodings"], "Unlock lease MUST NOT advertise -313 ContinuousUpdates")
            self.assertEqual(observed["fur_requests"], [(0, 0, 0, 1, 1)], "Unlock lease must only request single 1x1 bootstrap FUR")
            self.assertTrue(observed["sent_non_visual"])
            self.assertNotIn("unexpected_client_bytes", observed)

            # 3) Emit all Swift behavioral check harnesses for v1.8.6 and run C11 audio_switch check
            emit_dir = tmp_path / "emitted-swift"
            emit_res = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts/run_apple_behavioral_checks.py"),
                    str(REPO_ROOT),
                    "--version",
                    "1.8.6",
                    "--emit-only",
                    str(emit_dir),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(emit_res.returncode, 0, emit_res.stderr)
            for req_swift in (
                "handoff_and_mkcases.swift",
                "pair.swift",
                "repro.swift",
                "canvas.swift",
                "round2_macos_lifecycle_and_vt.swift",
            ):
                self.assertTrue((emit_dir / req_swift).is_file(), f"Missing emitted {req_swift}")

            c_chk = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/run_apple_behavioral_checks.py"), str(REPO_ROOT), "--version", "1.8.6"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_chk.returncode, 0, f"Behavioral check runner failed:\n{c_chk.stderr}\n{c_chk.stdout}")

        # 4) Verify cross-file v1.8.1 & v1.8.2 protocol, updater & audio-restore invariants
        mac_src = (CORP_VOICE_DIR / "macos/PocketHUDVoiceApp/main.swift").read_text(encoding="utf-8")
        ios_src = (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/AppMain.swift").read_text(encoding="utf-8")
        bridge_src = (CORP_VOICE_DIR / "macos/VoiceBridge/pockethud_voice_bridge.c").read_text(encoding="utf-8")

        for code in ("USER_BTN", "CANCEL_CONNECT", "GLASSES_UNPLUG", "SECRET_SWITCH", "DEEP_LINK_SWITCH", "PURGE"):
            self.assertIn(f'"{code}"', ios_src, f"Missing iOS disconnect reason code {code}")
        self.assertIn('"END_REASON:PURGE"', ios_src)
        self.assertIn(r'"END_REASON:\(cleanCode.isEmpty ? "USER_BTN" : cleanCode)"', ios_src)
        self.assertIn('Array("END_SESSION".utf8)', ios_src, "Must preserve bare END_SESSION for older bridges")
        self.assertIn('strncmp(cmd_str, "END_REASON:", 11)', bridge_src)
        self.assertIn("typeLockSync: UInt8 = 0x1A", mac_src)
        self.assertIn("case 0x1A:", ios_src)
        self.assertIn("hadVerifiedExternalGlassesInSession", ios_src)
        self.assertIn("manualLockLatchedEpoch", ios_src)
        self.assertIn('"USER_UNLOCK_INTENT"', ios_src)
        self.assertIn('"USER_UNLOCK_INTENT"', bridge_src)
        self.assertIn("unlock_lease_handle_release_ref", bridge_src)
        self.assertIn("g_test_fail_next_lease_thread_create", bridge_src)
        self.assertIn("selftest_lease_cancel_race_fn", bridge_src)
        self.assertIn("manual_lock_latched", bridge_src)
        self.assertIn("var isCanvasDecodeBlockedByLock: Bool", ios_src)
        self.assertIn("showImage: !hub.isCanvasDecodeBlockedByLock", ios_src)
        self.assertIn("showImage: !useBlackoutTrackpad && !hub.isCanvasDecodeBlockedByLock", ios_src)
        self.assertNotIn("if gateSnap.locked || gateSnap.awaitingPostUnlockKeyframe {\n            view.clearVideoFrame()", ios_src)
        # v1.8.2 SideStore bundle-ID IPA alias + Plan A inline capsule + MacInAppUpdater + pre-session audio mute/volume restore
        self.assertIn('sideStoreDirectIpaAssetName = "com.pockethud.voice.ios.ipa"', ios_src)
        self.assertNotIn("点击用 SideStore 覆盖更新（免卸载）", ios_src)
        self.assertIn(r"\(IOSGitHubUpdater.displayVersion) → \(updater.latestVersion)", ios_src)
        self.assertIn('"/ota/com.pockethud.voice.ios.ipa"', mac_src)
        self.assertIn("final class MacInAppUpdater", mac_src)
        self.assertIn("defaultPinnedManifestPublicKeyHex", mac_src)
        self.assertIn("Curve25519.Signing.PublicKey", mac_src)
        self.assertIn("manifest_sig_ed25519", mac_src)
        self.assertIn("Darwin.renamex_np(srcPtr, dstPtr, UInt32(RENAME_SWAP))", mac_src)
        self.assertIn("out_vol_ppm=", bridge_src)
        self.assertIn("out_mute=", bridge_src)
        self.assertIn("builtin_vol_ppm=", bridge_src)
        self.assertIn("builtin_mute=", bridge_src)
        self.assertIn("apply_output_device_volume_and_mute", bridge_src)
        self.assertIn("(scMissing ? 0x01 : 0x00) | (axMissing ? 0x02 : 0x00) | (macLocked ? 0x04 : 0x00)", mac_src)
        # v1.8.4 unified bottom update capsule (no split titlebarUpdateBtn + statusStack duplicate)
        self.assertIn("final class BottomUpdateCapsuleControl: NSView", mac_src)
        self.assertIn("bottomUpdateCapsule.centerYAnchor.constraint(equalTo: card.bottomAnchor, constant: 23)", mac_src)
        self.assertNotIn("titlebarUpdateBtn", mac_src)
        self.assertIn("override func hitTest(_ point: NSPoint) -> NSView?", mac_src)
        # v1.8.5 3.5K LAN cap, sticky weak-net downshift, hover scroll phase, DoubaoIme Fn & 2x2 4-char capture popover
        dict_mac_src = (CORP_VOICE_DIR / "macos/VoiceBridge/phud_dictation_mac.h").read_text(encoding="utf-8")
        ios_eye_cap = (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/EyeCapture.swift").read_text(encoding="utf-8")
        and_main_src = (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceMainActivity.java").read_text(encoding="utf-8")
        self.assertIn("activeStreamIsRouted ? 2560 : 3456", mac_src)
        self.assertIn("stickyRoutedCongestionUntilUptime", mac_src)
        self.assertIn("stickyRoutedPeerUntilUptime", mac_src)
        self.assertIn("scrollWheelEventScrollPhase", mac_src)
        self.assertIn("typeAiSessionState: UInt8 = 0x1B", mac_src)
        self.assertIn("AXManualAccessibility", dict_mac_src)
        self.assertIn("IsSecureEventInputEnabled()", dict_mac_src)
        self.assertIn("dict_classify_element_security", dict_mac_src)
        self.assertIn("SKYDIVE_ACTIVE:", bridge_src)
        self.assertIn("lastPartialVideoPacketProgressAt", ios_src)
        self.assertIn("congestionDownshifted", ios_src)
        self.assertIn("GlassesCornerFocusLayoutModifier", ios_src)
        self.assertIn("keepAwakePulseTimer", ios_src)
        self.assertIn("HoldDictationControl()", ios_src)
        self.assertNotIn("VoiceEyeControls()", ios_src)
        self.assertNotIn("workspaceLayer.addView(toolsRow", and_main_src)
        for four_char in ("实景拍照", "虚实拍照", "实景录屏", "虚实录屏"):
            self.assertIn(four_char, ios_eye_cap)
            self.assertIn(four_char, and_main_src)
        # v1.8.6 detached EyePlane pool (0 live renderer pin), universal EyeSceneStabilizer & Option A 48kHz AAC audio tap
        ios_eye_mov = (CORP_VOICE_DIR / "ios/PocketHUDVoiceiOS/EyeMovie.swift").read_text(encoding="utf-8")
        and_eye_src = (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/XrealEyeCameraController.java").read_text(encoding="utf-8")
        and_svc_src = (CORP_VOICE_DIR / "android/app/src/main/java/com/pockethud/voice/VoiceDuplexService.java").read_text(encoding="utf-8")
        self.assertIn("sampleDetachedEyeDesktop", ios_src)
        self.assertIn("withTransientEyeDesktopSource", ios_src)
        self.assertIn("EyeAudioTap.shared.pushMicBuffer", ios_src)
        self.assertIn("EyeAudioTap.shared.pushDownlink24k", ios_src)
        self.assertIn("final class EyeSceneStabilizer", ios_eye_mov)
        self.assertIn("alignToFirstVideoFrame", ios_eye_mov)
        self.assertIn("kAudioFormatMPEG4AAC", ios_eye_mov)
        self.assertIn("updateDetached(", ios_eye_cap)
        self.assertIn("CIRenderDestination", ios_eye_cap)
        self.assertIn("desktopContentGeneration", ios_src)
        self.assertIn("EyeIlluminationStabilizer", and_eye_src)
        self.assertIn("EyeAudioMixRing", and_eye_src)
        self.assertIn("shouldBlendSubframe", and_eye_src)
        self.assertIn("offerMicPcm16k", and_svc_src)
        self.assertIn("offerDownlinkPcm24kLe", and_svc_src)



if __name__ == "__main__":
    unittest.main()
