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

/* Processes one incoming RFB server message. Returns 1 if framebuffer updated, 0 on non-visual msg, <0 on disconnect/error. */
int phud_rfb_step(phud_rfb_client_t *cli);

uint64_t phud_rfb_frame_seq(phud_rfb_client_t *cli);
int phud_rfb_get_dimensions(phud_rfb_client_t *cli, int *out_w, int *out_h);

/* Thread-safe copy of BGRA pixels (little-endian [B, G, R, 255] = 0xFFRRGGBB uint32).
 * Returns required byte size if dst_bgra is NULL or dst_cap is smaller than w*h*4, otherwise copies and returns w*h*4. */
size_t phud_rfb_copy_bgra(
    phud_rfb_client_t *cli,
    uint8_t *dst_bgra,
    size_t dst_cap,
    int *out_w,
    int *out_h
);

int phud_rfb_send_pointer(phud_rfb_client_t *cli, uint8_t button_mask, uint16_t x, uint16_t y);
int phud_rfb_send_key(phud_rfb_client_t *cli, uint8_t down_flag, uint32_t keysym);
int phud_rfb_send_ascii_text(phud_rfb_client_t *cli, const char *ascii_str);
void phud_rfb_close(phud_rfb_client_t *cli);

#ifdef __cplusplus
}
#endif

#endif /* PHUD_RFB_ARD_H */
