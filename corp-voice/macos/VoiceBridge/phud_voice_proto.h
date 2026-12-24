#ifndef PHUD_VOICE_PROTO_H
#define PHUD_VOICE_PROTO_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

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

typedef struct {
    float samples[PHUD_RING_CAPACITY];
    atomic_uint write_idx;
    atomic_uint read_idx;
    atomic_uint src_rate;
    atomic_ulong packets_ok;
} phud_float_ring_t;

static inline void phud_float_ring_init(phud_float_ring_t *ring, uint32_t default_rate) {
    memset(ring->samples, 0, sizeof(ring->samples));
    atomic_init(&ring->write_idx, 0u);
    atomic_init(&ring->read_idx, 0u);
    atomic_init(&ring->src_rate, default_rate);
    atomic_init(&ring->packets_ok, 0ul);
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

    uint32_t prefill_samples = ((uint32_t)hdr.sample_rate * PHUD_JITTER_PREFILL_MS) / 1000u;
    uint32_t max_lat_samples = ((uint32_t)hdr.sample_rate * PHUD_MAX_LATENCY_MS) / 1000u;

    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint32_t avail = w - r;

    if (avail + (uint32_t)hdr.pcm_samples > max_lat_samples) {
        uint32_t new_r = (w + (uint32_t)hdr.pcm_samples) - prefill_samples;
        atomic_store_explicit(&ring->read_idx, new_r, memory_order_release);
    }

    const uint8_t *pcm = packet + PHUD_HEADER_BYTES;
    for (size_t i = 0; i < hdr.pcm_samples; i++) {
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

    atomic_store_explicit(&ring->write_idx, w + (uint32_t)hdr.pcm_samples, memory_order_release);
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
    uint32_t avail = w - r;
    if (avail + (uint32_t)count > max_preroll_keep) {
        uint32_t new_r = (w + (uint32_t)count) - max_preroll_keep;
        atomic_store_explicit(&ring->read_idx, new_r, memory_order_release);
    }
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
} phud_resampler_state_t;

static inline void phud_resampler_state_init(phud_resampler_state_t *rs) {
    rs->primed = false;
    rs->frac_pos = 0.0;
    rs->prev_sample = 0.0f;
    rs->cur_sample = 0.0f;
    rs->have_cur = false;
}

static inline void phud_resampler_render(
    phud_resampler_state_t *rs,
    phud_float_ring_t *ring,
    double dst_sample_rate,
    float *out_mono,
    size_t frames) {
    uint32_t src_sr = atomic_load_explicit(&ring->src_rate, memory_order_acquire);
    if (src_sr < 8000u) src_sr = PHUD_UPLINK_SAMPLE_RATE;
    uint32_t prefill = (src_sr * PHUD_JITTER_PREFILL_MS) / 1000u;

    uint32_t avail = phud_float_ring_available(ring);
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

/* Lock-free SPSC int16 capture ring for Mac BlackHole 16ch -> 24kHz Downlink */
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
    double ratio = in_sr / out_sr;
    uint32_t w = atomic_load_explicit(&r->write_idx, memory_order_relaxed);
    uint32_t rd = atomic_load_explicit(&r->read_idx, memory_order_acquire);
    uint32_t max_keep = (uint32_t)((out_sr * PHUD_MAX_LATENCY_MS) / 1000.0);

    while (r->phase < (double)in_frames) {
        size_t idx = (size_t)r->phase;
        float s = in_mono[idx];
        if (idx + 1 < in_frames) {
            float frac = (float)(r->phase - (double)idx);
            s = s + (in_mono[idx + 1] - s) * frac;
        }
        if (s > 1.0f) s = 1.0f;
        if (s < -1.0f) s = -1.0f;
        int32_t pcm = (int32_t)(s * 32767.0f);
        r->samples[w & PHUD_RING_MASK] = (int16_t)pcm;
        w++;
        r->phase += ratio;
    }
    r->phase -= (double)in_frames;
    if (r->phase < 0.0) r->phase = 0.0;

    if ((w - rd) > max_keep) {
        atomic_store_explicit(&r->read_idx, w - (max_keep / 2u), memory_order_release);
    }
    atomic_store_explicit(&r->write_idx, w, memory_order_release);
}

static inline bool phud_downlink_pop_frame(phud_downlink_ring_t *r, int16_t *out_pcm, size_t frame_samples) {
    uint32_t rd = atomic_load_explicit(&r->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&r->write_idx, memory_order_acquire);
    if ((w - rd) < (uint32_t)frame_samples) {
        return false;
    }
    for (size_t i = 0; i < frame_samples; i++) {
        out_pcm[i] = r->samples[(rd + (uint32_t)i) & PHUD_RING_MASK];
    }
    atomic_store_explicit(&r->read_idx, rd + (uint32_t)frame_samples, memory_order_release);
    return true;
}

#endif /* PHUD_VOICE_PROTO_H */
