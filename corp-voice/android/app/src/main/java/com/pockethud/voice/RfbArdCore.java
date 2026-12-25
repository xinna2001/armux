package com.pockethud.voice;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.math.BigInteger;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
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

    private Socket socket;
    private DataInputStream in;
    private DataOutputStream out;
    private final Object writeLock = new Object();
    private final Object fbLock = new Object();

    private int width;
    private int height;
    private int[] argbPixels;
    private long frameSeq;

    private final Inflater zlibRaw = new Inflater();
    private final Inflater zlibZrle = new Inflater();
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
        SecureRandom rng = new SecureRandom();
        byte[] privBytes = new byte[keyLen];
        rng.nextBytes(privBytes);
        privBytes[0] &= 0x7F;
        privBytes[keyLen - 1] |= 0x01;

        BigInteger p = new BigInteger(1, primeBytes);
        BigInteger g = BigInteger.valueOf(generator & 0xFFFFL);
        BigInteger srvPub = new BigInteger(1, serverPubBytes);
        BigInteger priv = new BigInteger(1, privBytes);

        byte[] clientPub = toUnsignedFixedBytes(g.modPow(priv, p), keyLen);
        byte[] sharedSecret = toUnsignedFixedBytes(srvPub.modPow(priv, p), keyLen);

        byte[] aesKey = MessageDigest.getInstance("MD5").digest(sharedSecret);

        byte[] creds = new byte[128];
        rng.nextBytes(creds);
        byte[] uBytes = (username != null ? username : "").getBytes(StandardCharsets.UTF_8);
        byte[] pBytes = (password != null ? password : "").getBytes(StandardCharsets.UTF_8);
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
    }

    public void connect(String host, int port, String username, String password) throws Exception {
        close();
        Socket s = new Socket();
        s.connect(new InetSocketAddress(host, port > 0 ? port : 5900), 4500);
        s.setTcpNoDelay(true);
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
            if (keyLen < 16 || keyLen > 512) {
                s.close();
                throw new IOException("不支持的 ARD DH 长度: " + keyLen);
            }
            byte[] prime = new byte[keyLen];
            byte[] srvPub = new byte[keyLen];
            din.readFully(prime);
            din.readFully(srvPub);
            byte[] ardReply = buildArdAuthPacket(generator, keyLen, prime, srvPub, username, password);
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
            din.readFully(new byte[nameLen]);
        }

        synchronized (fbLock) {
            this.width = fbW;
            this.height = fbH;
            this.argbPixels = new int[fbW * fbH];
            this.frameSeq = 0L;
        }
        zlibRaw.reset();
        zlibZrle.reset();

        s.setSoTimeout(60000);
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

            // Initial full FramebufferUpdateRequest
            dout.writeByte(3);
            dout.writeByte(0);
            dout.writeShort(0);
            dout.writeShort(0);
            dout.writeShort(fbW);
            dout.writeShort(fbH);
            dout.flush();
        }
    }

    public boolean step(FrameListener listener) throws IOException, DataFormatException {
        DataInputStream din = this.in;
        if (din == null) throw new EOFException("Disconnected");

        int msgType = din.readUnsignedByte();
        if (msgType == 0) {
            din.readUnsignedByte(); // padding
            int numRects = din.readUnsignedShort();
            for (int r = 0; r < numRects; r++) {
                int rx = din.readUnsignedShort();
                int ry = din.readUnsignedShort();
                int rw = din.readUnsignedShort();
                int rh = din.readUnsignedShort();
                int enc = din.readInt();

                if (enc == -223) {
                    if (rw > 0 && rh > 0 && rw <= 8192 && rh <= 8192) {
                        synchronized (fbLock) {
                            this.width = rw;
                            this.height = rh;
                            this.argbPixels = new int[rw * rh];
                        }
                    }
                    continue;
                }
                if (rw <= 0 || rh <= 0) continue;

                if (enc == 0) {
                    byte[] row = new byte[rw * 4];
                    for (int y = 0; y < rh; y++) {
                        din.readFully(row);
                        synchronized (fbLock) {
                            if (ry + y < height) {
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
                } else if (enc == 1) {
                    int sx = din.readUnsignedShort();
                    int sy = din.readUnsignedShort();
                    int[] tmp = new int[rw * rh];
                    synchronized (fbLock) {
                        for (int y = 0; y < rh; y++) {
                            if (sy + y < height && sx + rw <= width) {
                                System.arraycopy(argbPixels, (sy + y) * width + sx, tmp, y * rw, rw);
                            }
                        }
                        for (int y = 0; y < rh; y++) {
                            if (ry + y < height && rx + rw <= width) {
                                System.arraycopy(tmp, y * rw, argbPixels, (ry + y) * width + rx, rw);
                            }
                        }
                    }
                } else if (enc == 6) {
                    int compLen = din.readInt();
                    if (compLen < 0 || compLen > 32 * 1024 * 1024) throw new IOException("Invalid Zlib length");
                    byte[] comp = new byte[compLen];
                    din.readFully(comp);
                    inflateInto(zlibRaw, comp);
                    if (inflatedLen < rw * rh * 4) throw new IOException("Short Zlib frame");
                    synchronized (fbLock) {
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
                } else if (enc == 16) {
                    decodeZrleRect(din, rx, ry, rw, rh);
                } else {
                    throw new IOException("Unsupported VNC encoding: " + enc);
                }
            }

            int w, h;
            long seq;
            int[] snap;
            synchronized (fbLock) {
                frameSeq++;
                w = width;
                h = height;
                seq = frameSeq;
                snap = argbPixels;
            }
            if (listener != null && snap != null) {
                listener.onFrameUpdated(w, h, snap, seq);
            }
            requestIncrementalUpdate(w, h);
            return true;
        } else if (msgType == 1) {
            din.readUnsignedByte();
            din.readUnsignedShort();
            int ncol = din.readUnsignedShort();
            if (ncol > 0) din.readFully(new byte[ncol * 6]);
            return false;
        } else if (msgType == 2) {
            return false;
        } else if (msgType == 3) {
            din.readFully(new byte[3]);
            int cutLen = din.readInt();
            if (cutLen > 0 && cutLen <= 4 * 1024 * 1024) {
                din.readFully(new byte[cutLen]);
            }
            return false;
        }
        throw new IOException("Unknown RFB message: " + msgType);
    }

    private void inflateInto(Inflater inf, byte[] comp) throws DataFormatException, IOException {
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
        if (x >= 0 && y >= 0 && x < width && y < height) {
            argbPixels[y * width + x] = argb;
        }
    }

    private void decodeZrleRect(DataInputStream din, int rx, int ry, int rw, int rh)
            throws IOException, DataFormatException {
        int compLen = din.readInt();
        if (compLen < 0 || compLen > 32 * 1024 * 1024) throw new IOException("Invalid ZRLE length");
        byte[] comp = new byte[compLen];
        din.readFully(comp);
        inflateInto(zlibZrle, comp);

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

    private void requestIncrementalUpdate(int w, int h) throws IOException {
        synchronized (writeLock) {
            if (out == null) return;
            out.writeByte(3);
            out.writeByte(1);
            out.writeShort(0);
            out.writeShort(0);
            out.writeShort(w);
            out.writeShort(h);
            out.flush();
        }
    }

    public void sendPointer(int buttonMask, int x, int y) {
        synchronized (writeLock) {
            if (out == null) return;
            try {
                int cx = Math.max(0, Math.min(x, Math.max(0, width - 1)));
                int cy = Math.max(0, Math.min(y, Math.max(0, height - 1)));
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
                try { Thread.sleep(1L); } catch (InterruptedException ignored) {}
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
}
