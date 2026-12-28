#ifndef PHUD_DICTATION_H
#define PHUD_DICTATION_H

/* Commands live on the authenticated, ordered voice connection. The id binds a
 * release or a transcript to one press. Only one press can own the global Fn. */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { DICT_IDLE, DICT_PHONE, DICT_FN };
typedef struct {
    unsigned long owner;
    char id[9];
    uint64_t started, renewed;
    // A multi-frame transcript is written once, after all declared bytes arrive.
    size_t expected, received;
    char text[32768 + 1];
    int route;
} dict_press_t;

typedef struct {
    bool (*focus)(void);
    bool (*same_focus)(void);
    bool (*start_fn)(void);
    bool (*insert)(const char *);
    void (*release)(void);
} dict_actions_t;

static bool dict_expired(const dict_press_t *p, uint64_t now) {
    return now - p->renewed >= 3000 || now - p->started >= 65000;
}

static void dict_reset(dict_press_t *p, const dict_actions_t *a) {
    if (p->route != DICT_IDLE) a->release();
    memset(p, 0, sizeof(*p));
}

/* No transcript in replies, status files or logs. Caller serializes access. */
static void dict_command(dict_press_t *p, const dict_actions_t *a, unsigned long sid,
                         bool allowed, uint64_t now, const char *cmd, char reply[40]) {
    reply[0] = 0;
    const char *colon = strchr(cmd, ':');
    if (!colon || strlen(cmd) > 1024 || strlen(colon + 1) < 8) return;
    const char *id = colon + 1;
    if (strspn(id, "0123456789abcdefABCDEF") != 8) return;
    bool text = !strncmp(cmd, "DICT_TEXT:", 10);
    bool size = !strncmp(cmd, "DICT_SIZE:", 10);
    if ((text || size) ? (id[8] != ':' || !id[9]) : id[8] != 0) return;
    bool draft = !strncmp(cmd, "DICT_DRAFT:", 11);
    bool begin = draft || !strncmp(cmd, "DICT_BEGIN:", 11);
    bool keep = !strncmp(cmd, "DICT_KEEP:", 10);
    bool end = !strncmp(cmd, "DICT_END:", 9);
    if (!begin && !keep && !end && !text && !size) return;
    bool owns = p->owner == sid && p->route && !memcmp(id, p->id, 8);
    if (end) {
        if (owns) dict_reset(p, a);
        return;
    }
    const char *result = "BLOCKED";
    if (owns && (!allowed || dict_expired(p, now) || !a->same_focus())) {
        dict_reset(p, a);
    } else if (allowed && begin && (owns || !p->route)) {
        if (!owns && a->focus()) {
            p->owner = sid;
            memcpy(p->id, id, 8);
            p->started = p->renewed = now;
            p->route = !draft && a->start_fn() ? DICT_FN : DICT_PHONE;
        }
        if (p->route) result = p->route == DICT_FN ? "FN" : "PHONE";
    } else if (owns && keep) {
        p->renewed = now;
        return;
    } else if (owns && size && p->route == DICT_PHONE) {
        const char *number = id + 9;
        size_t bytes = 0;
        size_t digits = strspn(number, "0123456789");
        if (digits && digits <= 5 && !number[digits] && !p->expected) {
            for (size_t i = 0; i < digits; ++i) bytes = bytes * 10 + (size_t)(number[i] - '0');
        }
        if (bytes && bytes < sizeof p->text) {
            p->expected = bytes;
            p->renewed = now;
            return;
        }
        dict_reset(p, a);
    } else if (owns && text && p->route == DICT_PHONE) {
        const char *s = id + 9;
        bool clean = true;
        for (const unsigned char *c = (const unsigned char *)s; *c; ++c)
            if (*c < 32 || *c == 127) clean = false;
        size_t len = strlen(s);
        if (clean && p->expected) {
            if (len > p->expected - p->received) clean = false;
            else {
                memcpy(p->text + p->received, s, len);
                p->received += len;
                p->renewed = now;
                if (p->received < p->expected) return;
                p->text[p->received] = 0;
                s = p->text;
            }
        }
        if (clean && a->insert(s)) result = "INSERTED";
        dict_reset(p, a);
    }
    snprintf(reply, 40, "DICT:%.8s:%s", id, result);
}
#endif
