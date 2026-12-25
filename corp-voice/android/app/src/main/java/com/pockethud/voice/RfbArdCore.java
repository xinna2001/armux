package com.pockethud.voice;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.math.BigInteger;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.zip.DataFormatException;
import java.util.zip.Inflater;

import javax.crypto.Cipher;
import javax.crypto.spec.SecretKeySpec;

/**
 * Pure Java RFB 3.8 / 3.889 + Apple Remote Desktop (ARD Security Type 30) VNC Engine.
 * Supports macOS built-in Screen Sharing (:5900) including remote loginwindow unlock,
 * ZRLE (16), Zlib (6), CopyRect (1), Raw (0), DesktopSize (-223), PointerEvent, and KeyEvent.
 * Zero Android framework imports so it is 100% unit-testable on desktop OpenJDK as well.
 */
public final class RfbArdCore {
    public interface FrameListener {
        void onFrameUpdated(int width, int height, int[] argbPixels, long frameSeq);
    }

    private static final int MAX_CUT_TEXT_BYTES = 16 * 1024 * 1024;
    private static final int STREAM_SO_TIMEOUT_MS = 15000;

    private Socket socket;
    private DataInputStream in;
    private DataOutputStream out;
    private final Object writeLock = new Object();
    private final Object fbLock = new Object();
    private final Object decodeLock = new Object();

    private int width;
    private int height;
    private int[] argbPixels;
    private long frameSeq;

    private final Inflater zlibRaw = new Inflater();
    private final Inflater zlibZrle = new Inflater();
    private boolean disposed = false;
    private byte[] inflatedBuf = new byte[262144];
    private int inflatedLen = 0;
    private int inflatedPos = 0;

    public static byte[] toUnsignedFixedBytes(BigInteger val, int keyLen) {
        byte[] raw = val.toByteArray();
        if (raw.length == keyLen) {
            return raw;
        }
        byte[] fixed = new byte[keyLen];
        if (raw.length > keyLen) {
            System.arraycopy(raw, raw.length - keyLen, fixed, 0, keyLen);
        } else {
            System.arraycopy(raw, 0, fixed, keyLen - raw.length, raw.length);
        }
        return fixed;
    }

    public static byte[] buildArdAuthPacket(
            int generator,
            int keyLen,
            byte[] primeBytes,
            byte[] serverPubBytes,
            String username,
            String password
    ) throws Exception {
        if (primeBytes == null || serverPubBytes == null
                || keyLen < 64 || keyLen > 512
                || primeBytes.length != keyLen || serverPubBytes.length != keyLen) {
            throw new SecurityException("不支持的 ARD DH 密钥长度: " + keyLen);
        }

        BigInteger p = new BigInteger(1, primeBytes);
        BigInteger pMinusOne = p.subtract(BigInteger.ONE);
        BigInteger g = BigInteger.valueOf(generator & 0xFFFFL);
        BigInteger srvPub = new BigInteger(1, serverPubBytes);

        if (!p.testBit(0) || p.bitLength() < 512) {
            throw new SecurityException("ARD DH 素数参数不安全，已拦截连接");
        }
        if (g.compareTo(BigInteger.ONE) <= 0 || g.compareTo(pMinusOne) >= 0) {
            throw new SecurityException("ARD DH 生成元参数异常，已拦截连接");
        }
        if (srvPub.compareTo(BigInteger.ONE) <= 0 || srvPub.compareTo(pMinusOne) >= 0) {
            throw new SecurityException("ARD DH 服务端公钥退化，已拦截连接");
        }

        SecureRandom rng = new SecureRandom();
        byte[] privBytes = new byte[keyLen];
        byte[] sharedSecret = null;
        byte[] aesKey = null;
        byte[] creds = new byte[128];
        byte[] uBytes = (username != null ? username : "").getBytes(StandardCharsets.UTF_8);
        byte[] pBytes = (password != null ? password : "").getBytes(StandardCharsets.UTF_8);
        try {
            rng.nextBytes(privBytes);
            privBytes[0] &= 0x7F;
            privBytes[keyLen - 1] |= 0x01;
            BigInteger priv = new BigInteger(1, privBytes);

            BigInteger cliPubVal = g.modPow(priv, p);
            BigInteger sharedVal = srvPub.modPow(priv, p);
            if (sharedVal.compareTo(BigInteger.ONE) <= 0 || sharedVal.compareTo(pMinusOne) >= 0) {
                throw new SecurityException("ARD DH 共享密钥退化，已拦截连接");
            }

            byte[] clientPub = toUnsignedFixedBytes(cliPubVal, keyLen);
            sharedSecret = toUnsignedFixedBytes(sharedVal, keyLen);
            aesKey = MessageDigest.getInstance("MD5").digest(sharedSecret);

            rng.nextBytes(creds);
            int uLen = Math.min(uBytes.length, 63);
            int pLen = Math.min(pBytes.length, 63);
            System.arraycopy(uBytes, 0, creds, 0, uLen);
            creds[uLen] = 0;
            System.arraycopy(pBytes, 0, creds, 64, pLen);
            creds[64 + pLen] = 0;

            Cipher cipher = Cipher.getInstance("AES/ECB/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(aesKey, "AES"));
            byte[] encryptedCreds = cipher.doFinal(creds);

            byte[] packet = new byte[128 + keyLen];
            System.arraycopy(encryptedCreds, 0, packet, 0, 128);
            System.arraycopy(clientPub, 0, packet, 128, keyLen);
            return packet;
        } finally {
            Arrays.fill(privBytes, (byte) 0);
            Arrays.fill(creds, (byte) 0);
            Arrays.fill(uBytes, (byte) 0);
            Arrays.fill(pBytes, (byte) 0);
            if (sharedSecret != null) Arrays.fill(sharedSecret, (byte) 0);
            if (aesKey != null) Arrays.fill(aesKey, (byte) 0);
        }
    }

    public void connect(String host, int port, String username, String password) throws Exception {
        close();
        synchronized (decodeLock) {
            if (disposed) {
                throw new IOException("RfbArdCore instance already disposed");
            }
        }
        Socket s = new Socket();
        s.connect(new InetSocketAddress(host, port > 0 ? port : 5900), 4500);
        s.setTcpNoDelay(true);
        try { s.setKeepAlive(true); } catch (Throwable ignored) {}
        s.setSoTimeout(8000);

        DataInputStream din = new DataInputStream(s.getInputStream());
        DataOutputStream dout = new DataOutputStream(s.getOutputStream());

        byte[] ver = new byte[12];
        din.readFully(ver);
        String verStr = new String(ver, StandardCharsets.US_ASCII);
        if (!verStr.startsWith("RFB ")) {
            s.close();
            throw new IOException("屏幕共享版本握手异常");
        }

        dout.write("RFB 003.008\n".getBytes(StandardCharsets.US_ASCII));
        dout.flush();

        int numSec = din.readUnsignedByte();
        if (numSec == 0) {
            int rLen = din.readInt();
            byte[] rBytes = new byte[Math.max(0, Math.min(rLen, 512))];
            din.readFully(rBytes);
            s.close();
            throw new IOException("屏幕共享拒绝连接: " + new String(rBytes, StandardCharsets.UTF_8));
        }

        byte[] secTypes = new byte[numSec];
        din.readFully(secTypes);
        int chosen = 0;
        for (byte b : secTypes) {
            if ((b & 0xFF) == 30) {
                chosen = 30;
                break;
            }
        }
        if (chosen == 0) {
            for (byte b : secTypes) {
                if ((b & 0xFF) == 1) {
                    chosen = 1;
                    break;
                }
            }
        }
        if (chosen == 0) {
            s.close();
            throw new IOException("电脑未启用标准 macOS 屏幕共享认证 (ARD Type 30)");
        }

        dout.writeByte(chosen);
        dout.flush();

        if (chosen == 30) {
            int generator = din.readUnsignedShort();
            int keyLen = din.readUnsignedShort();
            if (keyLen < 64 || keyLen > 512) {
                s.close();
                throw new IOException("不支持的 ARD DH 长度: " + keyLen);
            }
            byte[] prime = new byte[keyLen];
            byte[] srvPub = new byte[keyLen];
            din.readFully(prime);
            din.readFully(srvPub);
            byte[] ardReply;
            try {
                ardReply = buildArdAuthPacket(generator, keyLen, prime, srvPub, username, password);
            } catch (Throwable dhErr) {
                s.close();
                if (dhErr instanceof Exception) throw (Exception) dhErr;
                throw new IOException(dhErr);
            }
            dout.write(ardReply);
            dout.flush();
        }

        int secResult = din.readInt();
        if (secResult != 0) {
            s.close();
            throw new SecurityException("Mac 用户名或锁屏密码不正确，请核对后重试");
        }

        // ClientInit: shared = 1
        dout.writeByte(1);
        dout.flush();

        int fbW = din.readUnsignedShort();
        int fbH = din.readUnsignedShort();
        byte[] srvPf = new byte[16];
        din.readFully(srvPf);
        int nameLen = din.readInt();
        if (fbW <= 0 || fbH <= 0 || fbW > 8192 || fbH > 8192 || nameLen < 0 || nameLen > 4096) {
            s.close();
            throw new IOException("无效的桌面分辨率");
        }
        if (nameLen > 0) {
            drainBytes(din, nameLen);
        }

        synchronized (fbLock) {
            this.width = fbW;
            this.height = fbH;
            this.argbPixels = new int[fbW * fbH];
            this.frameSeq = 0L;
        }
        synchronized (decodeLock) {
            if (disposed) {
                s.close();
                throw new IOException("RfbArdCore disposed during connect");
            }
            zlibRaw.reset();
            zlibZrle.reset();
        }

        s.setSoTimeout(STREAM_SO_TIMEOUT_MS);
        this.socket = s;
        this.in = din;
        this.out = dout;

        synchronized (writeLock) {
            // SetPixelFormat: 32bpp, depth 24, little-endian, TrueColor, R=16 G=8 B=0
            byte[] spf = new byte[]{
                    0, 0, 0, 0,
                    32, 24, 0, 1,
                    0, (byte) 255, 0, (byte) 255, 0, (byte) 255,
                    16, 8, 0,
                    0, 0, 0
            };
            dout.write(spf);

            // SetEncodings: ZRLE(16), Zlib(6), CopyRect(1), Raw(0), DesktopSize(-223)
            dout.writeByte(2);
            dout.writeByte(0);
            dout.writeShort(5);
            dout.writeInt(16);
            dout.writeInt(6);
            dout.writeInt(1);
            dout.writeInt(0);
            dout.writeInt(-223);

            // Initial full FramebufferUpdateRequest (incremental = 0)
            dout.writeByte(3);
            dout.writeByte(0);
            dout.writeShort(0);
            dout.writeShort(0);
            dout.writeShort(fbW);
            dout.writeShort(fbH);
            dout.flush();
        }
    }

    private static void drainBytes(DataInputStream din, int count) throws IOException {
        if (count <= 0) return;
        byte[] scratch = new byte[Math.min(count, 8192)];
        int remaining = count;
        while (remaining > 0) {
            int chunk = Math.min(remaining, scratch.length);
            din.readFully(scratch, 0, chunk);
            remaining -= chunk;
        }
    }

    public boolean step(FrameListener listener) throws IOException, DataFormatException {
        DataInputStream din = this.in;
        if (din == null) throw new EOFException("Disconnected");

        int msgType;
        try {
            msgType = din.readUnsignedByte();
        } catch (SocketTimeoutException idleTimeout) {
            int w;
            int h;
            synchronized (fbLock) {
                w = width;
                h = height;
            }
            if (w > 0 && h > 0) {
                requestFramebufferUpdate(true, w, h);
            }
            return false;
        }

        if (msgType == 0) {
            din.readUnsignedByte(); // padding
            int numRects = din.readUnsignedShort();
            boolean desktopResized = false;
            boolean paintedPixels = false;

            for (int r = 0; r < numRects; r++) {
                int rx = din.readUnsignedShort();
                int ry = din.readUnsignedShort();
                int rw = din.readUnsignedShort();
                int rh = din.readUnsignedShort();
                int enc = din.readInt();

                if (enc == -223) {
                    if (rw <= 0 || rh <= 0 || rw > 8192 || rh > 8192) {
                        throw new IOException("Invalid DesktopSize dimensions: " + rw + "x" + rh);
                    }
                    synchronized (fbLock) {
                        if (this.width != rw || this.height != rh || this.argbPixels == null) {
                            this.width = rw;
                            this.height = rh;
                            this.argbPixels = new int[rw * rh];
                            desktopResized = true;
                        }
                    }
                    continue;
                }
                if (rw <= 0 || rh <= 0) continue;
                if (rw > 8192 || rh > 8192) {
                    throw new IOException("Oversized RFB rectangle: " + rw + "x" + rh);
                }

                if (enc == 0) {
                    byte[] row = new byte[rw * 4];
                    for (int y = 0; y < rh; y++) {
                        din.readFully(row);
                        synchronized (fbLock) {
                            if (argbPixels != null && rx < width && ry + y < height) {
                                int dstOff = (ry + y) * width + rx;
                                int maxX = Math.min(rw, width - rx);
                                for (int x = 0; x < maxX; x++) {
                                    int b = row[x * 4] & 0xFF;
                                    int g = row[x * 4 + 1] & 0xFF;
                                    int red = row[x * 4 + 2] & 0xFF;
                                    argbPixels[dstOff + x] = 0xFF000000 | (red << 16) | (g << 8) | b;
                                }
                            }
                        }
                    }
                    paintedPixels = true;
                } else if (enc == 1) {
                    int sx = din.readUnsignedShort();
                    int sy = din.readUnsignedShort();
                    synchronized (fbLock) {
                        if (argbPixels != null && sx < width && sy < height && rx < width && ry < height) {
                            int copyW = Math.min(rw, Math.min(width - sx, width - rx));
                            int copyH = Math.min(rh, Math.min(height - sy, height - ry));
                            if (copyW > 0 && copyH > 0) {
                                int[] tmp = new int[copyW * copyH];
                                for (int y = 0; y < copyH; y++) {
                                    System.arraycopy(argbPixels, (sy + y) * width + sx, tmp, y * copyW, copyW);
                                }
                                for (int y = 0; y < copyH; y++) {
                                    System.arraycopy(tmp, y * copyW, argbPixels, (ry + y) * width + rx, copyW);
                                }
                                paintedPixels = true;
                            }
                        }
                    }
                } else if (enc == 6) {
                    int compLen = din.readInt();
                    if (compLen < 0 || compLen > 32 * 1024 * 1024) throw new IOException("Invalid Zlib length");
                    byte[] comp = new byte[compLen];
                    din.readFully(comp);
                    int expectedRawBytes = rw * rh * 4;
                    synchronized (decodeLock) {
                        if (disposed) throw new EOFException("Disposed");
                        inflateIntoLocked(zlibRaw, comp);
                        if (inflatedLen < expectedRawBytes) throw new IOException("Short Zlib frame");
                        synchronized (fbLock) {
                            if (argbPixels != null && rx < width) {
                                for (int y = 0; y < rh; y++) {
                                    if (ry + y < height) {
                                        int srcRow = y * rw * 4;
                                        int dstOff = (ry + y) * width + rx;
                                        int maxX = Math.min(rw, width - rx);
                                        for (int x = 0; x < maxX; x++) {
                                            int b = inflatedBuf[srcRow + x * 4] & 0xFF;
                                            int g = inflatedBuf[srcRow + x * 4 + 1] & 0xFF;
                                            int red = inflatedBuf[srcRow + x * 4 + 2] & 0xFF;
                                            argbPixels[dstOff + x] = 0xFF000000 | (red << 16) | (g << 8) | b;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    paintedPixels = true;
                } else if (enc == 16) {
                    decodeZrleRect(din, rx, ry, rw, rh);
                    paintedPixels = true;
                } else {
                    throw new IOException("Unsupported VNC encoding: " + enc);
                }
            }

            int w;
            int h;
            long seq;
            int[] snap;
            synchronized (fbLock) {
                w = width;
                h = height;
                if (paintedPixels) {
                    frameSeq++;
                    snap = argbPixels;
                } else {
                    snap = null;
                }
                seq = frameSeq;
            }
            if (paintedPixels && listener != null && snap != null) {
                listener.onFrameUpdated(w, h, snap, seq);
            }
            // After DesktopSize (-223), always request a full non-incremental refresh (incremental = 0)
            requestFramebufferUpdate(!desktopResized, w, h);
            return paintedPixels;
        } else if (msgType == 1) {
            din.readUnsignedByte();
            din.readUnsignedShort();
            int ncol = din.readUnsignedShort();
            if (ncol > 0) drainBytes(din, ncol * 6);
            return false;
        } else if (msgType == 2) {
            return false;
        } else if (msgType == 3) {
            drainBytes(din, 3);
            int cutLen = din.readInt();
            if (cutLen < 0 || cutLen > MAX_CUT_TEXT_BYTES) {
                throw new IOException("Invalid ServerCutText length: " + cutLen);
            }
            if (cutLen > 0) {
                drainBytes(din, cutLen);
            }
            return false;
        }
        throw new IOException("Unknown RFB message: " + msgType);
    }

    private void inflateIntoLocked(Inflater inf, byte[] comp) throws DataFormatException, IOException {
        inflatedLen = 0;
        inflatedPos = 0;
        if (comp.length == 0) return;
        inf.setInput(comp);
        while (!inf.finished()) {
            if (inflatedLen + 131072 > inflatedBuf.length) {
                int newCap = Math.max(inflatedBuf.length * 2, inflatedLen + 262144);
                if (newCap > 96 * 1024 * 1024) throw new IOException("Inflate overflow");
                byte[] next = new byte[newCap];
                System.arraycopy(inflatedBuf, 0, next, 0, inflatedLen);
                inflatedBuf = next;
            }
            int space = inflatedBuf.length - inflatedLen;
            int n = inf.inflate(inflatedBuf, inflatedLen, space);
            inflatedLen += n;
            if (n == 0 && inf.needsInput()) {
                break;
            }
        }
    }

    private int readInfU8() throws EOFException {
        if (inflatedPos >= inflatedLen) throw new EOFException("ZRLE buffer underrun");
        return inflatedBuf[inflatedPos++] & 0xFF;
    }

    private int readInfCpixel() throws EOFException {
        if (inflatedPos + 3 > inflatedLen) throw new EOFException("ZRLE cpixel underrun");
        int b = inflatedBuf[inflatedPos++] & 0xFF;
        int g = inflatedBuf[inflatedPos++] & 0xFF;
        int r = inflatedBuf[inflatedPos++] & 0xFF;
        return 0xFF000000 | (r << 16) | (g << 8) | b;
    }

    private int readInfRleLen() throws EOFException {
        int len = 1;
        int cur;
        do {
            cur = readInfU8();
            len += cur;
        } while (cur == 255);
        return len;
    }

    private void putPixelLocked(int x, int y, int argb) {
        if (argbPixels != null && x >= 0 && y >= 0 && x < width && y < height) {
            argbPixels[y * width + x] = argb;
        }
    }

    private void decodeZrleRect(DataInputStream din, int rx, int ry, int rw, int rh)
            throws IOException, DataFormatException {
        int compLen = din.readInt();
        if (compLen < 0 || compLen > 32 * 1024 * 1024) throw new IOException("Invalid ZRLE length");
        byte[] comp = new byte[compLen];
        din.readFully(comp);

        synchronized (decodeLock) {
            if (disposed) throw new EOFException("Disposed");
            inflateIntoLocked(zlibZrle, comp);

            synchronized (fbLock) {
                for (int ty = ry; ty < ry + rh; ty += 64) {
                    int th = Math.min(64, ry + rh - ty);
                    for (int tx = rx; tx < rx + rw; tx += 64) {
                        int tw = Math.min(64, rx + rw - tx);
                        int tilePx = tw * th;
                        int sub = readInfU8();

                        if (sub == 0) {
                            for (int py = 0; py < th; py++) {
                                for (int px = 0; px < tw; px++) {
                                    putPixelLocked(tx + px, ty + py, readInfCpixel());
                                }
                            }
                        } else if (sub == 1) {
                            int color = readInfCpixel();
                            for (int py = 0; py < th; py++) {
                                for (int px = 0; px < tw; px++) {
                                    putPixelLocked(tx + px, ty + py, color);
                                }
                            }
                        } else if (sub >= 2 && sub <= 16) {
                            int[] pal = new int[sub];
                            for (int i = 0; i < sub; i++) pal[i] = readInfCpixel();
                            int bpp = (sub <= 2) ? 1 : ((sub <= 4) ? 2 : 4);
                            int mask = (1 << bpp) - 1;
                            for (int py = 0; py < th; py++) {
                                int curByte = 0;
                                int shift = -1;
                                for (int px = 0; px < tw; px++) {
                                    if (shift < 0) {
                                        curByte = readInfU8();
                                        shift = 8 - bpp;
                                    }
                                    int idx = (curByte >> shift) & mask;
                                    shift -= bpp;
                                    putPixelLocked(tx + px, ty + py, pal[idx]);
                                }
                            }
                        } else if (sub == 128) {
                            int done = 0;
                            while (done < tilePx) {
                                int color = readInfCpixel();
                                int run = readInfRleLen();
                                for (int k = 0; k < run && done < tilePx; k++) {
                                    putPixelLocked(tx + (done % tw), ty + (done / tw), color);
                                    done++;
                                }
                            }
                        } else if (sub >= 129) {
                            int palSz = sub - 128;
                            int[] pal = new int[palSz];
                            for (int i = 0; i < palSz; i++) pal[i] = readInfCpixel();
                            int done = 0;
                            while (done < tilePx) {
                                int idxByte = readInfU8();
                                int idx = idxByte & 0x7F;
                                if (idx >= palSz) throw new IOException("ZRLE palette index out of range: " + idx);
                                int run = ((idxByte & 0x80) != 0) ? readInfRleLen() : 1;
                                int color = pal[idx];
                                for (int k = 0; k < run && done < tilePx; k++) {
                                    putPixelLocked(tx + (done % tw), ty + (done / tw), color);
                                    done++;
                                }
                            }
                        } else {
                            throw new IOException("Invalid ZRLE subencoding: " + sub);
                        }
                    }
                }
            }
        }
    }

    private void requestFramebufferUpdate(boolean incremental, int w, int h) throws IOException {
        synchronized (writeLock) {
            if (out == null) return;
            out.writeByte(3);
            out.writeByte(incremental ? 1 : 0);
            out.writeShort(0);
            out.writeShort(0);
            out.writeShort(w);
            out.writeShort(h);
            out.flush();
        }
    }

    public void sendPointer(int buttonMask, int x, int y) {
        int curW;
        int curH;
        synchronized (fbLock) {
            curW = width;
            curH = height;
        }
        synchronized (writeLock) {
            if (out == null) return;
            try {
                int cx = Math.max(0, Math.min(x, Math.max(0, curW - 1)));
                int cy = Math.max(0, Math.min(y, Math.max(0, curH - 1)));
                out.writeByte(5);
                out.writeByte(buttonMask & 0xFF);
                out.writeShort(cx);
                out.writeShort(cy);
                out.flush();
            } catch (IOException ignored) {}
        }
    }

    public void sendKey(boolean down, int keysym) {
        synchronized (writeLock) {
            if (out == null) return;
            try {
                out.writeByte(4);
                out.writeByte(down ? 1 : 0);
                out.writeShort(0);
                out.writeInt(keysym);
                out.flush();
            } catch (IOException ignored) {}
        }
    }

    public void sendText(String text) {
        if (text == null) return;
        for (int i = 0; i < text.length(); ) {
            int cp = text.codePointAt(i);
            i += Character.charCount(cp);
            int ks = 0;
            if (cp == '\n' || cp == '\r') ks = 0xFF0D;
            else if (cp == '\b') ks = 0xFF08;
            else if (cp == '\t') ks = 0xFF09;
            else if (cp >= 0x20 && cp <= 0x7E) ks = cp;
            else if (cp >= 0xA0 && cp <= 0xFF) ks = cp;
            else if (cp >= 0x100 && cp <= 0x10FFFF) ks = 0x01000000 | cp;
            if (ks != 0) {
                sendKey(true, ks);
                try { Thread.sleep(1L); } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    break;
                }
                sendKey(false, ks);
            }
        }
    }

    public int getWidth() {
        synchronized (fbLock) { return width; }
    }

    public int getHeight() {
        synchronized (fbLock) { return height; }
    }

    public int[] copyPixelsSnapshot() {
        synchronized (fbLock) {
            if (argbPixels == null) return null;
            int[] copy = new int[argbPixels.length];
            System.arraycopy(argbPixels, 0, copy, 0, argbPixels.length);
            return copy;
        }
    }

    public void close() {
        synchronized (writeLock) {
            Socket s = this.socket;
            this.socket = null;
            this.in = null;
            this.out = null;
            if (s != null) {
                try { s.close(); } catch (Throwable ignored) {}
            }
        }
    }

    public void dispose() {
        close();
        synchronized (decodeLock) {
            if (!disposed) {
                disposed = true;
                try { zlibRaw.end(); } catch (Throwable ignored) {}
                try { zlibZrle.end(); } catch (Throwable ignored) {}
                inflatedBuf = new byte[0];
                inflatedLen = 0;
                inflatedPos = 0;
            }
        }
    }
}
