#ifndef PHUD_PROTO_H
#define PHUD_PROTO_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define PHUD_HEADER_BYTES 12
#define PHUD_DEFAULT_UDP_PORT 48010
#define PHUD_DEFAULT_SAMPLE_RATE 16000
#define PHUD_RING_CAPACITY 16384u /* Power of 2 (~1.02s @ 16kHz) */
#define PHUD_RING_MASK (PHUD_RING_CAPACITY - 1u)
#define PHUD_JITTER_PREFILL_SAMPLES 640u /* 40ms @ 16kHz (2 x 20ms frames) */
#define PHUD_MAX_LATENCY_SAMPLES 1920u   /* Cap buffer at 120ms @ 16kHz to prevent drift */

typedef struct {
    uint32_t seq;
    uint16_t sample_rate;
    uint16_t channels;
    size_t pcm_samples; /* Number of int16 samples per channel */
} phud_frame_header_t;

static inline size_t phud_encode_packet(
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

static inline bool phud_decode_header(
    const uint8_t *buf,
    size_t len,
    phud_frame_header_t *out_hdr) {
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
    if (sr < 8000u || sr > 96000u || ch < 1u || ch > 2u) {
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
    atomic_ulong packets_bad;
} phud_jitter_ring_t;

static inline void phud_ring_init(phud_jitter_ring_t *ring) {
    memset(ring->samples, 0, sizeof(ring->samples));
    atomic_init(&ring->write_idx, 0u);
    atomic_init(&ring->read_idx, 0u);
    atomic_init(&ring->src_rate, PHUD_DEFAULT_SAMPLE_RATE);
    atomic_init(&ring->packets_ok, 0ul);
    atomic_init(&ring->packets_bad, 0ul);
}

static inline uint32_t phud_ring_available(const phud_jitter_ring_t *ring) {
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    return w - r;
}

static inline bool phud_ring_ingest_udp_packet(
    phud_jitter_ring_t *ring,
    const uint8_t *packet,
    size_t packet_len) {
    phud_frame_header_t hdr;
    if (!phud_decode_header(packet, packet_len, &hdr)) {
        atomic_fetch_add_explicit(&ring->packets_bad, 1ul, memory_order_relaxed);
        return false;
    }

    atomic_store_explicit(&ring->src_rate, (uint32_t)hdr.sample_rate, memory_order_release);

    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint32_t avail = w - r;

    /* Bound maximum latency so temporary stalls never create multi-second voice lag */
    if (avail + (uint32_t)hdr.pcm_samples > PHUD_MAX_LATENCY_SAMPLES) {
        uint32_t target_keep = PHUD_JITTER_PREFILL_SAMPLES;
        uint32_t new_r = (w + (uint32_t)hdr.pcm_samples) - target_keep;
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

typedef struct {
    bool primed;
    double frac_pos;
    float prev_sample;
    float cur_sample;
    bool have_cur;
} phud_resampler_t;

static inline void phud_resampler_init(phud_resampler_t *rs) {
    rs->primed = false;
    rs->frac_pos = 0.0;
    rs->prev_sample = 0.0f;
    rs->cur_sample = 0.0f;
    rs->have_cur = false;
}

static inline bool phud_ring_pop_one(phud_jitter_ring_t *ring, float *out) {
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    if (r == w) {
        return false;
    }
    *out = ring->samples[r & PHUD_RING_MASK];
    atomic_store_explicit(&ring->read_idx, r + 1u, memory_order_release);
    return true;
}

/* Real-time lock-free render function (safe inside CoreAudio AURenderCallback) */
static inline void phud_resampler_render_mono(
    phud_resampler_t *rs,
    phud_jitter_ring_t *ring,
    double dst_sample_rate,
    float *out_mono,
    size_t frames) {
    uint32_t avail = phud_ring_available(ring);
    if (!rs->primed) {
        if (avail < PHUD_JITTER_PREFILL_SAMPLES) {
            for (size_t i = 0; i < frames; i++) {
                rs->cur_sample *= 0.92f;
                out_mono[i] = rs->cur_sample;
            }
            return;
        }
        rs->primed = true;
        if (!rs->have_cur) {
            float s0 = 0.0f;
            if (phud_ring_pop_one(ring, &s0)) {
                rs->prev_sample = s0;
                rs->cur_sample = s0;
                rs->have_cur = true;
            }
        }
    }

    uint32_t src_sr = atomic_load_explicit(&ring->src_rate, memory_order_acquire);
    if (src_sr < 8000u) {
        src_sr = PHUD_DEFAULT_SAMPLE_RATE;
    }
    double step = (double)src_sr / (dst_sample_rate > 1000.0 ? dst_sample_rate : 48000.0);

    for (size_t i = 0; i < frames; i++) {
        while (rs->frac_pos >= 1.0) {
            rs->frac_pos -= 1.0;
            rs->prev_sample = rs->cur_sample;
            float next_s = 0.0f;
            if (!phud_ring_pop_one(ring, &next_s)) {
                /* Underrun: smoothly decay to zero and wait for 40ms prefill again */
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

#endif /* PHUD_PROTO_H */
