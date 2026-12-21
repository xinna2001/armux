#define _POSIX_C_SOURCE 200809L
#include "phud_rfb_ard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

/* =========================================================================
 * 1. CSPRNG Helper (macOS/iOS arc4random_buf or /dev/urandom on Linux)
 * ========================================================================= */
static int phud_random_bytes(uint8_t *buf, size_t len) {
#if defined(__APPLE__)
    arc4random_buf(buf, len);
    return 0;
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) return -1;
    size_t off = 0;
    while (off < len) {
        ssize_t n = read(fd, buf + off, len - off);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += (size_t)n;
    }
    close(fd);
    return 0;
#endif
}

/* =========================================================================
 * 2. RFC 1321 MD5 (128-bit digest for Apple ARD DH shared secret -> AES key)
 * ========================================================================= */
static uint32_t md5_rotl(uint32_t x, uint32_t c) {
    return (x << c) | (x >> (32U - c));
}

static void phud_md5(const uint8_t *msg, size_t len, uint8_t out16[16]) {
    static const uint32_t k[64] = {
        0xd76aa478U, 0xe8c7b756U, 0x242070dbU, 0xc1bdceeeU, 0xf57c0fafU, 0x4787c62aU, 0xa8304613U, 0xfd469501U,
        0x698098d8U, 0x8b44f7afU, 0xffff5bb1U, 0x895cd7beU, 0x6b901122U, 0xfd987193U, 0xa679438eU, 0x49b40821U,
        0xf61e2562U, 0xc040b340U, 0x265e5a51U, 0xe9b6c7aaU, 0xd62f105dU, 0x02441453U, 0xd8a1e681U, 0xe7d3fbc8U,
        0x21e1cde6U, 0xc33707d6U, 0xf4d50d87U, 0x455a14edU, 0xa9e3e905U, 0xfcefa3f8U, 0x676f02d9U, 0x8d2a4c8aU,
        0xfffa3942U, 0x8771f681U, 0x6d9d6122U, 0xfde5380cU, 0xa4beea44U, 0x4bdecfa9U, 0xf6bb4b60U, 0xbebfbc70U,
        0x289b7ec6U, 0xeaa127faU, 0xd4ef3085U, 0x04881d05U, 0xd9d4d039U, 0xe6db99e5U, 0x1fa27cf8U, 0xc4ac5665U,
        0xf4292244U, 0x432aff97U, 0xab9423a7U, 0xfc93a039U, 0x655b59c3U, 0x8f0ccc92U, 0xffeff47dU, 0x85845dd1U,
        0x6fa87e4fU, 0xfe2ce6e0U, 0xa3014314U, 0x4e0811a1U, 0xf7537e82U, 0xbd3af235U, 0x2ad7d2bbU, 0xeb86d391U
    };
    static const uint32_t s[64] = {
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    };

    size_t new_len = len + 1;
    while ((new_len % 64) != 56) new_len++;
    uint8_t *buf = (uint8_t *)calloc(new_len + 8, 1);
    if (!buf) return;
    if (len > 0) memcpy(buf, msg, len);
    buf[len] = 0x80;
    uint64_t bit_len = (uint64_t)len * 8ULL;
    for (int i = 0; i < 8; i++) {
        buf[new_len + i] = (uint8_t)((bit_len >> (i * 8)) & 0xFFU);
    }

    uint32_t a0 = 0x67452301U, b0 = 0xefcdab89U, c0 = 0x98badcfeU, d0 = 0x10325476U;
    size_t total = new_len + 8;
    for (size_t off = 0; off < total; off += 64) {
        uint32_t m[16];
        for (int i = 0; i < 16; i++) {
            const uint8_t *p = buf + off + i * 4;
            m[i] = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
        }
        uint32_t A = a0, B = b0, C = c0, D = d0;
        for (uint32_t i = 0; i < 64; i++) {
            uint32_t F, g;
            if (i < 16) {
                F = (B & C) | ((~B) & D);
                g = i;
            } else if (i < 32) {
                F = (D & B) | ((~D) & C);
                g = (5U * i + 1U) % 16U;
            } else if (i < 48) {
                F = B ^ C ^ D;
                g = (3U * i + 5U) % 16U;
            } else {
                F = C ^ (B | (~D));
                g = (7U * i) % 16U;
            }
            F = F + A + k[i] + m[g];
            A = D;
            D = C;
            C = B;
            B = B + md5_rotl(F, s[i]);
        }
        a0 += A; b0 += B; c0 += C; d0 += D;
    }
    free(buf);
    uint32_t st[4] = {a0, b0, c0, d0};
    for (int i = 0; i < 4; i++) {
        out16[i * 4 + 0] = (uint8_t)(st[i] & 0xFFU);
        out16[i * 4 + 1] = (uint8_t)((st[i] >> 8) & 0xFFU);
        out16[i * 4 + 2] = (uint8_t)((st[i] >> 16) & 0xFFU);
        out16[i * 4 + 3] = (uint8_t)((st[i] >> 24) & 0xFFU);
    }
}

/* =========================================================================
 * 3. FIPS-197 AES-128-ECB (Encrypts 128-byte ARD username/password block)
 * ========================================================================= */
static const uint8_t aes_sbox[256] = {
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
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
};

static uint8_t aes_xtime(uint8_t x) {
    return (uint8_t)((x << 1) ^ ((x & 0x80U) ? 0x1BU : 0x00U));
}

static void phud_aes128_ecb_encrypt_block(const uint8_t key[16], const uint8_t in16[16], uint8_t out16[16]) {
    static const uint8_t rcon[10] = {0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1B,0x36};
    uint8_t rk[176];
    memcpy(rk, key, 16);
    for (int i = 4; i < 44; i++) {
        uint8_t tmp[4];
        memcpy(tmp, &rk[(i - 1) * 4], 4);
        if ((i % 4) == 0) {
            uint8_t t = tmp[0];
            tmp[0] = aes_sbox[tmp[1]] ^ rcon[(i / 4) - 1];
            tmp[1] = aes_sbox[tmp[2]];
            tmp[2] = aes_sbox[tmp[3]];
            tmp[3] = aes_sbox[t];
        }
        for (int j = 0; j < 4; j++) {
            rk[i * 4 + j] = rk[(i - 4) * 4 + j] ^ tmp[j];
        }
    }

    uint8_t s[16];
    for (int i = 0; i < 16; i++) s[i] = in16[i] ^ rk[i];

    for (int round = 1; round <= 10; round++) {
        for (int i = 0; i < 16; i++) s[i] = aes_sbox[s[i]];
        uint8_t t;
        t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t;
        t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
        t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t;

        if (round < 10) {
            for (int c = 0; c < 4; c++) {
                int idx = c * 4;
                uint8_t a0 = s[idx], a1 = s[idx+1], a2 = s[idx+2], a3 = s[idx+3];
                uint8_t xr = a0 ^ a1 ^ a2 ^ a3;
                s[idx+0] ^= xr ^ aes_xtime(a0 ^ a1);
                s[idx+1] ^= xr ^ aes_xtime(a1 ^ a2);
                s[idx+2] ^= xr ^ aes_xtime(a2 ^ a3);
                s[idx+3] ^= xr ^ aes_xtime(a3 ^ a0);
            }
        }
        for (int i = 0; i < 16; i++) s[i] ^= rk[round * 16 + i];
    }
    memcpy(out16, s, 16);
}

/* =========================================================================
 * 4. Unsigned Big-Endian BigInt Modular Exponentiation (up to 4096-bit DH)
 * ========================================================================= */
#define PHUD_MAX_DH_BYTES 512

static int be_cmp(const uint8_t *a, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (a[i] != b[i]) return (a[i] < b[i]) ? -1 : 1;
    }
    return 0;
}

/* Computes dst = (a + b) mod m, where a < m and b < m, all fixed n-byte big-endian unsigned. */
static void be_add_mod(uint8_t *dst, const uint8_t *a, const uint8_t *b, const uint8_t *m, size_t n) {
    uint16_t carry = 0;
    for (size_t i = n; i > 0; i--) {
        uint16_t sum = (uint16_t)a[i - 1] + (uint16_t)b[i - 1] + carry;
        dst[i - 1] = (uint8_t)(sum & 0xFFU);
        carry = sum >> 8;
    }
    if (carry || be_cmp(dst, m, n) >= 0) {
        uint16_t borrow = 0;
        for (size_t i = n; i > 0; i--) {
            int diff = (int)dst[i - 1] - (int)m[i - 1] - (int)borrow;
            if (diff < 0) {
                diff += 256;
                borrow = 1;
            } else {
                borrow = 0;
            }
            dst[i - 1] = (uint8_t)diff;
        }
    }
}

/* Computes out = (a * b) mod m, where a < m, all fixed n-byte big-endian unsigned. */
static void be_mul_mod(uint8_t *out, const uint8_t *a, const uint8_t *b, const uint8_t *m, size_t n) {
    uint8_t acc[PHUD_MAX_DH_BYTES];
    uint8_t cur_a[PHUD_MAX_DH_BYTES];
    memset(acc, 0, n);
    memcpy(cur_a, a, n);
    while (be_cmp(cur_a, m, n) >= 0) {
        uint16_t borrow = 0;
        for (size_t i = n; i > 0; i--) {
            int diff = (int)cur_a[i - 1] - (int)m[i - 1] - (int)borrow;
            if (diff < 0) { diff += 256; borrow = 1; } else { borrow = 0; }
            cur_a[i - 1] = (uint8_t)diff;
        }
    }

    for (size_t byte_i = 0; byte_i < n; byte_i++) {
        uint8_t bv = b[byte_i];
        for (int bit = 7; bit >= 0; bit--) {
            be_add_mod(acc, acc, acc, m, n);
            if ((bv >> bit) & 1U) {
                be_add_mod(acc, acc, cur_a, m, n);
            }
        }
    }
    memcpy(out, acc, n);
}

/* Computes out = (base ^ exp) mod m, all fixed n-byte big-endian unsigned (m > 1). */
static void be_mod_pow(uint8_t *out, const uint8_t *base, const uint8_t *exp, const uint8_t *m, size_t n) {
    uint8_t res[PHUD_MAX_DH_BYTES];
    uint8_t b[PHUD_MAX_DH_BYTES];
    memset(res, 0, n);
    res[n - 1] = 1;
    memcpy(b, base, n);

    for (size_t byte_i = 0; byte_i < n; byte_i++) {
        uint8_t ev = exp[byte_i];
        for (int bit = 7; bit >= 0; bit--) {
            be_mul_mod(res, res, res, m, n);
            if ((ev >> bit) & 1U) {
                be_mul_mod(res, res, b, m, n);
            }
        }
    }
    memcpy(out, res, n);
}

/* =========================================================================
 * 5. RFB 3.8 / Apple ARD Client Implementation
 * ========================================================================= */
struct phud_rfb_client {
    int fd;
    pthread_mutex_t write_mu;
    pthread_mutex_t fb_mu;
    int width;
    int height;
    uint8_t *fb_bgra;
    uint64_t frame_seq;

    z_stream zlib_raw;
    int zlib_raw_inited;
    z_stream zlib_zrle;
    int zlib_zrle_inited;

    uint8_t *inflated_buf;
    size_t inflated_cap;
    size_t inflated_len;
    size_t inflated_pos;
};

static int sock_send_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0;
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    while (off < len) {
        ssize_t n = send(fd, p + off, len - off, flags);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int sock_recv_all(int fd, void *data, size_t len) {
    uint8_t *p = (uint8_t *)data;
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, p + off, len - off, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static uint16_t rd_u16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t rd_u32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void wr_u16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFFU);
    p[1] = (uint8_t)(v & 0xFFU);
}

static void wr_u32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFU);
    p[1] = (uint8_t)((v >> 16) & 0xFFU);
    p[2] = (uint8_t)((v >> 8) & 0xFFU);
    p[3] = (uint8_t)(v & 0xFFU);
}

static void set_err(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

static int connect_tcp_with_timeout(const char *host, uint16_t port, int timeout_ms) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_family = AF_UNSPEC;

    struct addrinfo *res = NULL;
    if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) return -1;

    int sock = -1;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc < 0 && errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv;
            tv.tv_sec = timeout_ms / 1000;
            tv.tv_usec = (timeout_ms % 1000) * 1000;
            if (select(fd + 1, NULL, &wfds, NULL, &tv) > 0) {
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) {
                    rc = 0;
                }
            }
        }
        if (rc == 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
            sock = fd;
            break;
        }
        close(fd);
    }
    freeaddrinfo(res);
    return sock;
}

static int perform_ard_auth(int fd, const char *username, const char *password, char *err_buf, size_t err_cap) {
    uint8_t hdr[4];
    if (sock_recv_all(fd, hdr, 4) != 0) {
        set_err(err_buf, err_cap, "读取 Apple ARD 握手头失败");
        return -1;
    }
    uint16_t gen_u16 = rd_u16(hdr);
    uint16_t key_len = rd_u16(hdr + 2);
    if (key_len < 16 || key_len > PHUD_MAX_DH_BYTES) {
        set_err(err_buf, err_cap, "不支持的 ARD DH 密钥长度");
        return -1;
    }

    uint8_t prime[PHUD_MAX_DH_BYTES];
    uint8_t srv_pub[PHUD_MAX_DH_BYTES];
    if (sock_recv_all(fd, prime, key_len) != 0 || sock_recv_all(fd, srv_pub, key_len) != 0) {
        set_err(err_buf, err_cap, "读取 ARD DH 参数中断");
        return -1;
    }

    uint8_t gen_be[PHUD_MAX_DH_BYTES];
    memset(gen_be, 0, key_len);
    gen_be[key_len - 2] = (uint8_t)((gen_u16 >> 8) & 0xFFU);
    gen_be[key_len - 1] = (uint8_t)(gen_u16 & 0xFFU);

    uint8_t priv_be[PHUD_MAX_DH_BYTES];
    if (phud_random_bytes(priv_be, key_len) != 0) {
        set_err(err_buf, err_cap, "生成随机密钥失败");
        return -1;
    }
    priv_be[0] &= 0x7FU;
    priv_be[key_len - 1] |= 0x01U;

    uint8_t cli_pub[PHUD_MAX_DH_BYTES];
    uint8_t shared_sec[PHUD_MAX_DH_BYTES];
    be_mod_pow(cli_pub, gen_be, priv_be, prime, key_len);
    be_mod_pow(shared_sec, srv_pub, priv_be, prime, key_len);

    uint8_t aes_key[16];
    phud_md5(shared_sec, key_len, aes_key);

    uint8_t creds_plain[128];
    if (phud_random_bytes(creds_plain, sizeof(creds_plain)) != 0) {
        set_err(err_buf, err_cap, "生成随机填充失败");
        return -1;
    }
    const char *u = username ? username : "";
    const char *p = password ? password : "";
    size_t u_len = strlen(u);
    if (u_len > 63) u_len = 63;
    size_t p_len = strlen(p);
    if (p_len > 63) p_len = 63;

    if (u_len > 0) memcpy(creds_plain, u, u_len);
    creds_plain[u_len] = 0x00;
    if (p_len > 0) memcpy(creds_plain + 64, p, p_len);
    creds_plain[64 + p_len] = 0x00;

    uint8_t creds_enc[128];
    for (int blk = 0; blk < 8; blk++) {
        phud_aes128_ecb_encrypt_block(aes_key, creds_plain + blk * 16, creds_enc + blk * 16);
    }

    if (sock_send_all(fd, creds_enc, 128) != 0 || sock_send_all(fd, cli_pub, key_len) != 0) {
        set_err(err_buf, err_cap, "发送 ARD 认证包失败");
        return -1;
    }
    return 0;
}

phud_rfb_client_t *phud_rfb_create(void) {
    phud_rfb_client_t *cli = (phud_rfb_client_t *)calloc(1, sizeof(phud_rfb_client_t));
    if (!cli) return NULL;
    cli->fd = -1;
    pthread_mutex_init(&cli->write_mu, NULL);
    pthread_mutex_init(&cli->fb_mu, NULL);
    return cli;
}

void phud_rfb_close(phud_rfb_client_t *cli) {
    if (!cli) return;
    pthread_mutex_lock(&cli->write_mu);
    int fd = cli->fd;
    cli->fd = -1;
    pthread_mutex_unlock(&cli->write_mu);
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }
    if (cli->zlib_raw_inited) {
        inflateEnd(&cli->zlib_raw);
        cli->zlib_raw_inited = 0;
    }
    if (cli->zlib_zrle_inited) {
        inflateEnd(&cli->zlib_zrle);
        cli->zlib_zrle_inited = 0;
    }
}

void phud_rfb_destroy(phud_rfb_client_t *cli) {
    if (!cli) return;
    phud_rfb_close(cli);
    pthread_mutex_lock(&cli->fb_mu);
    free(cli->fb_bgra);
    cli->fb_bgra = NULL;
    pthread_mutex_unlock(&cli->fb_mu);
    free(cli->inflated_buf);
    pthread_mutex_destroy(&cli->write_mu);
    pthread_mutex_destroy(&cli->fb_mu);
    free(cli);
}

int phud_rfb_connect(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    char *err_buf,
    size_t err_cap
) {
    if (!cli || !host || !host[0]) {
        set_err(err_buf, err_cap, "无效的主机地址");
        return -1;
    }
    phud_rfb_close(cli);

    int fd = connect_tcp_with_timeout(host, port ? port : 5900, 4500);
    if (fd < 0) {
        set_err(err_buf, err_cap, "无法连接电脑 5900 屏幕共享端口（请确认电脑已开启屏幕共享且手机已开飞连）");
        return -1;
    }

    struct timeval hs_tv;
    hs_tv.tv_sec = 8;
    hs_tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &hs_tv, sizeof(hs_tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &hs_tv, sizeof(hs_tv));

    char ver_banner[13];
    memset(ver_banner, 0, sizeof(ver_banner));
    if (sock_recv_all(fd, ver_banner, 12) != 0 || strncmp(ver_banner, "RFB ", 4) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "屏幕共享版本握手失败");
        return -1;
    }

    if (sock_send_all(fd, "RFB 003.008\n", 12) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "发送 RFB 3.8 握手失败");
        return -1;
    }

    uint8_t num_sec = 0;
    if (sock_recv_all(fd, &num_sec, 1) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "读取安全协商列表失败");
        return -1;
    }
    if (num_sec == 0) {
        uint8_t rlen_b[4];
        if (sock_recv_all(fd, rlen_b, 4) == 0) {
            uint32_t rlen = rd_u32(rlen_b);
            if (rlen > 0 && rlen < 512) {
                char reason[513];
                if (sock_recv_all(fd, reason, rlen) == 0) {
                    reason[rlen] = '\0';
                    set_err(err_buf, err_cap, reason);
                    close(fd);
                    return -1;
                }
            }
        }
        close(fd);
        set_err(err_buf, err_cap, "屏幕共享拒绝连接");
        return -1;
    }

    uint8_t sec_types[256];
    if (sock_recv_all(fd, sec_types, num_sec) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "读取安全认证类型失败");
        return -1;
    }

    uint8_t chosen = 0;
    for (int i = 0; i < num_sec; i++) {
        if (sec_types[i] == 30) { chosen = 30; break; }
    }
    if (chosen == 0) {
        for (int i = 0; i < num_sec; i++) {
            if (sec_types[i] == 1) { chosen = 1; break; }
        }
    }
    if (chosen == 0) {
        close(fd);
        set_err(err_buf, err_cap, "电脑未启用标准 macOS 用户名密码屏幕共享 (ARD Type 30)");
        return -1;
    }

    if (sock_send_all(fd, &chosen, 1) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "发送认证选择失败");
        return -1;
    }

    if (chosen == 30) {
        if (perform_ard_auth(fd, username, password, err_buf, err_cap) != 0) {
            close(fd);
            return -1;
        }
    }

    uint8_t sec_res_b[4];
    if (sock_recv_all(fd, sec_res_b, 4) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "读取认证结果失败");
        return -1;
    }
    uint32_t sec_res = rd_u32(sec_res_b);
    if (sec_res != 0) {
        set_err(err_buf, err_cap, "Mac 用户名或锁屏密码不正确，请核对后重试");
        close(fd);
        return -2;
    }

    /* ClientInit: shared = 1 */
    uint8_t shared_flag = 1;
    if (sock_send_all(fd, &shared_flag, 1) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "发送 ClientInit 失败");
        return -1;
    }

    /* ServerInit: width(2) + height(2) + pixel_format(16) + name_len(4) + name */
    uint8_t srv_init[24];
    if (sock_recv_all(fd, srv_init, 24) != 0) {
        close(fd);
        set_err(err_buf, err_cap, "读取桌面分辨率失败");
        return -1;
    }
    int w = (int)rd_u16(srv_init);
    int h = (int)rd_u16(srv_init + 2);
    uint32_t name_len = rd_u32(srv_init + 20);
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || name_len > 4096) {
        close(fd);
        set_err(err_buf, err_cap, "无效的远程桌面尺寸");
        return -1;
    }
    if (name_len > 0) {
        char *tmp_name = (char *)malloc(name_len);
        if (!tmp_name || sock_recv_all(fd, tmp_name, name_len) != 0) {
            free(tmp_name);
            close(fd);
            set_err(err_buf, err_cap, "读取桌面名称失败");
            return -1;
        }
        free(tmp_name);
    }

    pthread_mutex_lock(&cli->fb_mu);
    free(cli->fb_bgra);
    cli->width = w;
    cli->height = h;
    cli->fb_bgra = (uint8_t *)calloc((size_t)w * (size_t)h, 4);
    cli->frame_seq = 0;
    pthread_mutex_unlock(&cli->fb_mu);
    if (!cli->fb_bgra) {
        close(fd);
        set_err(err_buf, err_cap, "分配桌面画布内存失败");
        return -1;
    }

    memset(&cli->zlib_raw, 0, sizeof(cli->zlib_raw));
    inflateInit(&cli->zlib_raw);
    cli->zlib_raw_inited = 1;

    memset(&cli->zlib_zrle, 0, sizeof(cli->zlib_zrle));
    inflateInit(&cli->zlib_zrle);
    cli->zlib_zrle_inited = 1;

    /* Relax socket read timeout for streaming */
    struct timeval st_tv;
    st_tv.tv_sec = 60;
    st_tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &st_tv, sizeof(st_tv));
    cli->fd = fd;

    /* SetPixelFormat: 32bpp, depth 24, little-endian, TrueColor, R=16 G=8 B=0 (BGRA memory layout) */
    uint8_t spf[20] = {
        0, 0, 0, 0,
        32, 24, 0, 1,
        0, 255, 0, 255, 0, 255,
        16, 8, 0,
        0, 0, 0
    };
    /* SetEncodings: ZRLE(16), Zlib(6), CopyRect(1), Raw(0), DesktopSize(-223) */
    uint8_t enc[4 + 5 * 4];
    enc[0] = 2; enc[1] = 0; wr_u16(enc + 2, 5);
    wr_u32(enc + 4, 16U);
    wr_u32(enc + 8, 6U);
    wr_u32(enc + 12, 1U);
    wr_u32(enc + 16, 0U);
    wr_u32(enc + 20, (uint32_t)(-223));

    /* Initial full FramebufferUpdateRequest (incremental = 0) */
    uint8_t fur[10];
    fur[0] = 3; fur[1] = 0;
    wr_u16(fur + 2, 0); wr_u16(fur + 4, 0);
    wr_u16(fur + 6, (uint16_t)w); wr_u16(fur + 8, (uint16_t)h);

    pthread_mutex_lock(&cli->write_mu);
    int send_ok = (sock_send_all(fd, spf, sizeof(spf)) == 0 &&
                   sock_send_all(fd, enc, sizeof(enc)) == 0 &&
                   sock_send_all(fd, fur, sizeof(fur)) == 0) ? 0 : -1;
    pthread_mutex_unlock(&cli->write_mu);
    if (send_ok != 0) {
        phud_rfb_close(cli);
        set_err(err_buf, err_cap, "初始化桌面编码请求失败");
        return -1;
    }
    return 0;
}

int phud_rfb_unlock_only(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    char *err_buf,
    size_t err_cap
) {
    phud_rfb_client_t *cli = phud_rfb_create();
    if (!cli) return -1;
    int rc = phud_rfb_connect(cli, host, port, username, password, err_buf, err_cap);
    if (rc == 0) {
        /* Read first update packet briefly so loginwindow completes session transition */
        (void)phud_rfb_step(cli);
    }
    phud_rfb_destroy(cli);
    return rc;
}

static int inflate_chunk_into(z_stream *zs, const uint8_t *comp, size_t comp_len, phud_rfb_client_t *cli) {
    cli->inflated_len = 0;
    cli->inflated_pos = 0;
    if (comp_len == 0) return 0;

    if (cli->inflated_cap < 262144) {
        uint8_t *nb = (uint8_t *)realloc(cli->inflated_buf, 262144);
        if (!nb) return -1;
        cli->inflated_buf = nb;
        cli->inflated_cap = 262144;
    }

    zs->next_in = (Bytef *)(uintptr_t)comp;
    zs->avail_in = (uInt)comp_len;

    while (zs->avail_in > 0) {
        if (cli->inflated_len + 65536 > cli->inflated_cap) {
            size_t new_cap = cli->inflated_cap * 2;
            if (new_cap > 64U * 1024U * 1024U) return -1;
            uint8_t *nb = (uint8_t *)realloc(cli->inflated_buf, new_cap);
            if (!nb) return -1;
            cli->inflated_buf = nb;
            cli->inflated_cap = new_cap;
        }
        zs->next_out = cli->inflated_buf + cli->inflated_len;
        uInt space = (uInt)(cli->inflated_cap - cli->inflated_len);
        zs->avail_out = space;
        int ret = inflate(zs, Z_SYNC_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END && ret != Z_BUF_ERROR) {
            return -1;
        }
        size_t produced = (size_t)(space - zs->avail_out);
        cli->inflated_len += produced;
        if (produced == 0 && zs->avail_in > 0 && ret == Z_BUF_ERROR) {
            size_t new_cap = cli->inflated_cap * 2;
            uint8_t *nb = (uint8_t *)realloc(cli->inflated_buf, new_cap);
            if (!nb) return -1;
            cli->inflated_buf = nb;
            cli->inflated_cap = new_cap;
        } else if (ret == Z_STREAM_END) {
            break;
        }
    }
    return 0;
}

static int inf_read_u8(phud_rfb_client_t *cli, uint8_t *out) {
    if (cli->inflated_pos >= cli->inflated_len) return -1;
    *out = cli->inflated_buf[cli->inflated_pos++];
    return 0;
}

/* CPIXEL in 32bpp little-endian R=16,G=8,B=0 is 3 bytes [B, G, R] */
static int inf_read_cpixel(phud_rfb_client_t *cli, uint8_t bgra[4]) {
    if (cli->inflated_pos + 3 > cli->inflated_len) return -1;
    bgra[0] = cli->inflated_buf[cli->inflated_pos++];
    bgra[1] = cli->inflated_buf[cli->inflated_pos++];
    bgra[2] = cli->inflated_buf[cli->inflated_pos++];
    bgra[3] = 255;
    return 0;
}

static int inf_read_rle_len(phud_rfb_client_t *cli, int *out_len) {
    int total = 1;
    uint8_t b = 0;
    do {
        if (inf_read_u8(cli, &b) != 0) return -1;
        total += (int)b;
    } while (b == 255);
    *out_len = total;
    return 0;
}

static void fb_put_pixel(phud_rfb_client_t *cli, int x, int y, const uint8_t bgra[4]) {
    if (x < 0 || y < 0 || x >= cli->width || y >= cli->height) return;
    size_t idx = ((size_t)y * (size_t)cli->width + (size_t)x) * 4U;
    cli->fb_bgra[idx + 0] = bgra[0];
    cli->fb_bgra[idx + 1] = bgra[1];
    cli->fb_bgra[idx + 2] = bgra[2];
    cli->fb_bgra[idx + 3] = 255;
}

static int decode_zrle_rect(phud_rfb_client_t *cli, int rx, int ry, int rw, int rh) {
    uint8_t len_b[4];
    if (sock_recv_all(cli->fd, len_b, 4) != 0) return -1;
    uint32_t comp_len = rd_u32(len_b);
    if (comp_len > 32U * 1024U * 1024U) return -1;
    uint8_t *comp = (uint8_t *)malloc(comp_len > 0 ? comp_len : 1);
    if (!comp) return -1;
    if (comp_len > 0 && sock_recv_all(cli->fd, comp, comp_len) != 0) {
        free(comp);
        return -1;
    }
    int inf_rc = inflate_chunk_into(&cli->zlib_zrle, comp, comp_len, cli);
    free(comp);
    if (inf_rc != 0) return -1;

    pthread_mutex_lock(&cli->fb_mu);
    int ok = 0;
    for (int ty = ry; ty < ry + rh && ok == 0; ty += 64) {
        int th = (ty + 64 <= ry + rh) ? 64 : (ry + rh - ty);
        for (int tx = rx; tx < rx + rw && ok == 0; tx += 64) {
            int tw = (tx + 64 <= rx + rw) ? 64 : (rx + rw - tx);
            int tile_px = tw * th;
            uint8_t sub = 0;
            if (inf_read_u8(cli, &sub) != 0) { ok = -1; break; }

            if (sub == 0) {
                uint8_t px[4];
                for (int py = 0; py < th; py++) {
                    for (int px_x = 0; px_x < tw; px_x++) {
                        if (inf_read_cpixel(cli, px) != 0) { ok = -1; break; }
                        fb_put_pixel(cli, tx + px_x, ty + py, px);
                    }
                    if (ok != 0) break;
                }
            } else if (sub == 1) {
                uint8_t px[4];
                if (inf_read_cpixel(cli, px) != 0) { ok = -1; break; }
                for (int py = 0; py < th; py++) {
                    for (int px_x = 0; px_x < tw; px_x++) {
                        fb_put_pixel(cli, tx + px_x, ty + py, px);
                    }
                }
            } else if (sub >= 2 && sub <= 16) {
                int pal_sz = (int)sub;
                uint8_t pal[16][4];
                for (int i = 0; i < pal_sz; i++) {
                    if (inf_read_cpixel(cli, pal[i]) != 0) { ok = -1; break; }
                }
                if (ok != 0) break;
                int bpp = (pal_sz <= 2) ? 1 : ((pal_sz <= 4) ? 2 : 4);
                uint8_t mask = (uint8_t)((1 << bpp) - 1);
                for (int py = 0; py < th; py++) {
                    uint8_t cur_byte = 0;
                    int shift = -1;
                    for (int px_x = 0; px_x < tw; px_x++) {
                        if (shift < 0) {
                            if (inf_read_u8(cli, &cur_byte) != 0) { ok = -1; break; }
                            shift = 8 - bpp;
                        }
                        int idx = (cur_byte >> shift) & mask;
                        shift -= bpp;
                        if (idx >= pal_sz) { ok = -1; break; }
                        fb_put_pixel(cli, tx + px_x, ty + py, pal[idx]);
                    }
                    if (ok != 0) break;
                }
            } else if (sub == 128) {
                int done = 0;
                while (done < tile_px) {
                    uint8_t px[4];
                    int run = 0;
                    if (inf_read_cpixel(cli, px) != 0 || inf_read_rle_len(cli, &run) != 0) { ok = -1; break; }
                    if (done + run > tile_px) { ok = -1; break; }
                    for (int k = 0; k < run; k++) {
                        fb_put_pixel(cli, tx + (done % tw), ty + (done / tw), px);
                        done++;
                    }
                }
            } else if (sub >= 130) {
                int pal_sz = (int)sub - 128;
                if (pal_sz > 127) { ok = -1; break; }
                uint8_t pal[128][4];
                for (int i = 0; i < pal_sz; i++) {
                    if (inf_read_cpixel(cli, pal[i]) != 0) { ok = -1; break; }
                }
                if (ok != 0) break;
                int done = 0;
                while (done < tile_px) {
                    uint8_t idx_b = 0;
                    if (inf_read_u8(cli, &idx_b) != 0) { ok = -1; break; }
                    int run = 1;
                    int idx = (int)(idx_b & 0x7FU);
                    if (idx_b & 0x80U) {
                        if (inf_read_rle_len(cli, &run) != 0) { ok = -1; break; }
                    }
                    if (idx >= pal_sz || done + run > tile_px) { ok = -1; break; }
                    for (int k = 0; k < run; k++) {
                        fb_put_pixel(cli, tx + (done % tw), ty + (done / tw), pal[idx]);
                        done++;
                    }
                }
            } else {
                ok = -1;
            }
        }
    }
    pthread_mutex_unlock(&cli->fb_mu);
    return ok;
}

int phud_rfb_step(phud_rfb_client_t *cli) {
    if (!cli || cli->fd < 0) return -1;
    uint8_t msg_type = 0;
    if (sock_recv_all(cli->fd, &msg_type, 1) != 0) return -1;

    if (msg_type == 0) {
        /* FramebufferUpdate */
        uint8_t hdr[3];
        if (sock_recv_all(cli->fd, hdr, 3) != 0) return -1;
        uint16_t nrects = rd_u16(hdr + 1);
        for (uint16_t r = 0; r < nrects; r++) {
            uint8_t rhdr[12];
            if (sock_recv_all(cli->fd, rhdr, 12) != 0) return -1;
            int rx = (int)rd_u16(rhdr);
            int ry = (int)rd_u16(rhdr + 2);
            int rw = (int)rd_u16(rhdr + 4);
            int rh = (int)rd_u16(rhdr + 6);
            int32_t enc = (int32_t)rd_u32(rhdr + 8);

            if (enc == -223) {
                /* DesktopSize pseudo-encoding */
                if (rw > 0 && rh > 0 && rw <= 8192 && rh <= 8192) {
                    pthread_mutex_lock(&cli->fb_mu);
                    uint8_t *nfb = (uint8_t *)calloc((size_t)rw * (size_t)rh, 4);
                    if (nfb) {
                        free(cli->fb_bgra);
                        cli->fb_bgra = nfb;
                        cli->width = rw;
                        cli->height = rh;
                    }
                    pthread_mutex_unlock(&cli->fb_mu);
                }
                continue;
            }
            if (rw <= 0 || rh <= 0) continue;

            if (enc == 0) {
                /* Raw 32bpp */
                size_t row_bytes = (size_t)rw * 4U;
                uint8_t *row = (uint8_t *)malloc(row_bytes);
                if (!row) return -1;
                for (int y = 0; y < rh; y++) {
                    if (sock_recv_all(cli->fd, row, row_bytes) != 0) { free(row); return -1; }
                    for (int x = 0; x < rw; x++) row[x * 4 + 3] = 255;
                    pthread_mutex_lock(&cli->fb_mu);
                    if (ry + y < cli->height && rx < cli->width) {
                        int copy_w = (rx + rw <= cli->width) ? rw : (cli->width - rx);
                        if (copy_w > 0) {
                            memcpy(cli->fb_bgra + ((size_t)(ry + y) * (size_t)cli->width + (size_t)rx) * 4U,
                                   row, (size_t)copy_w * 4U);
                        }
                    }
                    pthread_mutex_unlock(&cli->fb_mu);
                }
                free(row);
            } else if (enc == 1) {
                /* CopyRect */
                uint8_t src_b[4];
                if (sock_recv_all(cli->fd, src_b, 4) != 0) return -1;
                int sx = (int)rd_u16(src_b);
                int sy = (int)rd_u16(src_b + 2);
                size_t tmp_sz = (size_t)rw * (size_t)rh * 4U;
                uint8_t *tmp = (uint8_t *)malloc(tmp_sz);
                if (!tmp) return -1;
                pthread_mutex_lock(&cli->fb_mu);
                for (int y = 0; y < rh; y++) {
                    if (sy + y >= 0 && sy + y < cli->height && sx >= 0 && sx + rw <= cli->width) {
                        memcpy(tmp + (size_t)y * (size_t)rw * 4U,
                               cli->fb_bgra + ((size_t)(sy + y) * (size_t)cli->width + (size_t)sx) * 4U,
                               (size_t)rw * 4U);
                    }
                }
                for (int y = 0; y < rh; y++) {
                    if (ry + y >= 0 && ry + y < cli->height && rx >= 0 && rx + rw <= cli->width) {
                        memcpy(cli->fb_bgra + ((size_t)(ry + y) * (size_t)cli->width + (size_t)rx) * 4U,
                               tmp + (size_t)y * (size_t)rw * 4U,
                               (size_t)rw * 4U);
                    }
                }
                pthread_mutex_unlock(&cli->fb_mu);
                free(tmp);
            } else if (enc == 6) {
                /* Zlib */
                uint8_t len_b[4];
                if (sock_recv_all(cli->fd, len_b, 4) != 0) return -1;
                uint32_t comp_len = rd_u32(len_b);
                if (comp_len > 32U * 1024U * 1024U) return -1;
                uint8_t *comp = (uint8_t *)malloc(comp_len > 0 ? comp_len : 1);
                if (!comp) return -1;
                if (comp_len > 0 && sock_recv_all(cli->fd, comp, comp_len) != 0) { free(comp); return -1; }
                int irc = inflate_chunk_into(&cli->zlib_raw, comp, comp_len, cli);
                free(comp);
                if (irc != 0 || cli->inflated_len < (size_t)rw * (size_t)rh * 4U) return -1;
                pthread_mutex_lock(&cli->fb_mu);
                for (int y = 0; y < rh; y++) {
                    uint8_t *src_row = cli->inflated_buf + (size_t)y * (size_t)rw * 4U;
                    for (int x = 0; x < rw; x++) src_row[x * 4 + 3] = 255;
                    if (ry + y < cli->height && rx < cli->width) {
                        int copy_w = (rx + rw <= cli->width) ? rw : (cli->width - rx);
                        if (copy_w > 0) {
                            memcpy(cli->fb_bgra + ((size_t)(ry + y) * (size_t)cli->width + (size_t)rx) * 4U,
                                   src_row, (size_t)copy_w * 4U);
                        }
                    }
                }
                pthread_mutex_unlock(&cli->fb_mu);
            } else if (enc == 16) {
                /* ZRLE */
                if (decode_zrle_rect(cli, rx, ry, rw, rh) != 0) return -1;
            } else {
                return -1;
            }
        }

        pthread_mutex_lock(&cli->fb_mu);
        cli->frame_seq++;
        int w = cli->width;
        int h = cli->height;
        pthread_mutex_unlock(&cli->fb_mu);

        /* Request next incremental update */
        uint8_t fur[10];
        fur[0] = 3; fur[1] = 1;
        wr_u16(fur + 2, 0); wr_u16(fur + 4, 0);
        wr_u16(fur + 6, (uint16_t)w); wr_u16(fur + 8, (uint16_t)h);
        pthread_mutex_lock(&cli->write_mu);
        if (cli->fd >= 0) (void)sock_send_all(cli->fd, fur, sizeof(fur));
        pthread_mutex_unlock(&cli->write_mu);
        return 1;
    } else if (msg_type == 1) {
        /* SetColourMapEntries */
        uint8_t hdr[5];
        if (sock_recv_all(cli->fd, hdr, 5) != 0) return -1;
        uint16_t ncol = rd_u16(hdr + 3);
        size_t skip = (size_t)ncol * 6U;
        uint8_t *tmp = (uint8_t *)malloc(skip > 0 ? skip : 1);
        if (!tmp) return -1;
        int ok = (skip == 0 || sock_recv_all(cli->fd, tmp, skip) == 0) ? 0 : -1;
        free(tmp);
        return ok;
    } else if (msg_type == 2) {
        /* Bell */
        return 0;
    } else if (msg_type == 3) {
        /* ServerCutText */
        uint8_t hdr[7];
        if (sock_recv_all(cli->fd, hdr, 7) != 0) return -1;
        uint32_t clen = rd_u32(hdr + 3);
        if (clen > 4U * 1024U * 1024U) return -1;
        if (clen > 0) {
            uint8_t *tmp = (uint8_t *)malloc(clen);
            if (!tmp) return -1;
            int ok = (sock_recv_all(cli->fd, tmp, clen) == 0) ? 0 : -1;
            free(tmp);
            if (ok != 0) return -1;
        }
        return 0;
    }
    return -1;
}

uint64_t phud_rfb_frame_seq(phud_rfb_client_t *cli) {
    if (!cli) return 0;
    pthread_mutex_lock(&cli->fb_mu);
    uint64_t s = cli->frame_seq;
    pthread_mutex_unlock(&cli->fb_mu);
    return s;
}

int phud_rfb_get_dimensions(phud_rfb_client_t *cli, int *out_w, int *out_h) {
    if (!cli) return -1;
    pthread_mutex_lock(&cli->fb_mu);
    int w = cli->width, h = cli->height;
    pthread_mutex_unlock(&cli->fb_mu);
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    return (w > 0 && h > 0) ? 0 : -1;
}

size_t phud_rfb_copy_bgra(
    phud_rfb_client_t *cli,
    uint8_t *dst_bgra,
    size_t dst_cap,
    int *out_w,
    int *out_h
) {
    if (!cli) return 0;
    pthread_mutex_lock(&cli->fb_mu);
    int w = cli->width;
    int h = cli->height;
    size_t req = (w > 0 && h > 0 && cli->fb_bgra) ? ((size_t)w * (size_t)h * 4U) : 0;
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (req > 0 && dst_bgra && dst_cap >= req) {
        memcpy(dst_bgra, cli->fb_bgra, req);
    }
    pthread_mutex_unlock(&cli->fb_mu);
    return req;
}

int phud_rfb_send_pointer(phud_rfb_client_t *cli, uint8_t button_mask, uint16_t x, uint16_t y) {
    if (!cli) return -1;
    uint8_t pkt[6];
    pkt[0] = 5;
    pkt[1] = button_mask;
    wr_u16(pkt + 2, x);
    wr_u16(pkt + 4, y);
    pthread_mutex_lock(&cli->write_mu);
    int rc = (cli->fd >= 0) ? sock_send_all(cli->fd, pkt, sizeof(pkt)) : -1;
    pthread_mutex_unlock(&cli->write_mu);
    return rc;
}

int phud_rfb_send_key(phud_rfb_client_t *cli, uint8_t down_flag, uint32_t keysym) {
    if (!cli) return -1;
    uint8_t pkt[8];
    pkt[0] = 4;
    pkt[1] = down_flag ? 1 : 0;
    pkt[2] = 0;
    pkt[3] = 0;
    wr_u32(pkt + 4, keysym);
    pthread_mutex_lock(&cli->write_mu);
    int rc = (cli->fd >= 0) ? sock_send_all(cli->fd, pkt, sizeof(pkt)) : -1;
    pthread_mutex_unlock(&cli->write_mu);
    return rc;
}

int phud_rfb_send_ascii_text(phud_rfb_client_t *cli, const char *ascii_str) {
    if (!cli || !ascii_str) return -1;
    for (const unsigned char *p = (const unsigned char *)ascii_str; *p; p++) {
        uint32_t ks = 0;
        if (*p == '\n' || *p == '\r') ks = 0xFF0DU;
        else if (*p == '\b') ks = 0xFF08U;
        else if (*p == '\t') ks = 0xFF09U;
        else if (*p >= 0x20U && *p <= 0x7EU) ks = (uint32_t)(*p);
        if (ks != 0) {
            if (phud_rfb_send_key(cli, 1, ks) != 0) return -1;
            if (phud_rfb_send_key(cli, 0, ks) != 0) return -1;
        }
    }
    return 0;
}

int phud_rfb_crypto_selftest(void) {
    /* 1. Verify MD5("abc") == 900150983cd24fb0d6963f7d28e17f72 */
    static const uint8_t exp_md5[16] = {
        0x90,0x01,0x50,0x98,0x3c,0xd2,0x4f,0xb0,0xd6,0x96,0x3f,0x7d,0x28,0xe1,0x7f,0x72
    };
    uint8_t got_md5[16];
    phud_md5((const uint8_t *)"abc", 3, got_md5);
    if (memcmp(got_md5, exp_md5, 16) != 0) return -1;

    /* 2. Verify FIPS-197 Appendix C.1 AES-128 test vector */
    static const uint8_t fips_key[16] = {
        0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f
    };
    static const uint8_t fips_pt[16] = {
        0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff
    };
    static const uint8_t fips_ct[16] = {
        0x69,0xc4,0xe0,0xd8,0x6a,0x7b,0x04,0x30,0xd8,0xcd,0xb7,0x80,0x70,0xb4,0xc5,0x5a
    };
    uint8_t got_ct[16];
    phud_aes128_ecb_encrypt_block(fips_key, fips_pt, got_ct);
    if (memcmp(got_ct, fips_ct, 16) != 0) return -2;

    /* 3. Verify BigInt Diffie-Hellman symmetry: (g^a mod p)^b == (g^b mod p)^a */
    uint8_t p[16] = {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xC9,0x0F,0xDA,0xA2,0x21,0x68,0xC2,0x35};
    uint8_t g[16] = {0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,2};
    uint8_t a[16] = {0x12,0x34,0x56,0x78,0x9A,0xBC,0xDE,0xF0,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x89};
    uint8_t b[16] = {0x77,0x66,0x55,0x44,0x33,0x22,0x11,0x00,0xFE,0xDC,0xBA,0x98,0x76,0x54,0x32,0x13};
    uint8_t pub_a[16], pub_b[16], sec_ab[16], sec_ba[16];
    be_mod_pow(pub_a, g, a, p, 16);
    be_mod_pow(pub_b, g, b, p, 16);
    be_mod_pow(sec_ab, pub_b, a, p, 16);
    be_mod_pow(sec_ba, pub_a, b, p, 16);
    if (memcmp(sec_ab, sec_ba, 16) != 0) return -3;
    return 0;
}
