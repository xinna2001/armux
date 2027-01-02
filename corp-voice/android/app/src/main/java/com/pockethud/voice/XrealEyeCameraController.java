package com.pockethud.voice;

import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbManager;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Date;
import java.util.Enumeration;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * XREAL Eye First-Person Camera & Mixed-Reality Screen Recorder for Android:
 * - Hardware-verified on XREAL 1 Pro+ (`USB 3318:0444`, generic `VID=0x3318` support, never restricted to `0436`):
 *   Uses wired USB Ethernet routes (`NCM 169.254.2.10 -> 169.254.2.1`, `ECM 169.254.1.10 -> 169.254.1.1`)
 *   simultaneously alongside 1080p DisplayPort projection.
 * - Strictly zero phone-camera access: NEVER imports or opens phone built-in camera APIs!
 * - Zero idle power drain: normal projection and availability checks NEVER start the Eye stream (`0x2781`);
 *   the camera is opened ONLY when the user explicitly taps "拍照" or "虚实录屏", and immediately stopped (`0x2782`) afterwards.
 * - Wire protocol verified on 1 Pro+:
 *   1. Connect video TCP `:52995` first, then control TCP `:52999`, send 12-byte start `0x2781`.
 *   2. Video packet `0x2785`: 6-byte BE header + 97-byte metadata + 1280x720 HEVC Annex-B payload (offset 103).
 *   3. Control channel interleaves `0x278A` telemetry; stop `0x2782` matches `0x2782` + success payload without requiring echoed txId.
 * - Auto-saves JPEG photos (`DCIM/ARMux`) and 720p30 H.264 MP4 mixed-reality videos (`Movies/ARMux`) directly to MediaStore.
 */
public final class XrealEyeCameraController {
    public static final int XREAL_USB_VENDOR_ID = 0x3318;
    public static final int XREAL_ONE_PRO_PLUS_PID = 0x0444;
    public static final int XREAL_ONE_PRO_PID = 0x0436;

    public static final String EYE_NCM_HOST = "169.254.2.1";
    public static final String EYE_ECM_HOST = "169.254.1.1";
    public static final int EYE_VIDEO_PORT = 52995;
    public static final int EYE_CONTROL_PORT = 52999;

    public static final int MSG_START_REQ = 0x2781;
    public static final int MSG_STOP_REQ = 0x2782;
    public static final int MSG_VIDEO_FRAME = 0x2785;
    public static final int MSG_CTRL_TELEMETRY = 0x278A;

    public static final int EYE_HEADER_BYTES = 6;
    public static final int EYE_VIDEO_METADATA_BYTES = 97;
    public static final int EYE_HEVC_TOTAL_OFFSET = EYE_HEADER_BYTES + EYE_VIDEO_METADATA_BYTES; // 103
    public static final int MAX_EYE_BODY_BYTES = 4 * 1024 * 1024;

    public static final int EYE_CAMERA_WIDTH = 1280;
    public static final int EYE_CAMERA_HEIGHT = 720;

    public static final int MR_WIDTH = 1920;
    public static final int MR_HEIGHT = 1080;
    public static final int MR_FPS = 30;
    public static final int MR_BITRATE = 12_000_000;
    public static final float MR_DESKTOP_CENTER_Y_FRAC = 0.48f;
    public static final float DEFAULT_DESKTOP_WINDOW_WIDTH_RATIO = 0.84f;
    public static final int DEFAULT_DESKTOP_WINDOW_ALPHA = 255;

    public enum CompositionStyle {
        FIRST_PERSON("第一视角 · 清晰大屏", 0.84f, 0.90f, 255),
        ENVIRONMENT("全景展示 · 微透", 0.70f, 0.78f, Math.round(255f * 0.94f));

        public final String title;
        public final float maxWidthFraction;
        public final float maxHeightFraction;
        public final int alpha;

        CompositionStyle(String title, float maxWidthFraction, float maxHeightFraction, int alpha) {
            this.title = title;
            this.maxWidthFraction = maxWidthFraction;
            this.maxHeightFraction = maxHeightFraction;
            this.alpha = alpha;
        }
    }

    public static final class EyeMotion {
        public static final EyeMotion STILL = new EyeMotion(0.0, 0.0, 0.0);
        public final double x;
        public final double y;
        public final double roll;

        public EyeMotion(double x, double y, double roll) {
            this.x = x;
            this.y = y;
            this.roll = roll;
        }

        public boolean isStill() {
            return x == 0.0 && y == 0.0 && roll == 0.0;
        }
    }

    /**
     * Estimates short-lived relative head/scene motion directly from consecutive XREAL Eye luma frames
     * (never using phone IMU so pocketed-phone operation works identically), filtering out moving foreground
     * hands/cups via two-stage median + rigid-roll outlier rejection and settling smoothly back to center.
     */
    public static final class EyeMotionEstimator {
        public static final int WIDTH = 192;
        public static final int HEIGHT = 108;
        private static final int[] PATCH_Y = new int[]{12, 32, 54, 76, 95};
        private static final int[] PATCH_X = new int[]{12, 32, 53, 75, 96, 117, 139, 160, 179};
        private static final int SEARCH_RADIUS = 7;

        private int[] previous = null;
        private final int[] scratch = new int[WIDTH * HEIGHT];
        private double lastTimeSec = Double.NaN;
        private double lagX = 0.0, lagY = 0.0, lagRoll = 0.0;
        private double resX = 0.0, resY = 0.0, resRoll = 0.0;

        public EyeMotion reset() {
            previous = null;
            lastTimeSec = Double.NaN;
            lagX = lagY = lagRoll = 0.0;
            resX = resY = resRoll = 0.0;
            return EyeMotion.STILL;
        }

        public EyeMotion updateFromBitmap(Bitmap eyeFrame, double timeSec) {
            if (eyeFrame == null || eyeFrame.isRecycled()) return reset();
            int w = eyeFrame.getWidth();
            int h = eyeFrame.getHeight();
            int cropW = Math.min(w, h * 16 / 9);
            int cropH = Math.min(h, w * 9 / 16);
            if (cropW < WIDTH || cropH < HEIGHT) return reset();
            int ox = (w - cropW) / 2;
            int oy = (h - cropH) / 2;
            int[] rowBuf = new int[cropW];
            for (int gy = 0; gy < HEIGHT; gy++) {
                int sy = Math.min(h - 1, oy + (gy * cropH + cropH / 2) / HEIGHT);
                eyeFrame.getPixels(rowBuf, 0, cropW, ox, sy, cropW, 1);
                int dstBase = gy * WIDTH;
                for (int gx = 0; gx < WIDTH; gx++) {
                    int sx = Math.min(cropW - 1, (gx * cropW + cropW / 2) / WIDTH);
                    int c = rowBuf[sx];
                    int r = (c >> 16) & 0xFF;
                    int g = (c >> 8) & 0xFF;
                    int b = c & 0xFF;
                    scratch[dstBase + gx] = (77 * r + 150 * g + 29 * b + 128) >> 8;
                }
            }
            return update(scratch, timeSec);
        }

        public EyeMotion updateFromNv12Luma(ByteBuffer yPlane, int basePos, int width, int height, int rowStride, double timeSec) {
            if (yPlane == null) return reset();
            int cropW = Math.min(width, height * 16 / 9);
            int cropH = Math.min(height, width * 9 / 16);
            if (cropW < WIDTH || cropH < HEIGHT) return reset();
            int ox = (width - cropW) / 2;
            int oy = (height - cropH) / 2;
            int lim = yPlane.limit();
            for (int gy = 0; gy < HEIGHT; gy++) {
                int sy = oy + (gy * cropH + cropH / 2) / HEIGHT;
                int srcRow = basePos + sy * rowStride;
                int dstBase = gy * WIDTH;
                for (int gx = 0; gx < WIDTH; gx++) {
                    int sx = ox + (gx * cropW + cropW / 2) / WIDTH;
                    int idx = srcRow + sx;
                    scratch[dstBase + gx] = idx < lim ? (yPlane.get(idx) & 0xFF) : 16;
                }
            }
            return update(scratch, timeSec);
        }

        public EyeMotion update(int[] luma, double timeSec) {
            if (luma == null || luma.length != WIDTH * HEIGHT || !Double.isFinite(timeSec)) {
                return reset();
            }
            double dt = Double.isNaN(lastTimeSec) ? 0.0 : (timeSec - lastTimeSec);
            if (previous == null || dt <= 0.0 || dt > 0.18) {
                reset();
                previous = Arrays.copyOf(luma, luma.length);
                lastTimeSec = timeSec;
                return EyeMotion.STILL;
            }
            EyeMotion flow = estimateGlobalMotion(previous, luma);
            System.arraycopy(luma, 0, previous, 0, luma.length);
            lastTimeSec = timeSec;

            double decay = Math.exp(-dt / (flow == null ? 0.075 : 0.185));
            double blend = 1.0 - Math.exp(-dt / 0.042);
            EyeMotion m = (flow != null) ? flow : EyeMotion.STILL;

            lagX = clampFollow(lagX, m.x, decay, 0.027);
            lagY = clampFollow(lagY, m.y, decay, 0.016);
            lagRoll = clampFollow(lagRoll, m.roll, decay, 0.014);

            resX += (lagX - resX) * blend;
            resY += (lagY - resY) * blend;
            resRoll += (lagRoll - resRoll) * blend;

            if (Math.abs(resX) < 0.00025 && Math.abs(resY) < 0.0004 && Math.abs(resRoll) < 0.0005) {
                return EyeMotion.STILL;
            }
            return new EyeMotion(resX, resY, resRoll);
        }

        private static double clampFollow(double last, double step, double decay, double limit) {
            double v = last * decay + step * 0.64;
            return Math.max(-limit, Math.min(limit, v));
        }

        private static int patchSsd(int[] a, int[] b, int origin, int dx, int dy) {
            int cost = 0;
            int delta = dy * WIDTH + dx;
            for (int j = -3; j <= 3; j++) {
                int row = origin + j * WIDTH;
                for (int i = -3; i <= 3; i++) {
                    int diff = a[row + i] - b[row + i + delta];
                    cost += diff * diff;
                }
            }
            return cost;
        }

        private static double subpixelOffset(int leftCost, int bestCost, int rightCost) {
            int curv = leftCost + rightCost - 2 * bestCost;
            if (curv <= 60 || bestCost <= 49) return 0.0;
            return Math.max(-0.5, Math.min(0.5, (double) (leftCost - rightCost) / (2.0 * curv)));
        }

        private static double medianOf(double[] vals, int len) {
            double[] copy = Arrays.copyOf(vals, len);
            Arrays.sort(copy);
            return copy[len / 2];
        }

        private static EyeMotion estimateGlobalMotion(int[] a, int[] b) {
            double[] vx = new double[45];
            double[] vy = new double[45];
            double[] vdx = new double[45];
            double[] vdy = new double[45];
            int count = 0;

            for (int cy : PATCH_Y) {
                for (int cx : PATCH_X) {
                    int origin = cy * WIDTH + cx;
                    int minV = 255, maxV = 0;
                    for (int j = -3; j <= 3; j++) {
                        int row = origin + j * WIDTH;
                        for (int i = -3; i <= 3; i++) {
                            int v = a[row + i];
                            if (v < minV) minV = v;
                            if (v > maxV) maxV = v;
                        }
                    }
                    if (maxV - minV < 23) continue;

                    int bx = 0, by = 0;
                    int best = patchSsd(a, b, origin, 0, 0);
                    int second = Integer.MAX_VALUE;
                    if (best > 49) {
                        for (int dy = -SEARCH_RADIUS; dy <= SEARCH_RADIUS; dy++) {
                            for (int dx = -SEARCH_RADIUS; dx <= SEARCH_RADIUS; dx++) {
                                if (dx == 0 && dy == 0) continue;
                                int cost = patchSsd(a, b, origin, dx, dy);
                                if (cost < best) {
                                    second = best;
                                    best = cost;
                                    bx = dx;
                                    by = dy;
                                } else if (cost < second) {
                                    second = cost;
                                }
                            }
                        }
                    }
                    if (Math.abs(bx) >= SEARCH_RADIUS || Math.abs(by) >= SEARCH_RADIUS || best >= 49 * 24 * 24) {
                        continue;
                    }
                    if (second != Integer.MAX_VALUE && !(best < second * 0.96)) {
                        continue;
                    }
                    double subX = subpixelOffset(
                            patchSsd(a, b, origin, bx - 1, by),
                            best,
                            patchSsd(a, b, origin, bx + 1, by));
                    double subY = subpixelOffset(
                            patchSsd(a, b, origin, bx, by - 1),
                            best,
                            patchSsd(a, b, origin, bx, by + 1));
                    vx[count] = cx - WIDTH * 0.5;
                    vy[count] = cy - HEIGHT * 0.5;
                    vdx[count] = bx + subX;
                    vdy[count] = by + subY;
                    count++;
                }
            }
            if (count < 6) return null;

            double dx = medianOf(vdx, count);
            double dy = medianOf(vdy, count);
            double r = 0.0;
            double[] thresholds = new double[]{2.2, 0.95};
            int[] keepIdx = new int[count];
            double[] tmpVals = new double[count];

            for (double th : thresholds) {
                int kCount = 0;
                for (int i = 0; i < count; i++) {
                    if (Math.abs(vdx[i] - dx + r * vy[i]) < th && Math.abs(vdy[i] - dy - r * vx[i]) < th) {
                        keepIdx[kCount++] = i;
                    }
                }
                if (kCount < Math.max(5, (count * 2) / 5)) return null;

                double mx = 0.0, my = 0.0;
                for (int k = 0; k < kCount; k++) {
                    int idx = keepIdx[k];
                    mx += vx[idx];
                    my += vy[idx];
                }
                mx /= kCount;
                my /= kCount;

                double num = 0.0, den = 0.0;
                for (int k = 0; k < kCount; k++) {
                    int idx = keepIdx[k];
                    double px = vx[idx] - mx;
                    double py = vy[idx] - my;
                    num += px * vdy[idx] - py * vdx[idx];
                    den += px * px + py * py;
                }
                if (den / kCount <= 550.0) return null;
                r = num / den;

                for (int k = 0; k < kCount; k++) {
                    int idx = keepIdx[k];
                    tmpVals[k] = vdx[idx] + r * vy[idx];
                }
                dx = medianOf(tmpVals, kCount);

                for (int k = 0; k < kCount; k++) {
                    int idx = keepIdx[k];
                    tmpVals[k] = vdy[idx] - r * vx[idx];
                }
                dy = medianOf(tmpVals, kCount);
            }
            if (Math.abs(r) >= 0.07) return null;

            double outX = Math.abs(dx) < 0.033 ? 0.0 : (dx / WIDTH);
            double outY = Math.abs(dy) < 0.033 ? 0.0 : (dy / HEIGHT);
            double outRoll = Math.abs(r) < 0.0005 ? 0.0 : r;
            return new EyeMotion(outX, outY, outRoll);
        }
    }

    /**
     * Zero-contention in-memory 48 kHz mono audio mixer for MR/scene recording (Option A):
     * Taps raw 16 kHz microphone PCM (even when Mac uplink is muted) + 24 kHz Mac downlink PCM
     * onto an exact 1,600-sample-per-frame (48,000 / 30) timeline without opening a second AudioRecord.
     */
    public static final class EyeAudioMixRing {
        public static final int SAMPLE_RATE = 48_000;
        public static final int SAMPLES_PER_VIDEO_FRAME = 1_600;
        private static final int MAX_BUFFERED_SAMPLES = 24_000; // 500 ms cap

        private int activeCount = 0;
        private final float[] micRing = new float[MAX_BUFFERED_SAMPLES];
        private int micHead = 0;
        private int micCount = 0;
        private int micOverflowDropped = 0;
        private float micPrev = 0f;
        private boolean hasMicPrev = false;

        private final float[] downRing = new float[MAX_BUFFERED_SAMPLES];
        private int downHead = 0;
        private int downCount = 0;
        private int downOverflowDropped = 0;
        private float downPrev = 0f;
        private boolean hasDownPrev = false;

        public synchronized boolean isActive() {
            return activeCount > 0;
        }

        public synchronized void beginRecording() {
            activeCount++;
            if (activeCount == 1) {
                resetLocked();
            }
        }

        public synchronized void endRecording() {
            if (activeCount > 0) activeCount--;
            if (activeCount == 0) {
                resetLocked();
            }
        }

        private void resetLocked() {
            micHead = 0;
            micCount = 0;
            micOverflowDropped = 0;
            micPrev = 0f;
            hasMicPrev = false;
            downHead = 0;
            downCount = 0;
            downOverflowDropped = 0;
            downPrev = 0f;
            hasDownPrev = false;
        }

        private static void pushSample(float[] ring, int[] headCountDrop, float val) {
            int head = headCountDrop[0];
            int count = headCountDrop[1];
            if (count < ring.length) {
                int tail = (head + count) % ring.length;
                ring[tail] = val;
                headCountDrop[1] = count + 1;
            } else {
                ring[head] = val;
                headCountDrop[0] = (head + 1) % ring.length;
                headCountDrop[2] = Math.min(SAMPLE_RATE * 60, headCountDrop[2] + 1);
            }
        }

        /** Upsamples 16 kHz mono PCM16 (exact 1:3 linear interpolation) into the 48 kHz mic ring. */
        public synchronized void offerMicPcm16k(short[] pcm, int sampleCount) {
            if (activeCount <= 0 || pcm == null || sampleCount <= 0) return;
            int n = Math.min(sampleCount, pcm.length);
            float prev = hasMicPrev ? micPrev : Math.max(-1f, Math.min(1f, (pcm[0] / 32768f) * 1.25f));
            int[] hc = new int[]{micHead, micCount, micOverflowDropped};
            for (int i = 0; i < n; i++) {
                float cur = Math.max(-1f, Math.min(1f, (pcm[i] / 32768f) * 1.25f));
                pushSample(micRing, hc, prev + (cur - prev) * (1f / 3f));
                pushSample(micRing, hc, prev + (cur - prev) * (2f / 3f));
                pushSample(micRing, hc, cur);
                prev = cur;
            }
            micHead = hc[0];
            micCount = hc[1];
            micOverflowDropped = hc[2];
            micPrev = prev;
            hasMicPrev = true;
        }

        /** Upsamples 24 kHz mono little-endian PCM16 (exact 1:2 linear interpolation) into the 48 kHz downlink ring. */
        public synchronized void offerDownlinkPcm24kLe(byte[] leBytes, int offset, int byteLen) {
            if (activeCount <= 0 || leBytes == null || offset < 0 || byteLen < 2 || offset + byteLen > leBytes.length) {
                return;
            }
            int sampleCount = byteLen / 2;
            int lo0 = leBytes[offset] & 0xFF;
            int hi0 = leBytes[offset + 1];
            float first = ((short) ((hi0 << 8) | lo0)) / 32768f;
            float prev = hasDownPrev ? downPrev : first;
            int[] hc = new int[]{downHead, downCount, downOverflowDropped};
            for (int i = 0; i < sampleCount; i++) {
                int p = offset + i * 2;
                short s = (short) (((leBytes[p + 1]) << 8) | (leBytes[p] & 0xFF));
                float cur = Math.max(-1f, Math.min(1f, s / 32768f));
                pushSample(downRing, hc, 0.5f * (prev + cur));
                pushSample(downRing, hc, cur);
                prev = cur;
            }
            downHead = hc[0];
            downCount = hc[1];
            downOverflowDropped = hc[2];
            downPrev = prev;
            hasDownPrev = true;
        }

        /**
         * Discards pre-roll audio accumulated while opening the USB camera before video frame 0,
         * keeping at most `keepLatestSamples` (1 video frame = 1,600 samples = 33.3 ms) per channel.
         */
        public synchronized void alignToFirstVideoFrame(int keepLatestSamples) {
            int cap = Math.max(0, keepLatestSamples);
            if (micCount > cap) {
                int drop = micCount - cap;
                micHead = (micHead + drop) % micRing.length;
                micCount = cap;
            }
            if (downCount > cap) {
                int drop = downCount - cap;
                downHead = (downHead + drop) % downRing.length;
                downCount = cap;
            }
            micOverflowDropped = 0;
            downOverflowDropped = 0;
        }

        public synchronized int getBufferedMicSamples() {
            return micCount;
        }

        public synchronized int getBufferedDownlinkSamples() {
            return downCount;
        }

        /** Drains exact `count` 48 kHz mixed PCM16 samples, zero-filling any overflow-dropped gap FIRST so post-stall audio never shifts early. */
        public synchronized void drainMixedInt16(short[] dst, int count) {
            if (dst == null || count <= 0) return;
            int n = Math.min(count, dst.length);
            for (int i = 0; i < n; i++) {
                float m = 0f;
                if (micOverflowDropped > 0) {
                    micOverflowDropped--;
                } else if (micCount > 0) {
                    m = micRing[micHead];
                    micHead = (micHead + 1) % micRing.length;
                    micCount--;
                }
                float d = 0f;
                if (downOverflowDropped > 0) {
                    downOverflowDropped--;
                } else if (downCount > 0) {
                    d = downRing[downHead];
                    downHead = (downHead + 1) % downRing.length;
                    downCount--;
                }
                float sum = m + d;
                float absSum = Math.abs(sum);
                float soft;
                if (absSum <= 0.80f) {
                    soft = sum;
                } else {
                    float excess = absSum - 0.80f;
                    float comp = 0.80f + 0.20f * (excess / (0.20f + excess));
                    soft = sum >= 0f ? comp : -comp;
                }
                float clamped = Math.max(-1f, Math.min(1f, soft));
                dst[i] = (short) Math.round(clamped * 32767f);
            }
        }
    }

    /**
     * Universal, lighting-frequency-agnostic 24x18 illumination stabilizer for the Eye camera layer:
     * Suppresses rolling-shutter bands, PWM waves, and exposure stepping without touching spatial edges or desktop text.
     */
    public static final class EyeIlluminationStabilizer {
        public static final int GRID_W = 24;
        public static final int GRID_H = 18;
        public static final int CELL_COUNT = GRID_W * GRID_H;

        private float[] emaGrid = null;
        private float[] prevNormGrid = null;
        private final float[] rawGain = new float[CELL_COUNT];
        private final float[] smoothGain = new float[CELL_COUNT];

        public void reset() {
            emaGrid = null;
            prevNormGrid = null;
        }

        public static float[] extractLumaGridFromNv12(ByteBuffer yPlane, int basePos, int width, int height, int stride) {
            if (yPlane == null || width < GRID_W * 2 || height < GRID_H * 2) return null;
            int limit = yPlane.limit();
            int cropW = Math.min(width, height * 16 / 9);
            int cropH = Math.min(height, width * 9 / 16);
            int x0 = (width - cropW) / 2;
            int y0 = (height - cropH) / 2;
            float[] grid = new float[CELL_COUNT];
            for (int gy = 0; gy < GRID_H; gy++) {
                int ys = y0 + (gy * cropH) / GRID_H;
                int ye = Math.max(ys + 1, y0 + ((gy + 1) * cropH) / GRID_H);
                int yStep = Math.max(1, (ye - ys) / 4);
                for (int gx = 0; gx < GRID_W; gx++) {
                    int xs = x0 + (gx * cropW) / GRID_W;
                    int xe = Math.max(xs + 1, x0 + ((gx + 1) * cropW) / GRID_W);
                    int xStep = Math.max(1, (xe - xs) / 4);
                    int sum = 0, cnt = 0;
                    for (int y = ys; y < ye; y += yStep) {
                        int row = basePos + y * stride;
                        for (int x = xs; x < xe; x += xStep) {
                            int idx = row + x;
                            if (idx >= basePos && idx < limit) {
                                sum += (yPlane.get(idx) & 0xFF);
                                cnt++;
                            }
                        }
                    }
                    grid[gy * GRID_W + gx] = cnt > 0 ? ((float) sum / cnt) : 0f;
                }
            }
            return grid;
        }

        /** Updates temporal EMA and returns smoothed 24x18 multiplicative luma gain (or null when neutral). */
        public float[] updateAndComputeGain(float[] curGrid, EyeMotion motion) {
            if (curGrid == null || curGrid.length != CELL_COUNT) return null;
            float[] normGrid = new float[CELL_COUNT];
            for (int gy = 0; gy < GRID_H; gy++) {
                int rb = gy * GRID_W;
                float rSum = 0f;
                for (int gx = 0; gx < GRID_W; gx++) rSum += curGrid[rb + gx];
                float denom = (rSum / GRID_W) + 16f;
                for (int gx = 0; gx < GRID_W; gx++) normGrid[rb + gx] = curGrid[rb + gx] / denom;
            }
            if (emaGrid == null || prevNormGrid == null) {
                emaGrid = Arrays.copyOf(curGrid, CELL_COUNT);
                prevNormGrid = normGrid;
                return null;
            }

            float structDiffSum = 0f;
            for (int i = 0; i < CELL_COUNT; i++) {
                structDiffSum += Math.abs(normGrid[i] - prevNormGrid[i]);
            }
            prevNormGrid = normGrid;
            float meanStructDiff = structDiffSum / CELL_COUNT;

            EyeMotion m = motion != null ? motion : EyeMotion.STILL;
            float speed = (float) (Math.hypot(m.x, m.y) + Math.abs(m.roll) * 0.6);
            float motionBoost = Math.min(1f, Math.max(0f, (speed - 0.0018f) / 0.012f));
            float structBoost = Math.min(1f, Math.max(0f, (meanStructDiff - 0.040f) / 0.085f));
            float globalBoost = Math.max(motionBoost, structBoost);

            float maxDev = 0f;
            for (int i = 0; i < CELL_COUNT; i++) {
                float cur = curGrid[i];
                float prev = emaGrid[i];
                float relDiff = Math.abs(cur - prev) / Math.max(prev, 18f);
                float localBoost = Math.min(1f, Math.max(0f, (relDiff - 0.42f) / 0.35f));
                float alpha = 0.085f + 0.815f * Math.max(globalBoost, localBoost);
                float next = prev + alpha * (cur - prev);
                emaGrid[i] = next;
                float g = Math.min(1.48f, Math.max(0.66f, (next + 14f) / (cur + 14f)));
                rawGain[i] = g;
                float dev = Math.abs(g - 1f);
                if (dev > maxDev) maxDev = dev;
            }
            if (maxDev < 0.004f) return null;

            for (int gy = 0; gy < GRID_H; gy++) {
                int ym1 = Math.max(0, gy - 1), yp1 = Math.min(GRID_H - 1, gy + 1);
                for (int gx = 0; gx < GRID_W; gx++) {
                    int xm1 = Math.max(0, gx - 1), xp1 = Math.min(GRID_W - 1, gx + 1);
                    float acc =
                            rawGain[ym1 * GRID_W + xm1] + 2f * rawGain[ym1 * GRID_W + gx] + rawGain[ym1 * GRID_W + xp1] +
                            2f * rawGain[gy * GRID_W + xm1] + 4f * rawGain[gy * GRID_W + gx] + 2f * rawGain[gy * GRID_W + xp1] +
                            rawGain[yp1 * GRID_W + xm1] + 2f * rawGain[yp1 * GRID_W + gx] + rawGain[yp1 * GRID_W + xp1];
                    smoothGain[gy * GRID_W + gx] = acc * (1f / 16f);
                }
            }
            return smoothGain;
        }
    }

    public static final class EyeWiredRoute {
        public final String interfaceName;
        public final Inet4Address localAddress;
        public final String eyeHost;
        public final int videoPort;
        public final int controlPort;

        public EyeWiredRoute(String interfaceName, Inet4Address localAddress, String eyeHost, int videoPort, int controlPort) {
            this.interfaceName = interfaceName;
            this.localAddress = localAddress;
            this.eyeHost = eyeHost;
            this.videoPort = videoPort;
            this.controlPort = controlPort;
        }
    }

    public static final class EyeMessage {
        public final int type;
        public final byte[] body;

        public EyeMessage(int type, byte[] body) {
            this.type = type;
            this.body = body;
        }
    }

    public interface DesktopFrameProvider {
        Bitmap copyCurrentDesktopBitmap();
    }

    public interface Listener {
        void onEyeStateChanged(boolean eyeAvailable, boolean recording, int recordingSeconds);
        void onEyeToast(String message);
    }

    private static final XrealEyeCameraController INSTANCE = new XrealEyeCameraController();

    public static XrealEyeCameraController get() {
        return INSTANCE;
    }

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object stateLock = new Object();
    private final AtomicBoolean captureInFlight = new AtomicBoolean(false);
    private final AtomicBoolean recordingActive = new AtomicBoolean(false);
    private final AtomicBoolean stopRecordingRequested = new AtomicBoolean(false);
    private final EyeAudioMixRing audioMixRing = new EyeAudioMixRing();

    private volatile boolean eyeAvailable = false;
    private volatile EyeWiredRoute activeRoute = null;
    private volatile long lastRouteProbeAtMs = 0L;
    private volatile long recordingStartedAtMs = 0L;
    private volatile CompositionStyle compositionStyle = CompositionStyle.FIRST_PERSON;
    private Listener uiListener = null;
    private DesktopFrameProvider desktopProvider = null;
    private EyeWiredRoute testOverrideRoute = null;

    private final Runnable timerTickRunnable = new Runnable() {
        @Override
        public void run() {
            if (!recordingActive.get()) return;
            notifyStateOnMain();
            mainHandler.postDelayed(this, 1000L);
        }
    };

    private XrealEyeCameraController() {}

    public void attach(Listener listener, DesktopFrameProvider provider) {
        synchronized (stateLock) {
            this.uiListener = listener;
            this.desktopProvider = provider;
        }
    }

    public void detach(Listener listener) {
        synchronized (stateLock) {
            if (this.uiListener == listener) {
                this.uiListener = null;
                this.desktopProvider = null;
            }
        }
    }

    public void setTestOverrideRoute(EyeWiredRoute route) {
        this.testOverrideRoute = route;
        this.eyeAvailable = (route != null);
        this.activeRoute = route;
    }

    public boolean isEyeAvailable() {
        return eyeAvailable;
    }

    public boolean isRecording() {
        return recordingActive.get();
    }

    public CompositionStyle getCompositionStyle() {
        return compositionStyle;
    }

    public void setCompositionStyle(CompositionStyle style) {
        if (style != null && !recordingActive.get()) {
            this.compositionStyle = style;
        }
    }

    public int getRecordingElapsedSeconds() {
        if (!recordingActive.get() || recordingStartedAtMs <= 0L) return 0;
        return (int) Math.max(0L, (System.currentTimeMillis() - recordingStartedAtMs) / 1000L);
    }

    /**
     * Strictly accepts only wired USB Ethernet (CDC-NCM / CDC-ECM / RNDIS) interfaces and rejects
     * Wi-Fi, Cellular, VPN, Loopback, and P2P interfaces so traffic never leaves the wired glasses link.
     */
    public static boolean isWiredUsbEthernetInterfaceName(String ifName) {
        if (ifName == null) return false;
        String n = ifName.trim().toLowerCase(Locale.US);
        if (n.isEmpty()) return false;
        if (n.startsWith("wlan") || n.startsWith("ap") || n.startsWith("p2p")
                || n.startsWith("rmnet") || n.startsWith("ccmni") || n.startsWith("pdp")
                || n.startsWith("tun") || n.startsWith("tap") || n.startsWith("ppp")
                || n.startsWith("ipsec") || n.startsWith("v4-") || n.startsWith("dummy")
                || n.startsWith("lo") || n.startsWith("bt-")) {
            return false;
        }
        return n.startsWith("usb") || n.startsWith("ncm") || n.startsWith("ecm")
                || n.startsWith("eth") || n.startsWith("en") || n.startsWith("rndis");
    }

    /**
     * Maps a local link-local IPv4 (`169.254.2.x` -> `169.254.2.1`, `169.254.1.x` -> `169.254.1.1`)
     * to the glasses-side Eye host IP. Never matches `169.254.x.1` itself.
     */
    public static String matchEyePeerForLocalIpv4(byte[] ipv4) {
        if (ipv4 == null || ipv4.length != 4) return null;
        int a = ipv4[0] & 0xFF;
        int b = ipv4[1] & 0xFF;
        int c = ipv4[2] & 0xFF;
        int d = ipv4[3] & 0xFF;
        if (a != 169 || b != 254 || d == 0 || d == 1 || d == 255) {
            return null;
        }
        if (c == 2) return EYE_NCM_HOST;
        if (c == 1) return EYE_ECM_HOST;
        return null;
    }

    public static boolean hasConnectedXrealUsbDevice(Context context) {
        if (context == null) return false;
        try {
            UsbManager um = (UsbManager) context.getSystemService(Context.USB_SERVICE);
            if (um == null) return false;
            Map<String, UsbDevice> map = um.getDeviceList();
            if (map == null) return false;
            for (UsbDevice dev : map.values()) {
                // Generic VID=0x3318 check covers XREAL 1 Pro+ (0x0444), One Pro (0x0436), 1S, etc.
                if (dev != null && dev.getVendorId() == XREAL_USB_VENDOR_ID) {
                    return true;
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    public static List<EyeWiredRoute> discoverCandidateWiredRoutes() {
        List<EyeWiredRoute> ncmRoutes = new ArrayList<>();
        List<EyeWiredRoute> ecmRoutes = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> nifs = NetworkInterface.getNetworkInterfaces();
            while (nifs != null && nifs.hasMoreElements()) {
                NetworkInterface nif = nifs.nextElement();
                if (nif == null || !nif.isUp() || nif.isLoopback() || nif.isPointToPoint()) {
                    continue;
                }
                String name = nif.getName();
                if (!isWiredUsbEthernetInterfaceName(name)) {
                    continue;
                }
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress addr = ia != null ? ia.getAddress() : null;
                    if (!(addr instanceof Inet4Address)) continue;
                    String eyePeer = matchEyePeerForLocalIpv4(addr.getAddress());
                    if (EYE_NCM_HOST.equals(eyePeer)) {
                        ncmRoutes.add(new EyeWiredRoute(name, (Inet4Address) addr, EYE_NCM_HOST, EYE_VIDEO_PORT, EYE_CONTROL_PORT));
                    } else if (EYE_ECM_HOST.equals(eyePeer)) {
                        ecmRoutes.add(new EyeWiredRoute(name, (Inet4Address) addr, EYE_ECM_HOST, EYE_VIDEO_PORT, EYE_CONTROL_PORT));
                    }
                }
            }
        } catch (Throwable ignored) {}

        List<EyeWiredRoute> ordered = new ArrayList<>(ncmRoutes.size() + ecmRoutes.size());
        ordered.addAll(ncmRoutes);
        ordered.addAll(ecmRoutes);
        return ordered;
    }

    private static Socket connectBoundSocket(EyeWiredRoute route, int targetPort, int timeoutMs) throws IOException {
        Socket sock = new Socket();
        boolean ok = false;
        try {
            if (route.localAddress != null) {
                sock.bind(new InetSocketAddress(route.localAddress, 0));
            }
            sock.connect(new InetSocketAddress(InetAddress.getByName(route.eyeHost), targetPort), timeoutMs);
            sock.setTcpNoDelay(true);
            ok = true;
            return sock;
        } finally {
            if (!ok) {
                try { sock.close(); } catch (Throwable ignored) {}
            }
        }
    }

    /**
     * Non-invasive availability check: verifies wired link-local route + TCP `:52999` reachability
     * WITHOUT sending `0x2781`, so the Eye camera never turns on during idle projection!
     */
    public void refreshAvailabilityAsync(final Context context, final boolean force) {
        if (testOverrideRoute != null || captureInFlight.get()) return;
        if (!hasConnectedXrealUsbDevice(context)) {
            activeRoute = null;
            if (eyeAvailable) { eyeAvailable = false; notifyStateOnMain(); }
            return;
        }
        long now = System.currentTimeMillis();
        if (!force && (now - lastRouteProbeAtMs) < 2500L) {
            return;
        }
        lastRouteProbeAtMs = now;

        Thread probe = new Thread(new Runnable() {
            @Override
            public void run() {
                List<EyeWiredRoute> routes = discoverCandidateWiredRoutes();
                EyeWiredRoute found = null;
                for (EyeWiredRoute r : routes) {
                    Socket s = null;
                    try {
                        s = connectBoundSocket(r, r.controlPort, 320);
                        found = r;
                        break;
                    } catch (Throwable ignored) {
                    } finally {
                        if (s != null) {
                            try { s.close(); } catch (Throwable ignored) {}
                        }
                    }
                }
                boolean wasAvail = eyeAvailable;
                activeRoute = found;
                eyeAvailable = (found != null);
                if (wasAvail && !eyeAvailable && recordingActive.get()) {
                    stopRecordingRequested.set(true);
                    notifyToastOnMain("Eye 已断开，正在保存并结束录制");
                }
                if (wasAvail != eyeAvailable) {
                    notifyStateOnMain();
                }
            }
        }, "ARMux-EyeProbe");
        probe.setDaemon(true);
        probe.start();
    }

    public static byte[] buildStartRequestPacket(int txId) {
        return new byte[]{
                0x27, (byte) 0x81,
                0x00, 0x00, 0x00, 0x06,
                (byte) ((txId >>> 24) & 0xFF),
                (byte) ((txId >>> 16) & 0xFF),
                (byte) ((txId >>> 8) & 0xFF),
                (byte) (txId & 0xFF),
                0x1A, 0x00
        };
    }

    public static byte[] buildStopRequestPacket(int txId) {
        return new byte[]{
                0x27, (byte) 0x82,
                0x00, 0x00, 0x00, 0x06,
                (byte) ((txId >>> 24) & 0xFF),
                (byte) ((txId >>> 16) & 0xFF),
                (byte) ((txId >>> 8) & 0xFF),
                (byte) (txId & 0xFF),
                0x1A, 0x00
        };
    }

    private static void readExact(InputStream is, byte[] dst, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = is.read(dst, off, len - off);
            if (n < 0) throw new IOException("EOF");
            off += n;
        }
    }

    public static EyeMessage readOneEyePacket(InputStream is) throws IOException {
        byte[] hdr = new byte[EYE_HEADER_BYTES];
        readExact(is, hdr, EYE_HEADER_BYTES);
        int type = ((hdr[0] & 0xFF) << 8) | (hdr[1] & 0xFF);
        long bodyLenLong = ((long) (hdr[2] & 0xFF) << 24)
                | ((long) (hdr[3] & 0xFF) << 16)
                | ((long) (hdr[4] & 0xFF) << 8)
                | ((long) (hdr[5] & 0xFF));
        if (bodyLenLong < 0L || bodyLenLong > MAX_EYE_BODY_BYTES) {
            throw new IOException("Invalid Eye frame length: " + bodyLenLong);
        }
        int bodyLen = (int) bodyLenLong;
        byte[] body = new byte[bodyLen];
        if (bodyLen > 0) {
            readExact(is, body, bodyLen);
        }
        return new EyeMessage(type, body);
    }

    /**
     * Strips the 97-byte metadata prefix from a `0x2785` video message body, returning raw HEVC Annex-B bytes.
     */
    public static byte[] extractHevcAnnexBFromVideoBody(byte[] body) throws IOException {
        if (body == null || body.length <= EYE_VIDEO_METADATA_BYTES) {
            throw new IOException("Eye 0x2785 payload shorter than 97-byte metadata: "
                    + (body == null ? -1 : body.length));
        }
        int hevcLen = body.length - EYE_VIDEO_METADATA_BYTES;
        byte[] out = new byte[hevcLen];
        System.arraycopy(body, EYE_VIDEO_METADATA_BYTES, out, 0, hevcLen);
        return out;
    }

    /**
     * Sends `0x2782` Stop and drains interleaved `0x278A` control telemetry frames until `0x2782` ack arrives
     * or timeout elapses. Does NOT require transaction ID echo (per XREAL 1 Pro+ hardware verification).
     */
    public static boolean sendStopAndAwaitAck(Socket ctrlSock, int txId, int waitTimeoutMs) {
        if (ctrlSock == null) return false;
        try {
            ctrlSock.setSoTimeout(Math.max(120, waitTimeoutMs));
            OutputStream os = ctrlSock.getOutputStream();
            InputStream is = ctrlSock.getInputStream();
            os.write(buildStopRequestPacket(txId));
            os.flush();

            long deadline = System.currentTimeMillis() + Math.max(120, waitTimeoutMs);
            while (System.currentTimeMillis() < deadline) {
                EyeMessage msg = readOneEyePacket(is);
                if (msg.type == MSG_CTRL_TELEMETRY) {
                    continue; // Ignore interleaved 0x278A telemetry
                }
                if (msg.type == MSG_STOP_REQ) {
                    // Accept empty ack, 4-byte txId + 0x00 status, or non-error status payload
                    if (msg.body.length == 0) return true;
                    byte lastByte = msg.body[msg.body.length - 1];
                    return lastByte == 0;
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    /**
     * Computes the aspect-preserving Full-HD (`1920x1080`) desktop placement rectangle:
     * - Style A (`FIRST_PERSON`): max `84%` width, `90%` height (`3456x2234 -> 1504x972`, `1920x1080 -> 1613x907`)
     * - Style B (`ENVIRONMENT`): max `70%` width, `78%` height (`3456x2234 -> 1303x842`, `1920x1080 -> 1344x756`)
     * - Vertical center fixed at `48%` from top (`518.4px` on `1080p`), leaving natural bottom hand/keyboard room.
     */
    public static RectF computeDesktopRect(int srcW, int srcH, CompositionStyle style) {
        CompositionStyle eff = style != null ? style : CompositionStyle.FIRST_PERSON;
        int sw = Math.max(1, srcW);
        int sh = Math.max(1, srcH);
        double kx = (MR_WIDTH * (double) eff.maxWidthFraction) / sw;
        double ky = (MR_HEIGHT * (double) eff.maxHeightFraction) / sh;
        double k = Math.min(kx, ky);
        float w = (float) Math.round(sw * k);
        float h = (float) Math.round(sh * k);
        float centerY = MR_HEIGHT * MR_DESKTOP_CENTER_Y_FRAC;
        float left = Math.round(MR_WIDTH * 0.5f - w * 0.5f);
        float top = Math.round(centerY - h * 0.5f);
        return new RectF(left, top, left + w, top + h);
    }

    public static RectF computeDesktopRect(int srcW, int srcH, CompositionStyle style, float focusProgress) {
        RectF focusRect = computeDesktopRect(srcW, srcH, style);
        float t = Math.max(0f, Math.min(1f, focusProgress));
        if (t >= 0.999f) {
            return focusRect;
        }
        int sw = Math.max(1, srcW);
        int sh = Math.max(1, srcH);
        float cornerTargetW = Math.round(MR_WIDTH * 0.30f);
        double kCorner = Math.min(cornerTargetW / (double) sw, (MR_HEIGHT * 0.42) / (double) sh);
        float cw = (float) Math.round(sw * kCorner);
        float ch = (float) Math.round(sh * kCorner);
        float cLeft = Math.round(MR_WIDTH - 52f - cw);
        float cTop = Math.round(42f);
        RectF cornerRect = new RectF(cLeft, cTop, cLeft + cw, cTop + ch);
        if (t <= 0.001f) {
            return cornerRect;
        }
        return new RectF(
                cornerRect.left + (focusRect.left - cornerRect.left) * t,
                cornerRect.top + (focusRect.top - cornerRect.top) * t,
                cornerRect.right + (focusRect.right - cornerRect.right) * t,
                cornerRect.bottom + (focusRect.bottom - cornerRect.bottom) * t);
    }

    /**
     * Projects the 4 corners `[TLx, TLy, TRx, TRy, BRx, BRy, BLx, BLy]` under short-lived camera motion
     * with subtle flat-panel perspective depth and strict `10px` canvas inset clamping so all 4 corners
     * stay inside `[10, 1910] x [10, 1070]` across every Mac aspect ratio.
     */
    public static float[] computeProjectedCorners(RectF rect, EyeMotion motion) {
        EyeMotion m = motion != null ? motion : EyeMotion.STILL;
        double f = MR_WIDTH * 0.88;
        double dx = m.x * MR_WIDTH;
        double dy = m.y * MR_HEIGHT;
        double c = Math.cos(m.roll);
        double s = Math.sin(m.roll);
        double hw = rect.width() * 0.5;
        double hh = rect.height() * 0.5;
        double midX = rect.left + hw;
        double midY = rect.top + hh;

        double[] ox = new double[]{-hw, hw, hw, -hw};
        double[] oy = new double[]{-hh, -hh, hh, hh};
        double[] px = new double[4];
        double[] py = new double[4];
        double minX = Double.POSITIVE_INFINITY, maxX = Double.NEGATIVE_INFINITY;
        double minY = Double.POSITIVE_INFINITY, maxY = Double.NEGATIVE_INFINITY;

        for (int i = 0; i < 4; i++) {
            double u = ox[i] * c - oy[i] * s;
            double v = ox[i] * s + oy[i] * c;
            double depth = Math.max(0.9, 1.0 - (dx * u + dy * v) / (f * f));
            double x = midX + (u + dx) / depth;
            double y = midY + (v + dy) / depth;
            px[i] = x;
            py[i] = y;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
        }

        double tx = Math.max(0.0, 10.0 - minX) - Math.max(0.0, maxX + 10.0 - MR_WIDTH);
        double ty = Math.max(0.0, 10.0 - minY) - Math.max(0.0, maxY + 10.0 - MR_HEIGHT);

        float[] out = new float[8];
        for (int i = 0; i < 4; i++) {
            out[i * 2] = (float) (px[i] + tx);
            out[i * 2 + 1] = (float) (py[i] + ty);
        }
        return out;
    }

    private static void drawEyeBackgroundCover(Canvas canvas, Bitmap eyeBackground, Paint bmpPaint) {
        if (eyeBackground == null || eyeBackground.isRecycled()
                || eyeBackground.getWidth() <= 0 || eyeBackground.getHeight() <= 0) {
            canvas.drawColor(0xFF0A1018);
            return;
        }
        int ew = eyeBackground.getWidth();
        int eh = eyeBackground.getHeight();
        float scale = Math.max((float) MR_WIDTH / ew, (float) MR_HEIGHT / eh);
        float dw = ew * scale;
        float dh = eh * scale;
        float left = (MR_WIDTH - dw) * 0.5f;
        float top = (MR_HEIGHT - dh) * 0.5f;
        canvas.drawBitmap(eyeBackground, null, new RectF(left, top, left + dw, top + dh), bmpPaint);
    }

    /**
     * Composites a `1920x1080` Full-HD Mixed-Reality frame using the selected `CompositionStyle` and `EyeMotion`:
     * - Style A (`FIRST_PERSON`): `84% x 90%`, `centerY = 48%`, opaque crisp text (`alpha = 255`)
     * - Style B (`ENVIRONMENT`): `70% x 78%`, `centerY = 48%`, optical see-through (`alpha = 94%`)
     * - No artificial border rim or dark drop-shadow; preserves transparent side margins when 35/65 keyboard is open.
     */
    public static Bitmap compositeMixedRealityFrame(
            Bitmap eyeBackground,
            Bitmap macDesktop,
            CompositionStyle style,
            EyeMotion motion,
            Bitmap reuseTarget
    ) {
        return compositeMixedRealityFrame(eyeBackground, macDesktop, style, motion, 1.0f, reuseTarget);
    }

    public static Bitmap compositeMixedRealityFrame(
            Bitmap eyeBackground,
            Bitmap macDesktop,
            CompositionStyle style,
            EyeMotion motion,
            float focusProgress,
            Bitmap reuseTarget
    ) {
        Bitmap out = (reuseTarget != null
                && !reuseTarget.isRecycled()
                && reuseTarget.getWidth() == MR_WIDTH
                && reuseTarget.getHeight() == MR_HEIGHT)
                ? reuseTarget
                : Bitmap.createBitmap(MR_WIDTH, MR_HEIGHT, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(out);
        Paint bmpPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);

        drawEyeBackgroundCover(canvas, eyeBackground, bmpPaint);

        if (macDesktop != null && !macDesktop.isRecycled() && macDesktop.getWidth() > 0 && macDesktop.getHeight() > 0) {
            CompositionStyle effStyle = style != null ? style : CompositionStyle.FIRST_PERSON;
            EyeMotion rawMotion = motion != null ? motion : EyeMotion.STILL;
            float t = Math.max(0f, Math.min(1f, focusProgress));
            float mScale = 0.45f + 0.55f * t;
            EyeMotion effMotion = rawMotion.isStill()
                    ? EyeMotion.STILL
                    : new EyeMotion(rawMotion.x * mScale, rawMotion.y * mScale, rawMotion.roll * mScale);
            RectF winRect = computeDesktopRect(macDesktop.getWidth(), macDesktop.getHeight(), effStyle, t);

            Paint desktopPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);
            int focusAlpha = Math.max(80, Math.min(255, effStyle.alpha));
            int cornerAlpha = 237;
            desktopPaint.setAlpha(Math.round(cornerAlpha + (focusAlpha - cornerAlpha) * t));

            if (effMotion.isStill()) {
                canvas.drawBitmap(macDesktop, null, winRect, desktopPaint);
            } else {
                int sw = macDesktop.getWidth();
                int sh = macDesktop.getHeight();
                float[] srcQuad = new float[]{0f, 0f, sw, 0f, sw, sh, 0f, sh};
                float[] dstQuad = computeProjectedCorners(winRect, effMotion);
                Matrix warp = new Matrix();
                if (warp.setPolyToPoly(srcQuad, 0, dstQuad, 0, 4)) {
                    canvas.drawBitmap(macDesktop, warp, desktopPaint);
                } else {
                    canvas.drawBitmap(macDesktop, null, winRect, desktopPaint);
                }
            }
        }
        return out;
    }

    public static Bitmap compositeMixedRealityFrame(
            Bitmap eyeBackground,
            Bitmap macDesktop,
            float windowWidthRatio,
            int windowAlpha
    ) {
        CompositionStyle mapped = (windowWidthRatio <= 0.75f && windowAlpha < 250)
                ? CompositionStyle.ENVIRONMENT
                : CompositionStyle.FIRST_PERSON;
        return compositeMixedRealityFrame(eyeBackground, macDesktop, mapped, EyeMotion.STILL, null);
    }

    /**
     * Scans HEVC Annex-B byte stream for NAL unit types (`(nalHeaderByte0 >> 1) & 0x3F`).
     * Extracts VPS (32), SPS (33), PPS (34) parameter sets and detects IRAP keyframes (16..21).
     */
    public static final class HevcAnnexBInspector {
        private ByteArrayOutputStream csdAccum = new ByteArrayOutputStream();
        private boolean hasVps = false;
        private boolean hasSps = false;
        private boolean hasPps = false;

        public boolean inspectAndCollectCsd(byte[] annexB, boolean[] outIsKeyframe) {
            if (annexB == null || annexB.length < 5) return false;
            boolean sawIrap = false;
            int n = annexB.length;
            int i = 0;
            while (i + 3 < n) {
                int scLen = 0;
                if (annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 1) {
                    scLen = 3;
                } else if (i + 4 < n && annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 0 && annexB[i + 3] == 1) {
                    scLen = 4;
                }
                if (scLen == 0) {
                    i++;
                    continue;
                }
                int nalStart = i;
                int hdrPos = i + scLen;
                if (hdrPos >= n) break;
                int nalType = (annexB[hdrPos] >> 1) & 0x3F;

                int next = hdrPos + 1;
                while (next + 3 < n) {
                    if (annexB[next] == 0 && annexB[next + 1] == 0
                            && (annexB[next + 2] == 1 || (next + 3 < n && annexB[next + 2] == 0 && annexB[next + 3] == 1))) {
                        break;
                    }
                    next++;
                }
                int nalEnd = (next + 3 < n) ? next : n;

                if (nalType == 32 || nalType == 33 || nalType == 34) {
                    csdAccum.write(annexB, nalStart, nalEnd - nalStart);
                    if (nalType == 32) hasVps = true;
                    if (nalType == 33) hasSps = true;
                    if (nalType == 34) hasPps = true;
                } else if (nalType >= 16 && nalType <= 21) {
                    sawIrap = true;
                }
                i = nalEnd;
            }
            if (outIsKeyframe != null && outIsKeyframe.length > 0) {
                outIsKeyframe[0] = sawIrap;
            }
            return hasVps && hasSps && hasPps;
        }

        public byte[] getCsdBytes() {
            return csdAccum.toByteArray();
        }
    }

    public void capturePhotoToGallery(final Context context) {
        capturePhotoToGallery(context, false);
    }

    public void capturePhotoToGallery(final Context context, final boolean includeDesktop) {
        if (context == null) return;
        if (recordingActive.get()) {
            notifyToastOnMain("正在录屏中，请先停止录制再拍照");
            return;
        }
        if (!captureInFlight.compareAndSet(false, true)) {
            return;
        }
        stopRecordingRequested.set(false);
        final Context appCtx = context.getApplicationContext();
        final float snapshotFocusProgress = VncDesktopController.get().evaluateGlassesFocusProgress();
        notifyToastOnMain(includeDesktop ? "正在拍摄虚实照片..." : "正在拍摄实景照片...");

        Thread worker = new Thread(new Runnable() {
            @Override
            public void run() {
                Socket videoSock = null;
                Socket ctrlSock = null;
                MediaCodec decoder = null;
                try {
                    if (!captureAllowed(appCtx)) return;
                    EyeWiredRoute route = resolveLiveRoute();
                    if (route == null) {
                        eyeAvailable = false;
                        notifyStateOnMain();
                        notifyToastOnMain("未检测到可用的 Eye 相机");
                        return;
                    }

                    // 1. Connect video :52995 first, then control :52999, send 0x2781 Start
                    videoSock = connectBoundSocket(route, route.videoPort, 1200);
                    videoSock.setSoTimeout(2500);
                    ctrlSock = connectBoundSocket(route, route.controlPort, 1200);
                    if (!captureAllowed(appCtx)) return;
                    ctrlSock.getOutputStream().write(buildStartRequestPacket(0x80000001));
                    ctrlSock.getOutputStream().flush();

                    InputStream vis = videoSock.getInputStream();
                    HevcAnnexBInspector inspector = new HevcAnnexBInspector();
                    boolean decoderConfigured = false;
                    Bitmap latestDecoded = null;
                    int decodedCount = 0;
                    long deadline = System.currentTimeMillis() + 2800L;

                    while (!stopRecordingRequested.get() && System.currentTimeMillis() < deadline && decodedCount < 6) {
                        EyeMessage msg = readOneEyePacket(vis);
                        if (msg.type != MSG_VIDEO_FRAME) continue;
                        byte[] hevc = extractHevcAnnexBFromVideoBody(msg.body);
                        boolean[] isKf = new boolean[]{false};
                        boolean hasCsd = inspector.inspectAndCollectCsd(hevc, isKf);

                        if (!decoderConfigured) {
                            if (!hasCsd || !isKf[0]) continue;
                            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
                            MediaFormat fmt = MediaFormat.createVideoFormat(
                                    MediaFormat.MIMETYPE_VIDEO_HEVC, EYE_CAMERA_WIDTH, EYE_CAMERA_HEIGHT);
                            fmt.setByteBuffer("csd-0", ByteBuffer.wrap(inspector.getCsdBytes()));
                            fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                            decoder.configure(fmt, null, null, 0);
                            decoder.start();
                            decoderConfigured = true;
                        }

                        Bitmap frame = feedAndDrainHevcDecoder(decoder, hevc, decodedCount * 33_333L, null, 0.0, null);
                        if (frame != null) {
                            latestDecoded = frame;
                            decodedCount++;
                        }
                    }

                    sendStopAndAwaitAck(ctrlSock, 0x80000002, 350);
                    ctrlSock.close();
                    ctrlSock = null;
                    if (!captureAllowed(appCtx)) return;

                    if (latestDecoded == null) {
                        notifyToastOnMain("Eye 取景超时，请重试");
                        return;
                    }
                    Bitmap toSave = latestDecoded;
                    if (includeDesktop) {
                        DesktopFrameProvider provider;
                        synchronized (stateLock) {
                            provider = desktopProvider;
                        }
                        Bitmap macBmp = provider != null ? provider.copyCurrentDesktopBitmap() : null;
                        if (macBmp == null || macBmp.isRecycled()) {
                            notifyToastOnMain("等待电脑画面，暂时无法虚实拍照");
                            return;
                        }
                        toSave = compositeMixedRealityFrame(
                                latestDecoded,
                                macBmp,
                                compositionStyle,
                                EyeMotion.STILL,
                                snapshotFocusProgress,
                                null);
                    }
                    boolean saved = saveJpegToMediaStore(appCtx, toSave);
                    notifyToastOnMain(saved ? (includeDesktop ? "虚实照片已保存到相册" : "实景照片已保存到相册") : "保存照片到相册失败");
                } catch (Throwable t) {
                    notifyToastOnMain("Eye 拍照失败，请检查头显连接");
                } finally {
                    if (decoder != null) {
                        try { decoder.stop(); } catch (Throwable ignored) {}
                        try { decoder.release(); } catch (Throwable ignored) {}
                    }
                    if (ctrlSock != null) {
                        sendStopAndAwaitAck(ctrlSock, 0x80000103, 350);
                        try { ctrlSock.close(); } catch (Throwable ignored) {}
                    }
                    if (videoSock != null) { try { videoSock.close(); } catch (Throwable ignored) {} }
                    captureInFlight.set(false);
                }
            }
        }, "ARMux-EyePhoto");
        worker.setDaemon(true);
        worker.start();
    }

    public void toggleMixedRealityRecording(final Context context) {
        toggleRecording(context, true);
    }

    public void offerMicPcm16k(short[] pcm, int sampleCount) {
        if (recordingActive.get()) {
            audioMixRing.offerMicPcm16k(pcm, sampleCount);
        }
    }

    public void offerDownlinkPcm24kLe(byte[] leBytes, int offset, int byteLen) {
        if (recordingActive.get()) {
            audioMixRing.offerDownlinkPcm24kLe(leBytes, offset, byteLen);
        }
    }

    public void toggleRecording(final Context context, final boolean includeDesktop) {
        if (recordingActive.get()) {
            stopRecordingRequested.set(true);
            return;
        }
        if (context == null) return;
        if (!captureInFlight.compareAndSet(false, true)) {
            notifyToastOnMain("Eye 相机正在拍照，请稍候");
            return;
        }

        final Context appCtx = context.getApplicationContext();
        stopRecordingRequested.set(false);
        recordingStartedAtMs = System.currentTimeMillis();
        audioMixRing.beginRecording();
        recordingActive.set(true);
        notifyStateOnMain();
        mainHandler.removeCallbacks(timerTickRunnable);
        mainHandler.postDelayed(timerTickRunnable, 1000L);

        Thread recWorker = new Thread(new Runnable() {
            @Override
            public void run() {
                Socket videoSock = null;
                Socket ctrlSock = null;
                MediaCodec decoder = null;
                MediaCodec encoder = null;
                MediaCodec audioEncoder = null;
                MediaMuxer muxer = null;
                boolean muxerStarted = false;
                File tempMp4 = new File(appCtx.getCacheDir(), "armux_mr_" + System.currentTimeMillis() + ".mp4");
                int encodedFrames = 0;

                try {
                    if (!captureAllowed(appCtx)) return;
                    EyeWiredRoute route = resolveLiveRoute();
                    if (route == null) {
                        eyeAvailable = false;
                        notifyToastOnMain("未检测到可用的 Eye 相机");
                        return;
                    }

                    videoSock = connectBoundSocket(route, route.videoPort, 1200);
                    videoSock.setSoTimeout(2500);
                    ctrlSock = connectBoundSocket(route, route.controlPort, 1200);
                    if (!captureAllowed(appCtx)) return;
                    ctrlSock.getOutputStream().write(buildStartRequestPacket(0x80000101));
                    ctrlSock.getOutputStream().flush();

                    encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
                    MediaFormat encFmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, MR_WIDTH, MR_HEIGHT);
                    encFmt.setInteger(MediaFormat.KEY_BIT_RATE, MR_BITRATE);
                    encFmt.setInteger(MediaFormat.KEY_FRAME_RATE, MR_FPS);
                    encFmt.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
                    encFmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                    encoder.configure(encFmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                    encoder.start();

                    try {
                        audioEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC);
                        MediaFormat aFmt = MediaFormat.createAudioFormat(
                                MediaFormat.MIMETYPE_AUDIO_AAC, EyeAudioMixRing.SAMPLE_RATE, 1);
                        aFmt.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC);
                        aFmt.setInteger(MediaFormat.KEY_BIT_RATE, 64_000);
                        aFmt.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 8192);
                        audioEncoder.configure(aFmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                        audioEncoder.start();
                    } catch (Throwable audioInitErr) {
                        if (audioEncoder != null) {
                            try { audioEncoder.release(); } catch (Throwable ignored) {}
                            audioEncoder = null;
                        }
                        notifyToastOnMain("音频编码器不可用，本次仅录制画面");
                    }

                    muxer = new MediaMuxer(tempMp4.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
                    DualTrackMuxCoordinator muxCoord = new DualTrackMuxCoordinator(muxer, audioEncoder != null);
                    MediaCodec.BufferInfo encInfo = new MediaCodec.BufferInfo();
                    MediaCodec.BufferInfo audioInfo = new MediaCodec.BufferInfo();
                    short[] audioChunkPcm = new short[1024];
                    long audioSamplesQueued = 0L;

                    InputStream vis = videoSock.getInputStream();
                    HevcAnnexBInspector inspector = new HevcAnnexBInspector();
                    final CompositionStyle lockedStyle = compositionStyle;
                    final EyeMotionEstimator motionEstimator = new EyeMotionEstimator();
                    final EyeIlluminationStabilizer lumaStabilizer = new EyeIlluminationStabilizer();
                    final EyeMotion[] latestMotionHolder = new EyeMotion[]{EyeMotion.STILL};
                    Bitmap compositedScratch = Bitmap.createBitmap(MR_WIDTH, MR_HEIGHT, Bitmap.Config.ARGB_8888);
                    Bitmap pendingSubframeBmp = null;
                    int pendingSubframeTargetTick = -1;
                    double pendingSubframeElapsedSec = -1.0;
                    int[] mrArgbScratch = new int[MR_WIDTH * MR_HEIGHT];
                    byte[] mrNv12Scratch = new byte[MR_WIDTH * MR_HEIGHT * 3 / 2];
                    boolean decoderConfigured = false;
                    long lastPacedCameraNs = 0L;
                    long startPtsUs = -1L;
                    long lastPtsUs = -1L;
                    int lastTick = -1;

                    long firstFrameDeadline = System.nanoTime() + 4_000_000_000L;
                    while (!stopRecordingRequested.get()) {
                        if (encodedFrames == 0 && System.nanoTime() > firstFrameDeadline) throw new IOException("Eye timeout");
                        EyeMessage msg = readOneEyePacket(vis);
                        if (msg.type != MSG_VIDEO_FRAME) continue;
                        byte[] hevc = extractHevcAnnexBFromVideoBody(msg.body);
                        boolean[] isKf = new boolean[]{false};
                        boolean hasCsd = inspector.inspectAndCollectCsd(hevc, isKf);

                        if (!decoderConfigured) {
                            if (!hasCsd || !isKf[0]) continue;
                            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
                            MediaFormat decFmt = MediaFormat.createVideoFormat(
                                    MediaFormat.MIMETYPE_VIDEO_HEVC, EYE_CAMERA_WIDTH, EYE_CAMERA_HEIGHT);
                            decFmt.setByteBuffer("csd-0", ByteBuffer.wrap(inspector.getCsdBytes()));
                            decFmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                            decoder.configure(decFmt, null, null, 0);
                            decoder.start();
                            decoderConfigured = true;
                        }

                        long rawNs = System.nanoTime();
                        long pacedNs;
                        if (lastPacedCameraNs <= 0L) {
                            pacedNs = rawNs;
                        } else {
                            long minNext = lastPacedCameraNs + 16_666_667L;
                            long maxLead = rawNs + 32_000_000L;
                            pacedNs = Math.min(maxLead, Math.max(rawNs, minNext));
                        }
                        lastPacedCameraNs = pacedNs;
                        double nowSec = pacedNs / 1_000_000_000.0;
                        Bitmap eyeBmp = feedAndDrainHevcDecoder(
                                decoder, hevc, pacedNs / 1_000L, motionEstimator, lumaStabilizer, nowSec, latestMotionHolder);
                        if (eyeBmp == null) continue;

                        if (startPtsUs < 0L) startPtsUs = pacedNs / 1_000L;
                        double elapsedSec = Math.max(0.0, ((pacedNs / 1_000L) - startPtsUs) / 1_000_000.0);
                        int tick;
                        if (lastTick < 0) {
                            tick = 0;
                        } else {
                            double expectedNext = (lastTick + 1) / 30.0;
                            if (elapsedSec < expectedNext - 0.011) {
                                pendingSubframeBmp = eyeBmp;
                                pendingSubframeTargetTick = lastTick + 1;
                                pendingSubframeElapsedSec = elapsedSec;
                                continue;
                            }
                            int rawTick = (int) Math.round(elapsedSec * 30.0);
                            tick = Math.max(lastTick + 1, rawTick);
                        }

                        if (pendingSubframeBmp != null
                                && shouldBlendSubframe(pendingSubframeTargetTick, pendingSubframeElapsedSec, tick, elapsedSec)
                                && pendingSubframeBmp.getWidth() == eyeBmp.getWidth()
                                && pendingSubframeBmp.getHeight() == eyeBmp.getHeight()) {
                            blendBitmap5050Into(eyeBmp, pendingSubframeBmp);
                        }
                        pendingSubframeBmp = null;
                        pendingSubframeTargetTick = -1;
                        pendingSubframeElapsedSec = -1.0;

                        Bitmap composited;
                        if (includeDesktop) {
                            DesktopFrameProvider provider;
                            synchronized (stateLock) {
                                provider = desktopProvider;
                            }
                            Bitmap macBmp = provider != null ? provider.copyCurrentDesktopBitmap() : null;
                            if (stopRecordingRequested.get() || !VoiceDuplexService.canUseEye()
                                    || macBmp == null || macBmp.isRecycled()) {
                                if (encodedFrames == 0) notifyToastOnMain("电脑画面不可用，录制已停止");
                                break;
                            }
                            float liveFocusProgress = VncDesktopController.get().evaluateGlassesFocusProgress();
                            composited = compositeMixedRealityFrame(
                                    eyeBmp,
                                    macBmp,
                                    lockedStyle,
                                    latestMotionHolder[0],
                                    liveFocusProgress,
                                    compositedScratch);
                        } else {
                            if (stopRecordingRequested.get() || !VoiceDuplexService.canUseEye()) {
                                break;
                            }
                            composited = compositeMixedRealityFrame(
                                    eyeBmp,
                                    null,
                                    lockedStyle,
                                    EyeMotion.STILL,
                                    1.0f,
                                    compositedScratch);
                        }

                        long ptsUs = (tick * 1_000_000L) / 30L;
                        int inIdx = encoder.dequeueInputBuffer(12_000L);
                        if (inIdx >= 0) {
                            byte[] nv12 = bitmapToNv12Into(composited, MR_WIDTH, MR_HEIGHT, mrArgbScratch, mrNv12Scratch);
                            Image raw = encoder.getInputImage(inIdx);
                            if (raw != null) {
                                transfer420(raw, nv12, MR_WIDTH, MR_HEIGHT, true);
                            } else {
                                ByteBuffer inBuf = encoder.getInputBuffer(inIdx);
                                if (inBuf == null || inBuf.capacity() < nv12.length) throw new IOException("Short encoder input");
                                inBuf.clear();
                                inBuf.put(nv12);
                            }
                            encoder.queueInputBuffer(inIdx, 0, nv12.length, ptsUs, 0);
                            if (encodedFrames == 0) {
                                audioMixRing.alignToFirstVideoFrame(EyeAudioMixRing.SAMPLES_PER_VIDEO_FRAME);
                                if (audioEncoder != null && VoiceDuplexService.isMicMuted()) {
                                    notifyToastOnMain("开始录屏 · 闭麦仅静音电脑，仍收录解说");
                                }
                            }
                            lastPtsUs = ptsUs;
                            lastTick = tick;
                            encodedFrames++;
                        }

                        muxCoord.drainCodec(encoder, true, encInfo, false);
                        if (audioEncoder != null && lastTick >= 0) {
                            long targetAudioSamples = (long) (lastTick + 1) * EyeAudioMixRing.SAMPLES_PER_VIDEO_FRAME;
                            audioSamplesQueued = pumpAudioToAacEncoder(
                                    audioEncoder, audioMixRing, audioChunkPcm, audioSamplesQueued, targetAudioSamples, muxCoord, audioInfo);
                        }
                        muxerStarted = muxCoord.isStarted();
                    }

                    // Signal EOS and drain final encoded video + audio MP4 samples
                    int eosIdx = encoder.dequeueInputBuffer(15_000L);
                    if (eosIdx >= 0) {
                        encoder.queueInputBuffer(eosIdx, 0, 0, Math.max(0L, lastPtsUs) + 33_333L, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                    }
                    muxCoord.drainCodec(encoder, true, encInfo, true);

                    if (audioEncoder != null && encodedFrames >= 2) {
                        long endTargetSamples = (long) (lastTick + 1) * EyeAudioMixRing.SAMPLES_PER_VIDEO_FRAME;
                        audioSamplesQueued = pumpAudioToAacEncoder(
                                audioEncoder, audioMixRing, audioChunkPcm, audioSamplesQueued, endTargetSamples, muxCoord, audioInfo);
                        int aEos = audioEncoder.dequeueInputBuffer(15_000L);
                        if (aEos >= 0) {
                            long aEndPtsUs = (audioSamplesQueued * 1_000_000L) / EyeAudioMixRing.SAMPLE_RATE;
                            audioEncoder.queueInputBuffer(aEos, 0, 0, aEndPtsUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                        }
                        muxCoord.drainCodec(audioEncoder, false, audioInfo, true);
                    }
                    muxCoord.forceStartIfPendingSingleTrack();
                    muxerStarted = muxCoord.isStarted();

                    sendStopAndAwaitAck(ctrlSock, 0x80000102, 350);
                    ctrlSock.close();
                    ctrlSock = null;
                } catch (Throwable t) {
                    if (encodedFrames == 0) {
                        notifyToastOnMain("虚实录屏启动失败，请检查 Eye 连接");
                    }
                } finally {
                    mainHandler.removeCallbacks(timerTickRunnable);
                    recordingActive.set(false);
                    audioMixRing.endRecording();
                    stopRecordingRequested.set(false);
                    if (decoder != null) {
                        try { decoder.stop(); } catch (Throwable ignored) {}
                        try { decoder.release(); } catch (Throwable ignored) {}
                    }
                    if (encoder != null) {
                        try { encoder.stop(); } catch (Throwable ignored) {}
                        try { encoder.release(); } catch (Throwable ignored) {}
                    }
                    if (audioEncoder != null) {
                        try { audioEncoder.stop(); } catch (Throwable ignored) {}
                        try { audioEncoder.release(); } catch (Throwable ignored) {}
                    }
                    if (muxer != null) {
                        if (muxerStarted) {
                            try { muxer.stop(); } catch (Throwable failure) {
                                muxerStarted = false;
                                notifyToastOnMain("视频封装失败，未写入相册");
                            }
                        }
                        try { muxer.release(); } catch (Throwable ignored) {}
                    }
                    if (ctrlSock != null) {
                        sendStopAndAwaitAck(ctrlSock, 0x80000103, 350);
                        try { ctrlSock.close(); } catch (Throwable ignored) {}
                    }
                    if (videoSock != null) { try { videoSock.close(); } catch (Throwable ignored) {} }

                    if (muxerStarted && encodedFrames >= 2 && tempMp4.exists() && tempMp4.length() > 1024L) {
                        boolean saved = saveMp4ToMediaStore(appCtx, tempMp4);
                        notifyToastOnMain(saved
                                ? (includeDesktop ? "虚实录屏已保存到相册" : "实景录屏已保存到相册")
                                : "视频写入系统相册失败");
                    }
                    // Clean up temporary MP4 cache file
                    if (tempMp4.exists()) {
                        //noinspection ResultOfMethodCallIgnored
                        tempMp4.delete();
                    }
                    captureInFlight.set(false);
                    notifyStateOnMain();
                }
            }
        }, "ARMux-EyeMrRecorder");
        recWorker.setDaemon(true);
        recWorker.start();
    }

    public void stopRecordingIfActive() {
        if (captureInFlight.get()) stopRecordingRequested.set(true);
    }

    private EyeWiredRoute resolveLiveRoute() {
        if (testOverrideRoute != null) return testOverrideRoute;
        EyeWiredRoute cached = activeRoute;
        if (cached != null) return cached;
        List<EyeWiredRoute> list = discoverCandidateWiredRoutes();
        if (!list.isEmpty()) {
            activeRoute = list.get(0);
            eyeAvailable = true;
            return activeRoute;
        }
        return null;
    }

    // One reader owns 52999, including telemetry before the stop acknowledgement.
    private boolean captureAllowed(Context ctx) {
        return !stopRecordingRequested.get() && (testOverrideRoute != null ||
                (VoiceDuplexService.canUseEye() && hasConnectedXrealUsbDevice(ctx)));
    }

    private static Bitmap feedAndDrainHevcDecoder(
            MediaCodec decoder,
            byte[] annexB,
            long ptsUs,
            EyeMotionEstimator motionEstimator,
            double nowSec,
            EyeMotion[] outMotion
    ) {
        return feedAndDrainHevcDecoder(decoder, annexB, ptsUs, motionEstimator, null, nowSec, outMotion);
    }

    private static Bitmap feedAndDrainHevcDecoder(
            MediaCodec decoder,
            byte[] annexB,
            long ptsUs,
            EyeMotionEstimator motionEstimator,
            EyeIlluminationStabilizer lumaStabilizer,
            double nowSec,
            EyeMotion[] outMotion
    ) {
        int inIdx = decoder.dequeueInputBuffer(15_000L);
        if (inIdx >= 0) {
            ByteBuffer ib = decoder.getInputBuffer(inIdx);
            if (ib != null) {
                ib.clear();
                if (ib.remaining() < annexB.length) throw new IllegalStateException("HEVC input too small");
                int len = annexB.length;
                ib.put(annexB, 0, len);
                decoder.queueInputBuffer(inIdx, 0, len, ptsUs, 0);
            }
        }
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        Bitmap latest = null;
        while (true) {
            int outIdx = decoder.dequeueOutputBuffer(info, 8_000L);
            if (outIdx < 0) break;
            try {
                Image raw = decoder.getOutputImage(outIdx);
                MediaFormat outFmt = decoder.getOutputFormat();
                int w = outFmt.containsKey(MediaFormat.KEY_WIDTH) ? outFmt.getInteger(MediaFormat.KEY_WIDTH) : EYE_CAMERA_WIDTH;
                int h = outFmt.containsKey(MediaFormat.KEY_HEIGHT) ? outFmt.getInteger(MediaFormat.KEY_HEIGHT) : EYE_CAMERA_HEIGHT;
                int stride = outFmt.containsKey(MediaFormat.KEY_STRIDE) ? outFmt.getInteger(MediaFormat.KEY_STRIDE) : w;
                int sliceH = outFmt.containsKey(MediaFormat.KEY_SLICE_HEIGHT) ? outFmt.getInteger(MediaFormat.KEY_SLICE_HEIGHT) : h;
                if (w <= 0 || h <= 0 || w > 4096 || h > 2160 || (w & 1) != 0 || (h & 1) != 0) {
                    throw new IllegalStateException("Unsupported Eye format");
                }
                if (raw != null) {
                    byte[] nv12 = new byte[w * h * 3 / 2];
                    transfer420(raw, nv12, w, h, false);
                    ByteBuffer wrapped = ByteBuffer.wrap(nv12);
                    EyeMotion curMotion = EyeMotion.STILL;
                    if (motionEstimator != null) {
                        curMotion = motionEstimator.updateFromNv12Luma(wrapped, 0, w, h, w, nowSec);
                        if (outMotion != null && outMotion.length > 0) outMotion[0] = curMotion;
                    }
                    float[] gainGrid = null;
                    if (lumaStabilizer != null) {
                        float[] curGrid = EyeIlluminationStabilizer.extractLumaGridFromNv12(wrapped, 0, w, h, w);
                        gainGrid = lumaStabilizer.updateAndComputeGain(curGrid, curMotion);
                    }
                    latest = nv12BufferToBitmap(wrapped, w, h, w, h, gainGrid);
                } else {
                    ByteBuffer ob = decoder.getOutputBuffer(outIdx);
                    if (ob != null && info.size >= w * h) {
                        int effStride = Math.max(w, stride);
                        int basePos = ob.position();
                        EyeMotion curMotion = EyeMotion.STILL;
                        if (motionEstimator != null) {
                            curMotion = motionEstimator.updateFromNv12Luma(ob, basePos, w, h, effStride, nowSec);
                            if (outMotion != null && outMotion.length > 0) outMotion[0] = curMotion;
                        }
                        float[] gainGrid = null;
                        if (lumaStabilizer != null) {
                            float[] curGrid = EyeIlluminationStabilizer.extractLumaGridFromNv12(ob, basePos, w, h, effStride);
                            gainGrid = lumaStabilizer.updateAndComputeGain(curGrid, curMotion);
                        }
                        latest = nv12BufferToBitmap(ob, w, h, effStride, Math.max(h, sliceH), gainGrid);
                    }
                }
            } finally {
                decoder.releaseOutputBuffer(outIdx, false);
            }
        }
        return latest;
    }

    private static final class PendingMuxSample {
        final boolean isVideo;
        final byte[] data;
        final long ptsUs;
        final int flags;

        PendingMuxSample(boolean isVideo, byte[] data, long ptsUs, int flags) {
            this.isVideo = isVideo;
            this.data = data;
            this.ptsUs = ptsUs;
            this.flags = flags;
        }
    }

    private static final class DualTrackMuxCoordinator {
        private final MediaMuxer muxer;
        private final boolean expectAudio;
        private int videoTrack = -1;
        private int audioTrack = -1;
        private boolean started = false;
        private final List<PendingMuxSample> pending = new ArrayList<>();

        DualTrackMuxCoordinator(MediaMuxer muxer, boolean expectAudio) {
            this.muxer = muxer;
            this.expectAudio = expectAudio;
        }

        boolean isStarted() {
            return started;
        }

        private void maybeStartAndFlush() {
            if (started) return;
            if (videoTrack >= 0 && (!expectAudio || audioTrack >= 0)) {
                muxer.start();
                started = true;
                flushPending();
            }
        }

        void forceStartIfPendingSingleTrack() {
            if (!started && videoTrack >= 0) {
                muxer.start();
                started = true;
                flushPending();
            }
        }

        private void flushPending() {
            MediaCodec.BufferInfo bi = new MediaCodec.BufferInfo();
            for (PendingMuxSample s : pending) {
                int trk = s.isVideo ? videoTrack : audioTrack;
                if (trk >= 0 && s.data.length > 0) {
                    bi.set(0, s.data.length, s.ptsUs, s.flags);
                    muxer.writeSampleData(trk, ByteBuffer.wrap(s.data), bi);
                }
            }
            pending.clear();
        }

        void drainCodec(MediaCodec codec, boolean isVideo, MediaCodec.BufferInfo info, boolean waitForEos) {
            int loops = 0;
            while (loops++ < 60) {
                int outIdx = codec.dequeueOutputBuffer(info, waitForEos ? 10_000L : 0L);
                if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    if (!waitForEos) break;
                } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    if (!started) {
                        int added = muxer.addTrack(codec.getOutputFormat());
                        if (isVideo) videoTrack = added;
                        else audioTrack = added;
                        maybeStartAndFlush();
                    }
                } else if (outIdx >= 0) {
                    ByteBuffer encoded = codec.getOutputBuffer(outIdx);
                    if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        info.size = 0;
                    }
                    if (info.size > 0 && encoded != null) {
                        encoded.position(info.offset);
                        encoded.limit(info.offset + info.size);
                        if (started) {
                            int trk = isVideo ? videoTrack : audioTrack;
                            if (trk >= 0) {
                                muxer.writeSampleData(trk, encoded, info);
                            }
                        } else if (pending.size() < 90) {
                            byte[] copy = new byte[info.size];
                            encoded.get(copy);
                            pending.add(new PendingMuxSample(isVideo, copy, info.presentationTimeUs, info.flags));
                        }
                    }
                    codec.releaseOutputBuffer(outIdx, false);
                    if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        break;
                    }
                } else {
                    break;
                }
            }
        }
    }

    private static long pumpAudioToAacEncoder(
            MediaCodec audioEncoder,
            EyeAudioMixRing ring,
            short[] chunkScratch,
            long audioSamplesQueued,
            long targetSamples,
            DualTrackMuxCoordinator muxCoord,
            MediaCodec.BufferInfo audioInfo
    ) {
        long cur = audioSamplesQueued;
        while (cur < targetSamples) {
            int need = (int) Math.min((long) chunkScratch.length, targetSamples - cur);
            if (need <= 0) break;
            int inIdx = audioEncoder.dequeueInputBuffer(2_000L);
            if (inIdx < 0) break;
            ByteBuffer inBuf = audioEncoder.getInputBuffer(inIdx);
            if (inBuf == null) break;
            int maxSamples = Math.min(need, inBuf.capacity() / 2);
            if (maxSamples <= 0) break;
            ring.drainMixedInt16(chunkScratch, maxSamples);
            inBuf.clear();
            for (int i = 0; i < maxSamples; i++) {
                short s = chunkScratch[i];
                inBuf.put((byte) (s & 0xFF));
                inBuf.put((byte) ((s >> 8) & 0xFF));
            }
            long ptsUs = (cur * 1_000_000L) / EyeAudioMixRing.SAMPLE_RATE;
            audioEncoder.queueInputBuffer(inIdx, 0, maxSamples * 2, ptsUs, 0);
            cur += maxSamples;
            muxCoord.drainCodec(audioEncoder, false, audioInfo, false);
        }
        muxCoord.drainCodec(audioEncoder, false, audioInfo, false);
        return cur;
    }

    public static boolean shouldBlendSubframe(
            int pendingTargetTick,
            double pendingElapsedSec,
            int currentTick,
            double currentElapsedSec
    ) {
        return pendingTargetTick >= 0
                && pendingTargetTick == currentTick
                && currentElapsedSec >= pendingElapsedSec
                && (currentElapsedSec - pendingElapsedSec) <= (1.0 / 30.0);
    }

    private static void blendBitmap5050Into(Bitmap dst, Bitmap prev) {
        int w = dst.getWidth(), h = dst.getHeight();
        int[] a = new int[w * h];
        int[] b = new int[w * h];
        dst.getPixels(a, 0, w, 0, 0, w, h);
        prev.getPixels(b, 0, w, 0, 0, w, h);
        for (int i = 0; i < a.length; i++) {
            int ca = a[i], cb = b[i];
            int r = (((ca >> 16) & 0xFF) + ((cb >> 16) & 0xFF) + 1) >> 1;
            int g = (((ca >> 8) & 0xFF) + ((cb >> 8) & 0xFF) + 1) >> 1;
            int bl = ((ca & 0xFF) + (cb & 0xFF) + 1) >> 1;
            a[i] = 0xFF000000 | (r << 16) | (g << 8) | bl;
        }
        dst.setPixels(a, 0, w, 0, 0, w, h);
    }

    // COLOR_FormatYUV420Flexible can be planar or interleaved with row padding.
    // Convert through the actual platform planes. The codec owns the Image until
    // queueInputBuffer/releaseOutputBuffer. Never assume separate U/V strides match.
    private static void transfer420(Image image, byte[] nv12, int w, int h, boolean intoImage) {
        Image.Plane[] planes = image.getPlanes();
        if (planes.length < 3) throw new IllegalStateException("No YUV planes");
        for (int p = 0; p < 3; ++p) {
            Image.Plane plane = planes[p];
            ByteBuffer buf = plane.getBuffer();
            int samples = p == 0 ? w : w / 2, rows = p == 0 ? h : h / 2;
            int packedStride = p == 0 ? 1 : 2;
            int offset = p == 0 ? 0 : w * h + p - 1;
            int base = buf.position(), step = plane.getPixelStride(), row = plane.getRowStride();
            for (int y = 0; y < rows; ++y) {
                int start = base + y * row, packed = offset + y * w;
                if (step == 1 && packedStride == 1) {
                    buf.position(start);
                    if (intoImage) buf.put(nv12, packed, samples);
                    else buf.get(nv12, packed, samples);
                } else {
                    for (int x = 0; x < samples; ++x) {
                        int index = packed + x * packedStride;
                        if (intoImage) buf.put(start + x * step, nv12[index]);
                        else nv12[index] = buf.get(start + x * step);
                    }
                }
            }
        }
    }

    private static Bitmap nv12BufferToBitmap(ByteBuffer buf, int w, int h, int stride, int sliceH) {
        return nv12BufferToBitmap(buf, w, h, stride, sliceH, null);
    }

    public static Bitmap nv12BufferToBitmap(ByteBuffer buf, int w, int h, int stride, int sliceH, float[] gainGrid24x18) {
        int[] argb = new int[w * h];
        int basePos = buf.position();
        int limit = buf.limit();
        int uvBase = basePos + stride * sliceH;
        final boolean hasGain = (gainGrid24x18 != null && gainGrid24x18.length == EyeIlluminationStabilizer.CELL_COUNT);
        final int gw = EyeIlluminationStabilizer.GRID_W;
        final int gh = EyeIlluminationStabilizer.GRID_H;

        for (int y = 0; y < h; y++) {
            int yRow = basePos + y * stride;
            int uvRow = uvBase + (y >> 1) * stride;
            int outRow = y * w;
            float gyPos = hasGain ? (((y + 0.5f) * gh / h) - 0.5f) : 0f;
            int gy0 = hasGain ? Math.max(0, Math.min(gh - 1, (int) Math.floor(gyPos))) : 0;
            int gy1 = hasGain ? Math.min(gh - 1, gy0 + 1) : 0;
            float wy = hasGain ? Math.max(0f, Math.min(1f, gyPos - gy0)) : 0f;

            for (int x = 0; x < w; x++) {
                int yIdx = yRow + x;
                int uvIdx = uvRow + (x & ~1);
                int yy = (yIdx < limit ? (buf.get(yIdx) & 0xFF) : 16) - 16;
                if (yy < 0) yy = 0;
                int u = (uvIdx < limit ? (buf.get(uvIdx) & 0xFF) : 128) - 128;
                int v = (uvIdx + 1 < limit ? (buf.get(uvIdx + 1) & 0xFF) : 128) - 128;
                int y1192 = 1192 * yy;
                int r = (y1192 + 1634 * v) >> 10;
                int g = (y1192 - 833 * v - 400 * u) >> 10;
                int b = (y1192 + 2066 * u) >> 10;
                if (r < 0) r = 0; else if (r > 255) r = 255;
                if (g < 0) g = 0; else if (g > 255) g = 255;
                if (b < 0) b = 0; else if (b > 255) b = 255;
                if (hasGain) {
                    float gxPos = ((x + 0.5f) * gw / w) - 0.5f;
                    int gx0 = Math.max(0, Math.min(gw - 1, (int) Math.floor(gxPos)));
                    int gx1 = Math.min(gw - 1, gx0 + 1);
                    float wx = Math.max(0f, Math.min(1f, gxPos - gx0));
                    float g00 = gainGrid24x18[gy0 * gw + gx0];
                    float g10 = gainGrid24x18[gy0 * gw + gx1];
                    float g01 = gainGrid24x18[gy1 * gw + gx0];
                    float g11 = gainGrid24x18[gy1 * gw + gx1];
                    float top = g00 + (g10 - g00) * wx;
                    float bot = g01 + (g11 - g01) * wx;
                    float gain = top + (bot - top) * wy;
                    r = Math.min(255, Math.max(0, Math.round(r * gain)));
                    g = Math.min(255, Math.max(0, Math.round(g * gain)));
                    b = Math.min(255, Math.max(0, Math.round(b * gain)));
                }
                argb[outRow + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        bmp.setPixels(argb, 0, w, 0, 0, w, h);
        return bmp;
    }

    public static byte[] bitmapToNv12(Bitmap bmp, int w, int h) {
        return bitmapToNv12Into(bmp, w, h, new int[w * h], new byte[w * h * 3 / 2]);
    }

    public static byte[] bitmapToNv12Into(Bitmap bmp, int w, int h, int[] argbBuf, byte[] yuvBuf) {
        int[] argb = (argbBuf != null && argbBuf.length >= w * h) ? argbBuf : new int[w * h];
        byte[] yuv = (yuvBuf != null && yuvBuf.length >= w * h * 3 / 2) ? yuvBuf : new byte[w * h * 3 / 2];
        bmp.getPixels(argb, 0, w, 0, 0, w, h);
        int yIndex = 0;
        int uvIndex = w * h;
        for (int j = 0; j < h; j++) {
            for (int i = 0; i < w; i++) {
                int c = argb[j * w + i];
                int r = (c >> 16) & 0xFF;
                int g = (c >> 8) & 0xFF;
                int b = c & 0xFF;
                int y = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
                yuv[yIndex++] = (byte) Math.max(0, Math.min(255, y));
                if ((j & 1) == 0 && (i & 1) == 0 && uvIndex + 1 < yuv.length) {
                    int u = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
                    int v = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
                    yuv[uvIndex++] = (byte) Math.max(0, Math.min(255, u));
                    yuv[uvIndex++] = (byte) Math.max(0, Math.min(255, v));
                }
            }
        }
        return yuv;
    }

    private static boolean saveJpegToMediaStore(Context context, Bitmap bitmap) {
        String ts = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
        String displayName = "ARMux_Eye_" + ts + ".jpg";
        ContentResolver resolver = context.getContentResolver();
        if (resolver != null) {
            ContentValues cv = new ContentValues();
            cv.put(MediaStore.MediaColumns.DISPLAY_NAME, displayName);
            cv.put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg");
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DCIM + "/ARMux");
                cv.put(MediaStore.MediaColumns.IS_PENDING, 1);
            }
            Uri uri = null;
            try {
                uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv);
                if (uri != null) {
                    OutputStream os = resolver.openOutputStream(uri);
                    if (os == null) throw new IOException("No photo stream");
                    try (OutputStream photo = os) {
                        if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 94, photo)) throw new IOException("No JPEG");
                        photo.flush();
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        ContentValues done = new ContentValues();
                        done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                        if (resolver.update(uri, done, null, null) <= 0) throw new IOException("Gallery publish failed");
                    }
                    return true;
                }
            } catch (Throwable t) {
                if (uri != null) {
                    try { resolver.delete(uri, null, null); } catch (Throwable ignored) {}
                }
            }
        }
        return false;
    }

    private static boolean saveMp4ToMediaStore(Context context, File srcMp4) {
        String ts = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
        String displayName = "ARMux_MR_" + ts + ".mp4";
        ContentResolver resolver = context.getContentResolver();
        if (resolver == null) return false;
        ContentValues cv = new ContentValues();
        cv.put(MediaStore.MediaColumns.DISPLAY_NAME, displayName);
        cv.put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4");
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/ARMux");
            cv.put(MediaStore.MediaColumns.IS_PENDING, 1);
        }
        Uri uri = null;
        try {
            uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, cv);
            if (uri != null) {
                OutputStream os = resolver.openOutputStream(uri);
                if (os == null) throw new IOException("No movie stream");
                try (OutputStream movie = os; FileInputStream fis = new FileInputStream(srcMp4)) {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = fis.read(buf)) > 0) movie.write(buf, 0, n);
                    movie.flush();
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    ContentValues done = new ContentValues();
                    done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                    if (resolver.update(uri, done, null, null) <= 0) throw new IOException("Gallery publish failed");
                }
                return true;
            }
        } catch (Throwable t) {
            if (uri != null) {
                try { resolver.delete(uri, null, null); } catch (Throwable ignored) {}
            }
        }
        return false;
    }

    private void notifyStateOnMain() {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                Listener l;
                synchronized (stateLock) {
                    l = uiListener;
                }
                if (l != null) {
                    l.onEyeStateChanged(eyeAvailable, recordingActive.get(), getRecordingElapsedSeconds());
                }
            }
        });
    }

    private void notifyToastOnMain(final String message) {
        mainHandler.post(new Runnable() {
            @Override
            public void run() {
                Listener l;
                synchronized (stateLock) {
                    l = uiListener;
                }
                if (l != null && message != null && !message.isEmpty()) {
                    l.onEyeToast(message);
                }
            }
        });
    }
}
