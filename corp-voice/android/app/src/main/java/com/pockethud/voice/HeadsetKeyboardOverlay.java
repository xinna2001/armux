package com.pockethud.voice;

import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Spatial Obsidian Partitioned Headset Virtual Keyboard (`#hmd.kbd`):
 * - Occupies an independent 35% height band (bottom by default, or top via "移到上方" -> "移到下方"),
 *   leaving a dedicated 65% viewport for the Mac desktop so keys NEVER cover the active input line
 *   or Doubao/macOS Chinese candidate bar!
 * - Desktop viewport follows the last clicked input cursor anchor (`anchorNormY`), staying steady
 *   when the user slides the trackpad pointer onto the keyboard keys.
 * -Phone screen stays pure OLED black trackpad (never pops up a phone input dialog).
 */
public final class HeadsetKeyboardOverlay {
    public static final float KEYBOARD_BAND_FRAC = 0.35f;
    public static final float DESKTOP_BAND_FRAC = 1.0f - KEYBOARD_BAND_FRAC;
    private static final float CANDIDATE_MARGIN_BELOW_CURSOR = 0.12f;

    public enum KeyKind {
        VK_CHAR,
        SPECIAL,
        COMBO,
        TOGGLE_SHIFT,
        TOGGLE_SYMBOLS,
        SWITCH_DOCK_EDGE,
        CLOSE_KEYBOARD
    }

    public static final class VirtualKey {
        public final String id;
        public final String label;
        public final KeyKind kind;
        public final int macVkCode;
        public final int x11Keysym;
        public final String wireName;
        public final String normalText;
        public final String shiftedText;
        public final boolean isTool;
        public final boolean isMintAccent;
        public final RectF normRect;

        VirtualKey(
                String id,
                String label,
                KeyKind kind,
                int macVkCode,
                int x11Keysym,
                String wireName,
                String normalText,
                String shiftedText,
                boolean isTool,
                boolean isMintAccent,
                RectF normRect
        ) {
            this.id = id;
            this.label = label;
            this.kind = kind;
            this.macVkCode = macVkCode;
            this.x11Keysym = x11Keysym;
            this.wireName = wireName;
            this.normalText = normalText;
            this.shiftedText = shiftedText;
            this.isTool = isTool;
            this.isMintAccent = isMintAccent;
            this.normRect = normRect;
        }
    }

    private static final class KeySpec {
        final String id;
        final String label;
        final float weight;
        final KeyKind kind;
        final int macVk;
        final int keysym;
        final String wireName;
        final String normalText;
        final String shiftedText;
        final boolean tool;
        final boolean mint;

        KeySpec(
                String id,
                String label,
                float weight,
                KeyKind kind,
                int macVk,
                int keysym,
                String wireName,
                String normalText,
                String shiftedText,
                boolean tool,
                boolean mint
        ) {
            this.id = id;
            this.label = label;
            this.weight = weight;
            this.kind = kind;
            this.macVk = macVk;
            this.keysym = keysym;
            this.wireName = wireName;
            this.normalText = normalText;
            this.shiftedText = shiftedText;
            this.tool = tool;
            this.mint = mint;
        }
    }

    private boolean visible = false;
    private boolean dockAtTop = false;
    private boolean shifted = false;
    private boolean symbolPage = false;
    private List<VirtualKey> cachedKeys = null;

    private final Paint panelBgPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint panelBorderPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint keyFillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint keyStrokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint keyTextPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF tmpRect = new RectF();

    public HeadsetKeyboardOverlay() {
        panelBgPaint.setStyle(Paint.Style.FILL);
        panelBgPaint.setColor(0xF5141E2B);

        panelBorderPaint.setStyle(Paint.Style.STROKE);
        panelBorderPaint.setColor(0xFF475B6D);

        keyFillPaint.setStyle(Paint.Style.FILL);
        keyStrokePaint.setStyle(Paint.Style.STROKE);

        keyTextPaint.setTextAlign(Paint.Align.CENTER);
        keyTextPaint.setFakeBoldText(true);
    }

    public void drawForMrWorkspace(Canvas canvas, int vw, int vh, float pointerNormX, float pointerNormY) {
        List<VirtualKey> keys;
        synchronized (this) {
            if (!visible || vw <= 0 || vh <= 0) return;
            keys = getKeys();
        }
        if (keys.isEmpty()) return;

        float minL = vw, minT = vh, maxR = 0f, maxB = 0f;
        for (VirtualKey k : keys) {
            minL = Math.min(minL, k.normRect.left * vw);
            minT = Math.min(minT, k.normRect.top * vh);
            maxR = Math.max(maxR, k.normRect.right * vw);
            maxB = Math.max(maxB, k.normRect.bottom * vh);
        }
        float pad = Math.max(6f, vh * 0.0065f);
        tmpRect.set(
                Math.max(0f, minL - pad),
                Math.max(0f, minT - pad),
                Math.min(vw, maxR + pad),
                Math.min(vh, maxB + pad));
        Paint mrPanelPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        mrPanelPaint.setStyle(Paint.Style.FILL);
        mrPanelPaint.setColor(0xD1060B11);
        float panelR = Math.max(12f, vh * 0.014f);
        canvas.drawRoundRect(tmpRect, panelR, panelR, mrPanelPaint);

        float cornerR = Math.max(6f, vh * 0.008f);
        for (VirtualKey k : keys) {
            boolean hovered = k.normRect.contains(pointerNormX, pointerNormY);
            tmpRect.set(
                    k.normRect.left * vw + 2f,
                    k.normRect.top * vh + 2f,
                    k.normRect.right * vw - 2f,
                    k.normRect.bottom * vh - 2f);
            if (k.isMintAccent) {
                keyFillPaint.setColor(0xFF194733);
            } else {
                keyFillPaint.setColor(0xFF1A2633);
            }
            canvas.drawRoundRect(tmpRect, cornerR, cornerR, keyFillPaint);
            if (hovered) {
                keyFillPaint.setColor(0x4D40F0D4);
                canvas.drawRoundRect(tmpRect, cornerR, cornerR, keyFillPaint);
            }
            float kh = tmpRect.height();
            float textPx = Math.min(kh * 0.40f, vw * 0.018f);
            if (k.label.length() >= 4) {
                textPx *= 0.80f;
            }
            keyTextPaint.setTextSize(Math.max(10f, textPx));
            keyTextPaint.setColor(k.isMintAccent ? 0xFF7DFCE0 : 0xFFF7FAFC);
            float cy = tmpRect.top + kh * 0.5f + textPx * 0.34f;
            canvas.drawText(k.label, (tmpRect.left + tmpRect.right) * 0.5f, cy, keyTextPaint);
        }
    }

    public synchronized boolean isVisible() {
        return visible;
    }

    public synchronized void setVisible(boolean next) {
        if (this.visible != next) {
            this.visible = next;
            if (!next) {
                this.shifted = false;
                this.symbolPage = false;
            }
            this.cachedKeys = null;
        }
    }

    public synchronized boolean toggleVisible() {
        setVisible(!visible);
        return visible;
    }

    public synchronized boolean isDockAtTop() {
        return dockAtTop;
    }

    public synchronized void setDockAtTop(boolean top) {
        if (this.dockAtTop != top) {
            this.dockAtTop = top;
            this.cachedKeys = null;
        }
    }

    public synchronized boolean isShifted() {
        return shifted;
    }

    public synchronized boolean isSymbolPage() {
        return symbolPage;
    }

    public synchronized boolean isPointInKeyboardBand(float normY) {
        if (!visible) return false;
        return dockAtTop ? (normY < KEYBOARD_BAND_FRAC) : (normY >= DESKTOP_BAND_FRAC);
    }

    /**
     * Computes the normalized vertical slice `[srcTopNorm, srcBottomNorm]` of the Mac desktop
     * to display inside the 65% non-occluded viewport band so both the input line (`anchorNormY`)
     * and the Chinese candidate bar below it (`anchorNormY + 0.12`) stay visible.
     */
    public static float[] computeDesktopVerticalWindowNorm(boolean keyboardVisible, float anchorNormY) {
        if (!keyboardVisible) {
            return new float[]{0.0f, 1.0f};
        }
        float clampedAnchor = Math.max(0.0f, Math.min(1.0f, anchorNormY));
        float targetCenter = clampedAnchor + (CANDIDATE_MARGIN_BELOW_CURSOR * 0.5f);
        float winH = DESKTOP_BAND_FRAC;
        float top = targetCenter - (winH * 0.5f);
        if (top < 0.0f) top = 0.0f;
        if (top + winH > 1.0f) top = 1.0f - winH;
        return new float[]{top, top + winH};
    }

    public static RectF computeDesktopViewportRect(int viewW, int viewH, boolean keyboardVisible, boolean dockAtTop) {
        if (!keyboardVisible) {
            return new RectF(0f, 0f, viewW, viewH);
        }
        if (dockAtTop) {
            return new RectF(0f, viewH * KEYBOARD_BAND_FRAC, viewW, viewH);
        }
        return new RectF(0f, 0f, viewW, viewH * DESKTOP_BAND_FRAC);
    }

    public static float mapViewportYToDesktopNormY(
            float hudNormY,
            boolean keyboardVisible,
            boolean dockAtTop,
            float anchorNormY
    ) {
        if (!keyboardVisible) {
            return Math.max(0.0f, Math.min(1.0f, hudNormY));
        }
        float bandRel;
        if (dockAtTop) {
            bandRel = (hudNormY - KEYBOARD_BAND_FRAC) / DESKTOP_BAND_FRAC;
        } else {
            bandRel = hudNormY / DESKTOP_BAND_FRAC;
        }
        bandRel = Math.max(0.0f, Math.min(1.0f, bandRel));
        float[] win = computeDesktopVerticalWindowNorm(true, anchorNormY);
        return Math.max(0.0f, Math.min(1.0f, win[0] + bandRel * (win[1] - win[0])));
    }

    public synchronized List<VirtualKey> getKeys() {
        if (cachedKeys != null) {
            return cachedKeys;
        }
        float bandTop = dockAtTop ? 0.0f : DESKTOP_BAND_FRAC;
        float bandHeight = KEYBOARD_BAND_FRAC;
        float padX = 0.042f;
        float padY = 0.012f;
        float innerLeft = padX;
        float innerWidth = 1.0f - padX * 2.0f;
        float innerTop = bandTop + padY;
        float innerHeight = bandHeight - padY * 2.0f;

        List<List<KeySpec>> rows = new ArrayList<>();

        // Row 0: Tools & Edge Switch ("中 / 英", "⌘ C", "⌘ V", "⌘ Z", "⌘ A", "Esc", "移到上方/下方", "收起")
        List<KeySpec> r0 = new ArrayList<>();
        r0.add(comboKey("ime", "中 / 英", 1.20f, "CTRL_SPACE", true));
        r0.add(comboKey("cmdc", "⌘ C", 1.0f, "CMD_C", false));
        r0.add(comboKey("cmdv", "⌘ V", 1.0f, "CMD_V", false));
        r0.add(comboKey("cmdz", "⌘ Z", 1.0f, "CMD_Z", false));
        r0.add(comboKey("cmda", "⌘ A", 1.0f, "CMD_A", false));
        r0.add(specialKey("esc", "Esc", 1.0f, "ESC", 0xFF1B, false));
        r0.add(new KeySpec("edge", dockAtTop ? "移到下方" : "移到上方", 1.40f,
                KeyKind.SWITCH_DOCK_EDGE, -1, 0, "", "", "", true, false));
        r0.add(new KeySpec("close", "收起", 1.15f,
                KeyKind.CLOSE_KEYBOARD, -1, 0, "", "", "", true, false));
        rows.add(r0);

        if (!symbolPage) {
            List<KeySpec> r1 = new ArrayList<>();
            addCharRow(r1,
                    new String[]{"q", "w", "e", "r", "t", "y", "u", "i", "o", "p"},
                    new int[]{12, 13, 14, 15, 17, 16, 32, 34, 31, 35});
            r1.add(specialKey("bksp", "⌫", 1.45f, "BACKSPACE", 0xFF08, false));
            rows.add(r1);

            List<KeySpec> r2 = new ArrayList<>();
            addCharRow(r2,
                    new String[]{"a", "s", "d", "f", "g", "h", "j", "k", "l"},
                    new int[]{0, 1, 2, 3, 5, 4, 38, 40, 37});
            r2.add(specialKey("enter", "⏎", 1.55f, "RETURN", 0xFF0D, true));
            rows.add(r2);

            List<KeySpec> r3 = new ArrayList<>();
            r3.add(new KeySpec("shift", shifted ? "⇧ 大写" : "⇧", 1.45f,
                    KeyKind.TOGGLE_SHIFT, -1, 0, "", "", "", true, shifted));
            addCharRow(r3,
                    new String[]{"z", "x", "c", "v", "b", "n", "m"},
                    new int[]{6, 7, 8, 9, 11, 45, 46});
            r3.add(vkChar("comma", shifted ? "<" : "，", 1.0f, 43, ",", "<"));
            r3.add(vkChar("dot", shifted ? ">" : "。", 1.0f, 47, ".", ">"));
            r3.add(vkChar("qmark", "？", 1.0f, 44, "/", "?"));
            rows.add(r3);
        } else {
            List<KeySpec> r1 = new ArrayList<>();
            String[] nums = new String[]{"1", "2", "3", "4", "5", "6", "7", "8", "9", "0"};
            int[] numVks = new int[]{18, 19, 20, 21, 23, 22, 26, 28, 25, 29};
            for (int i = 0; i < nums.length; i++) {
                r1.add(vkChar("n" + nums[i], nums[i], 1.0f, numVks[i], nums[i], nums[i]));
            }
            r1.add(specialKey("bksp", "⌫", 1.45f, "BACKSPACE", 0xFF08, false));
            rows.add(r1);

            List<KeySpec> r2 = new ArrayList<>();
            String[] syms1 = new String[]{"@", "#", "$", "%", "&", "*", "(", ")", "+", "-"};
            for (int i = 0; i < syms1.length; i++) {
                r2.add(textCharKey("s1_" + i, syms1[i], 1.0f, syms1[i]));
            }
            rows.add(r2);

            List<KeySpec> r3 = new ArrayList<>();
            r3.add(new KeySpec("abc_mid", "ABC", 1.35f,
                    KeyKind.TOGGLE_SYMBOLS, -1, 0, "", "", "", true, false));
            String[] syms2 = new String[]{"/", "：", "；", "？", "！", "「", "」", "_", "="};
            for (int i = 0; i < syms2.length; i++) {
                r3.add(textCharKey("s2_" + i, syms2[i], 1.0f, syms2[i]));
            }
            r3.add(specialKey("enter", "⏎", 1.45f, "RETURN", 0xFF0D, true));
            rows.add(r3);
        }

        // Row 4: Mode switch + Wide Space + Left / Right + Return
        List<KeySpec> r4 = new ArrayList<>();
        r4.add(new KeySpec("sym_toggle", symbolPage ? "ABC" : "123 / 符号", 1.55f,
                KeyKind.TOGGLE_SYMBOLS, -1, 0, "", "", "", true, false));
        r4.add(specialKey("space", "空格", 5.10f, "SPACE", 0x0020, false));
        r4.add(specialKey("left", "←", 1.0f, "LEFT", 0xFF51, false));
        r4.add(specialKey("right", "→", 1.0f, "RIGHT", 0xFF53, false));
        r4.add(specialKey("newline", "换行", 1.45f, "RETURN", 0xFF0D, true));
        rows.add(r4);

        List<VirtualKey> built = new ArrayList<>();
        int rowCount = rows.size();
        float rowGap = 0.0045f;
        float colGap = 0.0040f;
        float rowH = (innerHeight - rowGap * (rowCount - 1)) / rowCount;

        for (int r = 0; r < rowCount; r++) {
            List<KeySpec> row = rows.get(r);
            float totalWeight = 0f;
            for (KeySpec ks : row) totalWeight += ks.weight;
            float availRowW = innerWidth - colGap * (row.size() - 1);
            float curX = innerLeft;
            float curY = innerTop + r * (rowH + rowGap);
            for (int c = 0; c < row.size(); c++) {
                KeySpec ks = row.get(c);
                float kw = availRowW * (ks.weight / Math.max(0.01f, totalWeight));
                RectF rect = new RectF(curX, curY, curX + kw, curY + rowH);
                built.add(new VirtualKey(
                        ks.id,
                        ks.label,
                        ks.kind,
                        ks.macVk,
                        ks.keysym,
                        ks.wireName,
                        ks.normalText,
                        ks.shiftedText,
                        ks.tool,
                        ks.mint,
                        rect));
                curX += kw + colGap;
            }
        }
        this.cachedKeys = Collections.unmodifiableList(built);
        return this.cachedKeys;
    }

    private void addCharRow(List<KeySpec> dst, String[] lowerChars, int[] macVks) {
        for (int i = 0; i < lowerChars.length; i++) {
            String lo = lowerChars[i];
            String up = lo.toUpperCase();
            dst.add(vkChar(lo, shifted ? up : up, 1.0f, macVks[i], lo, up));
        }
    }

    private static KeySpec vkChar(String id, String label, float wt, int vk, String normal, String shifted) {
        return new KeySpec(id, label, wt, KeyKind.VK_CHAR, vk, 0, "", normal, shifted, false, false);
    }

    private static KeySpec textCharKey(String id, String label, float wt, String literal) {
        return new KeySpec(id, label, wt, KeyKind.VK_CHAR, -1, 0, "", literal, literal, false, false);
    }

    private static KeySpec specialKey(String id, String label, float wt, String wireName, int keysym, boolean mint) {
        return new KeySpec(id, label, wt, KeyKind.SPECIAL, -1, keysym, wireName, "", "", true, mint);
    }

    private static KeySpec comboKey(String id, String label, float wt, String comboName, boolean mint) {
        return new KeySpec(id, label, wt, KeyKind.COMBO, -1, 0, comboName, "", "", true, mint);
    }

    public synchronized VirtualKey hitTest(float normX, float normY) {
        if (!visible || !isPointInKeyboardBand(normY)) {
            return null;
        }
        List<VirtualKey> keys = getKeys();
        for (VirtualKey k : keys) {
            if (k.normRect.contains(normX, normY)) {
                return k;
            }
        }
        return null;
    }

    /**
     * Handles internal state transitions (shift / symbol page / dock edge / close) or dispatches
     * the corresponding key command to Mac via `:48020` VoiceDuplexService or VNC fallback.
     * Returns true if the click was consumed inside the keyboard band.
     */
    public boolean handleTap(float normX, float normY) {
        VirtualKey hit;
        boolean wasShifted;
        synchronized (this) {
            if (!visible || !isPointInKeyboardBand(normY)) {
                return false;
            }
            hit = hitTest(normX, normY);
            if (hit == null) {
                return true; // Swallow taps on keyboard gutter so desktop isn't clicked accidentally
            }
            wasShifted = this.shifted;
            switch (hit.kind) {
                case TOGGLE_SHIFT:
                    this.shifted = !this.shifted;
                    this.cachedKeys = null;
                    return true;
                case TOGGLE_SYMBOLS:
                    this.symbolPage = !this.symbolPage;
                    this.shifted = false;
                    this.cachedKeys = null;
                    return true;
                case SWITCH_DOCK_EDGE:
                    this.dockAtTop = !this.dockAtTop;
                    this.cachedKeys = null;
                    return true;
                case CLOSE_KEYBOARD:
                    setVisible(false);
                    return true;
                default:
                    if (this.shifted && hit.kind == KeyKind.VK_CHAR) {
                        this.shifted = false;
                        this.cachedKeys = null;
                    }
                    break;
            }
        }

        dispatchKeyToMac(hit, wasShifted);
        return true;
    }

    private void dispatchKeyToMac(VirtualKey key, boolean useShift) {
        boolean voiceReady = VoiceDuplexService.isSessionConnected();
        VncDesktopController vnc = VncDesktopController.get();
        switch (key.kind) {
            case COMBO:
                if (voiceReady) {
                    VoiceDuplexService.sendShortcutToMac("KEY_COMBO:" + key.wireName);
                }
                break;
            case SPECIAL:
                if (voiceReady) {
                    VoiceDuplexService.sendShortcutToMac("KEY_SPECIAL:" + key.wireName);
                } else if (vnc.isConnected() && key.x11Keysym != 0) {
                    vnc.sendSpecialKeysym(key.x11Keysym);
                }
                break;
            case VK_CHAR:
                String txt = useShift ? key.shiftedText : key.normalText;
                if (voiceReady) {
                    if (key.macVkCode >= 0 && !"？".equals(key.label) && !"，".equals(key.label) && !"。".equals(key.label)) {
                        VoiceDuplexService.sendShortcutToMac("KEY_VK:" + key.macVkCode + ":" + (useShift ? "1" : "0"));
                    } else if (txt != null && !txt.isEmpty()) {
                        VoiceDuplexService.sendTextToMacChunked(txt);
                    }
                } else if (vnc.isConnected() && txt != null && !txt.isEmpty()) {
                    vnc.sendTextToMac(txt);
                }
                break;
            default:
                break;
        }
    }

    public void draw(Canvas canvas, int vw, int vh, float pointerNormX, float pointerNormY) {
        List<VirtualKey> keys;
        boolean topEdge;
        synchronized (this) {
            if (!visible || vw <= 0 || vh <= 0) return;
            topEdge = this.dockAtTop;
            keys = getKeys();
        }

        float bandTopPx = topEdge ? 0f : (vh * DESKTOP_BAND_FRAC);
        float bandBotPx = topEdge ? (vh * KEYBOARD_BAND_FRAC) : vh;

        tmpRect.set(0f, bandTopPx, vw, bandBotPx);
        canvas.drawRect(tmpRect, panelBgPaint);

        panelBorderPaint.setStrokeWidth(Math.max(1.5f, vh * 0.0018f));
        float borderY = topEdge ? bandBotPx : bandTopPx;
        canvas.drawLine(0f, borderY, vw, borderY, panelBorderPaint);

        float cornerR = Math.max(6f, vh * 0.012f);
        for (VirtualKey k : keys) {
            boolean hovered = k.normRect.contains(pointerNormX, pointerNormY);
            tmpRect.set(
                    k.normRect.left * vw,
                    k.normRect.top * vh,
                    k.normRect.right * vw,
                    k.normRect.bottom * vh);

            if (hovered) {
                keyFillPaint.setColor(0xFF25665E);
                keyStrokePaint.setColor(0xFF7DF6D9);
                keyStrokePaint.setStrokeWidth(2.2f);
            } else if (k.isMintAccent) {
                keyFillPaint.setColor(0xFF16413E);
                keyStrokePaint.setColor(0x557DF6D9);
                keyStrokePaint.setStrokeWidth(1.2f);
            } else if (k.isTool) {
                keyFillPaint.setColor(0xFF222E3C);
                keyStrokePaint.setColor(0x28FFFFFF);
                keyStrokePaint.setStrokeWidth(1.0f);
            } else {
                keyFillPaint.setColor(0xFF313E4E);
                keyStrokePaint.setColor(0x2EFFFFFF);
                keyStrokePaint.setStrokeWidth(1.0f);
            }
            canvas.drawRoundRect(tmpRect, cornerR, cornerR, keyFillPaint);
            canvas.drawRoundRect(tmpRect, cornerR, cornerR, keyStrokePaint);

            float kh = tmpRect.height();
            float textPx = Math.min(kh * 0.40f, vw * 0.020f);
            if (k.label.length() >= 4) {
                textPx *= 0.80f;
            }
            keyTextPaint.setTextSize(Math.max(10f, textPx));
            if (hovered) {
                keyTextPaint.setColor(Color.WHITE);
            } else if (k.isMintAccent) {
                keyTextPaint.setColor(0xFF9BF5E2);
            } else if (k.isTool) {
                keyTextPaint.setColor(0xFFBFCFDF);
            } else {
                keyTextPaint.setColor(0xFFF6FAFC);
            }
            float cy = tmpRect.top + kh * 0.5f + textPx * 0.34f;
            canvas.drawText(k.label, (tmpRect.left + tmpRect.right) * 0.5f, cy, keyTextPaint);
        }
    }
}
