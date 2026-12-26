#ifndef PHUD_RFB_ARD_H
#define PHUD_RFB_ARD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct phud_rfb_client phud_rfb_client_t;

/* Self-test for BigInt modpow, MD5, AES-128-ECB, and Apple ARD DH packet construction. Returns 0 on success. */
int phud_rfb_crypto_selftest(void);

/* One-shot Apple ARD unlock probe: authenticates via ARD Type 30 to unlock macOS loginwindow, reads ServerInit, and closes. */
int phud_rfb_unlock_only(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    char *err_buf,
    size_t err_cap
);

phud_rfb_client_t *phud_rfb_create(void);
void phud_rfb_destroy(phud_rfb_client_t *cli);

/* Connects to macOS Screen Sharing (:5900), negotiates RFB 3.8 + ARD Type 30 (or None), and requests initial frame.
 * Returns 0 on success, -2 on authentication failure, -1 on network/protocol error. */
int phud_rfb_connect(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    char *err_buf,
    size_t err_cap
);

/* Extended connect with optional 16-bit RGB555 native Quartz turbo pixel format and custom TCP connect timeout (ms). */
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
);

/* Lightweight Screen Sharing (:5900) unlock-lease handshake:
 * Authenticates ARD Type 30, omits ContinuousUpdates (-313) and full-desktop pixel allocation,
 * requests only a single 1x1 bootstrap rect so screensharingd binds the console unlock lease,
 * and never re-requests incremental/full frames during idle lease keepalive. */
int phud_rfb_connect_unlock_lease(
    phud_rfb_client_t *cli,
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    int connect_timeout_ms,
    char *err_buf,
    size_t err_cap
);

/* Polls an idle unlock-lease RFB connection for up to timeout_ms and drains any unsolicited RFB server packets
 * without requesting new frames. Returns 0 while alive, <0 on EOF/disconnect/cancel/protocol error. */
int phud_rfb_poll_lease_alive(phud_rfb_client_t *cli, int timeout_ms);

/* Processes one incoming RFB server message. Returns 1 if framebuffer updated, 0 on non-visual msg, <0 on disconnect/error. */
int phud_rfb_step(phud_rfb_client_t *cli);

/* Non-blocking socket peek: returns 1 if another RFB packet is already waiting in kernel recv buffer, 0 otherwise. */
int phud_rfb_has_pending_data(phud_rfb_client_t *cli);

/* Explicitly requests a framebuffer update (e.g. immediately after mouse click / key event). */
int phud_rfb_request_update(phud_rfb_client_t *cli, uint8_t incremental);

uint64_t phud_rfb_frame_seq(phud_rfb_client_t *cli);
int phud_rfb_get_dimensions(phud_rfb_client_t *cli, int *out_w, int *out_h);

/* Thread-safe read of latest server-pushed cursor position from RFB PointerPos (-232) pseudo-encoding.
 * Returns 1 if server has sent at least one PointerPos update (seq > 0), 0 otherwise. */
int phud_rfb_get_server_cursor(phud_rfb_client_t *cli, int *out_x, int *out_y, uint64_t *out_seq);

/* Thread-safe copy of BGRA pixels (little-endian [B, G, R, 255] = 0xFFRRGGBB uint32).
 * Returns required byte size if dst_bgra is NULL or dst_cap is smaller than w*h*4, otherwise copies and returns w*h*4. */
size_t phud_rfb_copy_bgra(
    phud_rfb_client_t *cli,
    uint8_t *dst_bgra,
    size_t dst_cap,
    int *out_w,
    int *out_h
);

/* Thread-safe copy of BGRA pixels with automatic 2x box-filter downsampling when framebuffer width > max_width.
 * Pass dst_stride = 0 for tightly packed sw*4 rows, or CGContext.bytesPerRow for 64-byte GPU-aligned rows. */
size_t phud_rfb_copy_bgra_scaled(
    phud_rfb_client_t *cli,
    uint8_t *dst_bgra,
    size_t dst_cap,
    size_t dst_stride,
    int max_width,
    int *out_w,
    int *out_h
);

int phud_rfb_send_pointer(phud_rfb_client_t *cli, uint8_t button_mask, uint16_t x, uint16_t y);
int phud_rfb_send_key(phud_rfb_client_t *cli, uint8_t down_flag, uint32_t keysym);
int phud_rfb_send_ascii_text(phud_rfb_client_t *cli, const char *ascii_str);
void phud_rfb_request_cancel(phud_rfb_client_t *cli);
void phud_rfb_close(phud_rfb_client_t *cli);

#ifdef __cplusplus
}
#endif

#endif /* PHUD_RFB_ARD_H */
