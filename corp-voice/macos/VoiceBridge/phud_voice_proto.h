#ifndef PHUD_VOICE_PROTO_H
#define PHUD_VOICE_PROTO_H

#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

static inline void phud_secure_zero(void *ptr, size_t len) {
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

#define PHUD_VOICE_DEFAULT_PORT 48020
#define PHUD_UPLINK_SAMPLE_RATE 16000u
#define PHUD_DOWNLINK_SAMPLE_RATE 24000u
#define PHUD_HEADER_BYTES 12u
#define PHV1_FRAME_HEADER_BYTES 8u
#define PHV1_MAX_PAYLOAD_BYTES 4096u

#define PHV1_TYPE_AUDIO_UP   0x01u /* Phone Mic -> Mac BlackHole 2ch (16kHz mono PCM16) */
#define PHV1_TYPE_AUDIO_DOWN 0x02u /* Mac BlackHole 16ch -> Phone Earphones (24kHz mono PCM16) */
#define PHV1_TYPE_CMD_KEY    0x03u /* Wake / Interrupt / Session command ("WAKE_OPTION", "DOUBLE_ESC", "OPT_SPACE", "TOGGLE_MAC_BLACKOUT", "LOCK_MAC_NOW", "END_SESSION") */
#define PHV1_TYPE_PING       0x04u
#define PHV1_TYPE_PONG       0x05u
#define PHV1_TYPE_META       0x06u /* Server -> Client metadata ("SUPERSEDED", "VNC_USER:bytedance") */

#define PHUD_RING_CAPACITY 32768u /* Power of 2 (~1.36s @ 24kHz) */
#define PHUD_RING_MASK (PHUD_RING_CAPACITY - 1u)
#define PHUD_JITTER_PREFILL_MS 40u
#define PHUD_MAX_LATENCY_MS 120u

/* Strict Corporate Intranet / Seal VPN IPv4 Whitelist:
 * Only allows 10.0.0.0/8, 100.64.0.0/10 (Seal/CGNAT), 172.16.0.0/12, 192.168.0.0/16, 127.0.0.0/8.
 * Rejects any unexpected external public IPv4 address.
 */
static inline bool phud_is_intranet_ipv4(uint32_t host_ip) {
    uint8_t a = (uint8_t)((host_ip >> 24) & 0xFFu);
    uint8_t b = (uint8_t)((host_ip >> 16) & 0xFFu);
    if (a == 10u) return true;                          /* 10.0.0.0/8 (ByteDance Corp & Seal) */
    if (a == 127u) return true;                         /* 127.0.0.0/8 (Loopback) */
    if (a == 100u && (b >= 64u && b <= 127u)) return true; /* 100.64.0.0/10 (Seal / Tailnet CGNAT) */
    if (a == 172u && (b >= 16u && b <= 31u)) return true;  /* 172.16.0.0/12 */
    if (a == 192u && b == 168u) return true;            /* 192.168.0.0/16 */
    if (a == 169u && b == 254u) return true;            /* 169.254.0.0/16 */
    return false;
}

static inline void phv1_write_header(uint8_t *hdr, uint8_t type, uint8_t flags, uint16_t payload_len) {
    hdr[0] = 'P';
    hdr[1] = 'H';
    hdr[2] = 'V';
    hdr[3] = '1';
    hdr[4] = type;
    hdr[5] = flags;
    hdr[6] = (uint8_t)((payload_len >> 8) & 0xFFu);
    hdr[7] = (uint8_t)(payload_len & 0xFFu);
}

static inline bool phv1_parse_header(const uint8_t *hdr, uint8_t *out_type, uint8_t *out_flags, uint16_t *out_len) {
    if (!hdr || hdr[0] != 'P' || hdr[1] != 'H' || hdr[2] != 'V' || hdr[3] != '1') {
        return false;
    }
    uint16_t len = (uint16_t)(((uint16_t)hdr[6] << 8) | (uint16_t)hdr[7]);
    if (len > PHV1_MAX_PAYLOAD_BYTES) {
        return false;
    }
    if (out_type) *out_type = hdr[4];
    if (out_flags) *out_flags = hdr[5];
    if (out_len) *out_len = len;
    return true;
}

typedef struct {
    uint32_t seq;
    uint16_t sample_rate;
    uint16_t channels;
    size_t pcm_samples;
} phud_pcm_header_t;

static inline size_t phud_encode_pcm_packet(
    uint8_t *out_buf,
    size_t out_cap,
    uint32_t seq,
    uint16_t sample_rate,
    uint16_t channels,
    const int16_t *pcm_samples,
    size_t total_samples) {
    size_t payload_bytes = total_samples * sizeof(int16_t);
    if (!out_buf || out_cap < PHUD_HEADER_BYTES + payload_bytes || channels == 0 || sample_rate == 0) {
        return 0;
    }
    out_buf[0] = 'P';
    out_buf[1] = 'H';
    out_buf[2] = 'U';
    out_buf[3] = 'D';
    out_buf[4] = (uint8_t)((seq >> 24) & 0xFFu);
    out_buf[5] = (uint8_t)((seq >> 16) & 0xFFu);
    out_buf[6] = (uint8_t)((seq >> 8) & 0xFFu);
    out_buf[7] = (uint8_t)(seq & 0xFFu);
    out_buf[8] = (uint8_t)((sample_rate >> 8) & 0xFFu);
    out_buf[9] = (uint8_t)(sample_rate & 0xFFu);
    out_buf[10] = (uint8_t)((channels >> 8) & 0xFFu);
    out_buf[11] = (uint8_t)(channels & 0xFFu);

    for (size_t i = 0; i < total_samples; i++) {
        uint16_t u = (uint16_t)pcm_samples[i];
        out_buf[PHUD_HEADER_BYTES + i * 2] = (uint8_t)(u & 0xFFu);
        out_buf[PHUD_HEADER_BYTES + i * 2 + 1] = (uint8_t)((u >> 8) & 0xFFu);
    }
    return PHUD_HEADER_BYTES + payload_bytes;
}

static inline bool phud_decode_pcm_header(
    const uint8_t *buf,
    size_t len,
    phud_pcm_header_t *out_hdr) {
    if (!buf || !out_hdr || len <= PHUD_HEADER_BYTES) {
        return false;
    }
    if (buf[0] != 'P' || buf[1] != 'H' || buf[2] != 'U' || buf[3] != 'D') {
        return false;
    }
    size_t payload_bytes = len - PHUD_HEADER_BYTES;
    if ((payload_bytes & 1u) != 0u) {
        return false;
    }
    uint32_t seq = ((uint32_t)buf[4] << 24) |
                   ((uint32_t)buf[5] << 16) |
                   ((uint32_t)buf[6] << 8) |
                   (uint32_t)buf[7];
    uint16_t sr = (uint16_t)(((uint16_t)buf[8] << 8) | (uint16_t)buf[9]);
    uint16_t ch = (uint16_t)(((uint16_t)buf[10] << 8) | (uint16_t)buf[11]);
    if (sr < 8000u || sr > 48000u || ch < 1u || ch > 2u) {
        return false;
    }
    size_t total_i16 = payload_bytes / 2u;
    if (total_i16 == 0u || (total_i16 % ch) != 0u) {
        return false;
    }
    out_hdr->seq = seq;
    out_hdr->sample_rate = sr;
    out_hdr->channels = ch;
    out_hdr->pcm_samples = total_i16 / ch;
    return true;
}

/* Strict SPSC float ring:
 * - write_idx is EXCLUSIVELY written by producer (serialized by uplink_push_mu across TCP session threads).
 * - read_idx is EXCLUSIVELY written by consumer (CoreAudio RT render callback / quiescent reset).
 * - cut_write_pos + cut_epoch allow producer to mark a session-handover sample cut boundary
 *   WITHOUT ever writing read_idx; consumer advances read_idx to cut_write_pos and clears resampler history! */
typedef struct {
    float samples[PHUD_RING_CAPACITY];
    atomic_uint write_idx;
    atomic_uint read_idx;
    atomic_uint cut_write_pos;
    atomic_uint cut_epoch;
    atomic_uint src_rate;
    atomic_uint preroll_active;
    atomic_ulong packets_ok;
} phud_float_ring_t;

static inline void phud_float_ring_init(phud_float_ring_t *ring, uint32_t default_rate) {
    memset(ring->samples, 0, sizeof(ring->samples));
    atomic_init(&ring->write_idx, 0u);
    atomic_init(&ring->read_idx, 0u);
    atomic_init(&ring->cut_write_pos, 0u);
    atomic_init(&ring->cut_epoch, 0u);
    atomic_init(&ring->src_rate, default_rate);
    atomic_init(&ring->preroll_active, 0u);
    atomic_init(&ring->packets_ok, 0ul);
}

/* Producer-side handover cut marker (caller holds uplink_push_mu BEFORE new session ingests samples).
 * Records current write_idx and bumps cut_epoch without touching consumer-owned read_idx. */
static inline void phud_float_ring_mark_handover_cut(phud_float_ring_t *ring) {
    if (!ring) return;
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    atomic_store_explicit(&ring->preroll_active, 0u, memory_order_release);
    atomic_store_explicit(&ring->cut_write_pos, w, memory_order_relaxed);
    atomic_fetch_add_explicit(&ring->cut_epoch, 1u, memory_order_release);
}

/* Consumer-side handover cut check: advances consumer-owned read_idx to at least cut_write_pos
 * (clamped to current write_idx) and reports true when a new cut epoch was observed. */
static inline bool phud_float_ring_consume_handover_cut(
    phud_float_ring_t *ring,
    uint32_t *inout_seen_cut_epoch) {
    if (!ring || !inout_seen_cut_epoch) return false;
    uint32_t cur_epoch = atomic_load_explicit(&ring->cut_epoch, memory_order_acquire);
    if (cur_epoch == *inout_seen_cut_epoch) {
        return false;
    }
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t cut_w = atomic_load_explicit(&ring->cut_write_pos, memory_order_relaxed);
    uint32_t w_now = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t avail_now = w_now - r;
    uint32_t after_cut = w_now - cut_w;
    if (after_cut <= avail_now) {
        atomic_store_explicit(&ring->read_idx, cut_w, memory_order_release);
    }
    *inout_seen_cut_epoch = cur_epoch;
    return true;
}

static inline uint32_t phud_float_ring_available(const phud_float_ring_t *ring) {
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    return w - r;
}

static inline bool phud_float_ring_ingest_packet(
    phud_float_ring_t *ring,
    const uint8_t *packet,
    size_t packet_len) {
    phud_pcm_header_t hdr;
    if (!phud_decode_pcm_header(packet, packet_len, &hdr)) {
        return false;
    }
    atomic_store_explicit(&ring->src_rate, (uint32_t)hdr.sample_rate, memory_order_release);

    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint32_t used = w - r;
    uint32_t max_cap = PHUD_RING_CAPACITY - 1u;
    if (used >= max_cap) {
        return false;
    }
    uint32_t space = max_cap - used;
    size_t to_write = hdr.pcm_samples <= (size_t)space ? hdr.pcm_samples : (size_t)space;

    const uint8_t *pcm = packet + PHUD_HEADER_BYTES;
    for (size_t i = 0; i < to_write; i++) {
        float mono = 0.0f;
        if (hdr.channels == 1u) {
            int16_t s = (int16_t)((uint16_t)pcm[i * 2] | ((uint16_t)pcm[i * 2 + 1] << 8));
            mono = (float)s / 32768.0f;
        } else {
            int16_t s0 = (int16_t)((uint16_t)pcm[i * 4] | ((uint16_t)pcm[i * 4 + 1] << 8));
            int16_t s1 = (int16_t)((uint16_t)pcm[i * 4 + 2] | ((uint16_t)pcm[i * 4 + 3] << 8));
            mono = 0.5f * (((float)s0 + (float)s1) / 32768.0f);
        }
        ring->samples[(w + (uint32_t)i) & PHUD_RING_MASK] = mono;
    }

    atomic_store_explicit(&ring->write_idx, w + (uint32_t)to_write, memory_order_release);
    atomic_fetch_add_explicit(&ring->packets_ok, 1ul, memory_order_relaxed);
    return true;
}

static inline void phud_float_ring_ingest_floats_unclamped(
    phud_float_ring_t *ring,
    const float *mono,
    size_t count,
    uint32_t sample_rate) {
    if (!ring || !mono || count == 0u) return;
    if (sample_rate >= 8000u && sample_rate <= 48000u) {
        atomic_store_explicit(&ring->src_rate, sample_rate, memory_order_release);
    }
    uint32_t max_preroll_keep = 28672u; /* ~1.79s @ 16kHz inside 32768-sample ring */
    if (count > (size_t)max_preroll_keep) {
        mono += (count - (size_t)max_preroll_keep);
        count = (size_t)max_preroll_keep;
    }
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint32_t used = w - r;
    uint32_t max_cap = PHUD_RING_CAPACITY - 1u;
    if (used >= max_cap) {
        return;
    }
    uint32_t space = max_cap - used;
    if (count > (size_t)space) {
        mono += (count - (size_t)space);
        count = (size_t)space;
    }
    atomic_store_explicit(&ring->preroll_active, 1u, memory_order_release);
    for (size_t i = 0; i < count; i++) {
        ring->samples[(w + (uint32_t)i) & PHUD_RING_MASK] = mono[i];
    }
    atomic_store_explicit(&ring->write_idx, w + (uint32_t)count, memory_order_release);
}

static inline bool phud_float_ring_pop_one(phud_float_ring_t *ring, float *out) {
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    if (r == w) {
        return false;
    }
    *out = ring->samples[r & PHUD_RING_MASK];
    atomic_store_explicit(&ring->read_idx, r + 1u, memory_order_release);
    return true;
}

typedef struct {
    bool primed;
    double frac_pos;
    float prev_sample;
    float cur_sample;
    bool have_cur;
    uint32_t seen_cut_epoch;
} phud_resampler_state_t;

static inline void phud_resampler_state_init(phud_resampler_state_t *rs) {
    rs->primed = false;
    rs->frac_pos = 0.0;
    rs->prev_sample = 0.0f;
    rs->cur_sample = 0.0f;
    rs->have_cur = false;
    rs->seen_cut_epoch = 0u;
}

static inline void phud_resampler_render(
    phud_resampler_state_t *rs,
    phud_float_ring_t *ring,
    double dst_sample_rate,
    float *out_mono,
    size_t frames) {
    /* Observe producer session-handover cut BEFORE reading samples: advance read_idx past Phone A's residual audio
     * and zero resampler interpolation/decay history so Phone B starts with 0 stale samples! */
    if (phud_float_ring_consume_handover_cut(ring, &rs->seen_cut_epoch)) {
        rs->primed = false;
        rs->frac_pos = 0.0;
        rs->prev_sample = 0.0f;
        rs->cur_sample = 0.0f;
        rs->have_cur = false;
    }

    uint32_t src_sr = atomic_load_explicit(&ring->src_rate, memory_order_acquire);
    if (src_sr < 8000u) src_sr = PHUD_UPLINK_SAMPLE_RATE;
    uint32_t prefill = (src_sr * PHUD_JITTER_PREFILL_MS) / 1000u;
    uint32_t max_lat = (src_sr * PHUD_MAX_LATENCY_MS) / 1000u;

    /* Consumer-side latency bounding (sole owner of read_idx!) */
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t avail = w - r;
    uint32_t preroll = atomic_load_explicit(&ring->preroll_active, memory_order_acquire);
    if (preroll != 0u) {
        if (avail <= ((src_sr * 160u) / 1000u)) {
            atomic_store_explicit(&ring->preroll_active, 0u, memory_order_release);
        } else if (avail > 28672u) {
            r = w - 28672u;
            atomic_store_explicit(&ring->read_idx, r, memory_order_release);
            avail = 28672u;
        }
    } else if (avail > max_lat && prefill < max_lat) {
        r = w - prefill;
        atomic_store_explicit(&ring->read_idx, r, memory_order_release);
        avail = prefill;
    }

    if (!rs->primed) {
        if (avail < prefill) {
            for (size_t i = 0; i < frames; i++) {
                rs->cur_sample *= 0.92f;
                out_mono[i] = rs->cur_sample;
            }
            return;
        }
        rs->primed = true;
        if (!rs->have_cur) {
            float s0 = 0.0f;
            if (phud_float_ring_pop_one(ring, &s0)) {
                rs->prev_sample = s0;
                rs->cur_sample = s0;
                rs->have_cur = true;
            }
        }
    }

    double step = (double)src_sr / (dst_sample_rate > 1000.0 ? dst_sample_rate : 48000.0);
    /* Smooth 1.16x catch-up when pre-roll wake buffer (>180ms) is draining back to real-time 40ms latency */
    if (avail > ((src_sr * 180u) / 1000u)) {
        step *= 1.16;
    }
    for (size_t i = 0; i < frames; i++) {
        while (rs->frac_pos >= 1.0) {
            rs->frac_pos -= 1.0;
            rs->prev_sample = rs->cur_sample;
            float next_s = 0.0f;
            if (!phud_float_ring_pop_one(ring, &next_s)) {
                rs->primed = false;
                rs->have_cur = false;
                rs->frac_pos = 0.0;
                atomic_store_explicit(&ring->preroll_active, 0u, memory_order_release);
                for (; i < frames; i++) {
                    rs->cur_sample *= 0.92f;
                    out_mono[i] = rs->cur_sample;
                }
                return;
            }
            rs->cur_sample = next_s;
        }
        float alpha = (float)rs->frac_pos;
        out_mono[i] = rs->prev_sample + (rs->cur_sample - rs->prev_sample) * alpha;
        rs->frac_pos += step;
    }
}

/* Strict SPSC int16 capture ring for Mac BlackHole 16ch / SCK -> 24kHz Downlink:
 * - write_idx is EXCLUSIVELY written by producer under downlink_push_mu.
 * - read_idx is EXCLUSIVELY written by consumer under downlink_pop_mu. */
typedef struct {
    int16_t samples[PHUD_RING_CAPACITY];
    atomic_uint write_idx;
    atomic_uint read_idx;
    double phase;
} phud_downlink_ring_t;

static inline void phud_downlink_ring_init(phud_downlink_ring_t *r) {
    memset(r->samples, 0, sizeof(r->samples));
    atomic_init(&r->write_idx, 0u);
    atomic_init(&r->read_idx, 0u);
    r->phase = 0.0;
}

static inline uint32_t phud_downlink_available(const phud_downlink_ring_t *r) {
    uint32_t w = atomic_load_explicit(&r->write_idx, memory_order_acquire);
    uint32_t rd = atomic_load_explicit(&r->read_idx, memory_order_acquire);
    return w - rd;
}

static inline void phud_downlink_push_float_resampled(
    phud_downlink_ring_t *r,
    const float *in_mono,
    size_t in_frames,
    double in_sr,
    double out_sr) {
    if (in_sr < 8000.0) in_sr = 48000.0;
    if (out_sr < 8000.0) out_sr = (double)PHUD_DOWNLINK_SAMPLE_RATE;
    double ratio = in_sr / out_sr;
    uint32_t w = atomic_load_explicit(&r->write_idx, memory_order_relaxed);
    uint32_t rd = atomic_load_explicit(&r->read_idx, memory_order_acquire);
    uint32_t max_cap = PHUD_RING_CAPACITY - 1u;

    while (r->phase < (double)in_frames) {
        size_t idx = (size_t)r->phase;
        float s0 = in_mono[idx];
        if (!(s0 == s0)) s0 = 0.0f;
        float s = s0;
        if (idx + 1 < in_frames) {
            float s1 = in_mono[idx + 1];
            if (!(s1 == s1)) s1 = 0.0f;
            float frac = (float)(r->phase - (double)idx);
            s = s0 + (s1 - s0) * frac;
        }
        if (!(s == s)) s = 0.0f;
        if (s > 1.0f) s = 1.0f;
        if (s < -1.0f) s = -1.0f;
        if ((w - rd) < max_cap) {
            int32_t pcm = (int32_t)(s * 32767.0f);
            r->samples[w & PHUD_RING_MASK] = (int16_t)pcm;
            w++;
        }
        r->phase += ratio;
    }
    r->phase -= (double)in_frames;
    if (r->phase < 0.0) r->phase = 0.0;

    atomic_store_explicit(&r->write_idx, w, memory_order_release);
}

static inline bool phud_downlink_pop_frame(phud_downlink_ring_t *r, int16_t *out_pcm, size_t frame_samples) {
    if (!r || !out_pcm || frame_samples == 0u) return false;
    uint32_t rd = atomic_load_explicit(&r->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&r->write_idx, memory_order_acquire);
    uint32_t avail = w - rd;
    uint32_t max_keep = (PHUD_DOWNLINK_SAMPLE_RATE * PHUD_MAX_LATENCY_MS) / 1000u;
    if (avail > max_keep) {
        uint32_t keep = max_keep / 2u;
        if (keep < (uint32_t)frame_samples) keep = (uint32_t)frame_samples;
        rd = w - keep;
        avail = keep;
    }
    if (avail < (uint32_t)frame_samples) {
        return false;
    }
    for (size_t i = 0; i < frame_samples; i++) {
        out_pcm[i] = r->samples[(rd + (uint32_t)i) & PHUD_RING_MASK];
    }
    atomic_store_explicit(&r->read_idx, rd + (uint32_t)frame_samples, memory_order_release);
    return true;
}

/* ============================================================================
 * Self-Contained FIPS 180-4 SHA-256 + RFC 2104 HMAC-SHA256 + Authenticated
 * Challenge-Response Auth (PHV2) & Sealed Credential Envelope (UNLOCK_MAC_ENC)
 * ============================================================================ */

static inline uint32_t phud_rotr32(uint32_t x, unsigned int n) {
    return (x >> n) | (x << (32u - n));
}

static inline void phud_sha256(const uint8_t *data, size_t len, uint8_t out[32]) {
    static const uint32_t k[64] = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
        0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
        0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
        0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
        0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
    };
    uint32_t h[8] = {
        0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u
    };

    size_t full_blocks = len / 64u;
    for (size_t blk = 0; blk <= full_blocks + 1u; blk++) {
        uint8_t block[64];
        if (blk < full_blocks) {
            memcpy(block, data + blk * 64u, 64u);
        } else if (blk == full_blocks) {
            size_t rem = len - full_blocks * 64u;
            memset(block, 0, 64u);
            if (rem > 0u && data != NULL) {
                memcpy(block, data + full_blocks * 64u, rem);
            }
            block[rem] = 0x80u;
            if (rem < 56u) {
                uint64_t bits = (uint64_t)len * 8ULL;
                for (int b = 0; b < 8; b++) {
                    block[56 + b] = (uint8_t)((bits >> (56 - b * 8)) & 0xFFu);
                }
            }
        } else {
            size_t rem = len - full_blocks * 64u;
            if (rem < 56u) break;
            memset(block, 0, 56u);
            uint64_t bits = (uint64_t)len * 8ULL;
            for (int b = 0; b < 8; b++) {
                block[56 + b] = (uint8_t)((bits >> (56 - b * 8)) & 0xFFu);
            }
        }

        uint32_t w[64];
        for (int i = 0; i < 16; i++) {
            w[i] = ((uint32_t)block[i * 4] << 24) |
                   ((uint32_t)block[i * 4 + 1] << 16) |
                   ((uint32_t)block[i * 4 + 2] << 8) |
                   (uint32_t)block[i * 4 + 3];
        }
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = phud_rotr32(w[i - 15], 7u) ^ phud_rotr32(w[i - 15], 18u) ^ (w[i - 15] >> 3);
            uint32_t s1 = phud_rotr32(w[i - 2], 17u) ^ phud_rotr32(w[i - 2], 19u) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }

        uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
        uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = phud_rotr32(e, 6u) ^ phud_rotr32(e, 11u) ^ phud_rotr32(e, 25u);
            uint32_t ch = (e & f) ^ ((~e) & g);
            uint32_t temp1 = hh + S1 + ch + k[i] + w[i];
            uint32_t S0 = phud_rotr32(a, 2u) ^ phud_rotr32(a, 13u) ^ phud_rotr32(a, 22u);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t temp2 = S0 + maj;

            hh = g;
            g = f;
            f = e;
            e = d + temp1;
            d = c;
            c = b;
            b = a;
            a = temp1 + temp2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d;
        h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
    }

    for (int i = 0; i < 8; i++) {
        out[i * 4]     = (uint8_t)((h[i] >> 24) & 0xFFu);
        out[i * 4 + 1] = (uint8_t)((h[i] >> 16) & 0xFFu);
        out[i * 4 + 2] = (uint8_t)((h[i] >> 8) & 0xFFu);
        out[i * 4 + 3] = (uint8_t)(h[i] & 0xFFu);
    }
}

static inline void phud_hmac_sha256(
    const uint8_t *key,
    size_t key_len,
    const uint8_t *msg,
    size_t msg_len,
    uint8_t out[32]) {
    uint8_t k_pad[64];
    memset(k_pad, 0, sizeof(k_pad));
    if (key_len > 64u) {
        phud_sha256(key, key_len, k_pad);
    } else if (key_len > 0u && key != NULL) {
        memcpy(k_pad, key, key_len);
    }

    uint8_t inner_buf[64 + 1024];
    uint8_t inner_digest[32];
    if (msg_len <= 1024u) {
        for (size_t i = 0; i < 64u; i++) inner_buf[i] = (uint8_t)(k_pad[i] ^ 0x36u);
        if (msg_len > 0u && msg != NULL) memcpy(inner_buf + 64u, msg, msg_len);
        phud_sha256(inner_buf, 64u + msg_len, inner_digest);
        phud_secure_zero(inner_buf, sizeof(inner_buf));
    } else {
        /* Fallback for large messages not used by control envelopes */
        phud_secure_zero(k_pad, sizeof(k_pad));
        memset(out, 0, 32u);
        return;
    }

    uint8_t outer_buf[64 + 32];
    for (size_t i = 0; i < 64u; i++) outer_buf[i] = (uint8_t)(k_pad[i] ^ 0x5Cu);
    memcpy(outer_buf + 64u, inner_digest, 32u);
    phud_sha256(outer_buf, sizeof(outer_buf), out);
    phud_secure_zero(k_pad, sizeof(k_pad));
    phud_secure_zero(inner_digest, sizeof(inner_digest));
    phud_secure_zero(outer_buf, sizeof(outer_buf));
}

static inline void phud_hex_encode_lower(const uint8_t *src, size_t len, char *dst_hex) {
    static const char *hex = "0123456789abcdef";
    for (size_t i = 0; i < len; i++) {
        dst_hex[i * 2]     = hex[(src[i] >> 4) & 0x0Fu];
        dst_hex[i * 2 + 1] = hex[src[i] & 0x0Fu];
    }
    dst_hex[len * 2] = '\0';
}

static inline int phud_hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static inline bool phud_hex_decode(const char *hex_str, size_t hex_len, uint8_t *out_bytes, size_t out_cap, size_t *out_len) {
    if ((hex_len & 1u) != 0u || (hex_len / 2u) > out_cap) return false;
    for (size_t i = 0; i < hex_len / 2u; i++) {
        int hi = phud_hex_nibble(hex_str[i * 2]);
        int lo = phud_hex_nibble(hex_str[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out_bytes[i] = (uint8_t)((hi << 4) | lo);
    }
    if (out_len) *out_len = hex_len / 2u;
    return true;
}

static inline bool phud_ct_hex_eq_ci(const char *a, const char *b, size_t expected_len) {
    if (!a || !b) return false;
    size_t la = strlen(a);
    size_t lb = strlen(b);
    if (la != expected_len || lb != expected_len) return false;
    uint8_t diff = 0u;
    for (size_t i = 0; i < expected_len; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'F') ca = (unsigned char)(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'F') cb = (unsigned char)(cb - 'A' + 'a');
        diff |= (uint8_t)(ca ^ cb);
    }
    return diff == 0u;
}

static inline void phud_derive_session_key(const char *auth_hex, uint8_t out_key[32]) {
    char material[128];
    size_t pfx = 19u; /* strlen("PHUD-UNLOCK-KEY-V1:") */
    memcpy(material, "PHUD-UNLOCK-KEY-V1:", pfx);
    size_t n = 0u;
    while (auth_hex && auth_hex[n] && n < 96u) {
        char c = auth_hex[n];
        if (c >= 'A' && c <= 'F') c = (char)(c - 'A' + 'a');
        material[pfx + n] = c;
        n++;
    }
    phud_sha256((const uint8_t *)material, pfx + n, out_key);
    phud_secure_zero(material, sizeof(material));
}

static inline void phud_compute_auth2_hex(
    const char *auth_hex,
    const char *srv_nonce_hex,
    char out_hmac_hex[65]) {
    uint8_t key[32];
    phud_derive_session_key(auth_hex, key);
    char msg[96];
    size_t mlen = 0u;
    memcpy(msg, "AUTH2|", 6u);
    mlen = 6u;
    for (size_t i = 0u; srv_nonce_hex && srv_nonce_hex[i] && mlen + 1u < sizeof(msg); i++) {
        char c = srv_nonce_hex[i];
        if (c >= 'A' && c <= 'F') c = (char)(c - 'A' + 'a');
        msg[mlen++] = c;
    }
    uint8_t mac[32];
    phud_hmac_sha256(key, 32u, (const uint8_t *)msg, mlen, mac);
    phud_hex_encode_lower(mac, 32u, out_hmac_hex);
    phud_secure_zero(key, sizeof(key));
}

static inline void phud_compute_srv_pub_mac_hex(
    const char *auth_hex,
    const char *srv_nonce_hex,
    const char *srv_eph_pub_hex,
    char out_hmac_hex[65]) {
    uint8_t key[32];
    phud_derive_session_key(auth_hex, key);
    char msg[144];
    size_t mlen = 0u;
    memcpy(msg, "SRVPUB|", 7u);
    mlen = 7u;
    for (size_t i = 0u; srv_nonce_hex && srv_nonce_hex[i] && mlen + 1u < sizeof(msg); i++) {
        char c = srv_nonce_hex[i];
        msg[mlen++] = (c >= 'A' && c <= 'F') ? (char)(c - 'A' + 'a') : c;
    }
    if (mlen + 1u < sizeof(msg)) msg[mlen++] = '|';
    for (size_t i = 0u; srv_eph_pub_hex && srv_eph_pub_hex[i] && mlen + 1u < sizeof(msg); i++) {
        char c = srv_eph_pub_hex[i];
        msg[mlen++] = (c >= 'A' && c <= 'F') ? (char)(c - 'A' + 'a') : c;
    }
    uint8_t mac[32];
    phud_hmac_sha256(key, 32u, (const uint8_t *)msg, mlen, mac);
    phud_hex_encode_lower(mac, 32u, out_hmac_hex);
    phud_secure_zero(key, sizeof(key));
}

/* ============================================================================
 * RFC 7748 X25519 Ephemeral ECDH (Forward Secrecy against Offline Brute-Force)
 * ============================================================================ */

typedef int64_t phud_gf25519[16];

static inline void phud_gf_car(phud_gf25519 o) {
    for (int i = 0; i < 16; i++) {
        o[i] += 65536LL;
        int64_t c = o[i] >> 16;
        o[(i + 1) * (i < 15)] += c - 1 + 37 * (c - 1) * (i == 15);
        o[i] -= c * 65536LL;
    }
}

static inline void phud_gf_sel(phud_gf25519 p, phud_gf25519 q, int b) {
    uint64_t mask = 0ULL - (uint64_t)(unsigned int)b;
    int64_t c = (int64_t)mask;
    for (int i = 0; i < 16; i++) {
        int64_t t = c & (p[i] ^ q[i]);
        p[i] ^= t;
        q[i] ^= t;
    }
}

static inline void phud_gf_add(phud_gf25519 o, const phud_gf25519 a, const phud_gf25519 b) {
    for (int i = 0; i < 16; i++) o[i] = a[i] + b[i];
}

static inline void phud_gf_sub(phud_gf25519 o, const phud_gf25519 a, const phud_gf25519 b) {
    for (int i = 0; i < 16; i++) o[i] = a[i] - b[i];
}

static inline void phud_gf_mul(phud_gf25519 o, const phud_gf25519 a, const phud_gf25519 b) {
    int64_t t[31];
    memset(t, 0, sizeof(t));
    for (int i = 0; i < 16; i++) {
        for (int j = 0; j < 16; j++) {
            t[i + j] += a[i] * b[j];
        }
    }
    for (int i = 0; i < 15; i++) t[i] += 38 * t[i + 16];
    for (int i = 0; i < 16; i++) o[i] = t[i];
    phud_gf_car(o);
    phud_gf_car(o);
}

static inline void phud_gf_inv(phud_gf25519 o, const phud_gf25519 inp) {
    phud_gf25519 c;
    for (int i = 0; i < 16; i++) c[i] = inp[i];
    for (int a = 253; a >= 0; a--) {
        phud_gf_mul(c, c, c);
        if (a != 2 && a != 4) phud_gf_mul(c, c, inp);
    }
    for (int i = 0; i < 16; i++) o[i] = c[i];
}

static inline void phud_x25519_scalarmult(uint8_t out[32], const uint8_t scalar[32], const uint8_t point[32]) {
    uint8_t z[32];
    memcpy(z, scalar, 32u);
    z[0] &= 248u;
    z[31] = (uint8_t)((z[31] & 127u) | 64u);

    phud_gf25519 x, a, b, c, d, e, f, k121665;
    memset(a, 0, sizeof(a));
    memset(b, 0, sizeof(b));
    memset(c, 0, sizeof(c));
    memset(d, 0, sizeof(d));
    memset(k121665, 0, sizeof(k121665));
    k121665[0] = 0xDB41;
    k121665[1] = 1;

    for (int i = 0; i < 16; i++) {
        x[i] = (int64_t)point[2 * i] + ((int64_t)point[2 * i + 1] << 8);
    }
    x[15] &= 0x7FFF;
    for (int i = 0; i < 16; i++) b[i] = x[i];
    a[0] = 1;
    d[0] = 1;

    for (int i = 254; i >= 0; --i) {
        int r = (z[i >> 3] >> (i & 7)) & 1;
        phud_gf_sel(a, b, r);
        phud_gf_sel(c, d, r);
        phud_gf_add(e, a, c);
        phud_gf_sub(a, a, c);
        phud_gf_add(c, b, d);
        phud_gf_sub(b, b, d);
        phud_gf_mul(d, e, e);
        phud_gf_mul(f, a, a);
        phud_gf_mul(a, c, a);
        phud_gf_mul(c, b, e);
        phud_gf_add(e, a, c);
        phud_gf_sub(a, a, c);
        phud_gf_mul(b, a, a);
        phud_gf_sub(c, d, f);
        phud_gf_mul(a, c, k121665);
        phud_gf_add(a, a, d);
        phud_gf_mul(c, c, a);
        phud_gf_mul(a, d, f);
        phud_gf_mul(d, b, x);
        phud_gf_mul(b, e, e);
        phud_gf_sel(a, b, r);
        phud_gf_sel(c, d, r);
    }

    phud_gf_inv(c, c);
    phud_gf_mul(a, a, c);
    phud_gf_car(a);
    phud_gf_car(a);
    phud_gf_car(a);

    phud_gf25519 m;
    for (int j = 0; j < 2; j++) {
        m[0] = a[0] - 0xFFED;
        for (int i = 1; i < 15; i++) {
            m[i] = a[i] - 0xFFFF - ((m[i - 1] >> 16) & 1);
            m[i - 1] &= 0xFFFF;
        }
        m[15] = a[15] - 0x7FFF - ((m[14] >> 16) & 1);
        int bflag = (int)((m[15] >> 16) & 1);
        m[14] &= 0xFFFF;
        phud_gf_sel(a, m, 1 - bflag);
    }
    for (int i = 0; i < 16; i++) {
        out[2 * i] = (uint8_t)(a[i] & 0xFF);
        out[2 * i + 1] = (uint8_t)((a[i] >> 8) & 0xFF);
    }
    phud_secure_zero(z, sizeof(z));
}

static inline void phud_x25519_public_from_private(uint8_t out_pub[32], const uint8_t priv[32]) {
    static const uint8_t basepoint9[32] = { 9u };
    phud_x25519_scalarmult(out_pub, priv, basepoint9);
}

static inline bool phud_derive_ecdh_unlock_key(
    const char *auth_hex,
    const char *srv_nonce_hex,
    const uint8_t ecdh_shared[32],
    const char *cli_pub_hex_lower,
    uint8_t out_fs_key[32]) {
    uint8_t zero_chk = 0u;
    for (size_t i = 0; i < 32u; i++) zero_chk |= ecdh_shared[i];
    if (zero_chk == 0u) return false; /* Reject RFC 7748 all-zero low-order shared secret */

    uint8_t psk[32];
    phud_derive_session_key(auth_hex, psk);

    /* msg = ecdh_shared(32B) || "|" || srv_nonce_lower(32B) || "|" || cli_pub_lower(64B) */
    uint8_t kdf_msg[32 + 1 + 32 + 1 + 64];
    size_t pos = 0u;
    memcpy(kdf_msg + pos, ecdh_shared, 32u); pos += 32u;
    kdf_msg[pos++] = '|';
    for (size_t i = 0; i < 32u; i++) {
        char s = srv_nonce_hex[i];
        kdf_msg[pos++] = (uint8_t)((s >= 'A' && s <= 'F') ? (s - 'A' + 'a') : s);
    }
    kdf_msg[pos++] = '|';
    memcpy(kdf_msg + pos, cli_pub_hex_lower, 64u); pos += 64u;

    phud_hmac_sha256(psk, 32u, kdf_msg, pos, out_fs_key);
    phud_secure_zero(psk, sizeof(psk));
    phud_secure_zero(kdf_msg, sizeof(kdf_msg));
    return true;
}

static inline bool phud_unlock_seal(
    const char *auth_hex,
    const char *srv_nonce_hex,
    const uint8_t srv_eph_pub[32],
    const uint8_t cli_eph_priv[32],
    const uint8_t *plaintext,
    size_t pt_len,
    char *out_cmd,
    size_t out_cmd_cap) {
    if (!auth_hex || !srv_nonce_hex || !srv_eph_pub || !cli_eph_priv || !plaintext || pt_len == 0u || pt_len > 224u) {
        return false;
    }
    if (strlen(srv_nonce_hex) != 32u) return false;
    /* "UNLOCK_MAC_ENC:" (15) + cli_pub_hex(64) + ":" + 2*pt_len + ":" + tag_hex(64) + NUL */
    if (out_cmd_cap < (15u + 64u + 1u + pt_len * 2u + 1u + 64u + 1u)) return false;

    uint8_t cli_pub[32];
    uint8_t shared[32];
    phud_x25519_public_from_private(cli_pub, cli_eph_priv);
    phud_x25519_scalarmult(shared, cli_eph_priv, srv_eph_pub);

    char sn[33], cpub_hex[65];
    for (size_t i = 0; i < 32u; i++) {
        char s = srv_nonce_hex[i];
        sn[i] = (s >= 'A' && s <= 'F') ? (char)(s - 'A' + 'a') : s;
    }
    sn[32] = '\0';
    phud_hex_encode_lower(cli_pub, 32u, cpub_hex);

    uint8_t fs_key[32];
    if (!phud_derive_ecdh_unlock_key(auth_hex, sn, shared, cpub_hex, fs_key)) {
        phud_secure_zero(shared, sizeof(shared));
        return false;
    }
    phud_secure_zero(shared, sizeof(shared));

    uint8_t ct[224];
    uint8_t ks[32];
    memset(ks, 0, sizeof(ks));
    for (size_t i = 0; i < pt_len; i++) {
        if ((i % 32u) == 0u) {
            unsigned int blk = (unsigned int)(i / 32u);
            uint8_t enc_msg[128];
            size_t em_len = 0u;
            memcpy(enc_msg + em_len, "ENC|", 4u); em_len += 4u;
            memcpy(enc_msg + em_len, sn, 32u); em_len += 32u;
            enc_msg[em_len++] = '|';
            memcpy(enc_msg + em_len, cpub_hex, 64u); em_len += 64u;
            enc_msg[em_len++] = '|';
            if (blk >= 10u) enc_msg[em_len++] = (uint8_t)('0' + (blk / 10u) % 10u);
            enc_msg[em_len++] = (uint8_t)('0' + (blk % 10u));
            phud_hmac_sha256(fs_key, 32u, enc_msg, em_len, ks);
        }
        ct[i] = (uint8_t)(plaintext[i] ^ ks[i % 32u]);
    }
    char cipher_hex[449];
    phud_hex_encode_lower(ct, pt_len, cipher_hex);

    uint8_t tag_msg[600];
    size_t tm_len = 0u;
    memcpy(tag_msg + tm_len, "TAG|", 4u); tm_len += 4u;
    memcpy(tag_msg + tm_len, sn, 32u); tm_len += 32u;
    tag_msg[tm_len++] = '|';
    memcpy(tag_msg + tm_len, cpub_hex, 64u); tm_len += 64u;
    tag_msg[tm_len++] = '|';
    memcpy(tag_msg + tm_len, cipher_hex, pt_len * 2u); tm_len += pt_len * 2u;

    uint8_t tag[32];
    char tag_hex[65];
    phud_hmac_sha256(fs_key, 32u, tag_msg, tm_len, tag);
    phud_hex_encode_lower(tag, 32u, tag_hex);

    size_t pos = 0u;
    memcpy(out_cmd + pos, "UNLOCK_MAC_ENC:", 15u); pos += 15u;
    memcpy(out_cmd + pos, cpub_hex, 64u); pos += 64u;
    out_cmd[pos++] = ':';
    memcpy(out_cmd + pos, cipher_hex, pt_len * 2u); pos += pt_len * 2u;
    out_cmd[pos++] = ':';
    memcpy(out_cmd + pos, tag_hex, 64u); pos += 64u;
    out_cmd[pos] = '\0';

    phud_secure_zero(fs_key, sizeof(fs_key));
    phud_secure_zero(ks, sizeof(ks));
    phud_secure_zero(ct, sizeof(ct));
    return true;
}

static inline bool phud_unlock_open(
    const char *auth_hex,
    const char *srv_nonce_hex,
    const uint8_t srv_eph_priv[32],
    const char *payload_after_prefix,
    uint8_t *out_pt,
    size_t out_pt_cap,
    size_t *out_pt_len) {
    if (!auth_hex || !srv_nonce_hex || !srv_eph_priv || !payload_after_prefix || !out_pt || out_pt_cap < 2u) {
        return false;
    }
    if (strlen(srv_nonce_hex) != 32u) return false;

    const char *c1 = strchr(payload_after_prefix, ':');
    if (!c1 || (size_t)(c1 - payload_after_prefix) != 64u) return false;
    const char *c2 = strchr(c1 + 1, ':');
    if (!c2) return false;
    size_t cipher_hex_len = (size_t)(c2 - (c1 + 1));
    if (cipher_hex_len < 2u || cipher_hex_len > 448u || (cipher_hex_len & 1u) != 0u) return false;
    const char *tag_hex = c2 + 1;
    if (strlen(tag_hex) != 64u) return false;
    if ((cipher_hex_len / 2u) >= out_pt_cap) return false;

    char sn[33], cpub_hex[65], chex[449];
    for (size_t i = 0; i < 32u; i++) {
        char s = srv_nonce_hex[i];
        if (phud_hex_nibble(s) < 0) return false;
        sn[i] = (s >= 'A' && s <= 'F') ? (char)(s - 'A' + 'a') : s;
    }
    sn[32] = '\0';
    for (size_t i = 0; i < 64u; i++) {
        char c = payload_after_prefix[i];
        if (phud_hex_nibble(c) < 0) return false;
        cpub_hex[i] = (c >= 'A' && c <= 'F') ? (char)(c - 'A' + 'a') : c;
    }
    cpub_hex[64] = '\0';
    for (size_t i = 0; i < cipher_hex_len; i++) {
        char h = c1[1 + i];
        if (phud_hex_nibble(h) < 0) return false;
        chex[i] = (h >= 'A' && h <= 'F') ? (char)(h - 'A' + 'a') : h;
    }
    chex[cipher_hex_len] = '\0';

    uint8_t cli_pub[32];
    size_t cp_len = 0u;
    if (!phud_hex_decode(cpub_hex, 64u, cli_pub, sizeof(cli_pub), &cp_len) || cp_len != 32u) {
        return false;
    }
    uint8_t shared[32];
    phud_x25519_scalarmult(shared, srv_eph_priv, cli_pub);

    uint8_t fs_key[32];
    if (!phud_derive_ecdh_unlock_key(auth_hex, sn, shared, cpub_hex, fs_key)) {
        phud_secure_zero(shared, sizeof(shared));
        return false;
    }
    phud_secure_zero(shared, sizeof(shared));

    uint8_t tag_msg[600];
    size_t tm_len = 0u;
    memcpy(tag_msg + tm_len, "TAG|", 4u); tm_len += 4u;
    memcpy(tag_msg + tm_len, sn, 32u); tm_len += 32u;
    tag_msg[tm_len++] = '|';
    memcpy(tag_msg + tm_len, cpub_hex, 64u); tm_len += 64u;
    tag_msg[tm_len++] = '|';
    memcpy(tag_msg + tm_len, chex, cipher_hex_len); tm_len += cipher_hex_len;

    uint8_t expected_tag[32];
    char expected_tag_hex[65];
    phud_hmac_sha256(fs_key, 32u, tag_msg, tm_len, expected_tag);
    phud_hex_encode_lower(expected_tag, 32u, expected_tag_hex);
    if (!phud_ct_hex_eq_ci(expected_tag_hex, tag_hex, 64u)) {
        phud_secure_zero(fs_key, sizeof(fs_key));
        return false;
    }

    uint8_t ct[224];
    size_t pt_len = 0u;
    if (!phud_hex_decode(chex, cipher_hex_len, ct, sizeof(ct), &pt_len)) {
        phud_secure_zero(fs_key, sizeof(fs_key));
        return false;
    }

    uint8_t ks[32];
    memset(ks, 0, sizeof(ks));
    for (size_t i = 0; i < pt_len; i++) {
        if ((i % 32u) == 0u) {
            unsigned int blk = (unsigned int)(i / 32u);
            uint8_t enc_msg[128];
            size_t em_len = 0u;
            memcpy(enc_msg + em_len, "ENC|", 4u); em_len += 4u;
            memcpy(enc_msg + em_len, sn, 32u); em_len += 32u;
            enc_msg[em_len++] = '|';
            memcpy(enc_msg + em_len, cpub_hex, 64u); em_len += 64u;
            enc_msg[em_len++] = '|';
            if (blk >= 10u) enc_msg[em_len++] = (uint8_t)('0' + (blk / 10u) % 10u);
            enc_msg[em_len++] = (uint8_t)('0' + (blk % 10u));
            phud_hmac_sha256(fs_key, 32u, enc_msg, em_len, ks);
        }
        out_pt[i] = (uint8_t)(ct[i] ^ ks[i % 32u]);
    }
    out_pt[pt_len] = '\0';
    if (out_pt_len) *out_pt_len = pt_len;
    phud_secure_zero(fs_key, sizeof(fs_key));
    phud_secure_zero(ks, sizeof(ks));
    phud_secure_zero(ct, sizeof(ct));
    return true;
}

#endif /* PHUD_VOICE_PROTO_H */
