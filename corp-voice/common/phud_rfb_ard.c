#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "phud_rfb_ard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

static void phud_rfb_secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0u) return;
#if defined(__STDC_LIB_EXT1__)
    (void)memset_s(ptr, len, 0, len);
#endif
    volatile unsigned char *vp = (volatile unsigned char *)ptr;
    while (len--) {
        *vp++ = 0u;
    }
#if defined(__GNUC__) || defined(__clang__)
    __asm__ __volatile__("" : : "r"(ptr) : "memory");
#endif
}

/* =========================================================================
 * 1. CSPRNG Helper (POSIX /dev/urandom available on macOS, iOS, and Linux)
 * ========================================================================= */
static int phud_random_bytes(uint8_t *buf, size_t len) {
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
    phud_rfb_secure_zero(buf, total);
    free(buf);
    uint32_t st[4] = {a0, b0, c0, d0};
    for (int i = 0; i < 4; i++) {
        out16[i * 4 + 0] = (uint8_t)(st[i] & 0xFFU);
        out16[i * 4 + 1] = (uint8_t)((st[i] >> 8) & 0xFFU);
        out16[i * 4 + 2] = (uint8_t)((st[i] >> 16) & 0xFFU);
        out16[i * 4 + 3] = (uint8_t)((st[i] >> 24) & 0xFFU);
    }
    phud_rfb_secure_zero(st, sizeof(st));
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
    phud_rfb_secure_zero(rk, sizeof(rk));
    phud_rfb_secure_zero(s, sizeof(s));
}

/* =========================================================================
 * 4. 32-bit Limb Montgomery BigInt Modular Exponentiation (up to 4096-bit DH)
 *    Reduces 2048-bit Apple ARD Diffie-Hellman from ~3.5s to < 1.5ms!
 * ========================================================================= */
#define PHUD_MAX_DH_BYTES 512
#define PHUD_MAX_DH_LIMBS (PHUD_MAX_DH_BYTES / 4)

static int limb_cmp(const uint32_t *a, const uint32_t *b, size_t k) {
    for (size_t i = k; i > 0; i--) {
        if (a[i - 1] != b[i - 1]) {
            return (a[i - 1] < b[i - 1]) ? -1 : 1;
        }
    }
    return 0;
}

static int limb_is_zero(const uint32_t *a, size_t k) {
    for (size_t i = 0; i < k; i++) {
        if (a[i] != 0) return 0;
    }
    return 1;
}

static void limb_sub_in_place(uint32_t *a, const uint32_t *b, size_t k) {
    uint64_t borrow = 0;
    for (size_t i = 0; i < k; i++) {
        uint64_t ai = (uint64_t)a[i];
        uint64_t bi = (uint64_t)b[i] + borrow;
        if (ai < bi) {
            a[i] = (uint32_t)((ai + (1ULL << 32)) - bi);
            borrow = 1;
        } else {
            a[i] = (uint32_t)(ai - bi);
            borrow = 0;
        }
    }
}

static void limb_add_mod(uint32_t *dst, const uint32_t *a, const uint32_t *b, const uint32_t *m, size_t k) {
    uint64_t carry = 0;
    for (size_t i = 0; i < k; i++) {
        uint64_t sum = (uint64_t)a[i] + (uint64_t)b[i] + carry;
        dst[i] = (uint32_t)sum;
        carry = sum >> 32;
    }
    if (carry || limb_cmp(dst, m, k) >= 0) {
        limb_sub_in_place(dst, m, k);
    }
}

static void limb_double_mod(uint32_t *a, const uint32_t *m, size_t k) {
    uint32_t carry = 0;
    for (size_t i = 0; i < k; i++) {
        uint32_t next_c = a[i] >> 31;
        a[i] = (a[i] << 1) | carry;
        carry = next_c;
    }
    if (carry || limb_cmp(a, m, k) >= 0) {
        limb_sub_in_place(a, m, k);
    }
}

static void be_to_limbs(const uint8_t *be, size_t n, uint32_t *limbs, size_t k) {
    memset(limbs, 0, k * sizeof(uint32_t));
    for (size_t i = 0; i < n; i++) {
        size_t rev = n - 1 - i;
        limbs[rev >> 2] |= ((uint32_t)be[i]) << ((rev & 3U) * 8U);
    }
}

static void limbs_to_be(const uint32_t *limbs, size_t k, uint8_t *be, size_t n) {
    memset(be, 0, n);
    for (size_t i = 0; i < n; i++) {
        size_t rev = n - 1 - i;
        size_t idx = rev >> 2;
        if (idx < k) {
            be[i] = (uint8_t)((limbs[idx] >> ((rev & 3U) * 8U)) & 0xFFU);
        }
    }
}

static size_t be_bit_length(const uint8_t *be, size_t n) {
    size_t i = 0;
    while (i < n && be[i] == 0) i++;
    if (i == n) return 0;
    uint8_t top = be[i];
    size_t top_bits = 0;
    while (top != 0) {
        top_bits++;
        top >>= 1;
    }
    return (n - 1 - i) * 8U + top_bits;
}

/* Validates ARD Type-30 Diffie-Hellman group & peer public key:
 * - key_len in [64, 512] bytes
 * - generator >= 2
 * - prime p is odd and >= 512 significant bits
 * - 1 < srv_pub < p - 1 (defeats confined small-subgroup / 0 / 1 / p-1 key-recovery attacks)
 */
static int phud_validate_ard_dh_params(
    uint16_t gen_u16,
    const uint8_t *prime,
    const uint8_t *srv_pub,
    size_t key_len
) {
    if (!prime || !srv_pub || key_len < 64U || key_len > PHUD_MAX_DH_BYTES) {
        return -1;
    }
    if (gen_u16 < 2U) {
        return -1;
    }
    if ((prime[key_len - 1U] & 1U) == 0U) {
        return -1;
    }
    if (be_bit_length(prime, key_len) < 512U) {
        return -1;
    }
    size_t k = (key_len + 3U) / 4U;
    uint32_t P[PHUD_MAX_DH_LIMBS];
    uint32_t S[PHUD_MAX_DH_LIMBS];
    uint32_t one[PHUD_MAX_DH_LIMBS];
    uint32_t p_minus_1[PHUD_MAX_DH_LIMBS];
    be_to_limbs(prime, key_len, P, k);
    be_to_limbs(srv_pub, key_len, S, k);
    memset(one, 0, k * sizeof(uint32_t));
    one[0] = 1U;
    memcpy(p_minus_1, P, k * sizeof(uint32_t));
    p_minus_1[0] &= ~1U; /* P is verified odd >= 512 bits, so P - 1 clears bit 0 */

    if (limb_cmp(S, one, k) <= 0 || limb_cmp(S, p_minus_1, k) >= 0) {
        return -1;
    }
    return 0;
}

/* Reduces x modulo m into rem (where m > 0), both k limbs. */
static void limb_reduce_mod(uint32_t *rem, const uint32_t *x, const uint32_t *m, size_t k) {
    if (limb_cmp(x, m, k) < 0) {
        memcpy(rem, x, k * sizeof(uint32_t));
        return;
    }
    memset(rem, 0, k * sizeof(uint32_t));
    for (size_t wi = k; wi > 0; wi--) {
        uint32_t w = x[wi - 1];
        for (int bit = 31; bit >= 0; bit--) {
            limb_double_mod(rem, m, k);
            if ((w >> bit) & 1U) {
                uint64_t c = 1;
                for (size_t j = 0; j < k && c; j++) {
                    uint64_t s = (uint64_t)rem[j] + c;
                    rem[j] = (uint32_t)s;
                    c = s >> 32;
                }
                if (c || limb_cmp(rem, m, k) >= 0) {
                    limb_sub_in_place(rem, m, k);
                }
            }
        }
    }
}

/* Constant-structure 32-bit word Montgomery multiplication: out = (x * y * R^-1) mod m, for odd m. */
static void limb_mont_mul(
    uint32_t *out,
    const uint32_t *x,
    const uint32_t *y,
    const uint32_t *m,
    size_t k,
    uint32_t m0_inv
) {
    uint32_t T[PHUD_MAX_DH_LIMBS + 2];
    memset(T, 0, (k + 2) * sizeof(uint32_t));
    for (size_t i = 0; i < k; i++) {
        uint64_t carry = 0;
        uint64_t xi = (uint64_t)x[i];
        for (size_t j = 0; j < k; j++) {
            uint64_t cur = (uint64_t)T[j] + xi * (uint64_t)y[j] + carry;
            T[j] = (uint32_t)cur;
            carry = cur >> 32;
        }
        uint64_t sum_k = (uint64_t)T[k] + carry;
        T[k] = (uint32_t)sum_k;
        T[k + 1] = (uint32_t)(sum_k >> 32);

        uint32_t u = T[0] * m0_inv;
        uint64_t mcarry = ((uint64_t)T[0] + (uint64_t)u * (uint64_t)m[0]) >> 32;
        for (size_t j = 1; j < k; j++) {
            uint64_t cur = (uint64_t)T[j] + (uint64_t)u * (uint64_t)m[j] + mcarry;
            T[j - 1] = (uint32_t)cur;
            mcarry = cur >> 32;
        }
        uint64_t top = (uint64_t)T[k] + mcarry;
        T[k - 1] = (uint32_t)top;
        T[k] = T[k + 1] + (uint32_t)(top >> 32);
        T[k + 1] = 0;
    }
    if (T[k] != 0 || limb_cmp(T, m, k) >= 0) {
        limb_sub_in_place(T, m, k);
    }
    memcpy(out, T, k * sizeof(uint32_t));
}

/* Fallback limb shift-add multiply for even modulus m (never hit on prime DH, kept for full generality). */
static void limb_mul_mod_even_fallback(
    uint32_t *out,
    const uint32_t *a,
    const uint32_t *b,
    const uint32_t *m,
    size_t k
) {
    uint32_t acc[PHUD_MAX_DH_LIMBS];
    memset(acc, 0, k * sizeof(uint32_t));
    for (size_t wi = k; wi > 0; wi--) {
        uint32_t bw = b[wi - 1];
        for (int bit = 31; bit >= 0; bit--) {
            limb_double_mod(acc, m, k);
            if ((bw >> bit) & 1U) {
                limb_add_mod(acc, acc, a, m, k);
            }
        }
    }
    memcpy(out, acc, k * sizeof(uint32_t));
}

/* Computes out = (base ^ exp) mod m, all fixed n-byte big-endian unsigned (m > 1). */
static void be_mod_pow(uint8_t *out, const uint8_t *base, const uint8_t *exp, const uint8_t *m, size_t n) {
    if (n == 0 || n > PHUD_MAX_DH_BYTES) return;
    size_t k = (n + 3U) / 4U;
    uint32_t M[PHUD_MAX_DH_LIMBS];
    uint32_t B_raw[PHUD_MAX_DH_LIMBS];
    uint32_t B[PHUD_MAX_DH_LIMBS];
    be_to_limbs(m, n, M, k);
    if (limb_is_zero(M, k)) {
        memset(out, 0, n);
        return;
    }
    be_to_limbs(base, n, B_raw, k);
    limb_reduce_mod(B, B_raw, M, k);

    /* Find first non-zero bit of exp so leading zeros cost 0 multiplications */
    size_t first_byte = 0;
    while (first_byte < n && exp[first_byte] == 0) first_byte++;
    if (first_byte == n) {
        /* exp == 0 -> 1 mod M */
        uint32_t one_raw[PHUD_MAX_DH_LIMBS];
        uint32_t one_red[PHUD_MAX_DH_LIMBS];
        memset(one_raw, 0, k * sizeof(uint32_t));
        one_raw[0] = 1U;
        limb_reduce_mod(one_red, one_raw, M, k);
        limbs_to_be(one_red, k, out, n);
        return;
    }

    if ((M[0] & 1U) == 1U) {
        /* Fast Montgomery path (always taken for odd ARD DH primes) */
        uint32_t inv = 1U;
        for (int i = 0; i < 5; i++) {
            inv *= (2U - M[0] * inv);
        }
        uint32_t m0_inv = 0U - inv;

        uint32_t acc[PHUD_MAX_DH_LIMBS];
        uint32_t base_mont[PHUD_MAX_DH_LIMBS];
        uint32_t one[PHUD_MAX_DH_LIMBS];
        memset(acc, 0, k * sizeof(uint32_t));
        memset(one, 0, k * sizeof(uint32_t));
        acc[0] = 1U;
        one[0] = 1U;
        memcpy(base_mont, B, k * sizeof(uint32_t));

        /* Map 1 -> R mod M and B -> B*R mod M where R = 2^(32*k) */
        size_t r_bits = k * 32U;
        for (size_t i = 0; i < r_bits; i++) {
            limb_double_mod(acc, M, k);
            limb_double_mod(base_mont, M, k);
        }

        for (size_t byte_i = first_byte; byte_i < n; byte_i++) {
            uint8_t ev = exp[byte_i];
            int start_bit = 7;
            if (byte_i == first_byte) {
                while (start_bit > 0 && ((ev >> start_bit) & 1U) == 0) start_bit--;
            }
            for (int bit = start_bit; bit >= 0; bit--) {
                if (byte_i == first_byte && bit == start_bit) {
                    /* First set bit: acc = base_mont */
                    memcpy(acc, base_mont, k * sizeof(uint32_t));
                } else {
                    limb_mont_mul(acc, acc, acc, M, k, m0_inv);
                    if ((ev >> bit) & 1U) {
                        limb_mont_mul(acc, acc, base_mont, M, k, m0_inv);
                    }
                }
            }
        }

        uint32_t res_limbs[PHUD_MAX_DH_LIMBS];
        limb_mont_mul(res_limbs, acc, one, M, k, m0_inv);
        limbs_to_be(res_limbs, k, out, n);
        phud_rfb_secure_zero(acc, sizeof(acc));
        phud_rfb_secure_zero(res_limbs, sizeof(res_limbs));
    } else {
        uint32_t res_limbs[PHUD_MAX_DH_LIMBS];
        memset(res_limbs, 0, k * sizeof(uint32_t));
        res_limbs[0] = 1U;
        for (size_t byte_i = first_byte; byte_i < n; byte_i++) {
            uint8_t ev = exp[byte_i];
            for (int bit = 7; bit >= 0; bit--) {
                limb_mul_mod_even_fallback(res_limbs, res_limbs, res_limbs, M, k);
                if ((ev >> bit) & 1U) {
                    limb_mul_mod_even_fallback(res_limbs, res_limbs, B, M, k);
                }
            }
        }
        limbs_to_be(res_limbs, k, out, n);
        phud_rfb_secure_zero(res_limbs, sizeof(res_limbs));
    }
}

/* =========================================================================
 * 5. RFB 3.8 / Apple ARD Client Implementation
 * ========================================================================= */
struct phud_rfb_client {
    int fd;
    atomic_int active_fd;
    int closed;
    atomic_int closed_flag;
    pthread_mutex_t write_mu;
    pthread_mutex_t fb_mu;
    int width;
    int height;
    int wire_bpp;
    int continuous_active;
    int lease_only;
    uint8_t *fb_bgra;
    uint64_t frame_seq;
    int server_cursor_x;
    int server_cursor_y;
    uint64_t server_cursor_seq;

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
        if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc < 0 && errno == EINPROGRESS) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr;
            do {
                pr = poll(&pfd, 1, timeout_ms);
            } while (pr < 0 && errno == EINTR);
            if (pr > 0 && (pfd.revents & (POLLOUT | POLLERR | POLLHUP))) {
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) {
                    rc = 0;
                }
            }
        }
        if (rc == 0) {
            if (flags >= 0) (void)fcntl(fd, F_SETFL, flags);
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            int rcv_buf = 2 * 1024 * 1024;
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv_buf, sizeof(rcv_buf));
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
    if (key_len < 64U || key_len > PHUD_MAX_DH_BYTES) {
        set_err(err_buf, err_cap, "不支持或过弱的 ARD DH 密钥长度");
        return -1;
    }

    uint8_t prime[PHUD_MAX_DH_BYTES];
    uint8_t srv_pub[PHUD_MAX_DH_BYTES];
    if (sock_recv_all(fd, prime, key_len) != 0 || sock_recv_all(fd, srv_pub, key_len) != 0) {
        set_err(err_buf, err_cap, "读取 ARD DH 参数中断");
        return -1;
    }
    if (phud_validate_ard_dh_params(gen_u16, prime, srv_pub, key_len) != 0) {
        set_err(err_buf, err_cap, "拒绝不安全的 ARD DH 素数或服务端公钥");
        return -1;
    }

    uint8_t gen_be[PHUD_MAX_DH_BYTES];
    uint8_t priv_be[PHUD_MAX_DH_BYTES];
    uint8_t cli_pub[PHUD_MAX_DH_BYTES];
    uint8_t shared_sec[PHUD_MAX_DH_BYTES];
    uint8_t aes_key[16];
    uint8_t creds_plain[128];
    uint8_t creds_enc[128];
    int ret = -1;

    memset(gen_be, 0, key_len);
    gen_be[key_len - 2] = (uint8_t)((gen_u16 >> 8) & 0xFFU);
    gen_be[key_len - 1] = (uint8_t)(gen_u16 & 0xFFU);

    if (phud_random_bytes(priv_be, key_len) != 0) {
        set_err(err_buf, err_cap, "生成随机密钥失败");
        goto cleanup;
    }
    priv_be[0] &= 0x7FU;
    priv_be[0] |= 0x40U;
    priv_be[key_len - 1] |= 0x01U;

    be_mod_pow(cli_pub, gen_be, priv_be, prime, key_len);
    be_mod_pow(shared_sec, srv_pub, priv_be, prime, key_len);

    /* Reject degenerate shared secret (<= 1 or >= p - 1) */
    if (phud_validate_ard_dh_params(gen_u16, prime, shared_sec, key_len) != 0) {
        set_err(err_buf, err_cap, "ARD DH 共享密钥校验未通过");
        goto cleanup;
    }

    phud_md5(shared_sec, key_len, aes_key);

    if (phud_random_bytes(creds_plain, sizeof(creds_plain)) != 0) {
        set_err(err_buf, err_cap, "生成随机填充失败");
        goto cleanup;
    }
    {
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
    }

    for (int blk = 0; blk < 8; blk++) {
        phud_aes128_ecb_encrypt_block(aes_key, creds_plain + blk * 16, creds_enc + blk * 16);
    }

    if (sock_send_all(fd, creds_enc, 128) != 0 || sock_send_all(fd, cli_pub, key_len) != 0) {
        set_err(err_buf, err_cap, "发送 ARD 认证包失败");
        goto cleanup;
    }
    ret = 0;

cleanup:
    phud_rfb_secure_zero(priv_be, sizeof(priv_be));
    phud_rfb_secure_zero(shared_sec, sizeof(shared_sec));
    phud_rfb_secure_zero(aes_key, sizeof(aes_key));
    phud_rfb_secure_zero(creds_plain, sizeof(creds_plain));
    return ret;
}

phud_rfb_client_t *phud_rfb_create(void) {
    phud_rfb_client_t *cli = (phud_rfb_client_t *)calloc(1, sizeof(phud_rfb_client_t));
    if (!cli) return NULL;
    cli->fd = -1;
    atomic_init(&cli->active_fd, -1);
    cli->closed = 1;
    atomic_init(&cli->closed_flag, 1);
    pthread_mutex_init(&cli->write_mu, NULL);
    pthread_mutex_init(&cli->fb_mu, NULL);
    return cli;
}

/* Lock-free non-blocking cancellation signal: sets atomic closed_flag and issues shutdown(SHUT_RDWR)
 * on active_fd BEFORE acquiring write_mu, waking both blocked recv() and blocked send() immediately
 * without waiting on write_mu or closing the descriptor! */
void phud_rfb_request_cancel(phud_rfb_client_t *cli);
void phud_rfb_request_cancel(phud_rfb_client_t *cli) {
    if (!cli) return;
    atomic_store_explicit(&cli->closed_flag, 1, memory_order_release);
    int fast_fd = atomic_load_explicit(&cli->active_fd, memory_order_acquire);
    if (fast_fd >= 0) {
        (void)shutdown(fast_fd, SHUT_RDWR);
    }
}

/* Thread-safe cancellation: wakes blocking recv/send via lock-free phud_rfb_request_cancel first, then seals write_mu
 * WITHOUT closing fd (prevents fd reuse races) or calling inflateEnd while phud_rfb_step may still be inflating! */
void phud_rfb_close(phud_rfb_client_t *cli) {
    if (!cli) return;
    phud_rfb_request_cancel(cli);
    pthread_mutex_lock(&cli->write_mu);
    cli->closed = 1;
    if (cli->fd >= 0) {
        (void)shutdown(cli->fd, SHUT_RDWR);
    }
    pthread_mutex_unlock(&cli->write_mu);
}

/* Quiescent resource release: called ONLY from phud_rfb_destroy or phud_rfb_connect_ex reset when no stream/close lease is active. */
static void rfb_release_session_resources_unshared(phud_rfb_client_t *cli) {
    if (!cli) return;
    atomic_store_explicit(&cli->closed_flag, 1, memory_order_release);
    atomic_store_explicit(&cli->active_fd, -1, memory_order_release);
    pthread_mutex_lock(&cli->write_mu);
    cli->closed = 1;
    int fd = cli->fd;
    cli->fd = -1;
    pthread_mutex_unlock(&cli->write_mu);
    if (fd >= 0) {
        (void)shutdown(fd, SHUT_RDWR);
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
    rfb_release_session_resources_unshared(cli);
    pthread_mutex_lock(&cli->fb_mu);
    free(cli->fb_bgra);
    cli->fb_bgra = NULL;
    pthread_mutex_unlock(&cli->fb_mu);
    free(cli->inflated_buf);
    cli->inflated_buf = NULL;
    pthread_mutex_destroy(&cli->write_mu);
    pthread_mutex_destroy(&cli->fb_mu);
    free(cli);
}

static int phud_rfb_connect_internal(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    int prefer_16bpp,
    int connect_timeout_ms,
    int lease_only,
    char *err_buf,
    size_t err_cap
) {
    if (!cli || !host || !host[0]) {
        set_err(err_buf, err_cap, "无效的主机地址");
        return -1;
    }
    rfb_release_session_resources_unshared(cli);

    int tmo = (connect_timeout_ms > 200) ? connect_timeout_ms : 2800;
    int fd = connect_tcp_with_timeout(host, port ? port : 5900, tmo);
    if (fd < 0) {
        set_err(err_buf, err_cap, "无法连接电脑 5900 屏幕共享端口（请确认电脑已开启屏幕共享且手机已开飞连）");
        return -1;
    }

    struct timeval hs_tv;
    hs_tv.tv_sec = 6;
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
    cli->wire_bpp = prefer_16bpp ? 16 : 32;
    cli->continuous_active = 0;
    cli->lease_only = lease_only ? 1 : 0;
    cli->fb_bgra = lease_only ? NULL : (uint8_t *)calloc((size_t)w * (size_t)h, 4);
    cli->frame_seq = 0;
    cli->server_cursor_x = w / 2;
    cli->server_cursor_y = h / 2;
    cli->server_cursor_seq = 0;
    pthread_mutex_unlock(&cli->fb_mu);
    if (!lease_only && !cli->fb_bgra) {
        close(fd);
        set_err(err_buf, err_cap, "分配桌面画布内存失败");
        return -1;
    }

    memset(&cli->zlib_raw, 0, sizeof(cli->zlib_raw));
    if (inflateInit(&cli->zlib_raw) != Z_OK) {
        close(fd);
        set_err(err_buf, err_cap, "初始化 zlib 失败");
        return -1;
    }
    cli->zlib_raw_inited = 1;

    memset(&cli->zlib_zrle, 0, sizeof(cli->zlib_zrle));
    if (inflateInit(&cli->zlib_zrle) != Z_OK) {
        inflateEnd(&cli->zlib_raw);
        cli->zlib_raw_inited = 0;
        close(fd);
        set_err(err_buf, err_cap, "初始化 ZRLE zlib 失败");
        return -1;
    }
    cli->zlib_zrle_inited = 1;

    /* Socket timeouts: bounded 1.5s in lease_only mode (instant 0ms wakeup on shutdown(SHUT_RDWR)), 60s for full VNC viewer */
    struct timeval st_tv;
    if (lease_only) {
        st_tv.tv_sec = 1;
        st_tv.tv_usec = 500000;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &st_tv, sizeof(st_tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &st_tv, sizeof(st_tv));
    } else {
        st_tv.tv_sec = 60;
        st_tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &st_tv, sizeof(st_tv));
    }

    pthread_mutex_lock(&cli->write_mu);
    cli->fd = fd;
    cli->closed = 0;
    atomic_store_explicit(&cli->active_fd, fd, memory_order_release);
    atomic_store_explicit(&cli->closed_flag, 0, memory_order_release);
    pthread_mutex_unlock(&cli->write_mu);

    /* SetPixelFormat: either 16bpp RGB555 (native macOS Quartz fast 16-bit) or 32bpp TrueColor BGRA */
    uint8_t spf[20];
    memset(spf, 0, sizeof(spf));
    if (prefer_16bpp) {
        spf[4] = 16; /* bits_per_pixel */
        spf[5] = 15; /* depth = 15 (RGB555) */
        spf[6] = 0;  /* little-endian */
        spf[7] = 1;  /* true-color */
        wr_u16(spf + 8, 31);
        wr_u16(spf + 10, 31);
        wr_u16(spf + 12, 31);
        spf[14] = 10; /* red_shift */
        spf[15] = 5;  /* green_shift */
        spf[16] = 0;  /* blue_shift */
    } else {
        spf[4] = 32;
        spf[5] = 24;
        spf[6] = 0;
        spf[7] = 1;
        wr_u16(spf + 8, 255);
        wr_u16(spf + 10, 255);
        wr_u16(spf + 12, 255);
        spf[14] = 16;
        spf[15] = 8;
        spf[16] = 0;
    }

    int send_ok = -1;
    if (lease_only) {
        /* Lease-only mode: omit ContinuousUpdates (-313) so screensharingd never streams unsolicited frames,
         * and send a single 1x1 bootstrap FramebufferUpdateRequest so loginwindow/ScreensharingAgent binds the console session. */
        uint8_t enc_lease[4 + 2 * 4];
        enc_lease[0] = 2; enc_lease[1] = 0; wr_u16(enc_lease + 2, 2);
        wr_u32(enc_lease + 4, 0U);                 /* Raw(0) */
        wr_u32(enc_lease + 8, (uint32_t)(-223));   /* DesktopSize(-223) */

        uint8_t fur_min[10];
        fur_min[0] = 3; fur_min[1] = 0;
        wr_u16(fur_min + 2, 0); wr_u16(fur_min + 4, 0);
        wr_u16(fur_min + 6, 1); wr_u16(fur_min + 8, 1);

        uint8_t lease_batch[sizeof(spf) + sizeof(enc_lease) + sizeof(fur_min)];
        memcpy(lease_batch, spf, sizeof(spf));
        memcpy(lease_batch + sizeof(spf), enc_lease, sizeof(enc_lease));
        memcpy(lease_batch + sizeof(spf) + sizeof(enc_lease), fur_min, sizeof(fur_min));

        pthread_mutex_lock(&cli->write_mu);
        send_ok = (!cli->closed && cli->fd >= 0) ? sock_send_all(cli->fd, lease_batch, sizeof(lease_batch)) : -1;
        pthread_mutex_unlock(&cli->write_mu);
    } else {
        /* SetEncodings: ZRLE(16), Zlib(6), CopyRect(1), Raw(0), DesktopSize(-223), PointerPos(-232), ContinuousUpdates(-313) */
        uint8_t enc[4 + 7 * 4];
        enc[0] = 2; enc[1] = 0; wr_u16(enc + 2, 7);
        wr_u32(enc + 4, 16U);
        wr_u32(enc + 8, 6U);
        wr_u32(enc + 12, 1U);
        wr_u32(enc + 16, 0U);
        wr_u32(enc + 20, (uint32_t)(-223));
        wr_u32(enc + 24, (uint32_t)(-232));
        wr_u32(enc + 28, (uint32_t)(-313));

        /* Initial full FramebufferUpdateRequest (incremental = 0) */
        uint8_t fur[10];
        fur[0] = 3; fur[1] = 0;
        wr_u16(fur + 2, 0); wr_u16(fur + 4, 0);
        wr_u16(fur + 6, (uint16_t)w); wr_u16(fur + 8, (uint16_t)h);

        /* Combine SPF + SetEncodings + Initial FUR into one atomic TCP write (1 packet, zero Nagle/syscall split) */
        uint8_t init_batch[sizeof(spf) + sizeof(enc) + sizeof(fur)];
        memcpy(init_batch, spf, sizeof(spf));
        memcpy(init_batch + sizeof(spf), enc, sizeof(enc));
        memcpy(init_batch + sizeof(spf) + sizeof(enc), fur, sizeof(fur));

        pthread_mutex_lock(&cli->write_mu);
        send_ok = (!cli->closed && cli->fd >= 0) ? sock_send_all(cli->fd, init_batch, sizeof(init_batch)) : -1;
        pthread_mutex_unlock(&cli->write_mu);
    }
    if (send_ok != 0) {
        rfb_release_session_resources_unshared(cli);
        set_err(err_buf, err_cap, "初始化桌面编码请求失败");
        return -1;
    }
    return 0;
}

int phud_rfb_connect_ex(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    int prefer_16bpp,
    int connect_timeout_ms,
    char *err_buf,
    size_t err_cap
) {
    return phud_rfb_connect_internal(cli, host, port, username, password, prefer_16bpp, connect_timeout_ms, 0, err_buf, err_cap);
}

int phud_rfb_connect_unlock_lease(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    int connect_timeout_ms,
    char *err_buf,
    size_t err_cap
) {
    return phud_rfb_connect_internal(cli, host, port, username, password, 1, connect_timeout_ms, 1, err_buf, err_cap);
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
    return phud_rfb_connect_ex(cli, host, port, username, password, 0, 2800, err_buf, err_cap);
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

    for (;;) {
        if (cli->inflated_len + 131072 > cli->inflated_cap) {
            size_t new_cap = cli->inflated_cap * 2;
            if (new_cap < cli->inflated_len + 262144) new_cap = cli->inflated_len + 262144;
            if (new_cap > 96U * 1024U * 1024U) return -1;
            uint8_t *nb = (uint8_t *)realloc(cli->inflated_buf, new_cap);
            if (!nb) return -1;
            cli->inflated_buf = nb;
            cli->inflated_cap = new_cap;
        }
        uInt space = (uInt)(cli->inflated_cap - cli->inflated_len);
        zs->next_out = cli->inflated_buf + cli->inflated_len;
        zs->avail_out = space;
        int ret = inflate(zs, Z_SYNC_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END && ret != Z_BUF_ERROR) {
            return -1;
        }
        size_t produced = (size_t)(space - zs->avail_out);
        cli->inflated_len += produced;
        if (ret == Z_STREAM_END) {
            break;
        }
        /* Stop only when all input is consumed AND zlib did not fill the output buffer */
        if (zs->avail_in == 0 && zs->avail_out > 0) {
            break;
        }
        if (produced == 0 && zs->avail_in == 0) {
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

static inline uint32_t rgb555_to_bgra32(uint16_t v) {
    uint32_t r5 = (v >> 10) & 0x1FU;
    uint32_t g5 = (v >> 5) & 0x1FU;
    uint32_t b5 = v & 0x1FU;
    uint32_t r8 = (r5 << 3) | (r5 >> 2);
    uint32_t g8 = (g5 << 3) | (g5 >> 2);
    uint32_t b8 = (b5 << 3) | (b5 >> 2);
    return b8 | (g8 << 8) | (r8 << 16) | 0xFF000000U;
}

static inline void write_bgra32_le(uint8_t *dst4, uint32_t bgra32) {
    dst4[0] = (uint8_t)(bgra32 & 0xFFU);
    dst4[1] = (uint8_t)((bgra32 >> 8) & 0xFFU);
    dst4[2] = (uint8_t)((bgra32 >> 16) & 0xFFU);
    dst4[3] = 255;
}

/* CPIXEL: 2 bytes little-endian RGB555 in 16bpp mode; 3 bytes [B, G, R] in 32bpp mode */
static inline int inf_read_cpixel32(phud_rfb_client_t *cli, uint32_t *out_bgra32) {
    if (cli->wire_bpp == 16) {
        if (cli->inflated_pos + 2 > cli->inflated_len) return -1;
        uint16_t v = (uint16_t)cli->inflated_buf[cli->inflated_pos] |
                     ((uint16_t)cli->inflated_buf[cli->inflated_pos + 1] << 8);
        cli->inflated_pos += 2;
        *out_bgra32 = rgb555_to_bgra32(v);
        return 0;
    }
    if (cli->inflated_pos + 3 > cli->inflated_len) return -1;
    uint32_t b = cli->inflated_buf[cli->inflated_pos++];
    uint32_t g = cli->inflated_buf[cli->inflated_pos++];
    uint32_t r = cli->inflated_buf[cli->inflated_pos++];
    *out_bgra32 = b | (g << 8) | (r << 16) | 0xFF000000U;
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

static inline void fb_put_pixel32(phud_rfb_client_t *cli, int x, int y, uint32_t bgra32) {
    if ((unsigned)x >= (unsigned)cli->width || (unsigned)y >= (unsigned)cli->height) return;
    size_t idx = ((size_t)y * (size_t)cli->width + (size_t)x) * 4U;
    write_bgra32_le(cli->fb_bgra + idx, bgra32);
}

static int decode_zrle_rect(phud_rfb_client_t *cli, int fd, int rx, int ry, int rw, int rh) {
    uint8_t len_b[4];
    if (sock_recv_all(fd, len_b, 4) != 0) return -1;
    uint32_t comp_len = rd_u32(len_b);
    if (comp_len > 32U * 1024U * 1024U) return -1;
    uint8_t *comp = (uint8_t *)malloc(comp_len > 0 ? comp_len : 1);
    if (!comp) return -1;
    if (comp_len > 0 && sock_recv_all(fd, comp, comp_len) != 0) {
        free(comp);
        return -1;
    }
    int inf_rc = inflate_chunk_into(&cli->zlib_zrle, comp, comp_len, cli);
    free(comp);
    if (inf_rc != 0) return -1;

    pthread_mutex_lock(&cli->fb_mu);
    int fb_w = cli->width;
    int fb_h = cli->height;
    int ok = 0;
    for (int ty = ry; ty < ry + rh && ok == 0; ty += 64) {
        int th = (ty + 64 <= ry + rh) ? 64 : (ry + rh - ty);
        for (int tx = rx; tx < rx + rw && ok == 0; tx += 64) {
            int tw = (tx + 64 <= rx + rw) ? 64 : (rx + rw - tx);
            int tile_px = tw * th;
            uint8_t sub = 0;
            if (inf_read_u8(cli, &sub) != 0) { ok = -1; break; }

            if (sub == 0) {
                uint32_t px = 0;
                for (int py = 0; py < th; py++) {
                    int dy = ty + py;
                    if ((unsigned)dy < (unsigned)fb_h && tx >= 0 && tx + tw <= fb_w) {
                        uint8_t *row_ptr = cli->fb_bgra + ((size_t)dy * (size_t)fb_w + (size_t)tx) * 4U;
                        for (int px_x = 0; px_x < tw; px_x++) {
                            if (inf_read_cpixel32(cli, &px) != 0) { ok = -1; break; }
                            write_bgra32_le(row_ptr + (size_t)px_x * 4U, px);
                        }
                    } else {
                        for (int px_x = 0; px_x < tw; px_x++) {
                            if (inf_read_cpixel32(cli, &px) != 0) { ok = -1; break; }
                            fb_put_pixel32(cli, tx + px_x, dy, px);
                        }
                    }
                    if (ok != 0) break;
                }
            } else if (sub == 1) {
                uint32_t px = 0;
                if (inf_read_cpixel32(cli, &px) != 0) { ok = -1; break; }
                int c_tw = (tx >= 0 && tx + tw <= fb_w) ? tw : -1;
                for (int py = 0; py < th; py++) {
                    int dy = ty + py;
                    if (c_tw > 0 && (unsigned)dy < (unsigned)fb_h) {
                        uint8_t *row_ptr = cli->fb_bgra + ((size_t)dy * (size_t)fb_w + (size_t)tx) * 4U;
                        for (int px_x = 0; px_x < tw; px_x++) {
                            write_bgra32_le(row_ptr + (size_t)px_x * 4U, px);
                        }
                    } else {
                        for (int px_x = 0; px_x < tw; px_x++) {
                            fb_put_pixel32(cli, tx + px_x, dy, px);
                        }
                    }
                }
            } else if (sub >= 2 && sub <= 16) {
                int pal_sz = (int)sub;
                uint32_t pal[16];
                for (int i = 0; i < pal_sz; i++) {
                    if (inf_read_cpixel32(cli, &pal[i]) != 0) { ok = -1; break; }
                }
                if (ok != 0) break;
                int bpp = (pal_sz <= 2) ? 1 : ((pal_sz <= 4) ? 2 : 4);
                uint8_t mask = (uint8_t)((1 << bpp) - 1);
                for (int py = 0; py < th; py++) {
                    uint8_t cur_byte = 0;
                    int shift = -1;
                    int dy = ty + py;
                    uint8_t *row_ptr = ((unsigned)dy < (unsigned)fb_h && tx >= 0 && tx + tw <= fb_w)
                        ? (cli->fb_bgra + ((size_t)dy * (size_t)fb_w + (size_t)tx) * 4U)
                        : NULL;
                    for (int px_x = 0; px_x < tw; px_x++) {
                        if (shift < 0) {
                            if (inf_read_u8(cli, &cur_byte) != 0) { ok = -1; break; }
                            shift = 8 - bpp;
                        }
                        int idx = (cur_byte >> shift) & mask;
                        shift -= bpp;
                        if (idx >= pal_sz) { ok = -1; break; }
                        if (row_ptr) {
                            write_bgra32_le(row_ptr + (size_t)px_x * 4U, pal[idx]);
                        } else {
                            fb_put_pixel32(cli, tx + px_x, dy, pal[idx]);
                        }
                    }
                    if (ok != 0) break;
                }
            } else if (sub == 128) {
                int done = 0;
                while (done < tile_px) {
                    uint32_t px = 0;
                    int run = 0;
                    if (inf_read_cpixel32(cli, &px) != 0 || inf_read_rle_len(cli, &run) != 0) { ok = -1; break; }
                    if (done + run > tile_px) { ok = -1; break; }
                    for (int k = 0; k < run; k++) {
                        fb_put_pixel32(cli, tx + (done % tw), ty + (done / tw), px);
                        done++;
                    }
                }
            } else if (sub >= 129) {
                int pal_sz = (int)sub - 128;
                if (pal_sz > 127) { ok = -1; break; }
                uint32_t pal[128];
                for (int i = 0; i < pal_sz; i++) {
                    if (inf_read_cpixel32(cli, &pal[i]) != 0) { ok = -1; break; }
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
                    uint32_t px = pal[idx];
                    for (int k = 0; k < run; k++) {
                        fb_put_pixel32(cli, tx + (done % tw), ty + (done / tw), px);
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

int phud_rfb_request_update(phud_rfb_client_t *cli, uint8_t incremental) {
    if (!cli) return -1;
    if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    pthread_mutex_lock(&cli->fb_mu);
    int w = cli->width;
    int h = cli->height;
    int cont = cli->continuous_active;
    pthread_mutex_unlock(&cli->fb_mu);
    if (w <= 0 || h <= 0) return -1;
    if (cont && incremental) return 0;

    uint8_t fur[10];
    fur[0] = 3;
    fur[1] = incremental ? 1 : 0;
    wr_u16(fur + 2, 0);
    wr_u16(fur + 4, 0);
    wr_u16(fur + 6, (uint16_t)w);
    wr_u16(fur + 8, (uint16_t)h);

    pthread_mutex_lock(&cli->write_mu);
    int rc = (!cli->closed && cli->fd >= 0) ? sock_send_all(cli->fd, fur, sizeof(fur)) : -1;
    pthread_mutex_unlock(&cli->write_mu);
    return rc;
}

int phud_rfb_has_pending_data(phud_rfb_client_t *cli) {
    if (!cli) return 0;
    if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return 0;
    pthread_mutex_lock(&cli->write_mu);
    int fd = cli->closed ? -1 : cli->fd;
    pthread_mutex_unlock(&cli->write_mu);
    if (fd < 0) return 0;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, 0);
    return (pr > 0 && (pfd.revents & POLLIN)) ? 1 : 0;
}

int phud_rfb_step(phud_rfb_client_t *cli) {
    if (!cli || atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    int fd = atomic_load_explicit(&cli->active_fd, memory_order_acquire);
    if (fd < 0) return -1;
    uint8_t msg_type = 0;
    if (sock_recv_all(fd, &msg_type, 1) != 0) return -1;

    if (msg_type == 0) {
        /* FramebufferUpdate */
        uint8_t hdr[3];
        if (sock_recv_all(fd, hdr, 3) != 0) return -1;
        uint16_t nrects = rd_u16(hdr + 1);

        pthread_mutex_lock(&cli->fb_mu);
        int is_lease_only = cli->lease_only;
        pthread_mutex_unlock(&cli->fb_mu);

        /* Pipeline the next incremental FramebufferUpdateRequest ONLY for active desktop viewers (NEVER in lease_only mode!). */
        if (!is_lease_only) {
            (void)phud_rfb_request_update(cli, 1);
        }

        int resized = 0;
        int had_pixel_rect = 0;
        int had_pointer_pos = 0;
        for (uint16_t r = 0; r < nrects; r++) {
            uint8_t rhdr[12];
            if (sock_recv_all(fd, rhdr, 12) != 0) return -1;
            int rx = (int)rd_u16(rhdr);
            int ry = (int)rd_u16(rhdr + 2);
            int rw = (int)rd_u16(rhdr + 4);
            int rh = (int)rd_u16(rhdr + 6);
            int32_t enc = (int32_t)rd_u32(rhdr + 8);

            if (enc == -223) {
                /* DesktopSize pseudo-encoding */
                if (rw > 0 && rh > 0 && rw <= 8192 && rh <= 8192) {
                    pthread_mutex_lock(&cli->fb_mu);
                    if (cli->lease_only) {
                        cli->width = rw;
                        cli->height = rh;
                    } else {
                        uint8_t *nfb = (uint8_t *)calloc((size_t)rw * (size_t)rh, 4);
                        if (nfb) {
                            free(cli->fb_bgra);
                            cli->fb_bgra = nfb;
                            cli->width = rw;
                            cli->height = rh;
                            resized = 1;
                            had_pixel_rect = 1;
                        }
                    }
                    pthread_mutex_unlock(&cli->fb_mu);
                }
                continue;
            }
            if (enc == -232) {
                /* PointerPos pseudo-encoding: 0 payload bytes, server cursor at (rx, ry) */
                pthread_mutex_lock(&cli->fb_mu);
                int cw = cli->width > 0 ? cli->width : 1;
                int ch = cli->height > 0 ? cli->height : 1;
                int cx = (rx < 0) ? 0 : ((rx >= cw) ? (cw - 1) : rx);
                int cy = (ry < 0) ? 0 : ((ry >= ch) ? (ch - 1) : ry);
                cli->server_cursor_x = cx;
                cli->server_cursor_y = cy;
                cli->server_cursor_seq++;
                pthread_mutex_unlock(&cli->fb_mu);
                had_pointer_pos = 1;
                continue;
            }
            if (rw <= 0 || rh <= 0) continue;
            had_pixel_rect = 1;

            if (enc == 0) {
                /* Raw (16bpp RGB555 or 32bpp BGRA) */
                size_t px_bytes = (cli->wire_bpp == 16) ? 2U : 4U;
                size_t row_bytes = (size_t)rw * px_bytes;
                uint8_t *row = (uint8_t *)calloc((size_t)rw, px_bytes);
                if (!row) return -1;
                for (int y = 0; y < rh; y++) {
                    if (sock_recv_all(fd, row, row_bytes) != 0) { free(row); return -1; }
                    pthread_mutex_lock(&cli->fb_mu);
                    if (cli->fb_bgra && ry + y >= 0 && ry + y < cli->height && rx >= 0 && rx < cli->width) {
                        int copy_w = (rx + rw <= cli->width) ? rw : (cli->width - rx);
                        if (copy_w > 0) {
                            uint8_t *dst_row = cli->fb_bgra + ((size_t)(ry + y) * (size_t)cli->width + (size_t)rx) * 4U;
                            if (cli->wire_bpp == 16) {
                                for (int x = 0; x < copy_w; x++) {
                                    uint16_t v = (uint16_t)row[x * 2] | ((uint16_t)row[x * 2 + 1] << 8);
                                    write_bgra32_le(dst_row + (size_t)x * 4U, rgb555_to_bgra32(v));
                                }
                            } else {
                                for (int x = 0; x < copy_w; x++) row[x * 4 + 3] = 255;
                                memcpy(dst_row, row, (size_t)copy_w * 4U);
                            }
                        }
                    }
                    pthread_mutex_unlock(&cli->fb_mu);
                }
                free(row);
            } else if (enc == 1) {
                /* CopyRect: strictly clip source & destination to [0, fb_w) x [0, fb_h) and use calloc */
                uint8_t src_b[4];
                if (sock_recv_all(fd, src_b, 4) != 0) return -1;
                int sx = (int)rd_u16(src_b);
                int sy = (int)rd_u16(src_b + 2);
                pthread_mutex_lock(&cli->fb_mu);
                int fb_w = cli->width;
                int fb_h = cli->height;
                if (cli->fb_bgra && fb_w > 0 && fb_h > 0 &&
                    rx >= 0 && ry >= 0 && sx >= 0 && sy >= 0 &&
                    rx < fb_w && ry < fb_h && sx < fb_w && sy < fb_h) {
                    int cw = rw;
                    if (rx + cw > fb_w) cw = fb_w - rx;
                    if (sx + cw > fb_w) cw = fb_w - sx;
                    int ch = rh;
                    if (ry + ch > fb_h) ch = fb_h - ry;
                    if (sy + ch > fb_h) ch = fb_h - sy;
                    if (cw > 0 && ch > 0) {
                        uint8_t *tmp = (uint8_t *)calloc((size_t)cw * (size_t)ch, 4U);
                        if (!tmp) {
                            pthread_mutex_unlock(&cli->fb_mu);
                            return -1;
                        }
                        for (int y = 0; y < ch; y++) {
                            memcpy(tmp + (size_t)y * (size_t)cw * 4U,
                                   cli->fb_bgra + ((size_t)(sy + y) * (size_t)fb_w + (size_t)sx) * 4U,
                                   (size_t)cw * 4U);
                        }
                        for (int y = 0; y < ch; y++) {
                            memcpy(cli->fb_bgra + ((size_t)(ry + y) * (size_t)fb_w + (size_t)rx) * 4U,
                                   tmp + (size_t)y * (size_t)cw * 4U,
                                   (size_t)cw * 4U);
                        }
                        free(tmp);
                    }
                }
                pthread_mutex_unlock(&cli->fb_mu);
            } else if (enc == 6) {
                /* Zlib */
                uint8_t len_b[4];
                if (sock_recv_all(fd, len_b, 4) != 0) return -1;
                uint32_t comp_len = rd_u32(len_b);
                if (comp_len > 32U * 1024U * 1024U) return -1;
                uint8_t *comp = (uint8_t *)malloc(comp_len > 0 ? comp_len : 1);
                if (!comp) return -1;
                if (comp_len > 0 && sock_recv_all(fd, comp, comp_len) != 0) { free(comp); return -1; }
                int irc = inflate_chunk_into(&cli->zlib_raw, comp, comp_len, cli);
                free(comp);
                size_t px_bytes = (cli->wire_bpp == 16) ? 2U : 4U;
                if (irc != 0 || cli->inflated_len < (size_t)rw * (size_t)rh * px_bytes) return -1;
                pthread_mutex_lock(&cli->fb_mu);
                if (cli->fb_bgra) {
                    for (int y = 0; y < rh; y++) {
                        uint8_t *src_row = cli->inflated_buf + (size_t)y * (size_t)rw * px_bytes;
                        if (ry + y >= 0 && ry + y < cli->height && rx >= 0 && rx < cli->width) {
                            int copy_w = (rx + rw <= cli->width) ? rw : (cli->width - rx);
                            if (copy_w > 0) {
                                uint8_t *dst_row = cli->fb_bgra + ((size_t)(ry + y) * (size_t)cli->width + (size_t)rx) * 4U;
                                if (cli->wire_bpp == 16) {
                                    for (int x = 0; x < copy_w; x++) {
                                        uint16_t v = (uint16_t)src_row[x * 2] | ((uint16_t)src_row[x * 2 + 1] << 8);
                                        write_bgra32_le(dst_row + (size_t)x * 4U, rgb555_to_bgra32(v));
                                    }
                                } else {
                                    for (int x = 0; x < copy_w; x++) src_row[x * 4 + 3] = 255;
                                    memcpy(dst_row, src_row, (size_t)copy_w * 4U);
                                }
                            }
                        }
                    }
                }
                pthread_mutex_unlock(&cli->fb_mu);
            } else if (enc == 16) {
                /* ZRLE */
                if (decode_zrle_rect(cli, fd, rx, ry, rw, rh) != 0) return -1;
            } else {
                return -1;
            }
        }

        if (had_pixel_rect) {
            pthread_mutex_lock(&cli->fb_mu);
            cli->frame_seq++;
            pthread_mutex_unlock(&cli->fb_mu);
        }

        if (resized && !is_lease_only) {
            (void)phud_rfb_request_update(cli, 0);
        }
        if (had_pixel_rect) return 1;
        return had_pointer_pos ? 2 : 0;
    } else if (msg_type == 150) {
        /* EndOfContinuousUpdates: Enable continuous push ONLY for active viewers; explicitly keep disabled in lease_only mode. */
        pthread_mutex_lock(&cli->fb_mu);
        int w = cli->width;
        int h = cli->height;
        int is_lease_only = cli->lease_only;
        cli->continuous_active = is_lease_only ? 0 : 1;
        pthread_mutex_unlock(&cli->fb_mu);
        if (w > 0 && h > 0) {
            uint8_t ecu[10];
            ecu[0] = 150;
            ecu[1] = is_lease_only ? 0 : 1;
            wr_u16(ecu + 2, 0);
            wr_u16(ecu + 4, 0);
            wr_u16(ecu + 6, (uint16_t)(is_lease_only ? 1 : w));
            wr_u16(ecu + 8, (uint16_t)(is_lease_only ? 1 : h));
            pthread_mutex_lock(&cli->write_mu);
            if (!cli->closed && cli->fd >= 0) (void)sock_send_all(cli->fd, ecu, sizeof(ecu));
            pthread_mutex_unlock(&cli->write_mu);
        }
        return 0;
    } else if (msg_type == 1) {
        /* SetColourMapEntries */
        uint8_t hdr[5];
        if (sock_recv_all(fd, hdr, 5) != 0) return -1;
        uint16_t ncol = rd_u16(hdr + 3);
        size_t skip = (size_t)ncol * 6U;
        uint8_t *tmp = (uint8_t *)malloc(skip > 0 ? skip : 1);
        if (!tmp) return -1;
        int ok = (skip == 0 || sock_recv_all(fd, tmp, skip) == 0) ? 0 : -1;
        free(tmp);
        return ok;
    } else if (msg_type == 2) {
        /* Bell */
        return 0;
    } else if (msg_type == 3) {
        /* ServerCutText */
        uint8_t hdr[7];
        if (sock_recv_all(fd, hdr, 7) != 0) return -1;
        uint32_t clen = rd_u32(hdr + 3);
        if (clen > 4U * 1024U * 1024U) return -1;
        if (clen > 0) {
            uint8_t *tmp = (uint8_t *)malloc(clen);
            if (!tmp) return -1;
            int ok = (sock_recv_all(fd, tmp, clen) == 0) ? 0 : -1;
            free(tmp);
            if (ok != 0) return -1;
        }
        return 0;
    }
    return -1;
}

int phud_rfb_poll_lease_alive(phud_rfb_client_t *cli, int timeout_ms) {
    if (!cli || atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    int fd = atomic_load_explicit(&cli->active_fd, memory_order_acquire);
    if (fd < 0) return -1;

    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int wait_ms = (timeout_ms < 0) ? 0 : timeout_ms;
    int pr = poll(&pfd, 1, wait_ms);
    if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    if (pr < 0) {
        return (errno == EINTR) ? 0 : -1;
    }
    if (pr == 0) {
        return 0;
    }
    if (pfd.revents & POLLNVAL) {
        return -1;
    }
    if (pfd.revents & POLLIN) {
        uint8_t peek_b = 0;
#ifdef MSG_DONTWAIT
        ssize_t pk = recv(fd, &peek_b, 1, MSG_PEEK | MSG_DONTWAIT);
#else
        ssize_t pk = recv(fd, &peek_b, 1, MSG_PEEK);
#endif
        if (pk == 0) {
            return -1; /* Clean EOF from screensharingd */
        }
        if (pk < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            return -1;
        }
        for (int iter = 0; iter < 8 && phud_rfb_has_pending_data(cli) == 1; iter++) {
            if (phud_rfb_step(cli) < 0) {
                return -1;
            }
        }
        if (pfd.revents & (POLLERR | POLLHUP)) {
            /* Re-peek after draining to see whether peer closed after sending final packet */
#ifdef MSG_DONTWAIT
            ssize_t pk2 = recv(fd, &peek_b, 1, MSG_PEEK | MSG_DONTWAIT);
#else
            ssize_t pk2 = recv(fd, &peek_b, 1, MSG_PEEK);
#endif
            if (pk2 == 0 || (pk2 < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                return -1;
            }
        }
        return 0;
    }
    if (pfd.revents & (POLLERR | POLLHUP)) {
        return -1;
    }
    return 0;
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

int phud_rfb_get_server_cursor(phud_rfb_client_t *cli, int *out_x, int *out_y, uint64_t *out_seq) {
    if (!cli) return 0;
    pthread_mutex_lock(&cli->fb_mu);
    int x = cli->server_cursor_x;
    int y = cli->server_cursor_y;
    uint64_t seq = cli->server_cursor_seq;
    pthread_mutex_unlock(&cli->fb_mu);
    if (out_x) *out_x = x;
    if (out_y) *out_y = y;
    if (out_seq) *out_seq = seq;
    return (seq > 0) ? 1 : 0;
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

size_t phud_rfb_copy_bgra_scaled(
    phud_rfb_client_t *cli,
    uint8_t *dst_bgra,
    size_t dst_cap,
    size_t dst_stride,
    int max_width,
    int *out_w,
    int *out_h
) {
    if (!cli) return 0;
    pthread_mutex_lock(&cli->fb_mu);
    int w = cli->width;
    int h = cli->height;
    if (w <= 0 || h <= 0 || !cli->fb_bgra) {
        pthread_mutex_unlock(&cli->fb_mu);
        if (out_w) *out_w = 0;
        if (out_h) *out_h = 0;
        return 0;
    }

    int downsample2x = (max_width > 0 && w > max_width && w >= 4 && h >= 4) ? 1 : 0;
    int sw = downsample2x ? (w / 2) : w;
    int sh = downsample2x ? (h / 2) : h;
    size_t min_row = (size_t)sw * 4U;
    size_t row_stride = (dst_stride >= min_row) ? dst_stride : min_row;
    size_t req = row_stride * (size_t)sh;
    if (out_w) *out_w = sw;
    if (out_h) *out_h = sh;

    if (dst_bgra && dst_cap >= req) {
        if (!downsample2x) {
            if (row_stride == min_row) {
                memcpy(dst_bgra, cli->fb_bgra, req);
            } else {
                for (int y = 0; y < sh; y++) {
                    memcpy(dst_bgra + (size_t)y * row_stride,
                           cli->fb_bgra + (size_t)y * min_row,
                           min_row);
                }
            }
        } else {
            size_t src_stride = (size_t)w * 4U;
            for (int y = 0; y < sh; y++) {
                const uint8_t *r0 = cli->fb_bgra + (size_t)(y * 2) * src_stride;
                const uint8_t *r1 = r0 + src_stride;
                uint8_t *drow = dst_bgra + (size_t)y * row_stride;
                for (int x = 0; x < sw; x++) {
                    uint32_t p00, p01, p10, p11;
                    memcpy(&p00, r0 + (size_t)(x * 8), 4);
                    memcpy(&p01, r0 + (size_t)(x * 8 + 4), 4);
                    memcpy(&p10, r1 + (size_t)(x * 8), 4);
                    memcpy(&p11, r1 + (size_t)(x * 8 + 4), 4);
                    uint32_t rb = (p00 & 0x00FF00FFU) + (p01 & 0x00FF00FFU)
                                + (p10 & 0x00FF00FFU) + (p11 & 0x00FF00FFU) + 0x00020002U;
                    uint32_t ag = ((p00 >> 8) & 0x00FF00FFU) + ((p01 >> 8) & 0x00FF00FFU)
                                + ((p10 >> 8) & 0x00FF00FFU) + ((p11 >> 8) & 0x00FF00FFU) + 0x00020002U;
                    uint32_t avg = ((rb >> 2) & 0x00FF00FFU) | ((ag << 6) & 0x0000FF00U) | 0xFF000000U;
                    memcpy(drow + (size_t)(x * 4), &avg, 4);
                }
            }
        }
    }
    pthread_mutex_unlock(&cli->fb_mu);
    return req;
}

int phud_rfb_send_pointer(phud_rfb_client_t *cli, uint8_t button_mask, uint16_t x, uint16_t y) {
    if (!cli) return -1;
    if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    uint8_t pkt[6];
    pkt[0] = 5;
    pkt[1] = button_mask;
    wr_u16(pkt + 2, x);
    wr_u16(pkt + 4, y);
    pthread_mutex_lock(&cli->write_mu);
    int rc = (!cli->closed && cli->fd >= 0) ? sock_send_all(cli->fd, pkt, sizeof(pkt)) : -1;
    pthread_mutex_unlock(&cli->write_mu);
    return rc;
}

int phud_rfb_send_key(phud_rfb_client_t *cli, uint8_t down_flag, uint32_t keysym) {
    if (!cli) return -1;
    if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
    uint8_t pkt[8];
    pkt[0] = 4;
    pkt[1] = down_flag ? 1 : 0;
    pkt[2] = 0;
    pkt[3] = 0;
    wr_u32(pkt + 4, keysym);
    pthread_mutex_lock(&cli->write_mu);
    int rc = (!cli->closed && cli->fd >= 0) ? sock_send_all(cli->fd, pkt, sizeof(pkt)) : -1;
    pthread_mutex_unlock(&cli->write_mu);
    return rc;
}

static size_t phud_utf8_decode_one(const unsigned char *s, uint32_t *out_cp) {
    unsigned char c0 = s[0];
    if (c0 < 0x80U) {
        *out_cp = (uint32_t)c0;
        return 1u;
    }
    if ((c0 & 0xE0U) == 0xC0U) {
        unsigned char c1 = s[1];
        if ((c1 & 0xC0U) != 0x80U) { *out_cp = 0; return 1u; }
        uint32_t cp = ((uint32_t)(c0 & 0x1FU) << 6) | (uint32_t)(c1 & 0x3FU);
        if (cp < 0x80U) { *out_cp = 0; return 1u; }
        *out_cp = cp;
        return 2u;
    }
    if ((c0 & 0xF0U) == 0xE0U) {
        unsigned char c1 = s[1], c2 = s[2];
        if ((c1 & 0xC0U) != 0x80U || (c2 & 0xC0U) != 0x80U) { *out_cp = 0; return 1u; }
        uint32_t cp = ((uint32_t)(c0 & 0x0FU) << 12) |
                      ((uint32_t)(c1 & 0x3FU) << 6) |
                      (uint32_t)(c2 & 0x3FU);
        if (cp < 0x800U || (cp >= 0xD800U && cp <= 0xDFFFU)) { *out_cp = 0; return 1u; }
        *out_cp = cp;
        return 3u;
    }
    if ((c0 & 0xF8U) == 0xF0U) {
        unsigned char c1 = s[1], c2 = s[2], c3 = s[3];
        if ((c1 & 0xC0U) != 0x80U || (c2 & 0xC0U) != 0x80U || (c3 & 0xC0U) != 0x80U) {
            *out_cp = 0;
            return 1u;
        }
        uint32_t cp = ((uint32_t)(c0 & 0x07U) << 18) |
                      ((uint32_t)(c1 & 0x3FU) << 12) |
                      ((uint32_t)(c2 & 0x3FU) << 6) |
                      (uint32_t)(c3 & 0x3FU);
        if (cp < 0x10000U || cp > 0x10FFFFU) { *out_cp = 0; return 1u; }
        *out_cp = cp;
        return 4u;
    }
    *out_cp = 0;
    return 1u;
}

static uint32_t phud_unicode_to_rfb_keysym(uint32_t cp) {
    if (cp == '\n' || cp == '\r') return 0xFF0DU;
    if (cp == '\b') return 0xFF08U;
    if (cp == '\t') return 0xFF09U;
    if (cp >= 0x20U && cp <= 0x7EU) return cp;
    if (cp >= 0xA0U && cp <= 0xFFU) return cp;
    if (cp >= 0x100U && cp <= 0x10FFFFU) return 0x01000000U | cp;
    return 0U;
}

int phud_rfb_send_ascii_text(phud_rfb_client_t *cli, const char *ascii_str) {
    if (!cli || !ascii_str) return -1;
    const unsigned char *p = (const unsigned char *)ascii_str;
    while (*p) {
        if (atomic_load_explicit(&cli->closed_flag, memory_order_acquire) != 0) return -1;
        uint32_t cp = 0;
        size_t adv = phud_utf8_decode_one(p, &cp);
        p += adv;
        uint32_t ks = phud_unicode_to_rfb_keysym(cp);
        if (ks != 0U) {
            if (phud_rfb_send_key(cli, 1, ks) != 0) return -1;
            struct timespec ts_hold = { .tv_sec = 0, .tv_nsec = 1200000L };
            nanosleep(&ts_hold, NULL);
            if (phud_rfb_send_key(cli, 0, ks) != 0) return -1;
            if (*p != '\0') {
                struct timespec ts_gap = { .tv_sec = 0, .tv_nsec = 1800000L };
                nanosleep(&ts_gap, NULL);
            }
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

    /* 4. Verify 2048-bit RFC 3526 MODP Group 14 DH symmetry & ARD DH parameter security gates */
    uint8_t p2048[256];
    memset(p2048, 0xFF, sizeof(p2048));
    p2048[8] = 0xC9; p2048[9] = 0x0F; p2048[10] = 0xDA; p2048[11] = 0xA2;
    uint8_t g2048[256];
    memset(g2048, 0, sizeof(g2048));
    g2048[255] = 2;
    uint8_t a2048[256], b2048[256], pa2048[256], pb2048[256], sab2048[256], sba2048[256];
    for (int i = 0; i < 256; i++) {
        a2048[i] = (uint8_t)((i * 37 + 19) & 0xFF);
        b2048[i] = (uint8_t)((i * 73 + 91) & 0xFF);
    }
    a2048[0] &= 0x7F; a2048[255] |= 1;
    b2048[0] &= 0x7F; b2048[255] |= 1;
    be_mod_pow(pa2048, g2048, a2048, p2048, 256);
    be_mod_pow(pb2048, g2048, b2048, p2048, 256);
    be_mod_pow(sab2048, pb2048, a2048, p2048, 256);
    be_mod_pow(sba2048, pa2048, b2048, p2048, 256);
    if (memcmp(sab2048, sba2048, 256) != 0) return -4;

    if (phud_validate_ard_dh_params(2, p2048, pa2048, 256) != 0) return -5;
    /* Reject even prime, <512-bit prime, srvPub == 0, srvPub == 1, srvPub == p-1, srvPub == p */
    uint8_t bad_p[256];
    memcpy(bad_p, p2048, 256);
    bad_p[255] &= ~1U;
    if (phud_validate_ard_dh_params(2, bad_p, pa2048, 256) == 0) return -6;

    memset(bad_p, 0, 256);
    bad_p[250] = 0x81;
    bad_p[255] = 0x03;
    if (phud_validate_ard_dh_params(2, bad_p, g2048, 256) == 0) return -7;

    uint8_t bad_pub[256];
    memset(bad_pub, 0, 256);
    if (phud_validate_ard_dh_params(2, p2048, bad_pub, 256) == 0) return -8;
    bad_pub[255] = 1;
    if (phud_validate_ard_dh_params(2, p2048, bad_pub, 256) == 0) return -9;
    memcpy(bad_pub, p2048, 256);
    bad_pub[255] &= ~1U; /* p - 1 */
    if (phud_validate_ard_dh_params(2, p2048, bad_pub, 256) == 0) return -10;
    memcpy(bad_pub, p2048, 256); /* p */
    if (phud_validate_ard_dh_params(2, p2048, bad_pub, 256) == 0) return -11;

    /* 5. Verify thread-safe phud_rfb_request_cancel -> phud_rfb_close -> phud_rfb_destroy idempotency */
    phud_rfb_client_t *cli = phud_rfb_create();
    if (!cli) return -12;
    phud_rfb_request_cancel(cli);
    phud_rfb_close(cli);
    phud_rfb_close(cli);
    phud_rfb_destroy(cli);
    return 0;
}
