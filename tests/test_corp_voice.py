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
        "android/os/Bundle.java": "package android.os; public class Bundle {}",
        "android/os/IBinder.java": "package android.os; public interface IBinder {}",
        "android/os/Looper.java": """
package android.os;
public class Looper {
    private static final Looper MAIN = new Looper();
    public static Looper getMainLooper() { return MAIN; }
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
    public boolean getBooleanExtra(String name, boolean defaultValue) { return defaultValue; }
    public void removeExtra(String name) {}
}
""",
        "android/content/pm/PackageManager.java": """
package android.content.pm;
public class PackageManager {
    public static final int PERMISSION_GRANTED = 0;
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
public class Context {
    public static final int MODE_PRIVATE = 0;
    public static final String DISPLAY_SERVICE = "display";
    public static final String AUDIO_SERVICE = "audio";
    public static final String POWER_SERVICE = "power";
    public static final String WIFI_SERVICE = "wifi";
    public static final String NOTIFICATION_SERVICE = "notification";
    private final Resources res = new Resources();
    public Context getApplicationContext() { return this; }
    public Resources getResources() { return res; }
    public File getCacheDir() { return new File(System.getProperty("java.io.tmpdir")); }
    public PackageManager getPackageManager() { return new PackageManager(); }
    public String getPackageName() { return "com.pockethud.voice"; }
    public SharedPreferences getSharedPreferences(String name, int mode) { return null; }
    public Object getSystemService(String name) { return null; }
    public int checkSelfPermission(String permission) { return PackageManager.PERMISSION_GRANTED; }
    public void startActivity(Intent intent) {}
    public Intent startService(Intent service) { return service; }
    public Intent startForegroundService(Intent service) { return service; }
    public boolean stopService(Intent service) { return true; }
}
""",
        "android/content/ContentValues.java": "package android.content; public final class ContentValues {}",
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
        "android/graphics/Matrix.java": """
package android.graphics;
public class Matrix {
    public void setTranslate(float dx, float dy) {}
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
    public enum Align { CENTER }
    public Paint() {}
    public Paint(int flags) {}
    public void setColor(int color) {}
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
public class Bitmap {
    public enum Config { ARGB_8888 }
    private final int w, h;
    private Bitmap(int w, int h) { this.w = w; this.h = h; }
    public static Bitmap createBitmap(int width, int height, Config config) { return new Bitmap(width, height); }
    public int getWidth() { return w; }
    public int getHeight() { return h; }
    public boolean isRecycled() { return false; }
    public void setPixels(int[] pixels, int offset, int stride, int x, int y, int width, int height) {}
}
""",
        "android/graphics/Canvas.java": """
package android.graphics;
public class Canvas {
    public int save() { return 1; }
    public void restore() {}
    public void translate(float dx, float dy) {}
    public void scale(float sx, float sy) {}
    public void drawColor(int color) {}
    public void drawLine(float startX, float startY, float stopX, float stopY, Paint paint) {}
    public void drawPath(Path path, Paint paint) {}
    public void drawCircle(float cx, float cy, float radius, Paint paint) {}
    public void drawRoundRect(RectF rect, float rx, float ry, Paint paint) {}
    public void drawArc(RectF oval, float startAngle, float sweepAngle, boolean useCenter, Paint paint) {}
    public void drawText(String text, float x, float y, Paint paint) {}
    public void drawBitmap(Bitmap bitmap, RectF src, RectF dst, Paint paint) {}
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
    public static final int GONE = 8;
    public interface OnClickListener { void onClick(View v); }
    public interface OnTouchListener { boolean onTouch(View v, MotionEvent event); }
    public interface OnApplyWindowInsetsListener { WindowInsets onApplyWindowInsets(View v, WindowInsets insets); }
    private final Context ctx;
    public View(Context context) { this.ctx = context != null ? context : new Context(); }
    public Context getContext() { return ctx; }
    public Resources getResources() { return ctx.getResources(); }
    public int getWidth() { return 1080; }
    public int getHeight() { return 2400; }
    public int getVisibility() { return VISIBLE; }
    public void setVisibility(int visibility) {}
    public void setEnabled(boolean enabled) {}
    public void setBackgroundColor(int color) {}
    public void setBackground(Drawable background) {}
    public void setPadding(int l, int t, int r, int b) {}
    public void setElevation(float elevation) {}
    public void setLayoutParams(ViewGroup.LayoutParams params) {}
    public void setOnClickListener(OnClickListener l) {}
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
public class TextView extends View {
    public interface OnEditorActionListener {
        boolean onEditorAction(TextView v, int actionId, KeyEvent event);
    }
    private String text = "";
    public TextView(Context context) { super(context); }
    public void setText(CharSequence t) { this.text = t != null ? t.toString() : ""; }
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
    public void addTextChangedListener(TextWatcher watcher) {}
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
                [sys.executable, str(COMPUTE_VERSION_SCRIPT), "1.7.4"],
                text=True,
            )
        )
        exp_ver = ver_meta["display_version"]
        exp_mkt_ver = ver_meta["marketing_version"]
        exp_build = str(ver_meta["build_number"])
        self.assertEqual(exp_ver, "1.7.4")
        self.assertEqual(exp_build, "107049")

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
        self.assertTrue(exp_ver in ios_sh_src or "compute_build_version.py" in ios_sh_src)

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

        # Verify CI candidate/publish split & pinned Android release cert
        self.assertIn(f"default: '{exp_ver}'", wf_src)
        self.assertIn(PINNED_ANDROID_CERT_SHA256, wf_src)
        self.assertIn("candidate-manifest:", wf_src)
        self.assertIn("candidate_run_id", wf_src)
        self.assertIn("armux-safe-release-manifest", wf_src)
        self.assertNotIn("--clobber", wf_src)
        self.assertIn("ARMux-Safe-${VER}-macos-app.zip", wf_src)
        self.assertIn("ARMux-Safe-*-macos-app.zip", wf_src)
        self.assertIn('corp-voice/macos/build-voice-pkg.sh "$OUT_PKG" "$OUT_ZIP" "$OUT_IPA"', wf_src)

    def test_compute_build_version_strict_monotonicity(self) -> None:
        ordered_versions = [
            "1.7.3",
            "1.7.4-beta1",
            "1.7.4-rc1",
            "1.7.4",
            "1.7.10",
            "1.8.0-beta1",
            "1.8.0",
        ]
        prev_build = -1
        for ver in ordered_versions:
            meta = json.loads(
                subprocess.check_output(
                    [sys.executable, str(COMPUTE_VERSION_SCRIPT), ver],
                    text=True,
                )
            )
            bnum = int(meta["build_number"])
            self.assertGreater(
                bnum,
                prev_build,
                f"Non-monotonic build_number for {ver}: {bnum} <= {prev_build}",
            )
            self.assertEqual(meta["display_version"], ver)
            self.assertEqual(meta["voice_tag"], f"voice-v{ver}")
            self.assertEqual(bool(meta["is_prerelease"]), "-" in ver)
            if ver == "1.7.4":
                self.assertEqual(bnum, 107049)
                self.assertEqual(meta["marketing_version"], "1.7.4")
            prev_build = bnum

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
            self.assertGreaterEqual(len(prod_java_files), 8)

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
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "AudioToolbox",
                    "-framework",
                    "CoreFoundation",
                    "-framework",
                    "ApplicationServices",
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


if __name__ == "__main__":
    unittest.main()
