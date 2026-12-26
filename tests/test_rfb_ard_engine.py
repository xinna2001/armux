from __future__ import annotations

import hashlib
import os
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
COMMON_DIR = REPO_ROOT / "corp-voice" / "common"
JAVA_CORE = REPO_ROOT / "corp-voice" / "android/app/src/main/java/com/pockethud/voice/RfbArdCore.java"


def aes128_ecb_decrypt_block(key: bytes, block: bytes) -> bytes:
    """Pure-Python FIPS-197 AES-128 single-block inverse cipher for zero-dependency test server."""
    sbox = [
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16,
    ]
    inv_sbox = [0] * 256
    for idx, val in enumerate(sbox):
        inv_sbox[val] = idx

    def gmul(a: int, b: int) -> int:
        p = 0
        for _ in range(8):
            if b & 1:
                p ^= a
            hi = a & 0x80
            a = (a << 1) & 0xFF
            if hi:
                a ^= 0x1B
            b >>= 1
        return p

    rcon = [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36]
    rk = bytearray(key)
    for i in range(4, 44):
        tmp = bytearray(rk[(i - 1) * 4 : i * 4])
        if i % 4 == 0:
            tmp = bytearray([sbox[tmp[1]] ^ rcon[i // 4 - 1], sbox[tmp[2]], sbox[tmp[3]], sbox[tmp[0]]])
        prev = rk[(i - 4) * 4 : (i - 3) * 4]
        rk.extend(prev[j] ^ tmp[j] for j in range(4))

    s = bytearray(block[i] ^ rk[160 + i] for i in range(16))
    for rnd in range(9, -1, -1):
        # InvShiftRows
        s[1], s[5], s[9], s[13] = s[13], s[1], s[5], s[9]
        s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
        s[3], s[7], s[11], s[15] = s[7], s[11], s[15], s[3]
        # InvSubBytes
        for i in range(16):
            s[i] = inv_sbox[s[i]]
        # AddRoundKey
        for i in range(16):
            s[i] ^= rk[rnd * 16 + i]
        if rnd > 0:
            for c in range(4):
                idx = c * 4
                a0, a1, a2, a3 = s[idx], s[idx + 1], s[idx + 2], s[idx + 3]
                s[idx + 0] = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9)
                s[idx + 1] = gmul(a0, 9) ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13)
                s[idx + 2] = gmul(a0, 13) ^ gmul(a1, 9) ^ gmul(a2, 14) ^ gmul(a3, 11)
                s[idx + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9) ^ gmul(a3, 14)
    return bytes(s)


def recv_exact(conn: socket.socket, n: int) -> bytes:
    out = bytearray()
    while len(out) < n:
        chunk = conn.recv(n - len(out))
        if not chunk:
            raise EOFError("Client closed early")
        out.extend(chunk)
    return bytes(out)


class MockMacScreensharingdServer:
    """Authenticates via RFB 003.889 + Apple ARD Security Type 30 and streams ZRLE + Zlib updates."""

    PRIME_HEX = (
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
        "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
        "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
        "E485B576625E7EC6F44C42E9A63A3620FFFFFFFFFFFFFFFF"
    )

    def __init__(self, expected_user: str, expected_pass: str) -> None:
        self.expected_user = expected_user
        self.expected_pass = expected_pass
        self.received_events: list[tuple] = []
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        self._thread = threading.Thread(target=self._serve_one, daemon=True)
        self._thread.start()

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass

    def _serve_one(self) -> None:
        conn, _ = self.sock.accept()
        with conn:
            conn.sendall(b"RFB 003.889\n")
            cli_ver = recv_exact(conn, 12)
            assert cli_ver == b"RFB 003.008\n", cli_ver

            # Offer Security Type 30 (Apple ARD) + 36
            conn.sendall(bytes([2, 36, 30]))
            chosen = recv_exact(conn, 1)[0]
            assert chosen == 30, chosen

            prime_bytes = bytes.fromhex(self.PRIME_HEX)
            key_len = len(prime_bytes)
            p_int = int.from_bytes(prime_bytes, "big")
            g_int = 2
            srv_priv = int.from_bytes(os.urandom(key_len - 1), "big") | 1
            srv_pub = pow(g_int, srv_priv, p_int).to_bytes(key_len, "big")

            conn.sendall(struct.pack(">HH", g_int, key_len) + prime_bytes + srv_pub)

            enc_creds = recv_exact(conn, 128)
            cli_pub_bytes = recv_exact(conn, key_len)
            cli_pub_int = int.from_bytes(cli_pub_bytes, "big")
            shared_bytes = pow(cli_pub_int, srv_priv, p_int).to_bytes(key_len, "big")
            aes_key = hashlib.md5(shared_bytes).digest()

            plain = b"".join(aes128_ecb_decrypt_block(aes_key, enc_creds[i : i + 16]) for i in range(0, 128, 16))
            got_user = plain[:64].split(b"\x00", 1)[0].decode("utf-8", "replace")
            got_pass = plain[64:128].split(b"\x00", 1)[0].decode("utf-8", "replace")

            if got_user != self.expected_user or got_pass != self.expected_pass:
                reason = b"ARD authentication failed"
                conn.sendall(struct.pack(">II", 1, len(reason)) + reason)
                return

            conn.sendall(struct.pack(">I", 0))
            _shared = recv_exact(conn, 1)

            # ServerInit: 1024x512 Retina-scale desktop (>2 MB uncompressed framebuffer!)
            name = b"FXJ97F6NXP-Mac"
            srv_pf = bytes([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
            conn.sendall(struct.pack(">HH", 1024, 512) + srv_pf + struct.pack(">I", len(name)) + name)

            # Read SetPixelFormat (20), SetEncodings (24), FramebufferUpdateRequest (10)
            spf = recv_exact(conn, 20)
            assert spf[0] == 0
            senc = recv_exact(conn, 4)
            assert senc[0] == 2
            enc_cnt = struct.unpack(">H", senc[2:4])[0]
            _enc_list = recv_exact(conn, enc_cnt * 4)
            fur = recv_exact(conn, 10)
            assert fur[0] == 3

            # Send 1 FramebufferUpdate with 3 rects:
            # Rect 1: (0,0,64,64) ZRLE solid tile [B=0x44, G=0x88, R=0xCC] -> subencoding=1 + 3-byte CPIXEL
            zrle_comp = zlib.compressobj()
            zrle_tile1 = bytes([1, 0x44, 0x88, 0xCC])
            zrle_data1 = zrle_comp.compress(zrle_tile1) + zrle_comp.flush(zlib.Z_SYNC_FLUSH)
            rect1 = struct.pack(">HHHHiI", 0, 0, 64, 64, 16, len(zrle_data1)) + zrle_data1

            # Rect 2: (0,64,64,64) ZRLE 1-color palette RLE tile -> subencoding=129, CPIXEL=[0xAA,0x55,0x33], run=4096 (4095 = 255*16 + 15)
            zrle_tile2 = bytes([129, 0xAA, 0x55, 0x33, 0x80]) + (bytes([255]) * 16) + bytes([15])
            zrle_data2 = zrle_comp.compress(zrle_tile2) + zrle_comp.flush(zlib.Z_SYNC_FLUSH)
            rect2 = struct.pack(">HHHHiI", 0, 64, 64, 64, 16, len(zrle_data2)) + zrle_data2

            # Rect 3: (64,0,960,512) Multi-megabyte Zlib (~1.97 MB > 256 KB initial inflate buffer!) [B=0x10, G=0xE0, R=0x20, X=0]
            zlib_comp = zlib.compressobj()
            raw_right = bytes([0x10, 0xE0, 0x20, 0x00]) * (960 * 512)
            zlib_data = zlib_comp.compress(raw_right) + zlib_comp.flush(zlib.Z_SYNC_FLUSH)
            rect3 = struct.pack(">HHHHiI", 64, 0, 960, 512, 6, len(zlib_data)) + zlib_data

            conn.sendall(struct.pack(">BBH", 0, 0, 3) + rect1 + rect2 + rect3)

            # Collect incremental FUR + pointer + key events from client
            conn.settimeout(2.0)
            try:
                while True:
                    mtype = recv_exact(conn, 1)[0]
                    if mtype == 3:
                        recv_exact(conn, 9)
                    elif mtype == 5:
                        body = recv_exact(conn, 5)
                        bmask, px, py = struct.unpack(">BHH", body)
                        self.received_events.append(("pointer", bmask, px, py))
                    elif mtype == 4:
                        body = recv_exact(conn, 7)
                        down, _, ks = struct.unpack(">BHI", body)
                        self.received_events.append(("key", down, ks))
            except (EOFError, OSError, socket.timeout):
                pass


class RfbArdEngineEndToEndTest(unittest.TestCase):
    def test_c11_ard_type30_and_zrle_zlib_client_e2e(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            harness_c = tmp_path / "harness.c"
            harness_c.write_text(
                f'#include "{(COMMON_DIR / "phud_rfb_ard.h").as_posix()}"\n'
                "#include <assert.h>\n"
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "int main(int argc, char **argv) {\n"
                "  assert(phud_rfb_crypto_selftest() == 0);\n"
                "  if (argc < 4) return 2;\n"
                "  int port = atoi(argv[1]);\n"
                "  char err[256] = {0};\n"
                "  phud_rfb_client_t *cli = phud_rfb_create();\n"
                "  int rc = phud_rfb_connect(cli, \"127.0.0.1\", (uint16_t)port, argv[2], argv[3], err, sizeof(err));\n"
                "  if (rc != 0) { fprintf(stderr, \"ERR:%d:%s\\n\", rc, err); phud_rfb_destroy(cli); return rc == -2 ? 20 : 10; }\n"
                "  assert(phud_rfb_step(cli) == 1);\n"
                "  int w = 0, h = 0;\n"
                "  size_t need = phud_rfb_copy_bgra(cli, NULL, 0, &w, &h);\n"
                "  assert(w == 1024 && h == 512 && need == 1024 * 512 * 4);\n"
                "  uint8_t *buf = malloc(need);\n"
                "  phud_rfb_copy_bgra(cli, buf, need, &w, &h);\n"
                "  assert(buf[0] == 0x44 && buf[1] == 0x88 && buf[2] == 0xCC && buf[3] == 255);\n"
                "  size_t p129_idx = (80 * 1024 + 10) * 4;\n"
                "  assert(buf[p129_idx] == 0xAA && buf[p129_idx+1] == 0x55 && buf[p129_idx+2] == 0x33 && buf[p129_idx+3] == 255);\n"
                "  size_t br_idx = (511 * 1024 + 1023) * 4;\n"
                "  assert(buf[br_idx] == 0x10 && buf[br_idx+1] == 0xE0 && buf[br_idx+2] == 0x20 && buf[br_idx+3] == 255);\n"
                "  assert(phud_rfb_send_pointer(cli, 1, 22, 15) == 0);\n"
                "  assert(phud_rfb_send_ascii_text(cli, \"A\\n\") == 0);\n"
                "  free(buf);\n"
                "  phud_rfb_destroy(cli);\n"
                "  printf(\"C11_ARD_E2E_OK\\n\");\n"
                "  return 0;\n"
                "}\n",
                encoding="utf-8",
            )
            out_bin = tmp_path / "c11_ard_test"
            comp = subprocess.run(
                [
                    cc,
                    "-O2",
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    str(COMMON_DIR / "phud_rfb_ard.c"),
                    str(harness_c),
                    "-lpthread",
                    "-lz",
                    "-o",
                    str(out_bin),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(comp.returncode, 0, comp.stderr)

            # 1. Valid ARD credentials -> unlocks, decodes ZRLE & Zlib pixels, sends pointer & keys
            srv_ok = MockMacScreensharingdServer("bytedance", "LockPass#2026")
            try:
                res = subprocess.run(
                    [str(out_bin), str(srv_ok.port), "bytedance", "LockPass#2026"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertIn("C11_ARD_E2E_OK", res.stdout)
                srv_ok._thread.join(timeout=2.0)
                self.assertIn(("pointer", 1, 22, 15), srv_ok.received_events)
                self.assertIn(("key", 1, ord("A")), srv_ok.received_events)
                self.assertIn(("key", 1, 0xFF0D), srv_ok.received_events)
            finally:
                srv_ok.close()

            # 2. Wrong password -> clean auth failure rc == -2 (exit 20)
            srv_bad = MockMacScreensharingdServer("bytedance", "LockPass#2026")
            try:
                bad = subprocess.run(
                    [str(out_bin), str(srv_bad.port), "bytedance", "WrongPass"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(bad.returncode, 20, bad.stderr)
            finally:
                srv_bad.close()

    def test_c11_2048bit_dh_speed_16bpp_rgb555_scaled_stride_and_continuous_updates(self) -> None:
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc)
        assert cc is not None

        # 2048-bit RFC 3526 MODP Group 14 prime
        prime_2048_hex = (
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
            "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
            "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
            "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            "15728E5A8AACAA68FFFFFFFFFFFFFFFF"
        )

        srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv_sock.bind(("127.0.0.1", 0))
        srv_sock.listen(1)
        port = srv_sock.getsockname()[1]
        events: list[tuple] = []

        def run_16bpp_2048_server() -> None:
            conn, _ = srv_sock.accept()
            with conn:
                conn.sendall(b"RFB 003.889\n")
                assert recv_exact(conn, 12) == b"RFB 003.008\n"
                conn.sendall(bytes([1, 30]))
                assert recv_exact(conn, 1)[0] == 30

                p_bytes = bytes.fromhex(prime_2048_hex)
                klen = len(p_bytes)
                assert klen == 256
                p_int = int.from_bytes(p_bytes, "big")
                srv_priv = int.from_bytes(os.urandom(255), "big") | 1
                srv_pub = pow(2, srv_priv, p_int).to_bytes(256, "big")
                conn.sendall(struct.pack(">HH", 2, 256) + p_bytes + srv_pub)

                enc_creds = recv_exact(conn, 128)
                cli_pub = int.from_bytes(recv_exact(conn, 256), "big")
                aes_key = hashlib.md5(pow(cli_pub, srv_priv, p_int).to_bytes(256, "big")).digest()
                plain = b"".join(aes128_ecb_decrypt_block(aes_key, enc_creds[i : i + 16]) for i in range(0, 128, 16))
                assert plain[:64].split(b"\x00", 1)[0] == b"bytedance"
                assert plain[64:128].split(b"\x00", 1)[0] == b"TurboPass!"
                conn.sendall(struct.pack(">I", 0))
                _ = recv_exact(conn, 1)

                # ServerInit: 2400x1200 (>1920 -> triggers 2x Retina downscaler to 1200x600!)
                name = b"Retina-Mac"
                srv_pf = bytes([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
                conn.sendall(struct.pack(">HH", 2400, 1200) + srv_pf + struct.pack(">I", len(name)) + name)

                spf = recv_exact(conn, 20)
                # Verify prefer_16bpp negotiated 16bpp depth 15 RGB555!
                events.append(("spf", spf[4], spf[5], spf[14], spf[15], spf[16]))
                senc = recv_exact(conn, 4)
                enc_cnt = struct.unpack(">H", senc[2:4])[0]
                enc_raw = recv_exact(conn, enc_cnt * 4)
                encs = [struct.unpack(">i", enc_raw[i : i + 4])[0] for i in range(0, len(enc_raw), 4)]
                events.append(("encs", tuple(encs)))
                _fur0 = recv_exact(conn, 10)

                # Send EndOfContinuousUpdates (150) first!
                conn.sendall(bytes([150]))

                # Send 16bpp RGB555 ZRLE solid tile at (0,0,64,64): R=31, G=0, B=31 -> (31<<10)|31 = 0x7C1F
                zrle_c = zlib.compressobj()
                t1 = zrle_c.compress(bytes([1]) + struct.pack("<H", 0x7C1F)) + zrle_c.flush(zlib.Z_SYNC_FLUSH)
                r1 = struct.pack(">HHHHiI", 0, 0, 64, 64, 16, len(t1)) + t1
                conn.sendall(struct.pack(">BBH", 0, 0, 1) + r1)

                # Send RFB PointerPos (-232) pseudo-encoding update (0 payload bytes, cursor at 1357, 864)
                r_cursor = struct.pack(">HHHHi", 1357, 864, 0, 0, -232)
                conn.sendall(struct.pack(">BBH", 0, 0, 1) + r_cursor)

                conn.settimeout(1.5)
                try:
                    while True:
                        mt = recv_exact(conn, 1)[0]
                        if mt == 150:
                            body = recv_exact(conn, 9)
                            en, x, y, w, h = struct.unpack(">BHHHH", body)
                            events.append(("ecu", en, x, y, w, h))
                        elif mt == 3:
                            recv_exact(conn, 9)
                except (EOFError, OSError, socket.timeout):
                    pass

        th = threading.Thread(target=run_16bpp_2048_server, daemon=True)
        th.start()

        try:
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                hc = tmp_path / "turbo_test.c"
                hc.write_text(
                    f'#include "{(COMMON_DIR / "phud_rfb_ard.h").as_posix()}"\n'
                    "#include <assert.h>\n"
                    "#include <stdio.h>\n"
                    "#include <stdlib.h>\n"
                    "#include <sys/time.h>\n"
                    "int main(int argc, char **argv) {\n"
                    "  (void)argc;\n"
                    "  struct timeval t0, t1;\n"
                    "  gettimeofday(&t0, NULL);\n"
                    "  assert(phud_rfb_crypto_selftest() == 0);\n"
                    "  gettimeofday(&t1, NULL);\n"
                    "  long us = (t1.tv_sec - t0.tv_sec) * 1000000L + (t1.tv_usec - t0.tv_usec);\n"
                    "  printf(\"SELFTEST_US=%ld\\n\", us);\n"
                    "  assert(us < 500000L); /* 4x 2048-bit mod_pow must finish well under 500ms (actual ~2ms) */\n"
                    "  phud_rfb_client_t *cli = phud_rfb_create();\n"
                    "  char err[256] = {0};\n"
                    "  assert(phud_rfb_connect_ex(cli, \"127.0.0.1\", (uint16_t)atoi(argv[1]), \"bytedance\", \"TurboPass!\", 1, 2000, err, sizeof(err)) == 0);\n"
                    "  assert(phud_rfb_step(cli) == 0); /* msg 150 EndOfContinuousUpdates */\n"
                    "  assert(phud_rfb_step(cli) == 1); /* msg 0 FramebufferUpdate */\n"
                    "  int sw = 0, sh = 0;\n"
                    "  size_t padded_stride = 1200 * 4 + 64;\n"
                    "  size_t need = phud_rfb_copy_bgra_scaled(cli, NULL, 0, padded_stride, 1920, &sw, &sh);\n"
                    "  assert(sw == 1200 && sh == 600 && need == padded_stride * 600);\n"
                    "  uint8_t *buf = calloc(1, need);\n"
                    "  phud_rfb_copy_bgra_scaled(cli, buf, need, padded_stride, 1920, &sw, &sh);\n"
                    "  /* Pixel (0,0) in 2x downscaled buffer = [B=255, G=0, R=255, A=255] from RGB555 0x7C1F */\n"
                    "  assert(buf[0] == 255 && buf[1] == 0 && buf[2] == 255 && buf[3] == 255);\n"
                    "  /* Row 1 at padded_stride offset must ALSO be [255, 0, 255, 255] */\n"
                    "  assert(buf[padded_stride + 0] == 255 && buf[padded_stride + 1] == 0 && buf[padded_stride + 2] == 255);\n"
                    "  int scx = -1, scy = -1;\n"
                    "  uint64_t scseq = 0;\n"
                    "  assert(phud_rfb_get_server_cursor(cli, &scx, &scy, &scseq) == 0);\n"
                    "  assert(phud_rfb_step(cli) == 2); /* PointerPos (-232) cursor-only update */\n"
                    "  assert(phud_rfb_get_server_cursor(cli, &scx, &scy, &scseq) == 1);\n"
                    "  assert(scx == 1357 && scy == 864 && scseq == 1);\n"
                    "  free(buf);\n"
                    "  phud_rfb_destroy(cli);\n"
                    "  printf(\"TURBO_E2E_OK\\n\");\n"
                    "  return 0;\n"
                    "}\n",
                    encoding="utf-8",
                )
                bin_p = tmp_path / "turbo_bin"
                comp = subprocess.run(
                    [cc, "-O2", "-std=c11", "-Wall", "-Wextra", str(COMMON_DIR / "phud_rfb_ard.c"), str(hc), "-lpthread", "-lz", "-o", str(bin_p)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(comp.returncode, 0, comp.stderr)
                self.assertEqual(comp.stderr.strip(), "")
                run = subprocess.run([str(bin_p), str(port)], capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertIn("TURBO_E2E_OK", run.stdout)
                th.join(timeout=2.0)
                self.assertIn(("spf", 16, 15, 10, 5, 0), events)
                self.assertIn(("ecu", 1, 0, 0, 2400, 1200), events)
                enc_tuples = [ev[1] for ev in events if ev[0] == "encs"]
                self.assertTrue(enc_tuples and (-232 in enc_tuples[0]), f"PointerPos -232 missing in {enc_tuples}")
        finally:
            srv_sock.close()

    def test_java_ard_type30_and_zrle_zlib_client_e2e(self) -> None:
        is_ci = os.environ.get("CI", "").lower() == "true"
        javac = shutil.which("javac")
        java = shutil.which("java")
        if not javac or not java:
            if is_ci:
                self.fail("JDK (javac/java) must be installed on CI runner")
            self.skipTest("JDK not installed on runner")
        probe = subprocess.run([javac, "-version"], capture_output=True, text=True)
        if probe.returncode != 0:
            if is_ci:
                self.fail(f"javac -version failed in CI: {probe.stderr}")
            self.skipTest("Working JDK runtime not installed on host (macOS stub only)")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            pkg_dir = tmp_path / "com/pockethud/voice"
            pkg_dir.mkdir(parents=True)
            shutil.copy2(JAVA_CORE, pkg_dir / "RfbArdCore.java")

            driver = tmp_path / "JavaArdDriver.java"
            driver.write_text(
                """import com.pockethud.voice.RfbArdCore;
public class JavaArdDriver {
    public static void main(String[] args) throws Exception {
        int port = Integer.parseInt(args[0]);
        RfbArdCore core = new RfbArdCore();
        core.connect("127.0.0.1", port, args[1], args[2]);
        boolean updated = core.step(null);
        if (!updated || core.getWidth() != 1024 || core.getHeight() != 512) {
            throw new RuntimeException("Unexpected frame state");
        }
        int[] px = core.copyPixelsSnapshot();
        if (px[0] != 0xFFCC8844) {
            throw new RuntimeException(String.format("Left pixel mismatch: 0x%08x", px[0]));
        }
        if (px[80 * 1024 + 10] != 0xFF3355AA) {
            throw new RuntimeException(String.format("Sub-129 pixel mismatch: 0x%08x", px[80 * 1024 + 10]));
        }
        if (px[511 * 1024 + 1023] != 0xFF20E010) {
            throw new RuntimeException(String.format("Bottom-right Retina pixel mismatch: 0x%08x", px[511 * 1024 + 1023]));
        }
        core.sendPointer(1, 50, 12);
        core.sendText("Z\\n");
        Thread.sleep(60);
        core.dispose();
        System.out.println("JAVA_ARD_E2E_OK");
    }
}
""",
                encoding="utf-8",
            )
            c_res = subprocess.run(
                [javac, "-encoding", "UTF-8", "--release", "8", str(pkg_dir / "RfbArdCore.java"), str(driver)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_res.returncode, 0, c_res.stderr)

            srv = MockMacScreensharingdServer("bytedance", "MacSecret99!")
            try:
                j_res = subprocess.run(
                    [java, "-Dfile.encoding=UTF-8", "-cp", str(tmp_path), "JavaArdDriver", str(srv.port), "bytedance", "MacSecret99!"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(j_res.returncode, 0, j_res.stderr)
                self.assertIn("JAVA_ARD_E2E_OK", j_res.stdout)
                srv._thread.join(timeout=2.0)
                self.assertIn(("pointer", 1, 50, 12), srv.received_events)
                self.assertIn(("key", 1, ord("Z")), srv.received_events)
                self.assertIn(("key", 1, 0xFF0D), srv.received_events)
            finally:
                srv.close()


if __name__ == "__main__":
    unittest.main()
