#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "phud_voice_proto.h"
#include "../../common/phud_rfb_ard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <ApplicationServices/ApplicationServices.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <spawn.h>
extern char **environ;
#endif

#ifndef PHUD_BRIDGE_VERSION
#define PHUD_BRIDGE_VERSION "1.8.5"
#endif

/* Runtime IPC directory & legacy migration note:
 * Pre-v1.7.4 placed IPC files in world-writable /tmp (e.g. legacy /tmp/pockethud-sck-audio.sock,
 * /tmp/pockethud-voice-session.json, /tmp/pockethud-voice-meta.txt, /tmp/armux-saved-audio-uids.txt).
 * v1.7.4+ isolates all runtime IPC inside a private 0700 user-owned directory:
 *   1) Prefer ~/.pockethud-voice/run (when <dir>/sck-audio.sock UTF-8 length <= 100 bytes)
 *   2) Fall back to /private/tmp/phud-<uid> (or /tmp/phud-<uid> on Linux) for long usernames.
 */
#define PHUD_LEGACY_SAVED_AUDIO_UID_FILE "/tmp/armux-saved-audio-uids.txt"
#define PHUD_LEGACY_SCK_SOCK_PATH "/tmp/pockethud-sck-audio.sock"

static atomic_int g_running = 1;
#ifdef __APPLE__
static atomic_int g_parent_died = 0;
static int g_sig_pipe[2] = { -1, -1 };
static pid_t g_launch_ppid = -1;
#endif
static atomic_int g_active_client_fd = -1;
static atomic_int g_active_worker_count = 0;
static atomic_int g_active_lease_workers = 0;
static atomic_int g_preauth_inflight = 0;
static atomic_int g_test_mock_locked = -1;
static atomic_uint g_test_rfb_port_override = 0u;
static atomic_ullong g_lock_state_seq = 0ULL;
static atomic_ulong g_last_client_epoch = 0;
static atomic_ullong g_total_up_pkts = 0;
static atomic_ullong g_total_down_pkts = 0;
static atomic_ulong g_tmp_file_seq = 0;

static char g_run_dir[256] = {0};
static char g_sck_sock_path[288] = {0};
static char g_saved_audio_uid_path[288] = {0};

#ifdef __APPLE__
static void wake_signal_pipe(void) {
    if (g_sig_pipe[1] >= 0) {
        const char ch = 'x';
        ssize_t wr = write(g_sig_pipe[1], &ch, 1);
        (void)wr;
    }
}

static bool set_fd_nonblocking(int fd) {
    if (fd < 0) return false;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return false;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}
#endif

static bool bridge_should_exit(void) {
    if (atomic_load_explicit(&g_running, memory_order_acquire) == 0) return true;
#ifdef __APPLE__
    if (g_launch_ppid > 1 && getppid() != g_launch_ppid) {
        atomic_store_explicit(&g_parent_died, 1, memory_order_release);
        atomic_store_explicit(&g_running, 0, memory_order_release);
        wake_signal_pipe();
        return true;
    }
#endif
    return false;
}

#ifdef __APPLE__
static void on_sig(int sig) {
    int saved_errno = errno;
    (void)sig;
    atomic_store_explicit(&g_running, 0, memory_order_release);
    wake_signal_pipe();
    errno = saved_errno;
}
#endif

static uint64_t monotonic_ms_now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0u;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void sleep_microseconds(unsigned int usec) {
    struct timespec req;
    req.tv_sec = (time_t)(usec / 1000000u);
    req.tv_nsec = (long)(usec % 1000000u) * 1000L;
    (void)nanosleep(&req, NULL);
}

/* Ensures `dir_path` exists, is NOT a symlink, is owned by getuid(), and has mode 0700. */
static bool ensure_owned_0700_dir(const char *dir_path) {
    if (!dir_path || !dir_path[0]) return false;
    uid_t my_uid = getuid();
    if (mkdir(dir_path, 0700) != 0 && errno != EEXIST) {
        return false;
    }
    struct stat lst;
    if (lstat(dir_path, &lst) != 0) return false;
    if (S_ISLNK(lst.st_mode) || !S_ISDIR(lst.st_mode) || lst.st_uid != my_uid) {
        return false;
    }
    int open_flags = O_RDONLY;
#ifdef O_NOFOLLOW
    open_flags |= O_NOFOLLOW;
#endif
#ifdef O_DIRECTORY
    open_flags |= O_DIRECTORY;
#endif
    int dfd = open(dir_path, open_flags);
    if (dfd < 0) return false;
    struct stat fst;
    if (fstat(dfd, &fst) != 0 || !S_ISDIR(fst.st_mode) || fst.st_uid != my_uid) {
        close(dfd);
        return false;
    }
    if ((fst.st_mode & 0777) != 0700) {
        if (fchmod(dfd, 0700) != 0) {
            close(dfd);
            return false;
        }
    }
    close(dfd);
    return true;
}

static bool resolve_private_run_dir(const char *explicit_dir, char *out_dir, size_t out_cap) {
    if (!out_dir || out_cap < 32u) return false;
    const size_t sock_suffix_len = strlen("/sck-audio.sock");

    if (explicit_dir && explicit_dir[0] != '\0') {
        size_t elen = strlen(explicit_dir);
        while (elen > 1u && explicit_dir[elen - 1u] == '/') elen--;
        if (elen > 0u && elen + 1u < out_cap && (elen + sock_suffix_len) <= 100u) {
            char clean_exp[256];
            if (elen < sizeof(clean_exp)) {
                memcpy(clean_exp, explicit_dir, elen);
                clean_exp[elen] = '\0';
                if (ensure_owned_0700_dir(clean_exp)) {
                    memcpy(out_dir, clean_exp, elen + 1u);
                    return true;
                }
            }
        }
    }

    char home_buf[512] = {0};
    char pw_scratch[4096];
    struct passwd pwd;
    struct passwd *pw_res = NULL;
    if (getpwuid_r(getuid(), &pwd, pw_scratch, sizeof(pw_scratch), &pw_res) == 0 &&
        pw_res && pw_res->pw_dir && pw_res->pw_dir[0] == '/') {
        snprintf(home_buf, sizeof(home_buf), "%s", pw_res->pw_dir);
    } else {
        const char *env_home = getenv("HOME");
        if (env_home && env_home[0] == '/') {
            snprintf(home_buf, sizeof(home_buf), "%s", env_home);
        }
    }

    if (home_buf[0] != '\0') {
        size_t hlen = strlen(home_buf);
        while (hlen > 1u && home_buf[hlen - 1u] == '/') home_buf[--hlen] = '\0';
        char base_dir[560];
        char cand_run[576];
        int bn = snprintf(base_dir, sizeof(base_dir), "%s/.pockethud-voice", home_buf);
        int rn = snprintf(cand_run, sizeof(cand_run), "%s/.pockethud-voice/run", home_buf);
        if (bn > 0 && (size_t)bn < sizeof(base_dir) &&
            rn > 0 && (size_t)rn < sizeof(cand_run) &&
            (size_t)rn + 1u < out_cap &&
            ((size_t)rn + sock_suffix_len) <= 100u) {
            if (ensure_owned_0700_dir(base_dir) && ensure_owned_0700_dir(cand_run)) {
                memcpy(out_dir, cand_run, (size_t)rn + 1u);
                return true;
            }
        }
    }

    char fallback[128];
#ifdef __APPLE__
    struct stat pst;
    const char *tmp_root = (stat("/private/tmp", &pst) == 0 && S_ISDIR(pst.st_mode)) ? "/private/tmp" : "/tmp";
#else
    const char *tmp_root = "/tmp";
#endif
    int fn = snprintf(fallback, sizeof(fallback), "%s/phud-%lu", tmp_root, (unsigned long)getuid());
    if (fn > 0 && (size_t)fn < sizeof(fallback) &&
        (size_t)fn + 1u < out_cap &&
        ((size_t)fn + sock_suffix_len) <= 100u) {
        if (ensure_owned_0700_dir(fallback)) {
            memcpy(out_dir, fallback, (size_t)fn + 1u);
            return true;
        }
    }
    return false;
}

static bool write_owned_atomic_0600(const char *target_path, const char *data, size_t len) {
    if (!target_path || !target_path[0] || (!data && len > 0u)) return false;
    unsigned long seq = atomic_fetch_add_explicit(&g_tmp_file_seq, 1ul, memory_order_relaxed) + 1ul;
    char tmp_path[384];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld.%lu", target_path, (long)getpid(), seq);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) return false;

    int flags = O_WRONLY | O_CREAT | O_EXCL;
#ifdef O_NOFOLLOW
    flags |= O_NOFOLLOW;
#endif
    int fd = open(tmp_path, flags, 0600);
    if (fd < 0) return false;
    (void)fchmod(fd, 0600);

    size_t off = 0u;
    while (off < len) {
        ssize_t wr = write(fd, data + off, len - off);
        if (wr <= 0) {
            if (wr < 0 && errno == EINTR) continue;
            close(fd);
            unlink(tmp_path);
            return false;
        }
        off += (size_t)wr;
    }
    if (close(fd) != 0) {
        unlink(tmp_path);
        return false;
    }
    if (rename(tmp_path, target_path) != 0) {
        unlink(tmp_path);
        return false;
    }
    return true;
}

static bool read_owned_regular_file(const char *path, char *out_buf, size_t out_cap, size_t *out_len) {
    if (!path || !path[0] || !out_buf || out_cap < 2u) return false;
    out_buf[0] = '\0';
    if (out_len) *out_len = 0u;
    int flags = O_RDONLY;
#ifdef O_NOFOLLOW
    flags |= O_NOFOLLOW;
#endif
    int fd = open(path, flags);
    if (fd < 0) return false;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid() ||
        st.st_size < 0 || (size_t)st.st_size >= out_cap) {
        close(fd);
        return false;
    }
    size_t total = 0u;
    size_t target = (size_t)st.st_size;
    while (total < target) {
        ssize_t rd = read(fd, out_buf + total, target - total);
        if (rd < 0) {
            if (errno == EINTR) continue;
            close(fd);
            out_buf[0] = '\0';
            return false;
        }
        if (rd == 0) break;
        total += (size_t)rd;
    }
    close(fd);
    out_buf[total] = '\0';
    if (out_len) *out_len = total;
    return true;
}

static void json_escape_string(const char *src, char *dst, size_t dst_cap) {
    if (!dst || dst_cap == 0u) return;
    dst[0] = '\0';
    if (!src) return;
    size_t pos = 0u;
    for (const unsigned char *p = (const unsigned char *)src; *p != '\0'; p++) {
        unsigned char c = *p;
        const char *esc = NULL;
        char u_esc[7];
        if (c == '"') esc = "\\\"";
        else if (c == '\\') esc = "\\\\";
        else if (c == '\b') esc = "\\b";
        else if (c == '\f') esc = "\\f";
        else if (c == '\n') esc = "\\n";
        else if (c == '\r') esc = "\\r";
        else if (c == '\t') esc = "\\t";
        else if (c < 0x20u) {
            snprintf(u_esc, sizeof(u_esc), "\\u%04x", (unsigned int)c);
            esc = u_esc;
        }
        if (esc) {
            size_t el = strlen(esc);
            if (pos + el >= dst_cap) break;
            memcpy(dst + pos, esc, el);
            pos += el;
        } else {
            if (pos + 1u >= dst_cap) break;
            dst[pos++] = (char)c;
        }
    }
    dst[pos] = '\0';
}

static bool send_all_bytes(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        int flags = 0;
#ifdef MSG_NOSIGNAL
        flags = MSG_NOSIGNAL;
#endif
        ssize_t n = send(fd, buf + off, len - off, flags);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static bool recv_all_bytes(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static bool constant_time_eq(const char *a, const char *b) {
    size_t la = strlen(a);
    size_t lb = strlen(b);
    if (la == 0 || la != lb) return false;
    uint8_t diff = 0;
    for (size_t i = 0; i < la; i++) {
        uint8_t ca = (uint8_t)a[i];
        uint8_t cb = (uint8_t)b[i];
        if (ca >= 'A' && ca <= 'F') ca = (uint8_t)(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'F') cb = (uint8_t)(cb - 'A' + 'a');
        diff |= (uint8_t)(ca ^ cb);
    }
    return diff == 0;
}

#ifdef __APPLE__
static void trigger_macos_shortcut(const char *cmd, const atomic_int *alive_flag) {
    if (!cmd) return;
    if (alive_flag && atomic_load_explicit(alive_flag, memory_order_acquire) == 0) return;
    if (strcmp(cmd, "WAKE_OPTION") == 0) {
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)61, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)61, false);
        if (down && up) {
            CGEventSetFlags(down, kCGEventFlagMaskAlternate);
            CGEventPost(kCGHIDEventTap, down);
            usleep(45000);
            CGEventSetFlags(up, 0);
            CGEventPost(kCGHIDEventTap, up);
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
    } else if (strcmp(cmd, "DOUBLE_ESC") == 0) {
        for (int i = 0; i < 2; i++) {
            if (alive_flag && atomic_load_explicit(alive_flag, memory_order_acquire) == 0) break;
            CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)53, true);
            CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)53, false);
            if (down && up) {
                CGEventPost(kCGHIDEventTap, down);
                usleep(30000);
                CGEventPost(kCGHIDEventTap, up);
            }
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            if (i == 0) usleep(55000);
        }
    } else if (strcmp(cmd, "OPT_SPACE") == 0) {
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)49, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)49, false);
        if (down && up) {
            CGEventSetFlags(down, kCGEventFlagMaskAlternate);
            CGEventPost(kCGHIDEventTap, down);
            usleep(40000);
            CGEventSetFlags(up, 0);
            CGEventPost(kCGHIDEventTap, up);
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
    }
}

static void handle_remote_input_cmd(const char *cmd, const atomic_int *alive_flag) {
    if (!cmd) return;
    if (alive_flag && atomic_load_explicit(alive_flag, memory_order_acquire) == 0) return;
    if (strncmp(cmd, "MOUSE_REL:", 10) == 0) {
        int dx = 0, dy = 0;
        if (sscanf(cmd + 10, "%d,%d", &dx, &dy) == 2) {
            CGEventRef probe = CGEventCreate(NULL);
            CGPoint cur = probe ? CGEventGetLocation(probe) : CGPointMake(640, 400);
            if (probe) CFRelease(probe);
            CGDirectDisplayID main_id = CGMainDisplayID();
            double max_w = (double)CGDisplayPixelsWide(main_id);
            double max_h = (double)CGDisplayPixelsHigh(main_id);
            if (max_w < 100.0) max_w = 1920.0;
            if (max_h < 100.0) max_h = 1080.0;
            double nx = cur.x + (double)dx;
            double ny = cur.y + (double)dy;
            if (nx < 0.0) nx = 0.0;
            if (ny < 0.0) ny = 0.0;
            if (nx >= max_w) nx = max_w - 1.0;
            if (ny >= max_h) ny = max_h - 1.0;
            CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(nx, ny), kCGMouseButtonLeft);
            if (mv) {
                CGEventPost(kCGHIDEventTap, mv);
                CFRelease(mv);
            }
        }
    } else if (strncmp(cmd, "MOUSE_CLICK:", 12) == 0) {
        int btn = atoi(cmd + 12);
        CGEventRef probe = CGEventCreate(NULL);
        CGPoint cur = probe ? CGEventGetLocation(probe) : CGPointMake(640, 400);
        if (probe) CFRelease(probe);
        if (btn == 1 || btn == 2) {
            CGEventType down_t = (btn == 2) ? kCGEventRightMouseDown : kCGEventLeftMouseDown;
            CGEventType up_t = (btn == 2) ? kCGEventRightMouseUp : kCGEventLeftMouseUp;
            CGMouseButton mb = (btn == 2) ? kCGMouseButtonRight : kCGMouseButtonLeft;
            CGEventRef d = CGEventCreateMouseEvent(NULL, down_t, cur, mb);
            CGEventRef u = CGEventCreateMouseEvent(NULL, up_t, cur, mb);
            if (d && u) {
                CGEventPost(kCGHIDEventTap, d);
                usleep(22000);
                CGEventPost(kCGHIDEventTap, u);
            }
            if (d) CFRelease(d);
            if (u) CFRelease(u);
        } else if (btn == 4 || btn == 5) {
            int32_t lines = (btn == 4) ? 4 : -4;
            CGEventRef sc = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, lines);
            if (sc) {
                CGEventPost(kCGHIDEventTap, sc);
                CFRelease(sc);
            }
        }
    } else if (strncmp(cmd, "KEY_SPECIAL:", 12) == 0) {
        const char *k = cmd + 12;
        CGKeyCode kc = 0xFFFF;
        if (strcmp(k, "RETURN") == 0 || strcmp(k, "ENTER") == 0) kc = 36;
        else if (strcmp(k, "BACKSPACE") == 0) kc = 51;
        else if (strcmp(k, "TAB") == 0) kc = 48;
        else if (strcmp(k, "SPACE") == 0) kc = 49;
        else if (strcmp(k, "ESC") == 0) kc = 53;
        else if (strcmp(k, "UP") == 0) kc = 126;
        else if (strcmp(k, "DOWN") == 0) kc = 125;
        else if (strcmp(k, "LEFT") == 0) kc = 123;
        else if (strcmp(k, "RIGHT") == 0) kc = 124;
        if (kc != 0xFFFF) {
            CGEventRef d = CGEventCreateKeyboardEvent(NULL, kc, true);
            CGEventRef u = CGEventCreateKeyboardEvent(NULL, kc, false);
            if (d && u) {
                CGEventPost(kCGHIDEventTap, d);
                usleep(20000);
                CGEventPost(kCGHIDEventTap, u);
            }
            if (d) CFRelease(d);
            if (u) CFRelease(u);
        }
    } else if (strncmp(cmd, "KEY_COMBO:", 10) == 0) {
        const char *cb = cmd + 10;
        CGKeyCode kc = 0xFFFF;
        CGEventFlags fl = kCGEventFlagMaskCommand;
        if (strcmp(cb, "CMD_C") == 0) kc = 8;
        else if (strcmp(cb, "CMD_V") == 0) kc = 9;
        else if (strcmp(cb, "CMD_X") == 0) kc = 7;
        else if (strcmp(cb, "CMD_Z") == 0) kc = 6;
        else if (strcmp(cb, "CMD_A") == 0) kc = 0;
        else if (strcmp(cb, "CMD_S") == 0) kc = 1;
        else if (strcmp(cb, "CMD_W") == 0) kc = 13;
        else if (strcmp(cb, "CMD_SHIFT_Z") == 0) { kc = 6; fl = kCGEventFlagMaskCommand | kCGEventFlagMaskShift; }
        else if (strcmp(cb, "CTRL_SPACE") == 0) { kc = 49; fl = kCGEventFlagMaskControl; }
        else if (strcmp(cb, "CTRL_C") == 0) { kc = 8; fl = kCGEventFlagMaskControl; }
        if (kc != 0xFFFF) {
            CGEventRef d = CGEventCreateKeyboardEvent(NULL, kc, true);
            CGEventRef u = CGEventCreateKeyboardEvent(NULL, kc, false);
            if (d && u) {
                CGEventSetFlags(d, fl);
                CGEventPost(kCGHIDEventTap, d);
                usleep(20000);
                CGEventSetFlags(u, 0);
                CGEventPost(kCGHIDEventTap, u);
            }
            if (d) CFRelease(d);
            if (u) CFRelease(u);
        }
    } else if (strncmp(cmd, "KEY_VK:", 7) == 0) {
        int vk = -1;
        int sh = 0;
        if (sscanf(cmd + 7, "%d:%d", &vk, &sh) >= 1 && vk >= 0 && vk <= 127) {
            CGEventRef d = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)vk, true);
            CGEventRef u = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)vk, false);
            if (d && u) {
                CGEventFlags fl = (sh != 0) ? kCGEventFlagMaskShift : 0;
                CGEventSetFlags(d, fl);
                CGEventPost(kCGHIDEventTap, d);
                usleep(14000);
                CGEventSetFlags(u, 0);
                CGEventPost(kCGHIDEventTap, u);
            }
            if (d) CFRelease(d);
            if (u) CFRelease(u);
        }
    } else if (strncmp(cmd, "KEY_TEXT:", 9) == 0) {
        const char *txt = cmd + 9;
        if (*txt) {
            CFStringRef cfs = CFStringCreateWithCString(kCFAllocatorDefault, txt, kCFStringEncodingUTF8);
            if (cfs) {
                CFIndex total_len = CFStringGetLength(cfs);
                CFIndex offset = 0;
                while (offset < total_len) {
                    if (alive_flag && atomic_load_explicit(alive_flag, memory_order_acquire) == 0) break;
                    CFIndex chunk = total_len - offset;
                    if (chunk > 64) chunk = 64;
                    UniChar ubuf[64];
                    CFStringGetCharacters(cfs, CFRangeMake(offset, chunk), ubuf);
                    CGEventRef d = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)0, true);
                    CGEventRef u = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)0, false);
                    if (d && u) {
                        CGEventKeyboardSetUnicodeString(d, (UniCharCount)chunk, ubuf);
                        CGEventKeyboardSetUnicodeString(u, (UniCharCount)chunk, ubuf);
                        CGEventPost(kCGHIDEventTap, d);
                        usleep(12000);
                        CGEventPost(kCGHIDEventTap, u);
                    }
                    if (d) CFRelease(d);
                    if (u) CFRelease(u);
                    offset += chunk;
                    if (offset < total_len) usleep(8000);
                }
                CFRelease(cfs);
            }
        }
    }
}
#else
static void trigger_macos_shortcut(const char *cmd, const atomic_int *alive_flag) {
    (void)cmd;
    (void)alive_flag;
}
static void handle_remote_input_cmd(const char *cmd, const atomic_int *alive_flag) {
    (void)cmd;
    (void)alive_flag;
}
#endif

static bool is_mac_screen_locked_c(void) {
    int mock_v = atomic_load_explicit(&g_test_mock_locked, memory_order_acquire);
    if (mock_v >= 0) {
        return (mock_v != 0);
    }
#ifdef __APPLE__
    CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
    if (!dict) return false;
    bool locked = false;
    CFTypeRef val = CFDictionaryGetValue(dict, CFSTR("CGSSessionScreenIsLocked"));
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            locked = CFBooleanGetValue((CFBooleanRef)val);
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            int iv = 0;
            if (CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &iv)) {
                locked = (iv != 0);
            }
        }
    }
    CFRelease(dict);
    return locked;
#else
    return false;
#endif
}

#ifdef __APPLE__
static void trigger_sac_lock_screen_immediate_c(void) {
    if (is_mac_screen_locked_c()) return;
    typedef void (*sac_lock_fn_t)(void);
    void *h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY);
    if (h) {
        void *sym = dlsym(h, "SACLockScreenImmediate");
        if (sym) {
            sac_lock_fn_t fn = NULL;
            memcpy(&fn, &sym, sizeof(fn));
            if (fn) {
                fn();
                return;
            }
        }
    }
    /* Fallback: Ctrl + Cmd + Q (virtualKey 12) */
    CGEventRef d = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)12, true);
    CGEventRef u = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)12, false);
    if (d && u) {
        CGEventSetFlags(d, kCGEventFlagMaskCommand | kCGEventFlagMaskControl);
        CGEventPost(kCGHIDEventTap, d);
        usleep(35000);
        CGEventSetFlags(u, 0);
        CGEventPost(kCGHIDEventTap, u);
    }
    if (d) CFRelease(d);
    if (u) CFRelease(u);
}
#endif

#define PHUD_MAX_IO_FRAMES 8192u
#define PHUD_MAX_CAPTURE_CHANNELS 32u

typedef struct {
    phud_float_ring_t uplink_ring;
    pthread_mutex_t uplink_push_mu;
    phud_resampler_state_t uplink_resampler;
    phud_downlink_ring_t downlink_ring;
    pthread_mutex_t downlink_push_mu;
    pthread_mutex_t downlink_pop_mu;
    double out_dev_sr;
    double in_dev_sr;
    uint32_t in_dev_channels;
    bool manage_system_audio;
    atomic_bool duplex_ready;
    atomic_bool uplink_ready;
    atomic_bool downlink_ready;
    atomic_bool duplex_setup_inflight;
    atomic_bool duplex_force_rebuild;
    atomic_bool route_check_inflight;
    atomic_bool missing_bh_cached;
    atomic_bool pending_hal_teardown;
    atomic_uint in_render_err_streak;
    atomic_ullong last_sck_audio_ms;
    float render_scratch[PHUD_MAX_IO_FRAMES];
    float capture_mix_scratch[PHUD_MAX_IO_FRAMES];
#ifdef __APPLE__
    AudioDeviceID bh2_dev;
    AudioDeviceID bh16_dev;
    AudioComponentInstance out_unit;
    AudioComponentInstance in_unit;
    AudioBufferList *capture_abl;
    float *capture_ch_bufs[PHUD_MAX_CAPTURE_CHANNELS];
#endif
} duplex_ctx_t;

struct voice_session;
static pthread_mutex_t g_active_mu = PTHREAD_MUTEX_INITIALIZER;
static struct voice_session *g_active_session = NULL;
static char g_active_client_sess_token[65] = {0};
static unsigned long g_session_counter = 0;
static unsigned long long g_cmd_counter = 0;

static bool parse_valid_client_session_token(const char *raw, char *out_tok, size_t out_cap) {
    if (!raw || !out_tok || out_cap < 65u) return false;
    out_tok[0] = '\0';
    size_t len = strlen(raw);
    while (len > 0u && (raw[len - 1u] == '\r' || raw[len - 1u] == '\n')) {
        len--;
    }
    if (len < 16u || len > 64u || len >= out_cap) {
        return false;
    }
    for (size_t i = 0u; i < len; i++) {
        unsigned char c = (unsigned char)raw[i];
        bool ok = (c >= '0' && c <= '9') ||
                  (c >= 'a' && c <= 'z') ||
                  (c >= 'A' && c <= 'Z');
        if (!ok) {
            return false;
        }
    }
    memcpy(out_tok, raw, len);
    out_tok[len] = '\0';
    return true;
}

typedef struct {
    char in_uid[256];
    char out_uid[256];
    char sys_uid[256];
    char builtin_uid[256];
    int out_vol_ppm;      /* -1 if unknown, 0..1000000 otherwise */
    int out_mute;         /* -1 if unknown, 0 or 1 otherwise */
    int sys_vol_ppm;      /* -1 if unknown, 0..1000000 otherwise */
    int sys_mute;         /* -1 if unknown, 0 or 1 otherwise */
    int builtin_vol_ppm;  /* -1 if unknown, 0..1000000 otherwise */
    int builtin_mute;     /* -1 if unknown, 0 or 1 otherwise */
} phud_saved_audio_state_t;

static void phud_saved_audio_state_init(phud_saved_audio_state_t *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->out_vol_ppm = -1;
    st->out_mute = -1;
    st->sys_vol_ppm = -1;
    st->sys_mute = -1;
    st->builtin_vol_ppm = -1;
    st->builtin_mute = -1;
}

static int parse_bounded_nonneg_int_line(const char *s, size_t len, int max_val) {
    if (!s || len == 0u || len > 9u) return -1;
    long acc = 0;
    for (size_t i = 0u; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return -1;
        acc = acc * 10L + (long)(s[i] - '0');
        if (acc > (long)max_val) return -1;
    }
    return (int)acc;
}

static void parse_saved_audio_state_buf(const char *buf, phud_saved_audio_state_t *st) {
    phud_saved_audio_state_init(st);
    if (!buf || !st) return;
    const char *p = buf;
    while (*p != '\0') {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        while (len > 0u && (p[len - 1u] == '\r' || p[len - 1u] == '\n')) len--;
        if (len > 3u && strncmp(p, "in=", 3) == 0) {
            size_t vl = len - 3u;
            if (vl >= sizeof(st->in_uid)) vl = sizeof(st->in_uid) - 1u;
            memcpy(st->in_uid, p + 3, vl);
            st->in_uid[vl] = '\0';
        } else if (len > 4u && strncmp(p, "out=", 4) == 0) {
            size_t vl = len - 4u;
            if (vl >= sizeof(st->out_uid)) vl = sizeof(st->out_uid) - 1u;
            memcpy(st->out_uid, p + 4, vl);
            st->out_uid[vl] = '\0';
        } else if (len > 4u && strncmp(p, "sys=", 4) == 0) {
            size_t vl = len - 4u;
            if (vl >= sizeof(st->sys_uid)) vl = sizeof(st->sys_uid) - 1u;
            memcpy(st->sys_uid, p + 4, vl);
            st->sys_uid[vl] = '\0';
        } else if (len > 8u && strncmp(p, "builtin=", 8) == 0) {
            size_t vl = len - 8u;
            if (vl >= sizeof(st->builtin_uid)) vl = sizeof(st->builtin_uid) - 1u;
            memcpy(st->builtin_uid, p + 8, vl);
            st->builtin_uid[vl] = '\0';
        } else if (len > 12u && strncmp(p, "out_vol_ppm=", 12) == 0) {
            st->out_vol_ppm = parse_bounded_nonneg_int_line(p + 12, len - 12u, 1000000);
        } else if (len > 9u && strncmp(p, "out_mute=", 9) == 0) {
            st->out_mute = parse_bounded_nonneg_int_line(p + 9, len - 9u, 1);
        } else if (len > 12u && strncmp(p, "sys_vol_ppm=", 12) == 0) {
            st->sys_vol_ppm = parse_bounded_nonneg_int_line(p + 12, len - 12u, 1000000);
        } else if (len > 9u && strncmp(p, "sys_mute=", 9) == 0) {
            st->sys_mute = parse_bounded_nonneg_int_line(p + 9, len - 9u, 1);
        } else if (len > 16u && strncmp(p, "builtin_vol_ppm=", 16) == 0) {
            st->builtin_vol_ppm = parse_bounded_nonneg_int_line(p + 16, len - 16u, 1000000);
        } else if (len > 13u && strncmp(p, "builtin_mute=", 13) == 0) {
            st->builtin_mute = parse_bounded_nonneg_int_line(p + 13, len - 13u, 1);
        }
        if (!nl) break;
        p = nl + 1;
    }
}

static size_t format_saved_audio_state_buf(const phud_saved_audio_state_t *st, char *out_buf, size_t out_cap) {
    if (!st || !out_buf || out_cap == 0u) return 0u;
    int n = snprintf(
        out_buf,
        out_cap,
        "in=%s\n"
        "out=%s\n"
        "sys=%s\n"
        "builtin=%s\n"
        "out_vol_ppm=%d\n"
        "out_mute=%d\n"
        "sys_vol_ppm=%d\n"
        "sys_mute=%d\n"
        "builtin_vol_ppm=%d\n"
        "builtin_mute=%d\n",
        st->in_uid,
        st->out_uid,
        st->sys_uid,
        st->builtin_uid,
        st->out_vol_ppm,
        st->out_mute,
        st->sys_vol_ppm,
        st->sys_mute,
        st->builtin_vol_ppm,
        st->builtin_mute);
    if (n <= 0 || (size_t)n >= out_cap) {
        out_buf[0] = '\0';
        return 0u;
    }
    return (size_t)n;
}

static void merge_saved_audio_state_snapshot(
    phud_saved_audio_state_t *dst,
    const phud_saved_audio_state_t *prev,
    bool preserve_existing,
    const char *cur_in_uid,
    const char *cur_out_uid,
    int cur_out_vol_ppm,
    int cur_out_mute,
    const char *cur_sys_uid,
    int cur_sys_vol_ppm,
    int cur_sys_mute,
    const char *cur_builtin_uid,
    int cur_builtin_vol_ppm,
    int cur_builtin_mute) {
    phud_saved_audio_state_init(dst);
    if (!dst || !prev) return;

    if (preserve_existing && prev->in_uid[0] != '\0') {
        snprintf(dst->in_uid, sizeof(dst->in_uid), "%s", prev->in_uid);
    } else if (cur_in_uid && cur_in_uid[0] != '\0') {
        snprintf(dst->in_uid, sizeof(dst->in_uid), "%s", cur_in_uid);
    } else {
        snprintf(dst->in_uid, sizeof(dst->in_uid), "%s", prev->in_uid);
    }

    if (preserve_existing && prev->out_uid[0] != '\0') {
        snprintf(dst->out_uid, sizeof(dst->out_uid), "%s", prev->out_uid);
        dst->out_vol_ppm = prev->out_vol_ppm;
        dst->out_mute = prev->out_mute;
    } else if (cur_out_uid && cur_out_uid[0] != '\0') {
        snprintf(dst->out_uid, sizeof(dst->out_uid), "%s", cur_out_uid);
        dst->out_vol_ppm = cur_out_vol_ppm;
        dst->out_mute = cur_out_mute;
    } else {
        snprintf(dst->out_uid, sizeof(dst->out_uid), "%s", prev->out_uid);
        dst->out_vol_ppm = prev->out_vol_ppm;
        dst->out_mute = prev->out_mute;
    }

    if (preserve_existing && prev->sys_uid[0] != '\0') {
        snprintf(dst->sys_uid, sizeof(dst->sys_uid), "%s", prev->sys_uid);
        dst->sys_vol_ppm = prev->sys_vol_ppm;
        dst->sys_mute = prev->sys_mute;
    } else if (cur_sys_uid && cur_sys_uid[0] != '\0') {
        snprintf(dst->sys_uid, sizeof(dst->sys_uid), "%s", cur_sys_uid);
        dst->sys_vol_ppm = cur_sys_vol_ppm;
        dst->sys_mute = cur_sys_mute;
    } else if (dst->out_uid[0] != '\0') {
        snprintf(dst->sys_uid, sizeof(dst->sys_uid), "%s", dst->out_uid);
        dst->sys_vol_ppm = dst->out_vol_ppm;
        dst->sys_mute = dst->out_mute;
    } else {
        snprintf(dst->sys_uid, sizeof(dst->sys_uid), "%s", prev->sys_uid);
        dst->sys_vol_ppm = prev->sys_vol_ppm;
        dst->sys_mute = prev->sys_mute;
    }

    if (preserve_existing && prev->builtin_uid[0] != '\0') {
        snprintf(dst->builtin_uid, sizeof(dst->builtin_uid), "%s", prev->builtin_uid);
        dst->builtin_vol_ppm = prev->builtin_vol_ppm;
        dst->builtin_mute = prev->builtin_mute;
    } else if (cur_builtin_uid && cur_builtin_uid[0] != '\0') {
        snprintf(dst->builtin_uid, sizeof(dst->builtin_uid), "%s", cur_builtin_uid);
        dst->builtin_vol_ppm = cur_builtin_vol_ppm;
        dst->builtin_mute = cur_builtin_mute;
    } else {
        snprintf(dst->builtin_uid, sizeof(dst->builtin_uid), "%s", prev->builtin_uid);
        dst->builtin_vol_ppm = prev->builtin_vol_ppm;
        dst->builtin_mute = prev->builtin_mute;
    }
}

#ifdef __APPLE__

static bool copy_device_name(AudioDeviceID dev_id, char *out_name, size_t out_cap) {
    CFStringRef cf_name = NULL;
    UInt32 data_size = sizeof(cf_name);
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &data_size, &cf_name) != noErr || !cf_name) {
        return false;
    }
    Boolean ok = CFStringGetCString(cf_name, out_name, (CFIndex)out_cap, kCFStringEncodingUTF8);
    CFRelease(cf_name);
    return ok ? true : false;
}

static uint32_t count_device_channels(AudioDeviceID dev_id, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 prop_size = 0;
    if (AudioObjectGetPropertyDataSize(dev_id, &addr, 0, NULL, &prop_size) != noErr || prop_size == 0) {
        return 0;
    }
    AudioBufferList *abl = (AudioBufferList *)malloc(prop_size);
    if (!abl) return 0;
    uint32_t total = 0;
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &prop_size, abl) == noErr) {
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
            total += abl->mBuffers[i].mNumberChannels;
        }
    }
    free(abl);
    return total;
}

static AudioDeviceID find_audio_device_by_substring(const char *needle, bool require_output, bool require_input) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID matched = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (strstr(name, needle) != NULL) {
                if (require_output && count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) continue;
                if (require_input && count_device_channels(devices[i], kAudioDevicePropertyScopeInput) == 0) continue;
                matched = devices[i];
                break;
            }
        }
    }
    free(devices);
    return matched;
}

static bool copy_device_uid(AudioDeviceID dev_id, char *out_uid, size_t out_cap) {
    CFStringRef cf_uid = NULL;
    UInt32 data_size = sizeof(cf_uid);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &data_size, &cf_uid) != noErr || !cf_uid) {
        return false;
    }
    Boolean ok = CFStringGetCString(cf_uid, out_uid, (CFIndex)out_cap, kCFStringEncodingUTF8);
    CFRelease(cf_uid);
    return ok ? true : false;
}

static UInt32 get_device_transport_type(AudioDeviceID dev_id) {
    UInt32 transport = 0;
    UInt32 sz = sizeof(transport);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &sz, &transport) != noErr) {
        return 0;
    }
    return transport;
}

static bool is_virtual_or_blackhole_name(const char *name) {
    if (!name || !name[0]) return true;
    return strstr(name, "BlackHole") != NULL ||
           strstr(name, "LarkAudio") != NULL ||
           strstr(name, "Feishu") != NULL ||
           strstr(name, "ZoomAudio") != NULL ||
           strstr(name, "Teams Audio") != NULL ||
           strstr(name, "Loopback") != NULL ||
           strstr(name, "Soundflower") != NULL;
}

static AudioDeviceID find_audio_device_by_uid(const char *target_uid, bool require_output, bool require_input) {
    if (!target_uid || !target_uid[0]) return kAudioObjectUnknown;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID matched = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char uid[256];
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_uid(devices[i], uid, sizeof(uid))) continue;
            if (strcmp(uid, target_uid) != 0) continue;
            if (copy_device_name(devices[i], name, sizeof(name)) && strstr(name, "BlackHole") != NULL) continue;
            if (require_output && count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) continue;
            if (require_input && count_device_channels(devices[i], kAudioDevicePropertyScopeInput) == 0) continue;
            matched = devices[i];
            break;
        }
    }
    free(devices);
    return matched;
}

static AudioDeviceID find_physical_device(bool want_input) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID builtin_match = kAudioObjectUnknown;
    AudioDeviceID external_hw_match = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (is_virtual_or_blackhole_name(name)) continue;
            UInt32 transport = get_device_transport_type(devices[i]);
            if (transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate) {
                continue;
            }
            uint32_t ch = count_device_channels(
                devices[i],
                want_input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput);
            if (ch == 0) continue;
            if (transport == kAudioDeviceTransportTypeBuiltIn) {
                if (builtin_match == kAudioObjectUnknown) builtin_match = devices[i];
            } else if (external_hw_match == kAudioObjectUnknown) {
                external_hw_match = devices[i];
            }
        }
    }
    free(devices);
    return builtin_match != kAudioObjectUnknown ? builtin_match : external_hw_match;
}

static AudioDeviceID get_default_device(AudioObjectPropertySelector selector) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev) != noErr) {
        return kAudioObjectUnknown;
    }
    return dev;
}

static bool set_default_device(AudioObjectPropertySelector selector, AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    return AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sz, &dev) == noErr;
}

static double get_device_sample_rate(AudioDeviceID dev) {
    Float64 sr = 48000.0;
    UInt32 sz = sizeof(sr);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &sr) != noErr || sr < 8000.0) {
        return 48000.0;
    }
    return (double)sr;
}

static int print_status_json(void) {
    AudioDeviceID bh2 = find_audio_device_by_substring("BlackHole 2ch", true, true);
    AudioDeviceID bh16 = find_audio_device_by_substring("BlackHole 16ch", true, true);
    AudioDeviceID def_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID def_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);

    char in_name[256] = "Unknown";
    char out_name[256] = "Unknown";
    if (def_in != kAudioObjectUnknown) copy_device_name(def_in, in_name, sizeof(in_name));
    if (def_out != kAudioObjectUnknown) copy_device_name(def_out, out_name, sizeof(out_name));

    bool isolated = (strstr(in_name, "BlackHole 2ch") != NULL) &&
                    (strstr(out_name, "BlackHole 16ch") != NULL);

    char esc_in[520];
    char esc_out[520];
    json_escape_string(in_name, esc_in, sizeof(esc_in));
    json_escape_string(out_name, esc_out, sizeof(esc_out));

    printf("{\"blackhole_2ch\":%s,\"blackhole_16ch\":%s,\"default_input\":\"%s\",\"default_output\":\"%s\",\"isolated\":%s}\n",
           bh2 != kAudioObjectUnknown ? "true" : "false",
           bh16 != kAudioObjectUnknown ? "true" : "false",
           esc_in,
           esc_out,
           isolated ? "true" : "false");
    return 0;
}

static pthread_mutex_t g_audio_route_mu = PTHREAD_MUTEX_INITIALIZER;
static bool g_bridge_owns_isolation = false;
static bool g_audio_isolation_desired = false;
static uint64_t g_audio_route_gen = 0ULL;
static uint64_t g_pending_restore_since_ms = 0ULL;

static const char *effective_saved_audio_uid_path(void) {
    if (g_saved_audio_uid_path[0] != '\0') {
        return g_saved_audio_uid_path;
    }
    return PHUD_LEGACY_SAVED_AUDIO_UID_FILE;
}

static bool owned_regular_file_exists(const char *path) {
    if (!path || !path[0]) return false;
    struct stat st;
    if (lstat(path, &st) != 0) return false;
    return S_ISREG(st.st_mode) && !S_ISLNK(st.st_mode) && st.st_uid == getuid();
}

static bool saved_audio_uids_file_exists_locked(void) {
    return owned_regular_file_exists(effective_saved_audio_uid_path()) ||
           owned_regular_file_exists(PHUD_LEGACY_SAVED_AUDIO_UID_FILE);
}

static bool active_default_audio_is_blackhole_locked(void) {
    AudioDeviceID cur_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
    AudioDeviceID cur_sys = get_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice);
    char name[256];
    if (cur_in != kAudioObjectUnknown && copy_device_name(cur_in, name, sizeof(name)) && strstr(name, "BlackHole") != NULL) {
        return true;
    }
    if (cur_out != kAudioObjectUnknown && copy_device_name(cur_out, name, sizeof(name)) && strstr(name, "BlackHole") != NULL) {
        return true;
    }
    if (cur_sys != kAudioObjectUnknown && copy_device_name(cur_sys, name, sizeof(name)) && strstr(name, "BlackHole") != NULL) {
        return true;
    }
    return false;
}

static AudioDeviceID find_builtin_output_device(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID builtin_match = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (is_virtual_or_blackhole_name(name)) continue;
            if (get_device_transport_type(devices[i]) != kAudioDeviceTransportTypeBuiltIn) continue;
            if (count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) continue;
            builtin_match = devices[i];
            break;
        }
    }
    free(devices);
    return builtin_match;
}

#ifndef kAudioHardwareServiceDeviceProperty_VirtualMainVolume
#define PHUD_PROP_VIRTUAL_MAIN_VOLUME ((AudioObjectPropertySelector)0x766d7663u)
#else
#define PHUD_PROP_VIRTUAL_MAIN_VOLUME kAudioHardwareServiceDeviceProperty_VirtualMainVolume
#endif

static void read_output_device_volume_and_mute(AudioDeviceID dev_id, int *out_vol_ppm, int *out_mute) {
    if (out_vol_ppm) *out_vol_ppm = -1;
    if (out_mute) *out_mute = -1;
    if (dev_id == kAudioObjectUnknown) return;

    char dname[256] = {0};
    if (copy_device_name(dev_id, dname, sizeof(dname)) && strstr(dname, "BlackHole") != NULL) {
        return;
    }

    if (out_vol_ppm) {
        AudioObjectPropertyAddress vm_addr = {
            PHUD_PROP_VIRTUAL_MAIN_VOLUME,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        Float32 vm_vol = 0.0f;
        UInt32 vsz = sizeof(vm_vol);
        if (AudioObjectHasProperty(dev_id, &vm_addr) &&
            AudioObjectGetPropertyData(dev_id, &vm_addr, 0, NULL, &vsz, &vm_vol) == noErr &&
            isfinite(vm_vol)) {
            if (vm_vol < 0.0f) vm_vol = 0.0f;
            if (vm_vol > 1.0f) vm_vol = 1.0f;
            *out_vol_ppm = (int)(vm_vol * 1000000.0f + 0.5f);
        } else {
            AudioObjectPropertyAddress main_vol_addr = {
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyScopeOutput,
                kAudioObjectPropertyElementMain
            };
            Float32 mvol = 0.0f;
            vsz = sizeof(mvol);
            if (AudioObjectHasProperty(dev_id, &main_vol_addr) &&
                AudioObjectGetPropertyData(dev_id, &main_vol_addr, 0, NULL, &vsz, &mvol) == noErr &&
                isfinite(mvol)) {
                if (mvol < 0.0f) mvol = 0.0f;
                if (mvol > 1.0f) mvol = 1.0f;
                *out_vol_ppm = (int)(mvol * 1000000.0f + 0.5f);
            } else {
                float sum = 0.0f;
                int cnt = 0;
                for (UInt32 ch = 1u; ch <= 2u; ch++) {
                    AudioObjectPropertyAddress ch_addr = {
                        kAudioDevicePropertyVolumeScalar,
                        kAudioDevicePropertyScopeOutput,
                        ch
                    };
                    Float32 cvol = 0.0f;
                    vsz = sizeof(cvol);
                    if (AudioObjectHasProperty(dev_id, &ch_addr) &&
                        AudioObjectGetPropertyData(dev_id, &ch_addr, 0, NULL, &vsz, &cvol) == noErr &&
                        isfinite(cvol)) {
                        if (cvol < 0.0f) cvol = 0.0f;
                        if (cvol > 1.0f) cvol = 1.0f;
                        sum += cvol;
                        cnt++;
                    }
                }
                if (cnt > 0) {
                    float avg = sum / (float)cnt;
                    *out_vol_ppm = (int)(avg * 1000000.0f + 0.5f);
                }
            }
        }
    }

    if (out_mute) {
        AudioObjectPropertyAddress main_mute_addr = {
            kAudioDevicePropertyMute,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        UInt32 mmute = 0u;
        UInt32 msz = sizeof(mmute);
        bool got_main = false;
        if (AudioObjectHasProperty(dev_id, &main_mute_addr) &&
            AudioObjectGetPropertyData(dev_id, &main_mute_addr, 0, NULL, &msz, &mmute) == noErr) {
            got_main = true;
            if (mmute != 0u) {
                *out_mute = 1;
                return;
            }
        }
        int ch_seen = 0;
        int ch_muted = 0;
        for (UInt32 ch = 1u; ch <= 2u; ch++) {
            AudioObjectPropertyAddress ch_mute_addr = {
                kAudioDevicePropertyMute,
                kAudioDevicePropertyScopeOutput,
                ch
            };
            UInt32 cm = 0u;
            msz = sizeof(cm);
            if (AudioObjectHasProperty(dev_id, &ch_mute_addr) &&
                AudioObjectGetPropertyData(dev_id, &ch_mute_addr, 0, NULL, &msz, &cm) == noErr) {
                ch_seen++;
                if (cm != 0u) ch_muted++;
            }
        }
        if (ch_seen > 0 && ch_muted == ch_seen) {
            *out_mute = 1;
        } else if (got_main || ch_seen > 0) {
            *out_mute = 0;
        }
    }
}

static void apply_output_device_volume_and_mute(AudioDeviceID dev_id, int vol_ppm, int mute, bool pre_mute_only) {
    if (dev_id == kAudioObjectUnknown) return;
    char dname[256] = {0};
    if (copy_device_name(dev_id, dname, sizeof(dname)) && strstr(dname, "BlackHole") != NULL) {
        return;
    }

    const AudioObjectPropertyElement elems[3] = {
        kAudioObjectPropertyElementMain,
        1u,
        2u
    };

    if (pre_mute_only) {
        if (mute == 0 || mute == 1) { /* Skip unknown legacy states: no safe final mute value. */
            UInt32 mval = 1u;
            for (size_t e = 0u; e < 3u; e++) {
                AudioObjectPropertyAddress mute_addr = {
                    kAudioDevicePropertyMute,
                    kAudioDevicePropertyScopeOutput,
                    elems[e]
                };
                Boolean settable = false;
                if (AudioObjectHasProperty(dev_id, &mute_addr) &&
                    AudioObjectIsPropertySettable(dev_id, &mute_addr, &settable) == noErr &&
                    settable) {
                    (void)AudioObjectSetPropertyData(dev_id, &mute_addr, 0, NULL, sizeof(mval), &mval);
                }
            }
        }
        return;
    }

    /* 1) Restore output volume scalar FIRST */
    if (vol_ppm >= 0 && vol_ppm <= 1000000) {
        Float32 target_vol = (Float32)vol_ppm / 1000000.0f;
        bool applied_vm = false;
        AudioObjectPropertyAddress vm_addr = {
            PHUD_PROP_VIRTUAL_MAIN_VOLUME,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        Boolean vm_settable = false;
        if (AudioObjectHasProperty(dev_id, &vm_addr) &&
            AudioObjectIsPropertySettable(dev_id, &vm_addr, &vm_settable) == noErr &&
            vm_settable) {
            if (AudioObjectSetPropertyData(dev_id, &vm_addr, 0, NULL, sizeof(target_vol), &target_vol) == noErr) {
                applied_vm = true;
            }
        }
        if (!applied_vm) {
            for (size_t e = 0u; e < 3u; e++) {
                AudioObjectPropertyAddress vol_addr = {
                    kAudioDevicePropertyVolumeScalar,
                    kAudioDevicePropertyScopeOutput,
                    elems[e]
                };
                Boolean settable = false;
                if (AudioObjectHasProperty(dev_id, &vol_addr) &&
                    AudioObjectIsPropertySettable(dev_id, &vol_addr, &settable) == noErr &&
                    settable) {
                    (void)AudioObjectSetPropertyData(dev_id, &vol_addr, 0, NULL, sizeof(target_vol), &target_vol);
                }
            }
        }
    }

    /* 2) Restore output mute state LAST (setting VirtualMainVolume > 0 on Apple Silicon can clear mute,
     *    so applying kAudioDevicePropertyMute afterward guarantees pre-session muted Macs stay 100% muted!) */
    if (mute == 0 || mute == 1) {
        UInt32 target_mute = (mute != 0) ? 1u : 0u;
        for (size_t e = 0u; e < 3u; e++) {
            AudioObjectPropertyAddress mute_addr = {
                kAudioDevicePropertyMute,
                kAudioDevicePropertyScopeOutput,
                elems[e]
            };
            Boolean settable = false;
            if (AudioObjectHasProperty(dev_id, &mute_addr) &&
                AudioObjectIsPropertySettable(dev_id, &mute_addr, &settable) == noErr &&
                settable) {
                (void)AudioObjectSetPropertyData(dev_id, &mute_addr, 0, NULL, sizeof(target_mute), &target_mute);
            }
        }
    }
}

static void ensure_blackhole_unmuted_and_audible(AudioDeviceID dev_id) {
    if (dev_id == kAudioObjectUnknown) return;
    const AudioObjectPropertyScope scopes[2] = {
        kAudioDevicePropertyScopeOutput,
        kAudioDevicePropertyScopeInput
    };
    const AudioObjectPropertyElement elems[3] = {
        kAudioObjectPropertyElementMain,
        1u,
        2u
    };
    for (size_t s = 0; s < 2u; s++) {
        for (size_t e = 0; e < 3u; e++) {
            AudioObjectPropertyAddress mute_addr = {
                kAudioDevicePropertyMute,
                scopes[s],
                elems[e]
            };
            Boolean settable = false;
            if (AudioObjectHasProperty(dev_id, &mute_addr) &&
                AudioObjectIsPropertySettable(dev_id, &mute_addr, &settable) == noErr &&
                settable) {
                UInt32 muted = 0;
                UInt32 msz = sizeof(muted);
                if (AudioObjectGetPropertyData(dev_id, &mute_addr, 0, NULL, &msz, &muted) == noErr && muted != 0) {
                    UInt32 unmute = 0;
                    (void)AudioObjectSetPropertyData(dev_id, &mute_addr, 0, NULL, sizeof(unmute), &unmute);
                }
            }

            AudioObjectPropertyAddress vol_addr = {
                kAudioDevicePropertyVolumeScalar,
                scopes[s],
                elems[e]
            };
            settable = false;
            if (AudioObjectHasProperty(dev_id, &vol_addr) &&
                AudioObjectIsPropertySettable(dev_id, &vol_addr, &settable) == noErr &&
                settable) {
                Float32 vol = 1.0f;
                UInt32 vsz = sizeof(vol);
                if (AudioObjectGetPropertyData(dev_id, &vol_addr, 0, NULL, &vsz, &vol) == noErr && vol < 0.20f) {
                    Float32 full_vol = 1.0f;
                    (void)AudioObjectSetPropertyData(dev_id, &vol_addr, 0, NULL, sizeof(full_vol), &full_vol);
                }
            }
        }
    }
}

static void save_current_non_blackhole_audio_uids_locked(bool preserve_existing) {
    AudioDeviceID cur_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
    AudioDeviceID cur_sys = get_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice);
    AudioDeviceID builtin_out = find_builtin_output_device();

    char in_name[256] = {0}, out_name[256] = {0}, sys_name[256] = {0};
    if (cur_in != kAudioObjectUnknown) copy_device_name(cur_in, in_name, sizeof(in_name));
    if (cur_out != kAudioObjectUnknown) copy_device_name(cur_out, out_name, sizeof(out_name));
    if (cur_sys != kAudioObjectUnknown) copy_device_name(cur_sys, sys_name, sizeof(sys_name));

    const char *uid_file = effective_saved_audio_uid_path();
    phud_saved_audio_state_t prev_st;
    phud_saved_audio_state_init(&prev_st);
    char raw_buf[2048];
    if (read_owned_regular_file(uid_file, raw_buf, sizeof(raw_buf), NULL) ||
        read_owned_regular_file(PHUD_LEGACY_SAVED_AUDIO_UID_FILE, raw_buf, sizeof(raw_buf), NULL)) {
        parse_saved_audio_state_buf(raw_buf, &prev_st);
    }

    char cur_in_uid[256] = {0};
    if (cur_in != kAudioObjectUnknown && strstr(in_name, "BlackHole") == NULL) {
        copy_device_uid(cur_in, cur_in_uid, sizeof(cur_in_uid));
    }

    char cur_out_uid[256] = {0};
    int cur_out_vol_ppm = -1;
    int cur_out_mute = -1;
    if (cur_out != kAudioObjectUnknown && strstr(out_name, "BlackHole") == NULL) {
        if (copy_device_uid(cur_out, cur_out_uid, sizeof(cur_out_uid))) {
            read_output_device_volume_and_mute(cur_out, &cur_out_vol_ppm, &cur_out_mute);
        }
    }

    char cur_sys_uid[256] = {0};
    int cur_sys_vol_ppm = -1;
    int cur_sys_mute = -1;
    if (cur_sys != kAudioObjectUnknown && strstr(sys_name, "BlackHole") == NULL) {
        if (copy_device_uid(cur_sys, cur_sys_uid, sizeof(cur_sys_uid))) {
            read_output_device_volume_and_mute(cur_sys, &cur_sys_vol_ppm, &cur_sys_mute);
        }
    }

    char cur_builtin_uid[256] = {0};
    int cur_builtin_vol_ppm = -1;
    int cur_builtin_mute = -1;
    if (builtin_out != kAudioObjectUnknown && copy_device_uid(builtin_out, cur_builtin_uid, sizeof(cur_builtin_uid))) {
        read_output_device_volume_and_mute(builtin_out, &cur_builtin_vol_ppm, &cur_builtin_mute);
    }

    /* When BOTH input and output are already pointing at BlackHole, never overwrite saved physical UIDs with BlackHole;
     * still migrate legacy file or preserve built-in speaker baseline if not yet persisted. */
    if (strstr(in_name, "BlackHole") != NULL && strstr(out_name, "BlackHole") != NULL) {
        if (!owned_regular_file_exists(uid_file) &&
            (prev_st.in_uid[0] || prev_st.out_uid[0] || prev_st.sys_uid[0] || cur_builtin_uid[0])) {
            phud_saved_audio_state_t migrated;
            merge_saved_audio_state_snapshot(
                &migrated, &prev_st, true,
                "", "", -1, -1, "", -1, -1,
                cur_builtin_uid, cur_builtin_vol_ppm, cur_builtin_mute);
            char mbody[1600];
            size_t mn = format_saved_audio_state_buf(&migrated, mbody, sizeof(mbody));
            if (mn > 0u) {
                (void)write_owned_atomic_0600(uid_file, mbody, mn);
            }
        }
        return;
    }

    phud_saved_audio_state_t next_st;
    merge_saved_audio_state_snapshot(
        &next_st,
        &prev_st,
        preserve_existing,
        cur_in_uid,
        cur_out_uid,
        cur_out_vol_ppm,
        cur_out_mute,
        cur_sys_uid,
        cur_sys_vol_ppm,
        cur_sys_mute,
        cur_builtin_uid,
        cur_builtin_vol_ppm,
        cur_builtin_mute);

    char body[1600];
    size_t bn = format_saved_audio_state_buf(&next_st, body, sizeof(body));
    if (bn > 0u) {
        (void)write_owned_atomic_0600(uid_file, body, bn);
    }
}

static bool apply_dual_blackhole_locked(bool preserve_existing_saved) {
    /* ALWAYS snapshot pre-session physical audio device UIDs + output volume + mute state FIRST,
     * even on Macs without BlackHole installed (e.g. ScreenCaptureKit audio mode), so any session-time
     * volume/mute changes are 100% restored upon disconnect! */
    save_current_non_blackhole_audio_uids_locked(preserve_existing_saved);
    if (saved_audio_uids_file_exists_locked()) {
        g_bridge_owns_isolation = true;
    }

    AudioDeviceID bh2_in = find_audio_device_by_substring("BlackHole 2ch", false, true);
    AudioDeviceID bh16_out = find_audio_device_by_substring("BlackHole 16ch", true, false);
    if (bh2_in == kAudioObjectUnknown || bh16_out == kAudioObjectUnknown) {
        fprintf(
            stderr,
            "[ARMux] BlackHole virtual driver missing (BlackHole 2ch=%s, BlackHole 16ch=%s).\n",
            bh2_in != kAudioObjectUnknown ? "found" : "MISSING",
            bh16_out != kAudioObjectUnknown ? "found" : "MISSING");
        return false;
    }
    ensure_blackhole_unmuted_and_audible(bh2_in);
    ensure_blackhole_unmuted_and_audible(bh16_out);
    bool ok_in = set_default_device(kAudioHardwarePropertyDefaultInputDevice, bh2_in);
    bool ok_out = set_default_device(kAudioHardwarePropertyDefaultOutputDevice, bh16_out);
    bool ok_sys = set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, bh16_out);
    if (ok_in || ok_out || ok_sys) {
        g_bridge_owns_isolation = true;
    }
    return ok_in && ok_out;
}

static int configure_dual_blackhole(void) {
    pthread_mutex_lock(&g_audio_route_mu);
    bool ok = apply_dual_blackhole_locked(true);
    pthread_mutex_unlock(&g_audio_route_mu);
    return ok ? print_status_json() : 1;
}

static void resolve_saved_vol_and_mute_for_device(
    AudioDeviceID dev_id,
    const phud_saved_audio_state_t *saved,
    bool prefer_sys_slot,
    int *out_vol_ppm,
    int *out_mute) {
    *out_vol_ppm = -1;
    *out_mute = -1;
    if (dev_id == kAudioObjectUnknown || !saved) return;
    char uid[256] = {0};
    if (!copy_device_uid(dev_id, uid, sizeof(uid)) || uid[0] == '\0') return;

    if (prefer_sys_slot && saved->sys_uid[0] != '\0' && strcmp(uid, saved->sys_uid) == 0) {
        *out_vol_ppm = saved->sys_vol_ppm;
        *out_mute = saved->sys_mute;
        return;
    }
    if (saved->out_uid[0] != '\0' && strcmp(uid, saved->out_uid) == 0) {
        *out_vol_ppm = saved->out_vol_ppm;
        *out_mute = saved->out_mute;
        return;
    }
    if (saved->sys_uid[0] != '\0' && strcmp(uid, saved->sys_uid) == 0) {
        *out_vol_ppm = saved->sys_vol_ppm;
        *out_mute = saved->sys_mute;
        return;
    }
    if (saved->builtin_uid[0] != '\0' && strcmp(uid, saved->builtin_uid) == 0) {
        *out_vol_ppm = saved->builtin_vol_ppm;
        *out_mute = saved->builtin_mute;
    }
}

static void restore_physical_audio_locked(void) {
    const char *uid_file = effective_saved_audio_uid_path();
    phud_saved_audio_state_t saved;
    phud_saved_audio_state_init(&saved);
    bool had_saved_state = false;
    char raw_buf[2048];
    if (read_owned_regular_file(uid_file, raw_buf, sizeof(raw_buf), NULL) ||
        read_owned_regular_file(PHUD_LEGACY_SAVED_AUDIO_UID_FILE, raw_buf, sizeof(raw_buf), NULL)) {
        parse_saved_audio_state_buf(raw_buf, &saved);
        had_saved_state = true;
    }

    AudioDeviceID target_in = find_audio_device_by_uid(saved.in_uid, false, true);
    if (target_in == kAudioObjectUnknown) {
        AudioDeviceID cur_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
        char cname[256] = {0};
        if (cur_in != kAudioObjectUnknown && copy_device_name(cur_in, cname, sizeof(cname)) && strstr(cname, "BlackHole") == NULL) {
            target_in = cur_in;
        } else {
            target_in = find_physical_device(true);
        }
    }

    AudioDeviceID target_out = find_audio_device_by_uid(saved.out_uid, true, false);
    if (target_out == kAudioObjectUnknown) {
        AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
        char cname[256] = {0};
        if (cur_out != kAudioObjectUnknown && copy_device_name(cur_out, cname, sizeof(cname)) && strstr(cname, "BlackHole") == NULL) {
            target_out = cur_out;
        } else {
            target_out = find_physical_device(false);
        }
    }

    AudioDeviceID target_sys = find_audio_device_by_uid(saved.sys_uid, true, false);
    if (target_sys == kAudioObjectUnknown) target_sys = target_out;
    AudioDeviceID builtin_dev = find_builtin_output_device();

    int out_vol_ppm = -1, out_mute = -1;
    int sys_vol_ppm = -1, sys_mute = -1;
    if (had_saved_state) {
        resolve_saved_vol_and_mute_for_device(target_out, &saved, false, &out_vol_ppm, &out_mute);
        resolve_saved_vol_and_mute_for_device(target_sys, &saved, true, &sys_vol_ppm, &sys_mute);
        /* Pre-apply mute BEFORE switching default output back from BlackHole so zero transient pop escapes! */
        apply_output_device_volume_and_mute(target_out, out_vol_ppm, out_mute, true);
        if (target_sys != kAudioObjectUnknown && target_sys != target_out) {
            apply_output_device_volume_and_mute(target_sys, sys_vol_ppm, sys_mute, true);
        }
        if (builtin_dev != kAudioObjectUnknown && saved.builtin_mute == 1) {
            apply_output_device_volume_and_mute(builtin_dev, saved.builtin_vol_ppm, saved.builtin_mute, true);
        }
    }

    if (target_in != kAudioObjectUnknown) {
        set_default_device(kAudioHardwarePropertyDefaultInputDevice, target_in);
    }
    if (target_out != kAudioObjectUnknown) {
        set_default_device(kAudioHardwarePropertyDefaultOutputDevice, target_out);
    }
    if (target_sys != kAudioObjectUnknown) {
        set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, target_sys);
    }

    if (had_saved_state) {
        apply_output_device_volume_and_mute(target_out, out_vol_ppm, out_mute, false);
        if (target_sys != kAudioObjectUnknown && target_sys != target_out) {
            apply_output_device_volume_and_mute(target_sys, sys_vol_ppm, sys_mute, false);
        }
        if (builtin_dev != kAudioObjectUnknown &&
            builtin_dev != target_out &&
            builtin_dev != target_sys &&
            saved.builtin_uid[0] != '\0') {
            apply_output_device_volume_and_mute(builtin_dev, saved.builtin_vol_ppm, saved.builtin_mute, false);
        }
    }

    if (owned_regular_file_exists(uid_file)) {
        unlink(uid_file);
    }
    if (strcmp(uid_file, PHUD_LEGACY_SAVED_AUDIO_UID_FILE) != 0 && owned_regular_file_exists(PHUD_LEGACY_SAVED_AUDIO_UID_FILE)) {
        unlink(PHUD_LEGACY_SAVED_AUDIO_UID_FILE);
    }
}

static int restore_physical_audio(void) {
    pthread_mutex_lock(&g_audio_route_mu);
    g_bridge_owns_isolation = false;
    g_audio_isolation_desired = false;
    g_audio_route_gen++;
    g_pending_restore_since_ms = 0ULL;
    restore_physical_audio_locked();
    pthread_mutex_unlock(&g_audio_route_mu);
    return print_status_json();
}

/* Real-time CoreAudio render callback: NEVER locks any mutex, NEVER performs I/O, and strictly clamps mDataByteSize! */
static OSStatus hal_uplink_render_cb(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;

    duplex_ctx_t *ctx = (duplex_ctx_t *)inRefCon;
    if (!ctx || !ioData || ioData->mNumberBuffers == 0) return noErr;
    UInt32 max_buf_frames = inNumberFrames > PHUD_MAX_IO_FRAMES ? PHUD_MAX_IO_FRAMES : inNumberFrames;
    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        UInt32 nch = ioData->mBuffers[b].mNumberChannels;
        UInt32 cap_bytes = ioData->mBuffers[b].mDataByteSize;
        if (!ioData->mBuffers[b].mData || nch == 0u) {
            max_buf_frames = 0u;
            break;
        }
        UInt32 bpf = nch * (UInt32)sizeof(float);
        UInt32 avail_frames = bpf > 0u ? (cap_bytes / bpf) : 0u;
        if (avail_frames < max_buf_frames) {
            max_buf_frames = avail_frames;
        }
    }
    if (max_buf_frames == 0u) {
        for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
            ioData->mBuffers[b].mDataByteSize = 0u;
        }
        return noErr;
    }

    phud_resampler_render(
        &ctx->uplink_resampler,
        &ctx->uplink_ring,
        ctx->out_dev_sr,
        ctx->render_scratch,
        (size_t)max_buf_frames);

    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        float *dst = (float *)ioData->mBuffers[b].mData;
        UInt32 nch = ioData->mBuffers[b].mNumberChannels;
        if (!dst || nch == 0u) {
            ioData->mBuffers[b].mDataByteSize = 0u;
            continue;
        }
        ioData->mBuffers[b].mDataByteSize = max_buf_frames * nch * (UInt32)sizeof(float);
        if (nch == 1u) {
            memcpy(dst, ctx->render_scratch, max_buf_frames * sizeof(float));
        } else {
            for (UInt32 f = 0; f < max_buf_frames; f++) {
                float s = ctx->render_scratch[f];
                for (UInt32 c = 0; c < nch; c++) {
                    dst[f * nch + c] = s;
                }
            }
        }
    }
    return noErr;
}

static OSStatus hal_downlink_input_cb(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData) {
    (void)inBusNumber;
    (void)ioData;
    duplex_ctx_t *ctx = (duplex_ctx_t *)inRefCon;
    if (!ctx || !ctx->in_unit || !ctx->capture_abl || inNumberFrames == 0 || inNumberFrames > PHUD_MAX_IO_FRAMES) {
        return noErr;
    }

    UInt32 nbuf = ctx->capture_abl->mNumberBuffers;
    for (UInt32 b = 0; b < nbuf; b++) {
        ctx->capture_abl->mBuffers[b].mNumberChannels = 1u;
        ctx->capture_abl->mBuffers[b].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
        ctx->capture_abl->mBuffers[b].mData = ctx->capture_ch_bufs[b];
    }

    OSStatus st = AudioUnitRender(
        ctx->in_unit,
        ioActionFlags,
        inTimeStamp,
        1u,
        inNumberFrames,
        ctx->capture_abl);
    if (st != noErr) {
        atomic_fetch_add_explicit(&ctx->in_render_err_streak, 1u, memory_order_relaxed);
        return noErr;
    }
    atomic_store_explicit(&ctx->in_render_err_streak, 0u, memory_order_relaxed);

    if (atomic_load_explicit(&g_active_client_fd, memory_order_relaxed) < 0) {
        return noErr;
    }

    /* Suppress BlackHole 16ch HAL downlink whenever ScreenCaptureKit system audio is actively streaming (<1200ms) so we never double-send! */
    uint64_t last_sck = (uint64_t)atomic_load_explicit(&ctx->last_sck_audio_ms, memory_order_acquire);
    if (last_sck > 0u) {
        uint64_t now_ms = monotonic_ms_now();
        if (now_ms >= last_sck && (now_ms - last_sck) < 1200ULL) {
            return noErr;
        }
    }

    const float *ch0 = nbuf >= 1u ? (const float *)ctx->capture_abl->mBuffers[0].mData : NULL;
    const float *ch1 = nbuf >= 2u ? (const float *)ctx->capture_abl->mBuffers[1].mData : NULL;
    const float *ch2 = nbuf >= 3u ? (const float *)ctx->capture_abl->mBuffers[2].mData : NULL;
    if (!ch0) return noErr;

    if (ch1) {
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float m = 0.5f * (ch0[i] + ch1[i]);
            if (ch2) m += 0.5f * ch2[i];
            if (!(m == m)) m = 0.0f;
            if (m > 1.0f) m = 1.0f;
            else if (m < -1.0f) m = -1.0f;
            ctx->capture_mix_scratch[i] = m;
        }
    } else {
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float m = ch0[i];
            if (!(m == m)) m = 0.0f;
            if (m > 1.0f) m = 1.0f;
            else if (m < -1.0f) m = -1.0f;
            ctx->capture_mix_scratch[i] = m;
        }
    }

    if (pthread_mutex_trylock(&ctx->downlink_push_mu) == 0) {
        phud_downlink_push_float_resampled(
            &ctx->downlink_ring,
            ctx->capture_mix_scratch,
            (size_t)inNumberFrames,
            ctx->in_dev_sr,
            (double)PHUD_DOWNLINK_SAMPLE_RATE);
        pthread_mutex_unlock(&ctx->downlink_push_mu);
    }
    return noErr;
}

static pthread_mutex_t g_duplex_unit_mu = PTHREAD_MUTEX_INITIALIZER;

static void teardown_uplink_unit_locked(duplex_ctx_t *ctx) {
    atomic_store_explicit(&ctx->uplink_ready, false, memory_order_release);
    if (ctx->out_unit) {
        AudioOutputUnitStop(ctx->out_unit);
        AudioUnitUninitialize(ctx->out_unit);
        AudioComponentInstanceDispose(ctx->out_unit);
        ctx->out_unit = NULL;
    }
    ctx->bh2_dev = kAudioObjectUnknown;
}

static void teardown_downlink_unit_locked(duplex_ctx_t *ctx) {
    atomic_store_explicit(&ctx->downlink_ready, false, memory_order_release);
    if (ctx->in_unit) {
        AudioOutputUnitStop(ctx->in_unit);
        AudioUnitUninitialize(ctx->in_unit);
        AudioComponentInstanceDispose(ctx->in_unit);
        ctx->in_unit = NULL;
    }
    for (UInt32 b = 0; b < PHUD_MAX_CAPTURE_CHANNELS; b++) {
        if (ctx->capture_ch_bufs[b]) {
            free(ctx->capture_ch_bufs[b]);
            ctx->capture_ch_bufs[b] = NULL;
        }
    }
    if (ctx->capture_abl) {
        free(ctx->capture_abl);
        ctx->capture_abl = NULL;
    }
    ctx->bh16_dev = kAudioObjectUnknown;
}

static void teardown_coreaudio_duplex(duplex_ctx_t *ctx) {
    atomic_store_explicit(&ctx->duplex_ready, false, memory_order_release);
    teardown_downlink_unit_locked(ctx);
    teardown_uplink_unit_locked(ctx);
}

static bool is_audio_unit_running_locked(AudioComponentInstance unit) {
    if (!unit) return false;
    UInt32 running = 0u;
    UInt32 sz = sizeof(running);
    if (AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &sz) != noErr) {
        return false;
    }
    return running != 0u;
}

static bool setup_uplink_unit_locked(duplex_ctx_t *ctx, AudioComponent comp) {
    teardown_uplink_unit_locked(ctx);
    AudioDeviceID bh2_dev = find_audio_device_by_substring("BlackHole 2ch", true, false);
    if (bh2_dev == kAudioObjectUnknown) {
        return false;
    }
    ensure_blackhole_unmuted_and_audible(bh2_dev);
    ctx->bh2_dev = bh2_dev;
    ctx->out_dev_sr = get_device_sample_rate(bh2_dev);

    UInt32 max_frames = 4096u;
    if (AudioComponentInstanceNew(comp, &ctx->out_unit) != noErr || !ctx->out_unit) {
        teardown_uplink_unit_locked(ctx);
        return false;
    }
    if (AudioUnitSetProperty(ctx->out_unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bh2_dev, sizeof(bh2_dev)) != noErr) {
        teardown_uplink_unit_locked(ctx);
        return false;
    }
    AudioStreamBasicDescription hw_out_asbd;
    UInt32 out_asbd_sz = sizeof(hw_out_asbd);
    memset(&hw_out_asbd, 0, sizeof(hw_out_asbd));
    if (AudioUnitGetProperty(ctx->out_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hw_out_asbd, &out_asbd_sz) == noErr &&
        hw_out_asbd.mSampleRate >= 8000.0) {
        ctx->out_dev_sr = hw_out_asbd.mSampleRate;
    }
    AudioUnitSetProperty(ctx->out_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &max_frames, sizeof(max_frames));

    AudioStreamBasicDescription out_asbd;
    memset(&out_asbd, 0, sizeof(out_asbd));
    out_asbd.mSampleRate = ctx->out_dev_sr;
    out_asbd.mFormatID = kAudioFormatLinearPCM;
    out_asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    out_asbd.mBitsPerChannel = 32;
    out_asbd.mChannelsPerFrame = 2;
    out_asbd.mFramesPerPacket = 1;
    out_asbd.mBytesPerFrame = sizeof(float);
    out_asbd.mBytesPerPacket = sizeof(float);
    if (AudioUnitSetProperty(ctx->out_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &out_asbd, sizeof(out_asbd)) != noErr) {
        teardown_uplink_unit_locked(ctx);
        return false;
    }
    AURenderCallbackStruct out_cb = { .inputProc = hal_uplink_render_cb, .inputProcRefCon = ctx };
    AudioUnitSetProperty(ctx->out_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &out_cb, sizeof(out_cb));
    if (AudioUnitInitialize(ctx->out_unit) != noErr || AudioOutputUnitStart(ctx->out_unit) != noErr) {
        teardown_uplink_unit_locked(ctx);
        return false;
    }
    atomic_store_explicit(&ctx->uplink_ready, true, memory_order_release);
    return true;
}

static bool setup_downlink_unit_locked(duplex_ctx_t *ctx, AudioComponent comp) {
    teardown_downlink_unit_locked(ctx);
    AudioDeviceID bh16_dev = find_audio_device_by_substring("BlackHole 16ch", false, true);
    if (bh16_dev == kAudioObjectUnknown) {
        return false;
    }
    ensure_blackhole_unmuted_and_audible(bh16_dev);
    ctx->bh16_dev = bh16_dev;
    ctx->in_dev_sr = get_device_sample_rate(bh16_dev);
    atomic_store_explicit(&ctx->in_render_err_streak, 0u, memory_order_relaxed);

    UInt32 max_frames = 4096u;
    if (AudioComponentInstanceNew(comp, &ctx->in_unit) != noErr || !ctx->in_unit) {
        teardown_downlink_unit_locked(ctx);
        return false;
    }
    UInt32 enable_io = 1;
    UInt32 disable_io = 0;
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enable_io, sizeof(enable_io));
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disable_io, sizeof(disable_io));
    if (AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bh16_dev, sizeof(bh16_dev)) != noErr) {
        teardown_downlink_unit_locked(ctx);
        return false;
    }

    AudioStreamBasicDescription hw_in_asbd;
    UInt32 asbd_sz = sizeof(hw_in_asbd);
    memset(&hw_in_asbd, 0, sizeof(hw_in_asbd));
    if (AudioUnitGetProperty(ctx->in_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw_in_asbd, &asbd_sz) == noErr &&
        hw_in_asbd.mSampleRate >= 8000.0 && hw_in_asbd.mChannelsPerFrame >= 1) {
        ctx->in_dev_sr = hw_in_asbd.mSampleRate;
        ctx->in_dev_channels = hw_in_asbd.mChannelsPerFrame;
    } else {
        uint32_t dev_ch = count_device_channels(bh16_dev, kAudioDevicePropertyScopeInput);
        ctx->in_dev_channels = dev_ch >= 1u ? dev_ch : 16u;
    }
    if (ctx->in_dev_channels > PHUD_MAX_CAPTURE_CHANNELS) {
        ctx->in_dev_channels = PHUD_MAX_CAPTURE_CHANNELS;
    }

    AudioStreamBasicDescription client_in_asbd;
    memset(&client_in_asbd, 0, sizeof(client_in_asbd));
    client_in_asbd.mSampleRate = ctx->in_dev_sr;
    client_in_asbd.mFormatID = kAudioFormatLinearPCM;
    client_in_asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    client_in_asbd.mBitsPerChannel = 32;
    client_in_asbd.mChannelsPerFrame = ctx->in_dev_channels;
    client_in_asbd.mFramesPerPacket = 1;
    client_in_asbd.mBytesPerFrame = sizeof(float);
    client_in_asbd.mBytesPerPacket = sizeof(float);
    if (AudioUnitSetProperty(ctx->in_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client_in_asbd, sizeof(client_in_asbd)) != noErr) {
        ctx->in_dev_channels = 2u;
        client_in_asbd.mChannelsPerFrame = 2u;
        if (AudioUnitSetProperty(ctx->in_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client_in_asbd, sizeof(client_in_asbd)) != noErr) {
            teardown_downlink_unit_locked(ctx);
            return false;
        }
        SInt32 ch_map[2] = { 0, 1 };
        (void)AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, ch_map, sizeof(ch_map));
    }

    AudioUnitSetProperty(ctx->in_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &max_frames, sizeof(max_frames));

    size_t abl_bytes = offsetof(AudioBufferList, mBuffers) + (size_t)ctx->in_dev_channels * sizeof(AudioBuffer);
    ctx->capture_abl = (AudioBufferList *)calloc(1, abl_bytes);
    if (!ctx->capture_abl) {
        teardown_downlink_unit_locked(ctx);
        return false;
    }
    ctx->capture_abl->mNumberBuffers = ctx->in_dev_channels;
    for (UInt32 b = 0; b < ctx->in_dev_channels; b++) {
        ctx->capture_ch_bufs[b] = (float *)calloc(PHUD_MAX_IO_FRAMES, sizeof(float));
        if (!ctx->capture_ch_bufs[b]) {
            teardown_downlink_unit_locked(ctx);
            return false;
        }
        ctx->capture_abl->mBuffers[b].mNumberChannels = 1u;
        ctx->capture_abl->mBuffers[b].mDataByteSize = PHUD_MAX_IO_FRAMES * (UInt32)sizeof(float);
        ctx->capture_abl->mBuffers[b].mData = ctx->capture_ch_bufs[b];
    }

    AURenderCallbackStruct in_cb = { .inputProc = hal_downlink_input_cb, .inputProcRefCon = ctx };
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &in_cb, sizeof(in_cb));
    if (AudioUnitInitialize(ctx->in_unit) != noErr || AudioOutputUnitStart(ctx->in_unit) != noErr) {
        teardown_downlink_unit_locked(ctx);
        return false;
    }

    atomic_store_explicit(&ctx->downlink_ready, true, memory_order_release);
    return true;
}

static bool has_live_active_session_now(void) {
    pthread_mutex_lock(&g_active_mu);
    bool live = (g_active_session != NULL && atomic_load_explicit(&g_active_client_fd, memory_order_acquire) >= 0);
    pthread_mutex_unlock(&g_active_mu);
    return live;
}

/* Decoupled setup: BlackHole 2ch Output (uplink to Skydive, zero Mic TCC required!) stays alive even if BlackHole 16ch Input fails! */
static bool setup_coreaudio_duplex_once(duplex_ctx_t *ctx) {
    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return false;

    bool up_ok = atomic_load_explicit(&ctx->uplink_ready, memory_order_acquire);
    if (!up_ok) {
        up_ok = setup_uplink_unit_locked(ctx, comp);
    }
    uint64_t last_sck = (uint64_t)atomic_load_explicit(&ctx->last_sck_audio_ms, memory_order_acquire);
    uint64_t now_ms = monotonic_ms_now();
    bool sck_active = (last_sck > 0u && now_ms >= last_sck && (now_ms - last_sck) < 1500ULL);
    bool down_ok = atomic_load_explicit(&ctx->downlink_ready, memory_order_acquire);
    if (!down_ok && !sck_active) {
        down_ok = setup_downlink_unit_locked(ctx, comp);
    }
    atomic_store_explicit(&ctx->duplex_ready, up_ok && (down_ok || sck_active), memory_order_release);
    return up_ok;
}

static void *coreaudio_async_setup_worker(void *arg) {
    duplex_ctx_t *ctx = (duplex_ctx_t *)arg;
    while (!bridge_should_exit()) {
        bool want_rebuild = atomic_exchange_explicit(&ctx->duplex_force_rebuild, false, memory_order_acq_rel);
        pthread_mutex_lock(&g_duplex_unit_mu);
        if (bridge_should_exit() || !has_live_active_session_now()) {
            atomic_store_explicit(&ctx->pending_hal_teardown, false, memory_order_release);
            teardown_coreaudio_duplex(ctx);
        } else if (atomic_exchange_explicit(&ctx->pending_hal_teardown, false, memory_order_acq_rel) && !has_live_active_session_now()) {
            teardown_coreaudio_duplex(ctx);
        } else {
            if (want_rebuild) {
                teardown_coreaudio_duplex(ctx);
            }
            if (!atomic_load_explicit(&ctx->uplink_ready, memory_order_acquire) ||
                !atomic_load_explicit(&ctx->downlink_ready, memory_order_acquire)) {
                (void)setup_coreaudio_duplex_once(ctx);
            }
            if (!has_live_active_session_now()) {
                atomic_store_explicit(&ctx->pending_hal_teardown, false, memory_order_release);
                teardown_coreaudio_duplex(ctx);
            }
        }
        pthread_mutex_unlock(&g_duplex_unit_mu);
        if (!atomic_load_explicit(&ctx->duplex_force_rebuild, memory_order_acquire)) {
            break;
        }
    }
    atomic_store_explicit(&ctx->duplex_setup_inflight, false, memory_order_release);
    return NULL;
}

static void trigger_async_duplex_setup(duplex_ctx_t *ctx, bool force_rebuild) {
    if (!ctx || atomic_load_explicit(&g_running, memory_order_acquire) == 0) return;
    if (force_rebuild) {
        atomic_store_explicit(&ctx->duplex_force_rebuild, true, memory_order_release);
    }
    bool expected = false;
    if (atomic_compare_exchange_strong_explicit(
            &ctx->duplex_setup_inflight, &expected, true,
            memory_order_acq_rel, memory_order_relaxed)) {
        pthread_t tid;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&tid, &attr, coreaudio_async_setup_worker, ctx) != 0) {
            atomic_store_explicit(&ctx->duplex_setup_inflight, false, memory_order_release);
        }
        pthread_attr_destroy(&attr);
    }
}

static void bridge_on_session_connected(duplex_ctx_t *ctx, bool *out_missing_bh) {
    if (out_missing_bh) *out_missing_bh = false;
    if (!ctx || !ctx->manage_system_audio) return;

    atomic_store_explicit(&ctx->pending_hal_teardown, false, memory_order_release);

    pthread_mutex_lock(&g_audio_route_mu);
    if (!has_live_active_session_now()) {
        pthread_mutex_unlock(&g_audio_route_mu);
        return;
    }
    g_audio_isolation_desired = true;
    g_audio_route_gen++;
    g_pending_restore_since_ms = 0ULL;

    if (saved_audio_uids_file_exists_locked() || active_default_audio_is_blackhole_locked()) {
        g_bridge_owns_isolation = true;
    }
    AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
    char out_name[256] = {0};
    if (cur_out != kAudioObjectUnknown) copy_device_name(cur_out, out_name, sizeof(out_name));
    if (strstr(out_name, "BlackHole 16ch") == NULL) {
        g_bridge_owns_isolation = true;
    }

    bool routed = apply_dual_blackhole_locked(true);
    if (out_missing_bh) {
        *out_missing_bh = !routed;
    }
    pthread_mutex_unlock(&g_audio_route_mu);

    if (!atomic_load_explicit(&ctx->duplex_ready, memory_order_acquire) &&
        has_live_active_session_now()) {
        trigger_async_duplex_setup(ctx, false);
    }
}

static void bridge_on_session_periodic_check(duplex_ctx_t *ctx, uint64_t expected_gen, bool *out_missing_bh) {
    if (out_missing_bh) *out_missing_bh = false;
    if (!ctx || !ctx->manage_system_audio) return;

    bool routed = true;
    pthread_mutex_lock(&g_audio_route_mu);
    if (bridge_should_exit() ||
        !g_audio_isolation_desired ||
        g_audio_route_gen != expected_gen ||
        !has_live_active_session_now()) {
        pthread_mutex_unlock(&g_audio_route_mu);
        return;
    }
    AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
    AudioDeviceID cur_sys = get_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice);
    AudioDeviceID cur_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);

    char out_name[256] = {0}, sys_name[256] = {0}, in_name[256] = {0};
    if (cur_out != kAudioObjectUnknown) copy_device_name(cur_out, out_name, sizeof(out_name));
    if (cur_sys != kAudioObjectUnknown) copy_device_name(cur_sys, sys_name, sizeof(sys_name));
    if (cur_in != kAudioObjectUnknown) copy_device_name(cur_in, in_name, sizeof(in_name));

    bool out_ok = (strstr(out_name, "BlackHole 16ch") != NULL);
    bool sys_ok = (strstr(sys_name, "BlackHole 16ch") != NULL);
    bool in_ok = (strstr(in_name, "BlackHole 2ch") != NULL);

    if (out_ok || sys_ok || in_ok || saved_audio_uids_file_exists_locked()) {
        g_bridge_owns_isolation = true;
    }

    if (!out_ok || !sys_ok || !in_ok) {
        g_bridge_owns_isolation = true;
        routed = apply_dual_blackhole_locked(true);
        if (routed) {
            fprintf(
                stderr,
                "[ARMux] Re-locked drifted Mac audio route (out='%s', sys='%s', in='%s') -> BlackHole 16ch/2ch\n",
                out_name, sys_name, in_name);
        }
    } else {
        AudioDeviceID bh16 = find_audio_device_by_substring("BlackHole 16ch", true, false);
        if (bh16 != kAudioObjectUnknown) {
            ensure_blackhole_unmuted_and_audible(bh16);
        }
    }
    if (out_missing_bh) {
        *out_missing_bh = !routed;
    }
    pthread_mutex_unlock(&g_audio_route_mu);

    if (!has_live_active_session_now()) {
        return;
    }

    if (!atomic_load_explicit(&ctx->duplex_ready, memory_order_acquire)) {
        trigger_async_duplex_setup(ctx, false);
        return;
    }

    if (pthread_mutex_trylock(&g_duplex_unit_mu) == 0) {
        if (atomic_load_explicit(&ctx->duplex_ready, memory_order_acquire) &&
            has_live_active_session_now()) {
            AudioDeviceID live_bh16 = find_audio_device_by_substring("BlackHole 16ch", false, true);
            AudioDeviceID live_bh2 = find_audio_device_by_substring("BlackHole 2ch", true, false);
            double live_in_sr = (live_bh16 != kAudioObjectUnknown) ? get_device_sample_rate(live_bh16) : ctx->in_dev_sr;
            double live_out_sr = (live_bh2 != kAudioObjectUnknown) ? get_device_sample_rate(live_bh2) : ctx->out_dev_sr;
            unsigned int err_streak = atomic_load_explicit(&ctx->in_render_err_streak, memory_order_relaxed);
            uint64_t last_sck = (uint64_t)atomic_load_explicit(&ctx->last_sck_audio_ms, memory_order_acquire);
            uint64_t now_ms = monotonic_ms_now();
            bool sck_active = (last_sck > 0u && now_ms >= last_sck && (now_ms - last_sck) < 1500ULL);
            bool out_unit_running = is_audio_unit_running_locked(ctx->out_unit);
            bool in_unit_running = sck_active || (ctx->in_unit != NULL && is_audio_unit_running_locked(ctx->in_unit));
            bool need_rebuild = (!out_unit_running ||
                                 !in_unit_running ||
                                 (!sck_active && live_bh16 != ctx->bh16_dev) ||
                                 live_bh2 != ctx->bh2_dev ||
                                 (!sck_active && fabs(live_in_sr - ctx->in_dev_sr) > 1.0) ||
                                 fabs(live_out_sr - ctx->out_dev_sr) > 1.0 ||
                                 err_streak > 25u);
            pthread_mutex_unlock(&g_duplex_unit_mu);
            if (need_rebuild && has_live_active_session_now()) {
                fprintf(
                    stderr,
                    "[ARMux] Scheduling async rebuild of CoreAudio duplex units (in_sr=%.0f, out_sr=%.0f, out_run=%d, in_run=%d, err=%u)\n",
                    live_in_sr, live_out_sr, (int)out_unit_running, (int)in_unit_running, err_streak);
                trigger_async_duplex_setup(ctx, true);
            }
        } else {
            pthread_mutex_unlock(&g_duplex_unit_mu);
        }
    }
}

typedef struct {
    duplex_ctx_t *ctx;
    uint64_t expected_gen;
} route_check_task_t;

static void *periodic_route_check_worker(void *arg) {
    route_check_task_t *task = (route_check_task_t *)arg;
    duplex_ctx_t *ctx = task->ctx;
    uint64_t expected_gen = task->expected_gen;
    free(task);
    if (!bridge_should_exit() && has_live_active_session_now()) {
        bool missing_bh = false;
        bridge_on_session_periodic_check(ctx, expected_gen, &missing_bh);
        atomic_store_explicit(&ctx->missing_bh_cached, missing_bh, memory_order_release);
    }
    atomic_store_explicit(&ctx->route_check_inflight, false, memory_order_release);
    return NULL;
}

static void trigger_async_route_check(duplex_ctx_t *ctx) {
    if (!ctx || bridge_should_exit()) return;
    pthread_mutex_lock(&g_audio_route_mu);
    bool want_iso = g_audio_isolation_desired;
    uint64_t cur_gen = g_audio_route_gen;
    pthread_mutex_unlock(&g_audio_route_mu);
    if (!want_iso || !has_live_active_session_now()) return;

    bool expected = false;
    if (atomic_compare_exchange_strong_explicit(
            &ctx->route_check_inflight, &expected, true,
            memory_order_acq_rel, memory_order_relaxed)) {
        route_check_task_t *task = (route_check_task_t *)malloc(sizeof(route_check_task_t));
        if (!task) {
            atomic_store_explicit(&ctx->route_check_inflight, false, memory_order_release);
            return;
        }
        task->ctx = ctx;
        task->expected_gen = cur_gen;
        pthread_t tid;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&tid, &attr, periodic_route_check_worker, task) != 0) {
            free(task);
            atomic_store_explicit(&ctx->route_check_inflight, false, memory_order_release);
        }
        pthread_attr_destroy(&attr);
    }
}

static void bridge_on_session_ended_explicit(duplex_ctx_t *ctx) {
    if (!ctx || !ctx->manage_system_audio) return;
    pthread_mutex_lock(&g_audio_route_mu);
    if (has_live_active_session_now()) {
        pthread_mutex_unlock(&g_audio_route_mu);
        return;
    }
    g_audio_isolation_desired = false;
    g_audio_route_gen++;
    g_pending_restore_since_ms = 0ULL;
    if (g_bridge_owns_isolation || saved_audio_uids_file_exists_locked() || active_default_audio_is_blackhole_locked()) {
        g_bridge_owns_isolation = false;
        restore_physical_audio_locked();
    }
    pthread_mutex_unlock(&g_audio_route_mu);

    if (pthread_mutex_trylock(&g_duplex_unit_mu) == 0) {
        if (!has_live_active_session_now()) {
            atomic_store_explicit(&ctx->pending_hal_teardown, false, memory_order_release);
            teardown_coreaudio_duplex(ctx);
        }
        pthread_mutex_unlock(&g_duplex_unit_mu);
    } else {
        atomic_store_explicit(&ctx->pending_hal_teardown, true, memory_order_release);
    }
}

static void bridge_on_session_dropped(duplex_ctx_t *ctx) {
    if (!ctx || !ctx->manage_system_audio) return;
    pthread_mutex_lock(&g_audio_route_mu);
    if (!has_live_active_session_now()) {
        g_audio_isolation_desired = false;
        g_audio_route_gen++;
        g_pending_restore_since_ms = monotonic_ms_now();
        if (g_pending_restore_since_ms == 0ULL) g_pending_restore_since_ms = 1ULL;
    }
    pthread_mutex_unlock(&g_audio_route_mu);
}

static void bridge_on_idle_tick(duplex_ctx_t *ctx) {
    if (!ctx || !ctx->manage_system_audio) return;
    if (has_live_active_session_now()) return;

    pthread_mutex_lock(&g_audio_route_mu);
    if (!has_live_active_session_now() && g_pending_restore_since_ms > 0ULL) {
        uint64_t now_ms = monotonic_ms_now();
        if (now_ms >= g_pending_restore_since_ms + 4000ULL) {
            g_pending_restore_since_ms = 0ULL;
            atomic_store_explicit(&ctx->pending_hal_teardown, true, memory_order_release);
            if (g_bridge_owns_isolation || saved_audio_uids_file_exists_locked() || active_default_audio_is_blackhole_locked()) {
                g_bridge_owns_isolation = false;
                restore_physical_audio_locked();
            }
        }
    }
    pthread_mutex_unlock(&g_audio_route_mu);

    /* Retry AUHAL idle teardown whenever pending_hal_teardown is set (survives contended trylock!) */
    if (atomic_load_explicit(&ctx->pending_hal_teardown, memory_order_acquire) &&
        !has_live_active_session_now()) {
        if (pthread_mutex_trylock(&g_duplex_unit_mu) == 0) {
            if (!has_live_active_session_now()) {
                atomic_store_explicit(&ctx->pending_hal_teardown, false, memory_order_release);
                teardown_coreaudio_duplex(ctx);
            }
            pthread_mutex_unlock(&g_duplex_unit_mu);
        }
    }
}

#else

static void bridge_on_session_connected(duplex_ctx_t *ctx, bool *out_missing_bh) {
    (void)ctx;
    if (out_missing_bh) *out_missing_bh = false;
}

static void trigger_async_route_check(duplex_ctx_t *ctx) {
    (void)ctx;
}

static void bridge_on_session_ended_explicit(duplex_ctx_t *ctx) {
    (void)ctx;
}

static void bridge_on_session_dropped(duplex_ctx_t *ctx) {
    (void)ctx;
}

#endif /* __APPLE__ */

#define PHUD_AI_SLEEP      0
#define PHUD_AI_WAKING     1
#define PHUD_AI_ACTIVE     2
#define PHUD_AI_HARD_MUTED 3
#define PHUD_PREROLL_CAP   28000u
#define PHUD_PREROLL_IDLE  13600u /* 0.85s rolling pre-roll @ 16kHz */
#define PHUD_IDLE_SLEEP_MS 10000ULL
#define PHUD_WAKE_DELAY_MS 340ULL
#define PHUD_CTRL_FIFO_CAP 512u

typedef struct {
    bool is_shortcut;
    char *cmd;
} phud_ctrl_item_t;

typedef struct voice_session {
    duplex_ctx_t *ctx;
    int fd;
    unsigned long session_id;
    char peer_ip[64];
    pthread_mutex_t write_mu;
    pthread_mutex_t preroll_mu;
    pthread_mutex_t ctrl_mu;
    pthread_cond_t ctrl_cv;
    pthread_cond_t ctrl_space_cv;
    phud_ctrl_item_t ctrl_q[PHUD_CTRL_FIFO_CAP];
    size_t ctrl_head;
    size_t ctrl_len;
    bool has_deferred_mouse;
    int deferred_mouse_dx;
    int deferred_mouse_dy;
    bool ctrl_closed;
    atomic_int alive;
    bool warned_missing_bh;
    bool explicit_end_requested;
    bool end_status_written;
    bool manual_lock_latched;
    bool user_unlock_armed;
    uint64_t manual_lock_seq;
    uint64_t bound_lease_gen;
    char disconnect_reason[40];
    bool power_save_enabled;
    atomic_int dict_route;
    atomic_int ai_state;
    atomic_ullong last_activity_ms;
    uint64_t wake_started_ms;
    float noise_rms;
    uint16_t speech_hist_bits;
    size_t preroll_head;
    size_t preroll_len;
    float preroll_buf[PHUD_PREROLL_CAP];
    char auth_hex[96];
    char srv_nonce_hex[33];
    uint8_t srv_eph_priv[32];
    char srv_eph_pub_hex[65];
    char seen_unlock_cpubs[64][65];
    uint8_t seen_unlock_count;
    char client_sess_token[65];
    char status_file[256];
    char meta_file[256];
    char last_sent_meta[512];
    char last_sent_skydive_meta[32];
} voice_session_t;

static void preroll_clear_locked(voice_session_t *sess) {
    sess->preroll_head = 0u;
    sess->preroll_len = 0u;
}

static void preroll_push_samples(voice_session_t *sess, const float *mono, size_t n, size_t max_keep) {
    if (!sess || !mono || n == 0u) return;
    if (max_keep > PHUD_PREROLL_CAP) max_keep = PHUD_PREROLL_CAP;
    pthread_mutex_lock(&sess->preroll_mu);
    for (size_t i = 0; i < n; i++) {
        size_t write_pos = (sess->preroll_head + sess->preroll_len) % PHUD_PREROLL_CAP;
        sess->preroll_buf[write_pos] = mono[i];
        if (sess->preroll_len < max_keep) {
            sess->preroll_len++;
        } else {
            sess->preroll_head = (sess->preroll_head + 1u) % PHUD_PREROLL_CAP;
        }
    }
    while (sess->preroll_len > max_keep) {
        sess->preroll_head = (sess->preroll_head + 1u) % PHUD_PREROLL_CAP;
        sess->preroll_len--;
    }
    pthread_mutex_unlock(&sess->preroll_mu);
}

/* Re-verifies g_active_session == sess under g_active_mu -> uplink_push_mu before writing uplink_ring! */
static void ingest_uplink_packet_if_active(voice_session_t *sess, const uint8_t *payload, size_t flen) {
    if (!sess || !sess->ctx || !payload || flen == 0u) return;
    pthread_mutex_lock(&g_active_mu);
    if (g_active_session != sess || atomic_load_explicit(&sess->alive, memory_order_acquire) == 0) {
        pthread_mutex_unlock(&g_active_mu);
        return;
    }
    pthread_mutex_lock(&sess->ctx->uplink_push_mu);
    pthread_mutex_unlock(&g_active_mu);
    if (atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
        (void)phud_float_ring_ingest_packet(&sess->ctx->uplink_ring, payload, flen);
    }
    pthread_mutex_unlock(&sess->ctx->uplink_push_mu);
}

static void preroll_flush_to_uplink(voice_session_t *sess, uint32_t sample_rate) {
    if (!sess || !sess->ctx) return;
    pthread_mutex_lock(&sess->preroll_mu);
    size_t n = sess->preroll_len;
    if (n == 0u) {
        pthread_mutex_unlock(&sess->preroll_mu);
        return;
    }
    float *linear = (float *)malloc(n * sizeof(float));
    if (linear) {
        for (size_t i = 0; i < n; i++) {
            linear[i] = sess->preroll_buf[(sess->preroll_head + i) % PHUD_PREROLL_CAP];
        }
    }
    preroll_clear_locked(sess);
    pthread_mutex_unlock(&sess->preroll_mu);

    if (linear) {
        pthread_mutex_lock(&g_active_mu);
        if (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
            pthread_mutex_lock(&sess->ctx->uplink_push_mu);
            pthread_mutex_unlock(&g_active_mu);
            phud_float_ring_ingest_floats_unclamped(&sess->ctx->uplink_ring, linear, n, sample_rate);
            pthread_mutex_unlock(&sess->ctx->uplink_push_mu);
        } else {
            pthread_mutex_unlock(&g_active_mu);
        }
        free(linear);
    }
}

static bool ctrl_wait_for_slot_locked(voice_session_t *sess) {
    while (sess->ctrl_len >= PHUD_CTRL_FIFO_CAP &&
           !sess->ctrl_closed &&
           atomic_load_explicit(&sess->alive, memory_order_acquire) != 0 &&
           atomic_load_explicit(&g_running, memory_order_acquire) != 0) {
        struct timespec ts;
        if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
            ts.tv_nsec += 50000000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += 1;
                ts.tv_nsec -= 1000000000L;
            }
            (void)pthread_cond_timedwait(&sess->ctrl_space_cv, &sess->ctrl_mu, &ts);
        } else {
            pthread_cond_wait(&sess->ctrl_space_cv, &sess->ctrl_mu);
        }
    }
    return !sess->ctrl_closed &&
           atomic_load_explicit(&sess->alive, memory_order_acquire) != 0 &&
           atomic_load_explicit(&g_running, memory_order_acquire) != 0 &&
           sess->ctrl_len < PHUD_CTRL_FIFO_CAP;
}

static void ctrl_flush_deferred_mouse_if_space_locked(voice_session_t *sess) {
    if (!sess->has_deferred_mouse || sess->ctrl_len >= PHUD_CTRL_FIFO_CAP) {
        return;
    }
    int dx = sess->deferred_mouse_dx;
    int dy = sess->deferred_mouse_dy;
    sess->has_deferred_mouse = false;
    sess->deferred_mouse_dx = 0;
    sess->deferred_mouse_dy = 0;
    if (dx == 0 && dy == 0) {
        return;
    }
    if (sess->ctrl_len > 0u) {
        size_t tail_idx = (sess->ctrl_head + sess->ctrl_len - 1u) % PHUD_CTRL_FIFO_CAP;
        if (!sess->ctrl_q[tail_idx].is_shortcut &&
            sess->ctrl_q[tail_idx].cmd &&
            strncmp(sess->ctrl_q[tail_idx].cmd, "MOUSE_REL:", 10) == 0) {
            int dx1 = 0, dy1 = 0;
            if (sscanf(sess->ctrl_q[tail_idx].cmd + 10, "%d,%d", &dx1, &dy1) == 2) {
                char merged[64];
                int mn = snprintf(merged, sizeof(merged), "MOUSE_REL:%d,%d", dx1 + dx, dy1 + dy);
                if (mn > 0 && (size_t)mn < sizeof(merged)) {
                    char *dup_m = (char *)malloc((size_t)mn + 1u);
                    if (dup_m) {
                        memcpy(dup_m, merged, (size_t)mn + 1u);
                        free(sess->ctrl_q[tail_idx].cmd);
                        sess->ctrl_q[tail_idx].cmd = dup_m;
                        return;
                    }
                }
            }
        }
    }
    char mstr[64];
    int n = snprintf(mstr, sizeof(mstr), "MOUSE_REL:%d,%d", dx, dy);
    if (n <= 0 || (size_t)n >= sizeof(mstr)) return;
    char *copy = (char *)malloc((size_t)n + 1u);
    if (!copy) return;
    memcpy(copy, mstr, (size_t)n + 1u);
    size_t put_idx = (sess->ctrl_head + sess->ctrl_len) % PHUD_CTRL_FIFO_CAP;
    sess->ctrl_q[put_idx].is_shortcut = false;
    sess->ctrl_q[put_idx].cmd = copy;
    sess->ctrl_len++;
}

static void enqueue_session_ctrl_cmd(voice_session_t *sess, bool is_shortcut, const char *cmd_str) {
    if (!sess || !cmd_str || !cmd_str[0]) return;
    pthread_mutex_lock(&sess->ctrl_mu);
    if (sess->ctrl_closed || atomic_load_explicit(&sess->alive, memory_order_acquire) == 0) {
        pthread_mutex_unlock(&sess->ctrl_mu);
        return;
    }

    /* 1. Pure relative pointer displacement: coalesce into tail MOUSE_REL or deferred accumulator; NEVER evict keys/clicks! */
    if (!is_shortcut && strncmp(cmd_str, "MOUSE_REL:", 10) == 0) {
        int dx2 = 0, dy2 = 0;
        if (sscanf(cmd_str + 10, "%d,%d", &dx2, &dy2) == 2) {
            if (sess->has_deferred_mouse) {
                sess->deferred_mouse_dx += dx2;
                sess->deferred_mouse_dy += dy2;
                ctrl_flush_deferred_mouse_if_space_locked(sess);
                pthread_cond_signal(&sess->ctrl_cv);
                pthread_mutex_unlock(&sess->ctrl_mu);
                return;
            }
            if (sess->ctrl_len > 0u) {
                size_t tail_idx = (sess->ctrl_head + sess->ctrl_len - 1u) % PHUD_CTRL_FIFO_CAP;
                if (!sess->ctrl_q[tail_idx].is_shortcut &&
                    sess->ctrl_q[tail_idx].cmd &&
                    strncmp(sess->ctrl_q[tail_idx].cmd, "MOUSE_REL:", 10) == 0) {
                    int dx1 = 0, dy1 = 0;
                    if (sscanf(sess->ctrl_q[tail_idx].cmd + 10, "%d,%d", &dx1, &dy1) == 2) {
                        char merged[64];
                        int mn = snprintf(merged, sizeof(merged), "MOUSE_REL:%d,%d", dx1 + dx2, dy1 + dy2);
                        if (mn > 0 && (size_t)mn < sizeof(merged)) {
                            char *dup_m = (char *)malloc((size_t)mn + 1u);
                            if (dup_m) {
                                memcpy(dup_m, merged, (size_t)mn + 1u);
                                free(sess->ctrl_q[tail_idx].cmd);
                                sess->ctrl_q[tail_idx].cmd = dup_m;
                                pthread_mutex_unlock(&sess->ctrl_mu);
                                return;
                            }
                        }
                    }
                }
            }
            if (sess->ctrl_len >= PHUD_CTRL_FIFO_CAP) {
                sess->has_deferred_mouse = true;
                sess->deferred_mouse_dx += dx2;
                sess->deferred_mouse_dy += dy2;
                pthread_cond_signal(&sess->ctrl_cv);
                pthread_mutex_unlock(&sess->ctrl_mu);
                return;
            }
        }
    }

    /* 2. Preserve pointer-before-click ordering if deferred mouse motion exists before a discrete event */
    if (sess->has_deferred_mouse) {
        if (!ctrl_wait_for_slot_locked(sess)) {
            pthread_mutex_unlock(&sess->ctrl_mu);
            return;
        }
        ctrl_flush_deferred_mouse_if_space_locked(sess);
        pthread_cond_signal(&sess->ctrl_cv);
    }

    /* 3. Non-evicting lossless backpressure for ALL discrete control / key / click / shortcut events */
    if (!ctrl_wait_for_slot_locked(sess)) {
        pthread_mutex_unlock(&sess->ctrl_mu);
        return;
    }

    size_t clen = strlen(cmd_str);
    char *copy = (char *)malloc(clen + 1u);
    if (!copy) {
        pthread_mutex_unlock(&sess->ctrl_mu);
        return;
    }
    memcpy(copy, cmd_str, clen + 1u);

    size_t put_idx = (sess->ctrl_head + sess->ctrl_len) % PHUD_CTRL_FIFO_CAP;
    sess->ctrl_q[put_idx].is_shortcut = is_shortcut;
    sess->ctrl_q[put_idx].cmd = copy;
    sess->ctrl_len++;
    pthread_cond_signal(&sess->ctrl_cv);
    pthread_mutex_unlock(&sess->ctrl_mu);
}

static void *control_cmd_worker_thread(void *arg) {
    voice_session_t *sess = (voice_session_t *)arg;
    for (;;) {
        pthread_mutex_lock(&sess->ctrl_mu);
        ctrl_flush_deferred_mouse_if_space_locked(sess);
        while (sess->ctrl_len == 0u &&
               !sess->ctrl_closed &&
               atomic_load_explicit(&sess->alive, memory_order_acquire) != 0 &&
               atomic_load_explicit(&g_running, memory_order_acquire) != 0) {
            pthread_cond_wait(&sess->ctrl_cv, &sess->ctrl_mu);
            ctrl_flush_deferred_mouse_if_space_locked(sess);
        }
        if (sess->ctrl_closed ||
            atomic_load_explicit(&sess->alive, memory_order_acquire) == 0 ||
            atomic_load_explicit(&g_running, memory_order_acquire) == 0) {
            sess->has_deferred_mouse = false;
            sess->deferred_mouse_dx = 0;
            sess->deferred_mouse_dy = 0;
            while (sess->ctrl_len > 0u) {
                free(sess->ctrl_q[sess->ctrl_head].cmd);
                sess->ctrl_q[sess->ctrl_head].cmd = NULL;
                sess->ctrl_head = (sess->ctrl_head + 1u) % PHUD_CTRL_FIFO_CAP;
                sess->ctrl_len--;
            }
            pthread_cond_broadcast(&sess->ctrl_space_cv);
            pthread_mutex_unlock(&sess->ctrl_mu);
            break;
        }
        phud_ctrl_item_t item = sess->ctrl_q[sess->ctrl_head];
        sess->ctrl_q[sess->ctrl_head].cmd = NULL;
        sess->ctrl_head = (sess->ctrl_head + 1u) % PHUD_CTRL_FIFO_CAP;
        sess->ctrl_len--;
        ctrl_flush_deferred_mouse_if_space_locked(sess);
        pthread_cond_signal(&sess->ctrl_space_cv);
        pthread_mutex_unlock(&sess->ctrl_mu);

        if (item.cmd) {
            bool is_still_active = false;
            pthread_mutex_lock(&g_active_mu);
            is_still_active = (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0);
            pthread_mutex_unlock(&g_active_mu);
            if (is_still_active &&
                sess->ctx != NULL &&
                sess->ctx->manage_system_audio &&
                atomic_load_explicit(&g_running, memory_order_acquire) != 0 &&
                !is_mac_screen_locked_c()) {
                if (item.is_shortcut) {
                    trigger_macos_shortcut(item.cmd, &sess->alive);
                } else {
                    handle_remote_input_cmd(item.cmd, &sess->alive);
                }
            }
            free(item.cmd);
        }
    }
    return NULL;
}

static unsigned int popcount_u16(uint16_t v) {
    unsigned int c = 0u;
    while (v) {
        v &= (uint16_t)(v - 1u);
        c++;
    }
    return c;
}

static bool query_mac_cursor_moved(double *inout_x, double *inout_y, bool *inout_init) {
#ifdef __APPLE__
    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return false;
    CGPoint pt = CGEventGetLocation(ev);
    CFRelease(ev);
    if (!(*inout_init)) {
        *inout_x = (double)pt.x;
        *inout_y = (double)pt.y;
        *inout_init = true;
        return false;
    }
    double dx = (double)pt.x - *inout_x;
    double dy = (double)pt.y - *inout_y;
    if ((dx * dx + dy * dy) >= 4.0) {
        *inout_x = (double)pt.x;
        *inout_y = (double)pt.y;
        return true;
    }
    return false;
#else
    (void)inout_x;
    (void)inout_y;
    (void)inout_init;
    return false;
#endif
}

#define PHUD_CMD_EVENT_RING_CAP 12u
typedef struct {
    unsigned long long seq;
    unsigned long session_id;
    char peer_ip[64];
    char client_sess_token[65];
    char cmd[64];
    char disconnect_reason[40];
} phud_cmd_event_t;

static phud_cmd_event_t g_cmd_events[PHUD_CMD_EVENT_RING_CAP];
static size_t g_cmd_event_head = 0u;
static size_t g_cmd_event_count = 0u;
static char g_last_disconnect_reason[40] = {0};
static char g_latched_manual_lock_token[65] = {0};

static void sanitize_disconnect_reason(const char *raw, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    out[0] = '\0';
    if (!raw) return;
    while (*raw == ' ' || *raw == '\t') raw++;
    size_t j = 0u;
    for (size_t i = 0u; raw[i] != '\0' && raw[i] != '\r' && raw[i] != '\n' && j + 1u < cap && j < 32u; i++) {
        char c = raw[i];
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
            out[j++] = c;
        } else {
            break;
        }
    }
    out[j] = '\0';
}

static void read_app_status_lease_flags(bool *out_auto_lock_enabled, bool *out_video_connected, bool *out_app_terminating) {
    if (out_auto_lock_enabled) *out_auto_lock_enabled = true;
    if (out_video_connected) *out_video_connected = false;
    if (out_app_terminating) *out_app_terminating = false;
    if (!g_run_dir[0]) return;
    char app_status_path[320];
    int n = snprintf(app_status_path, sizeof(app_status_path), "%s/app-status.json", g_run_dir);
    if (n <= 0 || (size_t)n >= sizeof(app_status_path)) return;
    char buf[2048];
    if (!read_owned_regular_file(app_status_path, buf, sizeof(buf), NULL)) {
        return;
    }
    if (out_auto_lock_enabled) {
        if (strstr(buf, "\"auto_lock_enabled\":false") != NULL ||
            strstr(buf, "\"auto_lock_enabled\": false") != NULL) {
            *out_auto_lock_enabled = false;
        }
    }
    if (out_video_connected) {
        if (strstr(buf, "\"video_connected\":true") != NULL ||
            strstr(buf, "\"video_connected\": true") != NULL) {
            *out_video_connected = true;
        }
    }
    if (out_app_terminating) {
        if (strstr(buf, "\"terminating\":true") != NULL ||
            strstr(buf, "\"terminating\": true") != NULL ||
            strstr(buf, "\"session_ending\":true") != NULL ||
            strstr(buf, "\"session_ending\": true") != NULL) {
            *out_app_terminating = true;
        }
    }
}

static bool read_auto_lock_enabled_from_app_status(void) {
    bool auto_lock = true;
    read_app_status_lease_flags(&auto_lock, NULL, NULL);
    return auto_lock;
}

/* Caller MUST hold g_active_mu. Appends event to 8-slot ring and writes 0600 status JSON atomically. */
static void write_status_json_with_reason_locked(
    const char *status_file,
    bool connected,
    unsigned long session_id,
    const char *peer_ip,
    const char *event_sess_tok,
    const char *cmd,
    const char *disconnect_reason,
    unsigned long long cmd_seq) {
    const char *clean_reason = (disconnect_reason && disconnect_reason[0]) ? disconnect_reason : "";
    if (!connected && clean_reason[0] != '\0') {
        snprintf(g_last_disconnect_reason, sizeof(g_last_disconnect_reason), "%s", clean_reason);
    } else if (connected && cmd && strcmp(cmd, "CONNECTED") == 0) {
        g_last_disconnect_reason[0] = '\0';
    }
    if (cmd && cmd[0] != '\0' && cmd_seq > 0ULL) {
        size_t put_idx;
        if (g_cmd_event_count < PHUD_CMD_EVENT_RING_CAP) {
            put_idx = (g_cmd_event_head + g_cmd_event_count) % PHUD_CMD_EVENT_RING_CAP;
            g_cmd_event_count++;
        } else {
            put_idx = g_cmd_event_head;
            g_cmd_event_head = (g_cmd_event_head + 1u) % PHUD_CMD_EVENT_RING_CAP;
        }
        g_cmd_events[put_idx].seq = cmd_seq;
        g_cmd_events[put_idx].session_id = session_id;
        snprintf(g_cmd_events[put_idx].peer_ip, sizeof(g_cmd_events[put_idx].peer_ip), "%s", peer_ip ? peer_ip : "");
        snprintf(
            g_cmd_events[put_idx].client_sess_token,
            sizeof(g_cmd_events[put_idx].client_sess_token),
            "%s",
            event_sess_tok ? event_sess_tok : "");
        snprintf(g_cmd_events[put_idx].cmd, sizeof(g_cmd_events[put_idx].cmd), "%s", cmd);
        snprintf(
            g_cmd_events[put_idx].disconnect_reason,
            sizeof(g_cmd_events[put_idx].disconnect_reason),
            "%s",
            clean_reason);
    }

    if (!status_file || !status_file[0]) return;

    char events_json[3840];
    size_t epos = 0u;
    events_json[epos++] = '[';
    for (size_t i = 0u; i < g_cmd_event_count; i++) {
        size_t idx = (g_cmd_event_head + i) % PHUD_CMD_EVENT_RING_CAP;
        char esc_ev[140];
        char esc_ev_ip[140];
        char esc_ev_tok[140];
        char esc_ev_rsn[96];
        json_escape_string(g_cmd_events[idx].cmd, esc_ev, sizeof(esc_ev));
        json_escape_string(g_cmd_events[idx].peer_ip, esc_ev_ip, sizeof(esc_ev_ip));
        json_escape_string(g_cmd_events[idx].client_sess_token, esc_ev_tok, sizeof(esc_ev_tok));
        json_escape_string(g_cmd_events[idx].disconnect_reason, esc_ev_rsn, sizeof(esc_ev_rsn));
        int en = snprintf(
            events_json + epos,
            sizeof(events_json) - epos,
            "%s{\"seq\":%llu,\"cmd\":\"%s\",\"session_id\":%lu,\"peer_ip\":\"%s\",\"client_session_token\":\"%s\",\"disconnect_reason\":\"%s\"}",
            i == 0u ? "" : ",",
            g_cmd_events[idx].seq,
            esc_ev,
            g_cmd_events[idx].session_id,
            esc_ev_ip,
            esc_ev_tok,
            esc_ev_rsn);
        if (en <= 0 || (size_t)en >= (sizeof(events_json) - epos - 2u)) break;
        epos += (size_t)en;
    }
    events_json[epos++] = ']';
    events_json[epos] = '\0';

    char esc_cmd[160];
    char esc_ip[140];
    char esc_active_tok[140];
    char esc_top_rsn[96];
    json_escape_string(cmd ? cmd : "", esc_cmd, sizeof(esc_cmd));
    json_escape_string(peer_ip ? peer_ip : "", esc_ip, sizeof(esc_ip));
    json_escape_string(connected ? g_active_client_sess_token : "", esc_active_tok, sizeof(esc_active_tok));
    json_escape_string(connected ? "" : g_last_disconnect_reason, esc_top_rsn, sizeof(esc_top_rsn));
    unsigned long long up_cnt = atomic_load_explicit(&g_total_up_pkts, memory_order_relaxed);
    unsigned long long down_cnt = atomic_load_explicit(&g_total_down_pkts, memory_order_relaxed);

    char out_json[4992];
    int jn = snprintf(
        out_json,
        sizeof(out_json),
        "{\"connected\":%s,\"session_id\":%lu,\"peer_ip\":\"%s\",\"client_session_token\":\"%s\",\"bridge_pid\":%ld,\"owner_uid\":%lu,\"cmd\":\"%s\",\"disconnect_reason\":\"%s\",\"cmd_seq\":%llu,\"cmdSeq\":%llu,\"events\":%s,\"up_pkts\":%llu,\"down_pkts\":%llu,\"ts\":%lu}\n",
        connected ? "true" : "false",
        session_id,
        esc_ip,
        esc_active_tok,
        (long)getpid(),
        (unsigned long)getuid(),
        esc_cmd,
        esc_top_rsn,
        cmd_seq,
        cmd_seq,
        events_json,
        up_cnt,
        down_cnt,
        (unsigned long)time(NULL));
    if (jn > 0 && (size_t)jn < sizeof(out_json)) {
        (void)write_owned_atomic_0600(status_file, out_json, (size_t)jn);
    }
}

static void write_status_json_with_token_locked(
    const char *status_file,
    bool connected,
    unsigned long session_id,
    const char *peer_ip,
    const char *event_sess_tok,
    const char *cmd,
    unsigned long long cmd_seq) {
    write_status_json_with_reason_locked(status_file, connected, session_id, peer_ip, event_sess_tok, cmd, "", cmd_seq);
}

static void write_status_json_locked(
    const char *status_file,
    bool connected,
    unsigned long session_id,
    const char *peer_ip,
    const char *cmd,
    unsigned long long cmd_seq) {
    const char *ev_tok = (connected && g_active_session != NULL && g_active_session->session_id == session_id)
        ? g_active_client_sess_token
        : "";
    write_status_json_with_token_locked(status_file, connected, session_id, peer_ip, ev_tok, cmd, cmd_seq);
}

static bool send_phv1_frame_locked(voice_session_t *sess, uint8_t ftype, const uint8_t *payload, uint16_t plen) {
    uint8_t hdr[PHV1_FRAME_HEADER_BYTES];
    phv1_write_header(hdr, ftype, 0u, plen);
    pthread_mutex_lock(&sess->write_mu);
    bool ok = send_all_bytes(sess->fd, hdr, sizeof(hdr));
    if (ok && plen > 0 && payload != NULL) {
        ok = send_all_bytes(sess->fd, payload, plen);
    }
    pthread_mutex_unlock(&sess->write_mu);
    return ok;
}

#include "phud_dictation_mac.h"

/* Never hold the session lock across an AX call or a socket write. Handover
 * releases the previous Fn before making the next connection active. */
static pthread_mutex_t g_dict_mu = PTHREAD_MUTEX_INITIALIZER;
static dict_press_t g_press;

static void end_dictation(voice_session_t *sess, bool timeout_only, bool locked) {
    char reply[40] = {0};
    pthread_mutex_lock(&g_dict_mu);
    if (g_press.route && g_press.owner == sess->session_id &&
        (!timeout_only || locked || dict_expired(&g_press, monotonic_ms_now()))) {
        if (timeout_only) snprintf(reply, sizeof reply, "DICT:%s:STOPPED", g_press.id);
        atomic_store(&sess->dict_route, DICT_IDLE);
        dict_reset(&g_press, &dict_actions);
    }
    pthread_mutex_unlock(&g_dict_mu);
    if (reply[0]) (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)reply, (uint16_t)strlen(reply));
}

static void handle_dictation(voice_session_t *sess, const char *cmd, bool watchdog) {
    char reply[40] = {0}, note[48] = {0};
    pthread_mutex_lock(&g_active_mu);
    bool active = g_active_session == sess && atomic_load(&sess->alive);
    bool allowed = active && watchdog && sess->ctx->manage_system_audio &&
                   !sess->manual_lock_latched && atomic_load(&g_running);
    pthread_mutex_lock(&g_dict_mu);
    pthread_mutex_unlock(&g_active_mu);
    if (active) {
#ifdef __APPLE__
        dict_fn_audio_ready = !atomic_load(&sess->ctx->missing_bh_cached);
        dict_allow_app_fn_fallback = !strncmp(cmd, "DICT_BEGIN:", 11);
#endif
        const bool locked = is_mac_screen_locked_c();
        dict_failure = locked ? "LOCKED" : NULL;
        dict_command(&g_press, &dict_actions, sess->session_id, allowed && !locked,
                     monotonic_ms_now(), cmd, reply);
#ifdef __APPLE__
        dict_allow_app_fn_fallback = false;
        if (g_press.owner == sess->session_id && g_press.route == DICT_PHONE && dict_target == NULL) {
            dict_reset(&g_press, &dict_actions);
            if (!dict_failure) dict_failure = "FOCUS";
            if (!strncmp(cmd, "DICT_BEGIN:", 11) && strlen(cmd + 11) == 8) {
                snprintf(reply, sizeof reply, "DICT:%.8s:BLOCKED", cmd + 11);
            }
        }
#endif
        // Preserve the exact v1.8.4 BLOCKED frame for older mobile clients.
        if (dict_failure && !strncmp(reply, "DICT:", 5) && strstr(reply, ":BLOCKED"))
            snprintf(note, sizeof note, "DICT_REASON:%.8s:%s", reply + 5, dict_failure);
        int route = g_press.owner == sess->session_id ? g_press.route : DICT_IDLE;
        if (atomic_exchange(&sess->dict_route, route) != route) {
            pthread_mutex_lock(&sess->preroll_mu);
            preroll_clear_locked(sess);
            sess->speech_hist_bits = 0;
            pthread_mutex_unlock(&sess->preroll_mu);
        }
    }
    pthread_mutex_unlock(&g_dict_mu);
    if (note[0]) (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)note, (uint16_t)strlen(note));
    if (reply[0]) (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)reply, (uint16_t)strlen(reply));
}

static bool skydive_installed(void) {
#ifdef __APPLE__
    if (access("/Applications/Skydive.app/Contents/Info.plist", R_OK) == 0) return true;
    const char *home = getenv("HOME");
    if (!home || home[0] != '/') return false;
    char path[PATH_MAX];
    int n = snprintf(path, sizeof path, "%s/.codex/skydive/Skydive.app/Contents/Info.plist", home);
    return n > 0 && n < (int)sizeof path && access(path, R_OK) == 0;
#else
    return false;
#endif
}

static void maybe_push_meta_file(voice_session_t *sess) {
    if (!sess->meta_file[0]) return;
    char raw_meta[640];
    if (!read_owned_regular_file(sess->meta_file, raw_meta, sizeof(raw_meta), NULL)) {
        return;
    }
    char line[480] = {0};
    const char *nl = strchr(raw_meta, '\n');
    size_t len = nl ? (size_t)(nl - raw_meta) : strlen(raw_meta);
    if (len >= sizeof(line)) len = sizeof(line) - 1u;
    memcpy(line, raw_meta, len);
    line[len] = '\0';
    while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == '\n' || line[len - 1] == ' ')) {
        line[--len] = '\0';
    }
    if (len == 0 || strcmp(line, sess->last_sent_meta) == 0) {
        return;
    }
    if (send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)line, (uint16_t)len)) {
        snprintf(sess->last_sent_meta, sizeof(sess->last_sent_meta), "%s", line);
    }
}

static void maybe_push_skydive_state_file(voice_session_t *sess) {
    char skydive_path[320] = {0};
    const char *slash = sess->meta_file[0] ? strrchr(sess->meta_file, '/') : NULL;
    if (slash && slash > sess->meta_file) {
        size_t dir_len = (size_t)(slash - sess->meta_file);
        if (dir_len + strlen("/skydive-state.txt") + 1u < sizeof(skydive_path)) {
            memcpy(skydive_path, sess->meta_file, dir_len);
            snprintf(skydive_path + dir_len, sizeof(skydive_path) - dir_len, "/skydive-state.txt");
        }
    } else if (g_run_dir[0] != '\0') {
        snprintf(skydive_path, sizeof(skydive_path), "%s/skydive-state.txt", g_run_dir);
    }
    if (!skydive_path[0]) return;

    char raw_state[96];
    if (!read_owned_regular_file(skydive_path, raw_state, sizeof(raw_state), NULL)) {
        return;
    }
    char line[32] = {0};
    const char *nl = strchr(raw_state, '\n');
    size_t len = nl ? (size_t)(nl - raw_state) : strlen(raw_state);
    if (len >= sizeof(line)) len = sizeof(line) - 1u;
    memcpy(line, raw_state, len);
    line[len] = '\0';
    while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == '\n' || line[len - 1] == ' ')) {
        line[--len] = '\0';
    }
    if (strcmp(line, "SKYDIVE_ACTIVE:0") != 0 && strcmp(line, "SKYDIVE_ACTIVE:1") != 0) {
        return;
    }
    if (strcmp(line, sess->last_sent_skydive_meta) == 0) {
        return;
    }
    if (send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)line, (uint16_t)len)) {
        snprintf(sess->last_sent_skydive_meta, sizeof(sess->last_sent_skydive_meta), "%s", line);
    }
}

typedef struct {
    unsigned long session_id;
    uint64_t expected_manual_lock_seq;
    char status_file[256];
    char user[96];
    char pass[128];
} unlock_worker_arg_t;

typedef struct unlock_lease_handle {
    phud_rfb_client_t *cli;
    unsigned long owner_session_id;
    char owner_token[65];
    uint64_t lease_gen;
    atomic_int refcount;
    atomic_int released;
    uint64_t detached_since_ms;
    uint64_t handover_wait_token_since_ms;
} unlock_lease_handle_t;

static pthread_mutex_t g_unlock_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_unlock_lease_mu = PTHREAD_MUTEX_INITIALIZER;
static unlock_lease_handle_t *g_current_unlock_lease = NULL;
static uint64_t g_unlock_lease_gen_seq = 0ULL;
static atomic_int g_test_fail_next_lease_thread_create = 0;

/* Exclusive destructor for unlock_lease_handle_t and its phud_rfb_client_t (runs strictly when refcount reaches 0). */
static void unlock_lease_handle_release_ref(unlock_lease_handle_t *lh) {
    if (!lh) return;
    if (atomic_fetch_sub_explicit(&lh->refcount, 1, memory_order_acq_rel) == 1) {
        if (lh->cli) {
            phud_rfb_close(lh->cli);
            phud_rfb_destroy(lh->cli);
            lh->cli = NULL;
        }
        free(lh);
    }
}

static void cancel_and_release_victim_lease(unlock_lease_handle_t *victim) {
    if (!victim) return;
    if (victim->cli) {
        phud_rfb_request_cancel(victim->cli);
        phud_rfb_close(victim->cli);
    }
    unlock_lease_handle_release_ref(victim);
}

static void release_unlock_lease_matching(unsigned long caller_session_id, uint64_t caller_bound_lease_gen, bool release_all) {
    unlock_lease_handle_t *victim = NULL;
    pthread_mutex_lock(&g_unlock_lease_mu);
    if (g_current_unlock_lease != NULL) {
        bool match = false;
        if (release_all) {
            match = true;
        } else if (caller_session_id > 0ul) {
            /* Strictly guard against stale older connections sharing the same sessionToken:
             * an older session_id (< owner_session_id) or older lease_gen MUST NEVER close a newer lease! */
            if (g_current_unlock_lease->owner_session_id == caller_session_id) {
                match = (caller_bound_lease_gen == 0ULL || g_current_unlock_lease->lease_gen <= caller_bound_lease_gen);
            } else if (caller_bound_lease_gen > 0ULL &&
                       g_current_unlock_lease->lease_gen == caller_bound_lease_gen &&
                       caller_session_id >= g_current_unlock_lease->owner_session_id) {
                match = true;
            }
        }
        if (match) {
            victim = g_current_unlock_lease;
            g_current_unlock_lease = NULL; /* transfers slot's 1 reference to `victim` */
            atomic_store_explicit(&victim->released, 1, memory_order_release);
        }
    }
    pthread_mutex_unlock(&g_unlock_lease_mu);
    if (victim != NULL) {
        cancel_and_release_victim_lease(victim);
    }
}

static uint64_t on_session_token_bound_reconcile_lease(unsigned long session_id, const char *clean_tok) {
    if (!clean_tok || !clean_tok[0]) return 0ULL;
    unlock_lease_handle_t *victim = NULL;
    uint64_t adopted_gen = 0ULL;
    pthread_mutex_lock(&g_unlock_lease_mu);
    if (g_current_unlock_lease != NULL && session_id >= g_current_unlock_lease->owner_session_id) {
        if (g_current_unlock_lease->owner_session_id == session_id) {
            memcpy(g_current_unlock_lease->owner_token, clean_tok, sizeof(g_current_unlock_lease->owner_token));
            adopted_gen = g_current_unlock_lease->lease_gen;
        } else if (g_current_unlock_lease->owner_token[0] != '\0' &&
                   strcmp(g_current_unlock_lease->owner_token, clean_tok) == 0) {
            /* Same phone reconnected with identical logical session token -> seamlessly adopt newer session_id! */
            g_current_unlock_lease->owner_session_id = session_id;
            g_current_unlock_lease->detached_since_ms = 0ULL;
            g_current_unlock_lease->handover_wait_token_since_ms = 0ULL;
            adopted_gen = g_current_unlock_lease->lease_gen;
        } else {
            /* Different client preempted session -> immediately close prior client's unlock lease! */
            victim = g_current_unlock_lease;
            g_current_unlock_lease = NULL; /* transfers slot's 1 reference to `victim` */
            atomic_store_explicit(&victim->released, 1, memory_order_release);
        }
    }
    pthread_mutex_unlock(&g_unlock_lease_mu);
    if (victim != NULL) {
        cancel_and_release_victim_lease(victim);
    }
    return adopted_gen;
}

static bool has_active_unlock_lease_for_test(unsigned long *out_owner_sid) {
    bool active = false;
    pthread_mutex_lock(&g_unlock_lease_mu);
    if (g_current_unlock_lease != NULL &&
        atomic_load_explicit(&g_current_unlock_lease->released, memory_order_acquire) == 0) {
        active = true;
        if (out_owner_sid) *out_owner_sid = g_current_unlock_lease->owner_session_id;
    }
    pthread_mutex_unlock(&g_unlock_lease_mu);
    return active;
}

typedef struct {
    unsigned long target_sid;
    atomic_int stop_flag;
} selftest_lease_cancel_race_t;

static void *selftest_lease_cancel_race_fn(void *arg) {
    selftest_lease_cancel_race_t *rcfg = (selftest_lease_cancel_race_t *)arg;
    while (atomic_load_explicit(&rcfg->stop_flag, memory_order_acquire) == 0) {
        release_unlock_lease_matching(rcfg->target_sid, 0ULL, true);
        (void)on_session_token_bound_reconcile_lease(rcfg->target_sid + 1ul, "dddd9999eeee8888ffff7777aaaa6666");
    }
    return NULL;
}

static void *unlock_lease_keeper_thread(void *arg) {
    unlock_lease_handle_t *lh = (unlock_lease_handle_t *)arg;
    while (!bridge_should_exit() &&
           atomic_load_explicit(&lh->released, memory_order_acquire) == 0) {
        if (is_mac_screen_locked_c()) {
            break;
        }
        bool video_connected = false;
        bool app_terminating = false;
        read_app_status_lease_flags(NULL, &video_connected, &app_terminating);
        if (app_terminating) {
            break;
        }

        uint64_t now_ms = monotonic_ms_now();
        bool should_stop = false;

        pthread_mutex_lock(&g_active_mu);
        if (g_active_session != NULL &&
            atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0) {
            if (g_active_session->session_id == lh->owner_session_id) {
                if (g_active_session->manual_lock_latched) {
                    should_stop = true;
                } else {
                    if (lh->owner_token[0] == '\0' && g_active_session->client_sess_token[0] != '\0') {
                        pthread_mutex_lock(&g_unlock_lease_mu);
                        memcpy(lh->owner_token, g_active_session->client_sess_token, sizeof(lh->owner_token));
                        pthread_mutex_unlock(&g_unlock_lease_mu);
                    }
                    if (g_active_session->bound_lease_gen < lh->lease_gen) {
                        g_active_session->bound_lease_gen = lh->lease_gen;
                    }
                    lh->detached_since_ms = 0ULL;
                    lh->handover_wait_token_since_ms = 0ULL;
                }
            } else if (g_active_session->session_id > lh->owner_session_id) {
                const char *new_tok = g_active_session->client_sess_token;
                if (lh->owner_token[0] != '\0' && new_tok[0] != '\0' && strcmp(lh->owner_token, new_tok) == 0) {
                    if (g_active_session->manual_lock_latched) {
                        should_stop = true;
                    } else {
                        pthread_mutex_lock(&g_unlock_lease_mu);
                        lh->owner_session_id = g_active_session->session_id;
                        pthread_mutex_unlock(&g_unlock_lease_mu);
                        g_active_session->bound_lease_gen = lh->lease_gen;
                        lh->detached_since_ms = 0ULL;
                        lh->handover_wait_token_since_ms = 0ULL;
                    }
                } else if (new_tok[0] != '\0') {
                    should_stop = true;
                } else {
                    if (lh->handover_wait_token_since_ms == 0ULL) {
                        lh->handover_wait_token_since_ms = (now_ms > 0ULL) ? now_ms : 1ULL;
                    } else if (now_ms >= lh->handover_wait_token_since_ms + 1500ULL) {
                        should_stop = true;
                    }
                }
            }
        } else {
            lh->handover_wait_token_since_ms = 0ULL;
            if (video_connected) {
                lh->detached_since_ms = 0ULL;
            } else {
                if (lh->detached_since_ms == 0ULL) {
                    lh->detached_since_ms = (now_ms > 0ULL) ? now_ms : 1ULL;
                } else if (now_ms >= lh->detached_since_ms + 5000ULL) {
                    should_stop = true;
                }
            }
        }
        pthread_mutex_unlock(&g_active_mu);

        if (should_stop || atomic_load_explicit(&lh->released, memory_order_acquire) != 0) {
            break;
        }
        if (phud_rfb_poll_lease_alive(lh->cli, 120) < 0) {
            break;
        }
    }

    bool drop_slot_ref = false;
    pthread_mutex_lock(&g_unlock_lease_mu);
    if (g_current_unlock_lease == lh) {
        g_current_unlock_lease = NULL;
        drop_slot_ref = true;
    }
    pthread_mutex_unlock(&g_unlock_lease_mu);

    if (drop_slot_ref) {
        unlock_lease_handle_release_ref(lh);
    }
    unlock_lease_handle_release_ref(lh); /* drops keeper thread's own reference */
    atomic_fetch_sub_explicit(&g_active_lease_workers, 1, memory_order_acq_rel);
    return NULL;
}

/* Attempts to transfer ownership of `cli` to a background unlock lease keeper.
 * Returns true if ownership of `cli` was transferred (caller MUST NOT touch/destroy `cli`);
 * returns false if NOT installed (caller retains exclusive ownership and MUST close + destroy `cli`!). */
static bool try_install_unlock_lease(
    phud_rfb_client_t *cli,
    unsigned long session_id,
    uint64_t expected_manual_lock_seq) {
    if (!cli) return false;

    char active_tok[65] = {0};
    bool still_owner = false;
    pthread_mutex_lock(&g_active_mu);
    if (!bridge_should_exit() &&
        g_active_session != NULL &&
        g_active_session->session_id == session_id &&
        atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0 &&
        !g_active_session->manual_lock_latched &&
        g_active_session->manual_lock_seq == expected_manual_lock_seq) {
        still_owner = true;
        memcpy(active_tok, g_active_session->client_sess_token, sizeof(active_tok));
    }
    pthread_mutex_unlock(&g_active_mu);

    if (!still_owner) {
        return false;
    }

    unlock_lease_handle_t *lh = (unlock_lease_handle_t *)calloc(1, sizeof(unlock_lease_handle_t));
    if (!lh) {
        return false;
    }
    lh->cli = cli;
    lh->owner_session_id = session_id;
    memcpy(lh->owner_token, active_tok, sizeof(lh->owner_token));
    atomic_init(&lh->refcount, 2); /* 1 ref for g_current_unlock_lease slot + 1 ref for keeper thread */
    atomic_init(&lh->released, 0);

    pthread_t kt;
    pthread_attr_t kattr;
    pthread_attr_init(&kattr);
    pthread_attr_setdetachstate(&kattr, PTHREAD_CREATE_DETACHED);

    /* Spawn keeper thread BEFORE publishing `lh` into `g_current_unlock_lease`:
     * if `pthread_create` fails, `lh` was never visible to any concurrent canceller (`release_unlock_lease_matching` /
     * `on_session_token_bound_reconcile_lease`), so `cli` remains 100% exclusively owned by the caller! */
    unlock_lease_handle_t *prior_victim = NULL;
    uint64_t installed_gen = 0ULL;
    pthread_mutex_lock(&g_unlock_lease_mu);
    lh->lease_gen = ++g_unlock_lease_gen_seq;
    atomic_fetch_add_explicit(&g_active_lease_workers, 1, memory_order_acq_rel);
    int create_rc = (atomic_exchange_explicit(&g_test_fail_next_lease_thread_create, 0, memory_order_acq_rel) != 0)
        ? EAGAIN
        : pthread_create(&kt, &kattr, unlock_lease_keeper_thread, lh);
    if (create_rc != 0) {
        pthread_mutex_unlock(&g_unlock_lease_mu);
        pthread_attr_destroy(&kattr);
        atomic_fetch_sub_explicit(&g_active_lease_workers, 1, memory_order_acq_rel);
        lh->cli = NULL;
        free(lh);
        return false;
    }
    if (g_current_unlock_lease != NULL) {
        prior_victim = g_current_unlock_lease;
        atomic_store_explicit(&prior_victim->released, 1, memory_order_release);
    }
    g_current_unlock_lease = lh;
    installed_gen = lh->lease_gen;
    pthread_mutex_unlock(&g_unlock_lease_mu);
    pthread_attr_destroy(&kattr);

    pthread_mutex_lock(&g_active_mu);
    if (g_active_session != NULL && g_active_session->session_id == session_id) {
        g_active_session->bound_lease_gen = installed_gen;
    }
    pthread_mutex_unlock(&g_active_mu);

    if (prior_victim != NULL) {
        cancel_and_release_victim_lease(prior_victim);
    }
    return true;
}

static void emit_session_lock_meta_locked(voice_session_t *sess, bool locked) {
    if (!sess) return;
    unsigned long long seq = atomic_fetch_add_explicit(&g_lock_state_seq, 1ULL, memory_order_acq_rel) + 1ULL;
    const char *lock_meta = locked ? "MAC_LOCK_STATE:LOCKED" : "MAC_LOCK_STATE:UNLOCKED";
    const char *explicit_lock_meta = locked ? "LOCK_STATE:LOCKED" : "LOCK_STATE:UNLOCKED";
    char seq_meta[64];
    int sn = snprintf(seq_meta, sizeof(seq_meta), "LOCK_SEQ:%llu:%s", seq, locked ? "LOCKED" : "UNLOCKED");
    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)lock_meta, (uint16_t)strlen(lock_meta));
    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)explicit_lock_meta, (uint16_t)strlen(explicit_lock_meta));
    if (sn > 0 && (size_t)sn < sizeof(seq_meta)) {
        (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)seq_meta, (uint16_t)sn);
    }
}

static void rfb_clear_and_type_password_for_unlock(phud_rfb_client_t *cli, const char *pass) {
    if (!cli || !pass || !pass[0]) return;
    /* NEVER send Return (0xFF0D) first! Sending BackSpace (0xFF08) wakes/focuses the prompt if idle AND clears stale characters! */
    for (int i = 0; i < 18; i++) {
        (void)phud_rfb_send_key(cli, 1, 0xFF08u);
        sleep_microseconds(2500u);
        (void)phud_rfb_send_key(cli, 0, 0xFF08u);
        sleep_microseconds(3500u);
    }
    sleep_microseconds(65000u);

#ifdef __APPLE__
    bool caps_on = (CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskAlphaShift) != 0;
#else
    bool caps_on = false;
#endif
    for (const unsigned char *p = (const unsigned char *)pass; *p; p++) {
        unsigned char c = *p;
        if (c < 0x20u || c > 0x7Eu) continue;
        if (caps_on) {
            if (c >= 'a' && c <= 'z') c = (unsigned char)(c - 'a' + 'A');
            else if (c >= 'A' && c <= 'Z') c = (unsigned char)(c - 'A' + 'a');
        }
        (void)phud_rfb_send_key(cli, 1, (uint32_t)c);
        sleep_microseconds(4500u);
        (void)phud_rfb_send_key(cli, 0, (uint32_t)c);
        sleep_microseconds(7500u);
    }
    sleep_microseconds(45000u);
    (void)phud_rfb_send_key(cli, 1, 0xFF0Du);
    sleep_microseconds(12000u);
    (void)phud_rfb_send_key(cli, 0, 0xFF0Du);
}

static void resolve_local_mac_username(char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    char pwbuf[1024];
    struct passwd pwd;
    struct passwd *res = NULL;
    const char *cand = NULL;
    if (getpwuid_r(getuid(), &pwd, pwbuf, sizeof(pwbuf), &res) == 0 && res && res->pw_name && res->pw_name[0]) {
        cand = res->pw_name;
    } else {
        const char *env_u = getenv("USER");
        if (env_u && env_u[0]) cand = env_u;
    }
    if (!cand) return;
    size_t j = 0;
    for (size_t i = 0; cand[i] != '\0' && j + 1 < cap; i++) {
        char c = cand[i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
            out[j++] = c;
        }
    }
    out[j] = '\0';
}

static void *local_unlock_worker_thread(void *arg) {
    unlock_worker_arg_t *ua = (unlock_worker_arg_t *)arg;
    pthread_mutex_lock(&g_unlock_mu);
    bool sess_valid = false;
    pthread_mutex_lock(&g_active_mu);
    sess_valid = (!bridge_should_exit() &&
                  g_active_session != NULL &&
                  g_active_session->session_id == ua->session_id &&
                  atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0 &&
                  !g_active_session->manual_lock_latched &&
                  g_active_session->manual_lock_seq == ua->expected_manual_lock_seq);
    pthread_mutex_unlock(&g_active_mu);

    if (sess_valid && is_mac_screen_locked_c() && ua->pass[0] != '\0') {
#ifdef __APPLE__
        unsigned int rfb_port_ov = atomic_load_explicit(&g_test_rfb_port_override, memory_order_acquire);
        if (rfb_port_ov == 0u) {
            bool was_asleep = (CGDisplayIsActive(CGMainDisplayID()) == 0);
            /* Wake display server via posix_spawn (safe in multi-threaded daemon; never fork()!) */
            pid_t cpid = -1;
            char *const argv_caff[] = { "/usr/bin/caffeinate", "-u", "-t", "3", NULL };
            posix_spawn_file_actions_t actions;
            if (posix_spawn_file_actions_init(&actions) == 0) {
                (void)posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
                (void)posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
                if (posix_spawn(&cpid, "/usr/bin/caffeinate", &actions, NULL, argv_caff, environ) != 0) {
                    cpid = -1;
                }
                posix_spawn_file_actions_destroy(&actions);
            }
            for (int w = 0; w < 16 && CGDisplayIsActive(CGMainDisplayID()) == 0; w++) {
                usleep(20000);
            }
            usleep(was_asleep ? 180000 : 75000);
            if (cpid > 0) {
                (void)waitpid(cpid, NULL, WNOHANG);
            }
        }
#endif

        phud_rfb_client_t *cli = phud_rfb_create();
        if (cli) {
            bool handed_off_to_lease = false;
            char err_buf[256] = {0};
            char local_user[64] = {0};
            resolve_local_mac_username(local_user, sizeof(local_user));
            const char *u = ua->user[0] ? ua->user : (local_user[0] ? local_user : "bytedance");
            if (local_user[0] != '\0' && strcmp(u, "bytedance") == 0 && strcmp(local_user, "bytedance") != 0) {
                u = local_user;
            }
            unsigned int port_ov = atomic_load_explicit(&g_test_rfb_port_override, memory_order_acquire);
            uint16_t target_rfb_port = (port_ov > 0u && port_ov <= 65535u) ? (uint16_t)port_ov : 5900u;

            int rc = phud_rfb_connect_unlock_lease(cli, "127.0.0.1", target_rfb_port, u, ua->pass, 2200, err_buf, sizeof(err_buf));
            if (rc == -2 && local_user[0] != '\0' && strcmp(u, local_user) != 0) {
                rc = phud_rfb_connect_unlock_lease(cli, "127.0.0.1", target_rfb_port, local_user, ua->pass, 2200, err_buf, sizeof(err_buf));
            }
            if (rc == 0) {
                for (int i = 0; i < 4; i++) {
                    if (phud_rfb_has_pending_data(cli) == 1) {
                        (void)phud_rfb_step(cli);
                    }
                    if (!is_mac_screen_locked_c()) break;
                    sleep_microseconds(25000u);
                }
                if (is_mac_screen_locked_c()) {
                    rfb_clear_and_type_password_for_unlock(cli, ua->pass);
                    for (int w = 0; w < 15 && is_mac_screen_locked_c(); w++) {
                        if (phud_rfb_has_pending_data(cli) == 1) {
                            (void)phud_rfb_step(cli);
                        }
                        sleep_microseconds(80000u);
                    }
                    if (is_mac_screen_locked_c()) {
                        sleep_microseconds(120000u);
                        rfb_clear_and_type_password_for_unlock(cli, ua->pass);
                        for (int w = 0; w < 14 && is_mac_screen_locked_c(); w++) {
                            if (phud_rfb_has_pending_data(cli) == 1) {
                                (void)phud_rfb_step(cli);
                            }
                            sleep_microseconds(80000u);
                        }
                    }
                }
                if (!is_mac_screen_locked_c()) {
                    /* CRITICAL (macOS 26 ScreensharingAgent): Keep the authenticated 127.0.0.1:5900 lease open
                     * in zero-request lease_only mode for the lifetime of this verified ARMux session so
                     * ScreensharingAgent does NOT immediately re-lock loginwindow 0.2s after unlock! */
                    handed_off_to_lease = try_install_unlock_lease(
                        cli,
                        ua->session_id,
                        ua->expected_manual_lock_seq);
                    if (handed_off_to_lease) {
                        pthread_mutex_lock(&g_active_mu);
                        if (g_active_session != NULL && g_active_session->session_id == ua->session_id &&
                            atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0 &&
                            !g_active_session->manual_lock_latched) {
                            write_status_json_locked(ua->status_file, true, ua->session_id, g_active_session->peer_ip, "MAC_UNLOCKED_DIM_NOW", ++g_cmd_counter);
                            emit_session_lock_meta_locked(g_active_session, false);
                        }
                        pthread_mutex_unlock(&g_active_mu);
                    }
                } else {
                    const char *still_err = "FEISHU_STATE:UNLOCK_ERR:⚠️ 自动输密后仍处于锁屏态，请核对开机密码或大小写";
                    pthread_mutex_lock(&g_active_mu);
                    if (g_active_session != NULL && g_active_session->session_id == ua->session_id &&
                        atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0) {
                        (void)send_phv1_frame_locked(g_active_session, PHV1_TYPE_META, (const uint8_t *)still_err, (uint16_t)strlen(still_err));
                    }
                    pthread_mutex_unlock(&g_active_mu);
                }
            } else if (rc == -2) {
                const char *pw_err = "FEISHU_STATE:UNLOCK_ERR:⚠️ 电脑开机密码错误，请核对后重连";
                pthread_mutex_lock(&g_active_mu);
                if (g_active_session != NULL && g_active_session->session_id == ua->session_id &&
                    atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0) {
                    (void)send_phv1_frame_locked(g_active_session, PHV1_TYPE_META, (const uint8_t *)pw_err, (uint16_t)strlen(pw_err));
                }
                pthread_mutex_unlock(&g_active_mu);
            } else {
                const char *port_err = "FEISHU_STATE:UNLOCK_ERR:⚠️ 电脑未开启「屏幕共享」，无法远程自动输密解锁（请在 Mac 系统设置->通用->共享 开启屏幕共享）";
                pthread_mutex_lock(&g_active_mu);
                if (g_active_session != NULL && g_active_session->session_id == ua->session_id &&
                    atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0) {
                    (void)send_phv1_frame_locked(g_active_session, PHV1_TYPE_META, (const uint8_t *)port_err, (uint16_t)strlen(port_err));
                }
                pthread_mutex_unlock(&g_active_mu);
            }
            if (!handed_off_to_lease) {
                phud_rfb_close(cli);
                phud_rfb_destroy(cli);
            }
        }
    } else if (sess_valid && !is_mac_screen_locked_c()) {
        pthread_mutex_lock(&g_active_mu);
        if (g_active_session != NULL && g_active_session->session_id == ua->session_id &&
            atomic_load_explicit(&g_active_session->alive, memory_order_acquire) != 0 &&
            !g_active_session->manual_lock_latched) {
            write_status_json_locked(ua->status_file, true, ua->session_id, g_active_session->peer_ip, "MAC_UNLOCKED_DIM_NOW", ++g_cmd_counter);
            emit_session_lock_meta_locked(g_active_session, false);
        }
        pthread_mutex_unlock(&g_active_mu);
    }
    pthread_mutex_unlock(&g_unlock_mu);
    phud_secure_zero(ua->pass, sizeof(ua->pass));
    free(ua);
    return NULL;
}

static void *downlink_sender_thread(void *arg) {
    voice_session_t *sess = (voice_session_t *)arg;
    duplex_ctx_t *ctx = sess->ctx;

    const size_t samples_20ms = (PHUD_DOWNLINK_SAMPLE_RATE * 20u) / 1000u;
    int16_t pcm_buf[480];
    uint8_t wire_buf[PHV1_FRAME_HEADER_BYTES + PHUD_HEADER_BYTES + 960u];
    uint32_t seq = 0;
    unsigned int poll_ticks = 0;
    uint64_t last_route_check_ms = monotonic_ms_now();
    double last_cx = 0.0, last_cy = 0.0;
    bool cursor_init = false;
    bool sent_initial_ai_state = false;
    int last_reported_lock_state = -1;

    while (atomic_load_explicit(&g_running, memory_order_acquire) != 0 &&
           atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
        if ((poll_ticks++ % 6u) == 0u) {
            if ((poll_ticks - 1u) % 12u == 0u) {
                maybe_push_meta_file(sess);
            }
            maybe_push_skydive_state_file(sess);
            if (ctx->manage_system_audio) {
                int cur_locked = is_mac_screen_locked_c() ? 1 : 0;
                if (atomic_load(&sess->dict_route)) end_dictation(sess, true, cur_locked != 0);
                if (cur_locked != last_reported_lock_state) {
                    emit_session_lock_meta_locked(sess, cur_locked != 0);
                    last_reported_lock_state = cur_locked;
                }
            }
            if (!sent_initial_ai_state && sess->power_save_enabled) {
                const char *init_st = "AI_STATE:SLEEP";
                if (send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)init_st, (uint16_t)strlen(init_st))) {
                    sent_initial_ai_state = true;
                }
            }

            uint64_t now_ms = monotonic_ms_now();
            if (sess->power_save_enabled) {
                if (query_mac_cursor_moved(&last_cx, &last_cy, &cursor_init)) {
                    atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)now_ms, memory_order_relaxed);
                }
                int cur_ai = atomic_load_explicit(&sess->ai_state, memory_order_acquire);
                if (cur_ai == PHUD_AI_ACTIVE) {
                    uint64_t last_act = (uint64_t)atomic_load_explicit(&sess->last_activity_ms, memory_order_relaxed);
                    if (now_ms >= last_act + PHUD_IDLE_SLEEP_MS) {
                        int expected = PHUD_AI_ACTIVE;
                        if (atomic_compare_exchange_strong_explicit(
                                &sess->ai_state, &expected, PHUD_AI_SLEEP,
                                memory_order_acq_rel, memory_order_relaxed)) {
                            pthread_mutex_lock(&sess->preroll_mu);
                            preroll_clear_locked(sess);
                            sess->speech_hist_bits = 0u;
                            pthread_mutex_unlock(&sess->preroll_mu);

                            pthread_mutex_lock(&g_active_mu);
                            if (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
                                write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "AI_AUTO_SLEEP", ++g_cmd_counter);
                            }
                            pthread_mutex_unlock(&g_active_mu);

                            const char *sleep_meta = "AI_STATE:SLEEP";
                            (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)sleep_meta, (uint16_t)strlen(sleep_meta));
                        }
                    }
                }
            }

            if (now_ms >= last_route_check_ms + 1500ULL) {
                last_route_check_ms = now_ms;
                bool is_active_sess = false;
                pthread_mutex_lock(&g_active_mu);
                is_active_sess = (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0);
                pthread_mutex_unlock(&g_active_mu);
                if (is_active_sess) {
                    trigger_async_route_check(ctx);
                    if (atomic_load_explicit(&ctx->missing_bh_cached, memory_order_acquire) && !sess->warned_missing_bh) {
                        const char *warn_msg = "FEISHU_STATE:AUDIO_WARN:⚠️ Mac 未检测到 BlackHole 16ch/2ch 虚拟声卡，请重装 Mac 端 ARMux-Safe.pkg";
                        if (send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)warn_msg, (uint16_t)strlen(warn_msg))) {
                            sess->warned_missing_bh = true;
                        }
                    }
                }
            }
        }

        /* Preserve 30/30 preemption fix: downlink_pop_mu exclusively serializes downlink_ring.read_idx! */
        bool popped_down = false;
        pthread_mutex_lock(&ctx->downlink_pop_mu);
        if (atomic_load_explicit(&g_active_client_fd, memory_order_acquire) == sess->fd &&
            atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
            popped_down = phud_downlink_pop_frame(&ctx->downlink_ring, pcm_buf, samples_20ms);
        }
        pthread_mutex_unlock(&ctx->downlink_pop_mu);

        if (popped_down) {
            if (sess->power_save_enabled) {
                double sq_sum = 0.0;
                for (size_t i = 0; i < samples_20ms; i++) {
                    double v = (double)pcm_buf[i] / 32768.0;
                    sq_sum += v * v;
                }
                double dl_rms = sqrt(sq_sum / (double)samples_20ms);
                if (dl_rms >= 0.0055) {
                    atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)monotonic_ms_now(), memory_order_relaxed);
                }
            }
            size_t phud_len = phud_encode_pcm_packet(
                wire_buf + PHV1_FRAME_HEADER_BYTES,
                sizeof(wire_buf) - PHV1_FRAME_HEADER_BYTES,
                seq++,
                (uint16_t)PHUD_DOWNLINK_SAMPLE_RATE,
                1u,
                pcm_buf,
                samples_20ms);
            phv1_write_header(wire_buf, PHV1_TYPE_AUDIO_DOWN, 0u, (uint16_t)phud_len);
            pthread_mutex_lock(&sess->write_mu);
            bool ok = send_all_bytes(sess->fd, wire_buf, PHV1_FRAME_HEADER_BYTES + phud_len);
            pthread_mutex_unlock(&sess->write_mu);
            if (!ok) {
                atomic_store_explicit(&sess->alive, 0, memory_order_release);
                pthread_mutex_lock(&sess->ctrl_mu);
                pthread_cond_broadcast(&sess->ctrl_cv);
                pthread_cond_broadcast(&sess->ctrl_space_cv);
                pthread_mutex_unlock(&sess->ctrl_mu);
                break;
            }
            atomic_fetch_add_explicit(&g_total_down_pkts, 1ULL, memory_order_relaxed);
        } else {
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 4000000L };
            nanosleep(&ts, NULL);
        }
    }
    return NULL;
}

static void fill_csprng_bytes(uint8_t *dst, size_t n) {
    memset(dst, 0, n);
    bool ok = false;
    int ufd = open("/dev/urandom", O_RDONLY);
    if (ufd >= 0) {
        size_t got = 0u;
        while (got < n) {
            ssize_t r = read(ufd, dst + got, n - got);
            if (r <= 0) {
                if (r < 0 && errno == EINTR) continue;
                break;
            }
            got += (size_t)r;
        }
        close(ufd);
        if (got == n) ok = true;
    }
    if (!ok) {
        uint64_t seed[4] = {
            monotonic_ms_now(),
            (uint64_t)time(NULL),
            (uint64_t)getpid() ^ (uintptr_t)dst,
            0x9E3779B97F4A7C15ULL
        };
        uint8_t dig[32];
        phud_sha256((const uint8_t *)seed, sizeof(seed), dig);
        memcpy(dst, dig, n <= 32u ? n : 32u);
        phud_secure_zero(dig, sizeof(dig));
    }
}

static void generate_session_ephemeral_secrets(voice_session_t *sess) {
    uint8_t raw_nonce[16];
    fill_csprng_bytes(raw_nonce, sizeof(raw_nonce));
    phud_hex_encode_lower(raw_nonce, 16u, sess->srv_nonce_hex);
    fill_csprng_bytes(sess->srv_eph_priv, sizeof(sess->srv_eph_priv));
    uint8_t pub[32];
    phud_x25519_public_from_private(pub, sess->srv_eph_priv);
    phud_hex_encode_lower(pub, 32u, sess->srv_eph_pub_hex);
    phud_secure_zero(raw_nonce, sizeof(raw_nonce));
}

/* Bounded line reader with hard 4200ms monotonic wall-clock deadline & raw byte budget (defeats \r drip hang). */
static bool recv_line_trimmed(int fd, char *out_line, size_t cap) {
    if (!out_line || cap < 2u) return false;
    uint64_t deadline_ms = monotonic_ms_now() + 4200ULL;
    size_t pos = 0u;
    size_t raw_seen = 0u;
    size_t max_raw = cap * 2u;
    while (pos + 1u < cap && raw_seen < max_raw) {
        if (bridge_should_exit()) return false;
        uint64_t now_ms = monotonic_ms_now();
        if (now_ms >= deadline_ms) {
            out_line[0] = '\0';
            return false;
        }
        uint64_t rem_ms = deadline_ms - now_ms;
        int poll_ms = rem_ms > 250ULL ? 250 : (int)rem_ms;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, poll_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            out_line[0] = '\0';
            return false;
        }
        if (pr == 0) continue;
        if (!(pfd.revents & (POLLIN | POLLHUP | POLLERR))) continue;

        char ch = 0;
        ssize_t n = recv(fd, &ch, 1, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            out_line[0] = '\0';
            return false;
        }
        raw_seen++;
        if (ch == '\n') {
            out_line[pos] = '\0';
            return true;
        }
        if (ch != '\r') out_line[pos++] = ch;
    }
    out_line[pos] = '\0';
    return false;
}

static void release_preauth_slot(bool *held) {
    if (held && *held) {
        *held = false;
        atomic_fetch_sub_explicit(&g_preauth_inflight, 1, memory_order_acq_rel);
    }
}

static void run_voice_session(voice_session_t *sess, bool preauth_acquired) {
    int cfd = sess->fd;
    duplex_ctx_t *ctx = sess->ctx;
    bool preauth_held = preauth_acquired;

    if (bridge_should_exit()) {
        release_preauth_slot(&preauth_held);
        return;
    }

    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct timeval tv_auth = { .tv_sec = 4, .tv_usec = 200000 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv_auth, sizeof(tv_auth));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv_auth, sizeof(tv_auth));

    generate_session_ephemeral_secrets(sess);
    sess->seen_unlock_count = 0u;
    memset(sess->seen_unlock_cpubs, 0, sizeof(sess->seen_unlock_cpubs));

    char auth_line[160];
    if (!recv_line_trimmed(cfd, auth_line, sizeof(auth_line))) {
        release_preauth_slot(&preauth_held);
        return;
    }

    if (bridge_should_exit()) {
        release_preauth_slot(&preauth_held);
        return;
    }

    bool authed = false;
    if (strcmp(auth_line, "HELLO PHV2") == 0) {
        char chall_msg[144];
        int clen = snprintf(chall_msg, sizeof(chall_msg), "CHALLENGE %s %s\n", sess->srv_nonce_hex, sess->srv_eph_pub_hex);
        if (clen <= 0 || !send_all_bytes(cfd, (const uint8_t *)chall_msg, (size_t)clen)) {
            release_preauth_slot(&preauth_held);
            return;
        }
        char auth2_line[160];
        if (!recv_line_trimmed(cfd, auth2_line, sizeof(auth2_line))) {
            release_preauth_slot(&preauth_held);
            return;
        }
        char expected_hmac[65];
        phud_compute_auth2_hex(sess->auth_hex, sess->srv_nonce_hex, expected_hmac);
        if (strncmp(auth2_line, "AUTH2 ", 6) == 0 &&
            phud_ct_hex_eq_ci(auth2_line + 6, expected_hmac, 64u)) {
            authed = true;
        }
    } else if (strncmp(auth_line, "AUTH ", 5) == 0 && constant_time_eq(auth_line + 5, sess->auth_hex)) {
        authed = true;
    }

    if (!authed) {
        const char *deny = "ERR unauthorized\n";
        send_all_bytes(cfd, (const uint8_t *)deny, strlen(deny));
        release_preauth_slot(&preauth_held);
        return;
    }

    if (bridge_should_exit()) {
        release_preauth_slot(&preauth_held);
        return;
    }

    char smac_hex[65];
    phud_compute_srv_pub_mac_hex(sess->auth_hex, sess->srv_nonce_hex, sess->srv_eph_pub_hex, smac_hex);
    char local_user[64] = {0};
    resolve_local_mac_username(local_user, sizeof(local_user));
    const char *adv_user = local_user[0] ? local_user : "bytedance";
    char ok_msg[320];
    int ok_len = snprintf(
        ok_msg,
        sizeof(ok_msg),
        "OK PHV1 16000 24000 NONCE=%s PUB=%s SMAC=%s USER=%s\n",
        sess->srv_nonce_hex,
        sess->srv_eph_pub_hex,
        smac_hex,
        adv_user);
    if (ok_len <= 0 || !send_all_bytes(cfd, (const uint8_t *)ok_msg, (size_t)ok_len)) {
        release_preauth_slot(&preauth_held);
        return;
    }
    release_preauth_slot(&preauth_held);

    if (bridge_should_exit()) {
        return;
    }

    struct timeval tv_stream = { .tv_sec = 12, .tv_usec = 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv_stream, sizeof(tv_stream));

    /* Preempt any existing active phone session cleanly ("SUPERSEDED") so dual-phone switching never blocks! */
    pthread_mutex_lock(&g_active_mu);
    voice_session_t *prev = g_active_session;
    if (prev != NULL && prev != sess) {
        end_dictation(prev, false, false);
        const char *sup = "SUPERSEDED";
        send_phv1_frame_locked(prev, PHV1_TYPE_META, (const uint8_t *)sup, (uint16_t)strlen(sup));
        atomic_store_explicit(&prev->alive, 0, memory_order_release);
        pthread_mutex_lock(&prev->ctrl_mu);
        pthread_cond_broadcast(&prev->ctrl_cv);
        pthread_cond_broadcast(&prev->ctrl_space_cv);
        pthread_mutex_unlock(&prev->ctrl_mu);
        shutdown(prev->fd, SHUT_RDWR);
    }
    atomic_init(&sess->dict_route, DICT_IDLE);
    sess->session_id = ++g_session_counter;
    sess->client_sess_token[0] = '\0';
    g_active_client_sess_token[0] = '\0';
    atomic_store_explicit(&sess->alive, 1, memory_order_release);
    g_active_session = sess;
    atomic_store_explicit(&g_active_client_fd, cfd, memory_order_release);
    atomic_store_explicit(&g_last_client_epoch, (unsigned long)time(NULL), memory_order_release);
    pthread_mutex_lock(&ctx->uplink_push_mu);
    phud_float_ring_mark_handover_cut(&ctx->uplink_ring);
    pthread_mutex_unlock(&ctx->uplink_push_mu);
    write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "CONNECTED", ++g_cmd_counter);
    pthread_mutex_unlock(&g_active_mu);

    bool missing_bh = false;
    bridge_on_session_connected(ctx, &missing_bh);
    if (missing_bh && !sess->warned_missing_bh) {
        const char *warn_msg = "FEISHU_STATE:AUDIO_WARN:⚠️ Mac 未检测到 BlackHole 16ch/2ch 虚拟声卡，请重装 Mac 端 ARMux-Safe.pkg";
        if (send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)warn_msg, (uint16_t)strlen(warn_msg))) {
            sess->warned_missing_bh = true;
        }
    }

    pthread_mutex_lock(&ctx->downlink_pop_mu);
    atomic_store_explicit(
        &ctx->downlink_ring.read_idx,
        atomic_load_explicit(&ctx->downlink_ring.write_idx, memory_order_acquire),
        memory_order_release);
    pthread_mutex_unlock(&ctx->downlink_pop_mu);

    pthread_t sender_tid;
    bool sender_started = (pthread_create(&sender_tid, NULL, downlink_sender_thread, sess) == 0);

    pthread_t ctrl_tid;
    bool ctrl_started = (pthread_create(&ctrl_tid, NULL, control_cmd_worker_thread, sess) == 0);

    uint8_t hdr[PHV1_FRAME_HEADER_BYTES];
    uint8_t payload[PHV1_MAX_PAYLOAD_BYTES + 1];

    while (atomic_load_explicit(&g_running, memory_order_acquire) != 0 &&
           atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
        if (!recv_all_bytes(cfd, hdr, PHV1_FRAME_HEADER_BYTES)) {
            break;
        }
        uint8_t ftype = 0, fflags = 0;
        uint16_t flen = 0;
        if (!phv1_parse_header(hdr, &ftype, &fflags, &flen)) {
            break;
        }
        if (flen > 0 && !recv_all_bytes(cfd, payload, flen)) {
            break;
        }
        payload[flen] = '\0';
        atomic_store_explicit(&g_last_client_epoch, (unsigned long)time(NULL), memory_order_release);

        if (ftype == PHV1_TYPE_AUDIO_UP) {
            atomic_fetch_add_explicit(&g_total_up_pkts, 1ULL, memory_order_relaxed);
            if (atomic_load_explicit(&g_active_client_fd, memory_order_relaxed) == cfd) {
                int cur_st = atomic_load_explicit(&sess->ai_state, memory_order_acquire);
                int route = atomic_load(&sess->dict_route);
                if (route == DICT_FN) {
                    /* Hold-only input, independent of standby AI wake and persisted mute. */
                    ingest_uplink_packet_if_active(sess, payload, flen);
                } else if (route == DICT_PHONE || cur_st == PHUD_AI_HARD_MUTED) {
                    /* User explicitly muted mic on phone: feed zero audio to BlackHole 2ch */
                } else if (!sess->power_save_enabled) {
                    ingest_uplink_packet_if_active(sess, payload, flen);
                } else {
                    phud_pcm_header_t phdr;
                    if (phud_decode_pcm_header(payload, flen, &phdr) && phdr.pcm_samples <= 2048u) {
                        float mono_pkt[2048];
                        double sq = 0.0;
                        const uint8_t *pcm = payload + PHUD_HEADER_BYTES;
                        for (size_t i = 0; i < phdr.pcm_samples; i++) {
                            float m = 0.0f;
                            if (phdr.channels == 1u) {
                                int16_t s = (int16_t)((uint16_t)pcm[i * 2] | ((uint16_t)pcm[i * 2 + 1] << 8));
                                m = (float)s / 32768.0f;
                            } else {
                                int16_t s0 = (int16_t)((uint16_t)pcm[i * 4] | ((uint16_t)pcm[i * 4 + 1] << 8));
                                int16_t s1 = (int16_t)((uint16_t)pcm[i * 4 + 2] | ((uint16_t)pcm[i * 4 + 3] << 8));
                                m = 0.5f * (((float)s0 + (float)s1) / 32768.0f);
                            }
                            mono_pkt[i] = m;
                            sq += (double)m * (double)m;
                        }
                        float pkt_rms = (float)sqrt(sq / (double)phdr.pcm_samples);
                        bool is_speech = (pkt_rms >= 0.019f && pkt_rms >= sess->noise_rms * 2.5f);
                        if (!is_speech && pkt_rms < 0.03f) {
                            sess->noise_rms = 0.992f * sess->noise_rms + 0.008f * pkt_rms;
                            if (sess->noise_rms < 0.002f) sess->noise_rms = 0.002f;
                            if (sess->noise_rms > 0.024f) sess->noise_rms = 0.024f;
                        }
                        sess->speech_hist_bits = (uint16_t)(((sess->speech_hist_bits << 1) | (is_speech ? 1u : 0u)) & 0x3FFFu);
                        unsigned int sp_cnt = popcount_u16(sess->speech_hist_bits);
                        uint64_t now_ms = monotonic_ms_now();
                        int cur_ai_st = atomic_load_explicit(&sess->ai_state, memory_order_acquire);

                         if (cur_ai_st == PHUD_AI_HARD_MUTED) {
                            /* User explicitly muted mic */
                        } else if (cur_ai_st == PHUD_AI_SLEEP) {
                            preroll_push_samples(sess, mono_pkt, phdr.pcm_samples, PHUD_PREROLL_IDLE);
                            if (sp_cnt >= 9u && !is_mac_screen_locked_c()) {
                                sess->wake_started_ms = now_ms;
                                atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)now_ms, memory_order_relaxed);
                                atomic_store_explicit(&sess->ai_state, PHUD_AI_WAKING, memory_order_release);

                                pthread_mutex_lock(&g_active_mu);
                                if (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
                                    write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "AI_AUTO_WAKE", ++g_cmd_counter);
                                }
                                pthread_mutex_unlock(&g_active_mu);

                                const char *act_meta = "AI_STATE:ACTIVE";
                                (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)act_meta, (uint16_t)strlen(act_meta));
                            }
                        } else if (cur_ai_st == PHUD_AI_WAKING) {
                            preroll_push_samples(sess, mono_pkt, phdr.pcm_samples, PHUD_PREROLL_CAP);
                            if (is_speech) {
                                atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)now_ms, memory_order_relaxed);
                            }
                            if (now_ms >= sess->wake_started_ms + PHUD_WAKE_DELAY_MS) {
                                preroll_flush_to_uplink(sess, (uint32_t)phdr.sample_rate);
                                atomic_store_explicit(&sess->ai_state, PHUD_AI_ACTIVE, memory_order_release);
                            }
                        } else {
                            ingest_uplink_packet_if_active(sess, payload, flen);
                            if (is_speech) {
                                atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)now_ms, memory_order_relaxed);
                            }
                        }
                    }
                }
            }
        } else if (ftype == PHV1_TYPE_CMD_KEY) {
            const char *cmd_str = (const char *)payload;
            if (!strncmp(cmd_str, "DICT_", 5)) {
                if (strlen(cmd_str) == flen) handle_dictation(sess, cmd_str, sender_started);
                continue;
            }
            if (!strcmp(cmd_str, "LOCK_MAC_NOW") || !strcmp(cmd_str, "MUTE_AI_NOW") ||
                !strncmp(cmd_str, "END_SESSION", 11) || !strcmp(cmd_str, "WAKE_OPTION"))
                end_dictation(sess, false, false);
            if (strcmp(cmd_str, "WAKE_OPTION") == 0) {
                if (is_mac_screen_locked_c()) {
                    emit_session_lock_meta_locked(sess, true);
                } else if (ctx->manage_system_audio && !skydive_installed()) {
                    const char missing[] = "SKYDIVE_STATE:MISSING";
                    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)missing, sizeof missing - 1);
                } else {
                    uint64_t now_ms = monotonic_ms_now();
                    atomic_store_explicit(&sess->last_activity_ms, (unsigned long long)now_ms, memory_order_relaxed);
                    atomic_store_explicit(&sess->ai_state, PHUD_AI_ACTIVE, memory_order_release);
                    if (sess->status_file[0] != '\0') {
                        preroll_flush_to_uplink(sess, PHUD_UPLINK_SAMPLE_RATE);
                        pthread_mutex_lock(&g_active_mu);
                        if (g_active_session == sess) {
                            write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "AI_MANUAL_WAKE", ++g_cmd_counter);
                        }
                        pthread_mutex_unlock(&g_active_mu);
                        const char *act_meta = "AI_STATE:ACTIVE";
                        (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)act_meta, (uint16_t)strlen(act_meta));
                    } else {
                        enqueue_session_ctrl_cmd(sess, true, cmd_str);
                    }
                }
            } else if (strcmp(cmd_str, "STOP_SKYDIVE") == 0) {
                if (is_mac_screen_locked_c()) {
                    emit_session_lock_meta_locked(sess, true);
                } else if (sess->status_file[0] != '\0') {
                    pthread_mutex_lock(&g_active_mu);
                    if (g_active_session == sess) {
                        write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "AI_STOP_SKYDIVE", ++g_cmd_counter);
                    }
                    pthread_mutex_unlock(&g_active_mu);
                } else {
                    enqueue_session_ctrl_cmd(sess, true, "DOUBLE_ESC");
                }
            } else if (strcmp(cmd_str, "MUTE_AI_NOW") == 0) {
                pthread_mutex_lock(&sess->preroll_mu);
                preroll_clear_locked(sess);
                sess->speech_hist_bits = 0u;
                pthread_mutex_unlock(&sess->preroll_mu);
                atomic_store_explicit(&sess->ai_state, PHUD_AI_HARD_MUTED, memory_order_release);
                pthread_mutex_lock(&g_active_mu);
                if (g_active_session == sess) {
                    write_status_json_locked(sess->status_file, true, sess->session_id, sess->peer_ip, "AI_AUTO_SLEEP", ++g_cmd_counter);
                }
                pthread_mutex_unlock(&g_active_mu);
                const char *mute_meta = "AI_STATE:MUTED";
                (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)mute_meta, (uint16_t)strlen(mute_meta));
            } else if (strcmp(cmd_str, "UNMUTE_STANDBY") == 0) {
                pthread_mutex_lock(&sess->preroll_mu);
                preroll_clear_locked(sess);
                sess->speech_hist_bits = 0u;
                pthread_mutex_unlock(&sess->preroll_mu);
                atomic_store_explicit(&sess->ai_state, PHUD_AI_ACTIVE, memory_order_release);
                const char *slp_meta = "AI_STATE:ACTIVE";
                (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)slp_meta, (uint16_t)strlen(slp_meta));
            } else if (strcmp(cmd_str, "USER_UNLOCK_INTENT") == 0) {
                pthread_mutex_lock(&g_active_mu);
                if (g_active_session == sess) {
                    sess->user_unlock_armed = true;
                    sess->manual_lock_latched = false;
                    g_latched_manual_lock_token[0] = '\0';
                }
                pthread_mutex_unlock(&g_active_mu);
            } else if (strncmp(cmd_str, "UNLOCK_MAC_ENC:", 15) == 0) {
                uint8_t dec_pt[228];
                size_t dec_len = 0u;
                memset(dec_pt, 0, sizeof(dec_pt));
                const char *after_pfx = cmd_str + 15;
                char cur_cpub[65] = {0};
                bool replay_or_cap = (sess->seen_unlock_count >= 64u);
                if (!replay_or_cap && strlen(after_pfx) > 66u && after_pfx[64] == ':') {
                    for (size_t i = 0; i < 64u; i++) {
                        char c = after_pfx[i];
                        cur_cpub[i] = (c >= 'A' && c <= 'F') ? (char)(c - 'A' + 'a') : c;
                    }
                    cur_cpub[64] = '\0';
                    for (uint8_t k = 0u; k < sess->seen_unlock_count; k++) {
                        if (strcmp(sess->seen_unlock_cpubs[k], cur_cpub) == 0) {
                            replay_or_cap = true;
                            break;
                        }
                    }
                } else {
                    replay_or_cap = true;
                }
                if (!replay_or_cap &&
                    sess->srv_nonce_hex[0] != '\0' &&
                    phud_unlock_open(sess->auth_hex, sess->srv_nonce_hex, sess->srv_eph_priv, after_pfx, dec_pt, sizeof(dec_pt), &dec_len)) {
                    memcpy(sess->seen_unlock_cpubs[sess->seen_unlock_count], cur_cpub, 65u);
                    sess->seen_unlock_count++;
                    const char *body = (const char *)dec_pt;
                    const char *tab = strchr(body, '\t');
                    if (tab && tab[1] != '\0') {
                        bool allow_unlock = false;
                        uint64_t expected_ml_seq = 0ULL;
                        pthread_mutex_lock(&g_active_mu);
                        if (g_active_session == sess) {
                            /* Never let automatic reconnect UNLOCK_MAC_ENC clear a manual LOCK_MAC_NOW latch!
                             * Only explicit USER_UNLOCK_INTENT (or unlatched session) is permitted to unlock. */
                            if (!sess->manual_lock_latched || sess->user_unlock_armed) {
                                sess->user_unlock_armed = false;
                                sess->manual_lock_latched = false;
                                g_latched_manual_lock_token[0] = '\0';
                                expected_ml_seq = sess->manual_lock_seq;
                                allow_unlock = true;
                            }
                        }
                        pthread_mutex_unlock(&g_active_mu);
                        if (allow_unlock) {
                            unlock_worker_arg_t *ua = (unlock_worker_arg_t *)calloc(1, sizeof(unlock_worker_arg_t));
                            if (ua) {
                                ua->session_id = sess->session_id;
                                ua->expected_manual_lock_seq = expected_ml_seq;
                                snprintf(ua->status_file, sizeof(ua->status_file), "%s", sess->status_file);
                                size_t ulen = (size_t)(tab - body);
                                if (ulen >= sizeof(ua->user)) ulen = sizeof(ua->user) - 1u;
                                memcpy(ua->user, body, ulen);
                                ua->user[ulen] = '\0';
                                snprintf(ua->pass, sizeof(ua->pass), "%s", tab + 1);
                                pthread_t ut;
                                pthread_attr_t uattr;
                                pthread_attr_init(&uattr);
                                pthread_attr_setdetachstate(&uattr, PTHREAD_CREATE_DETACHED);
                                if (pthread_create(&ut, &uattr, local_unlock_worker_thread, ua) != 0) {
                                    phud_secure_zero(ua->pass, sizeof(ua->pass));
                                    free(ua);
                                }
                                pthread_attr_destroy(&uattr);
                            }
                        }
                    }
                } else {
                    const char *enc_err = "FEISHU_STATE:UNLOCK_ERR:⚠️ 加密解锁凭证校验未通过，请断开后重试";
                    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)enc_err, (uint16_t)strlen(enc_err));
                }
                phud_secure_zero(dec_pt, sizeof(dec_pt));
            } else if (strncmp(cmd_str, "UNLOCK_MAC:", 11) == 0) {
                const char *legacy_err = "FEISHU_STATE:UNLOCK_ERR:⚠️ 安全升级：请将手机端 ARMux 更新至 v" PHUD_BRIDGE_VERSION "（已启用端到端加密解锁）";
                (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)legacy_err, (uint16_t)strlen(legacy_err));
            } else if (strncmp(cmd_str, "CLIENT_SESS:", 12) == 0) {
                /* Bind logical cross-channel session token (16..64 ASCII hex/alnum); NEVER enqueue to HID/Skydive! */
                char clean_tok[65] = {0};
                if (parse_valid_client_session_token(cmd_str + 12, clean_tok, sizeof(clean_tok))) {
                    bool bound_now = false;
                    pthread_mutex_lock(&g_active_mu);
                    if (g_active_session == sess && atomic_load_explicit(&sess->alive, memory_order_acquire) != 0) {
                        memcpy(sess->client_sess_token, clean_tok, sizeof(sess->client_sess_token));
                        memcpy(g_active_client_sess_token, clean_tok, sizeof(g_active_client_sess_token));
                        if (g_latched_manual_lock_token[0] != '\0') {
                            if (strcmp(g_latched_manual_lock_token, clean_tok) == 0) {
                                sess->manual_lock_latched = true;
                            } else {
                                g_latched_manual_lock_token[0] = '\0';
                            }
                        }
                        write_status_json_with_token_locked(
                            sess->status_file,
                            true,
                            sess->session_id,
                            sess->peer_ip,
                            sess->client_sess_token,
                            "CLIENT_SESS_BOUND",
                            ++g_cmd_counter);
                        bound_now = true;
                    }
                    pthread_mutex_unlock(&g_active_mu);
                    if (bound_now) {
                        uint64_t adopted_gen = on_session_token_bound_reconcile_lease(sess->session_id, clean_tok);
                        if (adopted_gen > 0ULL) {
                            pthread_mutex_lock(&g_active_mu);
                            if (g_active_session == sess && sess->bound_lease_gen < adopted_gen) {
                                sess->bound_lease_gen = adopted_gen;
                            }
                            pthread_mutex_unlock(&g_active_mu);
                        }
                    }
                }
            } else if (strncmp(cmd_str, "END_REASON:", 11) == 0) {
                sanitize_disconnect_reason(cmd_str + 11, sess->disconnect_reason, sizeof(sess->disconnect_reason));
            } else if (strcmp(cmd_str, "DOUBLE_ESC") == 0 ||
                       strcmp(cmd_str, "OPT_SPACE") == 0) {
                if (!is_mac_screen_locked_c()) {
                    enqueue_session_ctrl_cmd(sess, true, cmd_str);
                }
            } else if (strncmp(cmd_str, "MOUSE_REL:", 10) == 0 ||
                       strncmp(cmd_str, "MOUSE_CLICK:", 12) == 0 ||
                       strncmp(cmd_str, "KEY_SPECIAL:", 12) == 0 ||
                       strncmp(cmd_str, "KEY_COMBO:", 10) == 0 ||
                       strncmp(cmd_str, "KEY_VK:", 7) == 0 ||
                       strncmp(cmd_str, "KEY_TEXT:", 9) == 0) {
                if (!is_mac_screen_locked_c()) {
                    enqueue_session_ctrl_cmd(sess, false, cmd_str);
                }
            } else if (strcmp(cmd_str, "TOGGLE_MAC_BLACKOUT") == 0 ||
                       strcmp(cmd_str, "LOCK_MAC_NOW") == 0 ||
                       strcmp(cmd_str, "END_SESSION") == 0 ||
                       strncmp(cmd_str, "END_SESSION:", 12) == 0) {
                bool is_end_cmd = (strcmp(cmd_str, "END_SESSION") == 0 || strncmp(cmd_str, "END_SESSION:", 12) == 0);
                if (strncmp(cmd_str, "END_SESSION:", 12) == 0) {
                    sanitize_disconnect_reason(cmd_str + 12, sess->disconnect_reason, sizeof(sess->disconnect_reason));
                }
                if (strcmp(cmd_str, "LOCK_MAC_NOW") == 0) {
                    uint64_t lgen = 0ULL;
                    pthread_mutex_lock(&g_active_mu);
                    sess->manual_lock_latched = true;
                    sess->user_unlock_armed = false;
                    sess->manual_lock_seq++;
                    lgen = sess->bound_lease_gen;
                    if (sess->client_sess_token[0] != '\0') {
                        memcpy(g_latched_manual_lock_token, sess->client_sess_token, sizeof(g_latched_manual_lock_token));
                    }
                    pthread_mutex_unlock(&g_active_mu);
                    release_unlock_lease_matching(sess->session_id, lgen, false);
                    const char *lock_st = is_mac_screen_locked_c() ? "LOCK_STATE:LOCKED" : "LOCK_STATE:PENDING";
                    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)lock_st, (uint16_t)strlen(lock_st));
                } else if (is_end_cmd) {
                    uint64_t lgen = 0ULL;
                    pthread_mutex_lock(&g_active_mu);
                    lgen = sess->bound_lease_gen;
                    if (sess->client_sess_token[0] != '\0' &&
                        strcmp(g_latched_manual_lock_token, sess->client_sess_token) == 0) {
                        g_latched_manual_lock_token[0] = '\0';
                    }
                    pthread_mutex_unlock(&g_active_mu);
                    release_unlock_lease_matching(sess->session_id, lgen, false);
                    const char *end_lock_st = is_mac_screen_locked_c()
                        ? "LOCK_STATE:LOCKED"
                        : (read_auto_lock_enabled_from_app_status() ? "LOCK_STATE:PENDING" : "LOCK_STATE:DISABLED");
                    (void)send_phv1_frame_locked(sess, PHV1_TYPE_META, (const uint8_t *)end_lock_st, (uint16_t)strlen(end_lock_st));
                }
                if (is_end_cmd) {
                    sess->explicit_end_requested = true;
                    const char *eff_reason = sess->disconnect_reason[0] ? sess->disconnect_reason : "CLIENT_END_SESSION";
                    pthread_mutex_lock(&g_active_mu);
                    if (g_active_session == sess) {
                        char ended_tok[65];
                        memcpy(ended_tok, sess->client_sess_token, sizeof(ended_tok));
                        g_active_session = NULL;
                        g_active_client_sess_token[0] = '\0';
                        atomic_store_explicit(&g_active_client_fd, -1, memory_order_release);
                        write_status_json_with_reason_locked(
                            sess->status_file,
                            false,
                            sess->session_id,
                            sess->peer_ip,
                            ended_tok,
                            "END_SESSION",
                            eff_reason,
                            ++g_cmd_counter);
                        sess->end_status_written = true;
                    }
                    pthread_mutex_unlock(&g_active_mu);
                    atomic_store_explicit(&sess->alive, 0, memory_order_release);
                    break;
                }
                pthread_mutex_lock(&g_active_mu);
                if (g_active_session == sess) {
                    write_status_json_locked(
                        sess->status_file,
                        true,
                        sess->session_id,
                        sess->peer_ip,
                        cmd_str,
                        ++g_cmd_counter);
                }
                pthread_mutex_unlock(&g_active_mu);
            }
        } else if (ftype == PHV1_TYPE_PING) {
            if (!send_phv1_frame_locked(sess, PHV1_TYPE_PONG, NULL, 0u)) {
                break;
            }
        }
    }

    atomic_store_explicit(&sess->alive, 0, memory_order_release);
    end_dictation(sess, false, false);
    pthread_mutex_lock(&sess->ctrl_mu);
    sess->ctrl_closed = true;
    pthread_cond_broadcast(&sess->ctrl_cv);
    pthread_cond_broadcast(&sess->ctrl_space_cv);
    pthread_mutex_unlock(&sess->ctrl_mu);

    phud_secure_zero(sess->srv_eph_priv, sizeof(sess->srv_eph_priv));
    shutdown(cfd, SHUT_RDWR);
    if (sender_started) {
        pthread_join(sender_tid, NULL);
    }
    if (ctrl_started) {
        pthread_join(ctrl_tid, NULL);
    }

    bool became_idle = sess->end_status_written;
    bool explicit_end = sess->explicit_end_requested;
    pthread_mutex_lock(&g_active_mu);
    if (g_active_session == sess) {
        char ended_tok[65];
        memcpy(ended_tok, sess->client_sess_token, sizeof(ended_tok));
        const char *drop_rsn = explicit_end
            ? (sess->disconnect_reason[0] ? sess->disconnect_reason : "CLIENT_END_SESSION")
            : (sess->disconnect_reason[0] ? sess->disconnect_reason : "SOCKET_DROPPED");
        g_active_session = NULL;
        g_active_client_sess_token[0] = '\0';
        atomic_store_explicit(&g_active_client_fd, -1, memory_order_release);
        write_status_json_with_reason_locked(
            sess->status_file,
            false,
            sess->session_id,
            sess->peer_ip,
            ended_tok,
            explicit_end ? "END_SESSION" : "DISCONNECTED",
            drop_rsn,
            ++g_cmd_counter);
        became_idle = true;
    }
    pthread_mutex_unlock(&g_active_mu);

    if (became_idle) {
        if (explicit_end) {
            bridge_on_session_ended_explicit(ctx);
        } else {
            bridge_on_session_dropped(ctx);
        }
    }
}

static void *detached_session_entry(void *arg) {
    voice_session_t *sess = (voice_session_t *)arg;
    run_voice_session(sess, true);
    phud_secure_zero(sess->srv_eph_priv, sizeof(sess->srv_eph_priv));
    pthread_mutex_lock(&sess->ctrl_mu);
    while (sess->ctrl_len > 0u) {
        free(sess->ctrl_q[sess->ctrl_head].cmd);
        sess->ctrl_q[sess->ctrl_head].cmd = NULL;
        sess->ctrl_head = (sess->ctrl_head + 1u) % PHUD_CTRL_FIFO_CAP;
        sess->ctrl_len--;
    }
    pthread_mutex_unlock(&sess->ctrl_mu);
    pthread_cond_destroy(&sess->ctrl_space_cv);
    pthread_cond_destroy(&sess->ctrl_cv);
    pthread_mutex_destroy(&sess->ctrl_mu);
    pthread_mutex_destroy(&sess->preroll_mu);
    pthread_mutex_destroy(&sess->write_mu);
    close(sess->fd);
    free(sess);
    atomic_fetch_sub_explicit(&g_active_worker_count, 1, memory_order_acq_rel);
    return NULL;
}

static void resolve_socket_peer_ipv4(int fd, char *out_ip, size_t cap) {
    if (!out_ip || cap == 0u) return;
    out_ip[0] = '\0';
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    if (getpeername(fd, (struct sockaddr *)&ss, &slen) != 0) {
        snprintf(out_ip, cap, "127.0.0.1");
        return;
    }
    if (ss.ss_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)&ss;
        if (inet_ntop(AF_INET, &sin->sin_addr, out_ip, (socklen_t)cap) != NULL) {
            return;
        }
    }
    snprintf(out_ip, cap, "127.0.0.1");
}

static void spawn_session_worker(
    duplex_ctx_t *ctx,
    int cfd,
    const char *auth_hex,
    const char *status_file,
    const char *meta_file) {
    if (bridge_should_exit()) {
        close(cfd);
        return;
    }

    int cur_pa = atomic_load_explicit(&g_preauth_inflight, memory_order_relaxed);
    for (;;) {
        if (cur_pa >= 8) {
            close(cfd);
            return;
        }
        if (atomic_compare_exchange_weak_explicit(
                &g_preauth_inflight, &cur_pa, cur_pa + 1,
                memory_order_acq_rel, memory_order_relaxed)) {
            break;
        }
    }

    voice_session_t *sess = (voice_session_t *)calloc(1, sizeof(voice_session_t));
    if (!sess) {
        atomic_fetch_sub_explicit(&g_preauth_inflight, 1, memory_order_acq_rel);
        close(cfd);
        return;
    }
    sess->ctx = ctx;
    sess->fd = cfd;
    resolve_socket_peer_ipv4(cfd, sess->peer_ip, sizeof(sess->peer_ip));
    pthread_mutex_init(&sess->write_mu, NULL);
    pthread_mutex_init(&sess->preroll_mu, NULL);
    pthread_mutex_init(&sess->ctrl_mu, NULL);
    pthread_cond_init(&sess->ctrl_cv, NULL);
    pthread_cond_init(&sess->ctrl_space_cv, NULL);
    sess->power_save_enabled = false;
    sess->noise_rms = 0.004f;
    atomic_init(&sess->alive, 0);
    atomic_init(&sess->ai_state, PHUD_AI_ACTIVE);
    atomic_init(&sess->last_activity_ms, (unsigned long long)monotonic_ms_now());
    snprintf(sess->auth_hex, sizeof(sess->auth_hex), "%s", auth_hex ? auth_hex : "");
    if (status_file) snprintf(sess->status_file, sizeof(sess->status_file), "%s", status_file);
    if (meta_file) snprintf(sess->meta_file, sizeof(sess->meta_file), "%s", meta_file);

    atomic_fetch_add_explicit(&g_active_worker_count, 1, memory_order_acq_rel);
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&tid, &attr, detached_session_entry, sess) != 0) {
        atomic_fetch_sub_explicit(&g_active_worker_count, 1, memory_order_acq_rel);
        atomic_fetch_sub_explicit(&g_preauth_inflight, 1, memory_order_acq_rel);
        pthread_attr_destroy(&attr);
        pthread_cond_destroy(&sess->ctrl_space_cv);
        pthread_cond_destroy(&sess->ctrl_cv);
        pthread_mutex_destroy(&sess->ctrl_mu);
        pthread_mutex_destroy(&sess->preroll_mu);
        pthread_mutex_destroy(&sess->write_mu);
        close(cfd);
        free(sess);
        return;
    }
    pthread_attr_destroy(&attr);
}

#ifdef __APPLE__
typedef struct {
    int udp_fd;
    char disc_tag[64];
    uint16_t tcp_port;
} udp_disc_arg_t;

static void *udp_discovery_thread(void *arg) {
    udp_disc_arg_t *u = (udp_disc_arg_t *)arg;
    char buf[256];
    char expected[96];
    snprintf(expected, sizeof(expected), "PHUD_VDISC:%s", u->disc_tag);

    while (!bridge_should_exit()) {
        struct pollfd pfds[2];
        int nfds = 1;
        pfds[0].fd = u->udp_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (g_sig_pipe[0] >= 0) {
            pfds[1].fd = g_sig_pipe[0];
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }
        int pr = poll(pfds, (nfds_t)nfds, 200);
        if (bridge_should_exit()) break;
        if (pr <= 0 || !(pfds[0].revents & POLLIN)) {
            continue;
        }

        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        ssize_t n = recvfrom(u->udp_fd, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&peer, &plen);
        if (n <= 0) {
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
            break;
        }
        buf[n] = '\0';
        uint32_t hip = ntohl(peer.sin_addr.s_addr);
        if (!phud_is_intranet_ipv4(hip)) continue;

        while (n > 0 && (buf[n - 1] == '\r' || buf[n - 1] == '\n' || buf[n - 1] == ' ')) {
            buf[--n] = '\0';
        }
        if (strcmp(buf, expected) == 0) {
            char reply[128];
            int rlen = snprintf(reply, sizeof(reply), "PHUD_VHERE:%s:%u", u->disc_tag, (unsigned)u->tcp_port);
            sendto(u->udp_fd, reply, (size_t)rlen, 0, (struct sockaddr *)&peer, plen);
        }
    }
    return NULL;
}

typedef struct {
    int sck_fd;
    duplex_ctx_t *ctx;
} sck_audio_arg_t;

/* Receives 24kHz mono Float32 system audio chunks from ARMuxSafe ScreenCaptureKit (zero Mic TCC required!) */
static void *sck_audio_rx_thread(void *arg) {
    sck_audio_arg_t *sa = (sck_audio_arg_t *)arg;
    uint8_t pkt[6 + 4096 * sizeof(float)];
    float samples[4096];

    while (!bridge_should_exit()) {
        struct pollfd pfds[2];
        int nfds = 1;
        pfds[0].fd = sa->sck_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (g_sig_pipe[0] >= 0) {
            pfds[1].fd = g_sig_pipe[0];
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }
        int pr = poll(pfds, (nfds_t)nfds, 200);
        if (bridge_should_exit()) break;
        if (pr <= 0 || !(pfds[0].revents & POLLIN)) {
            continue;
        }

        while (!bridge_should_exit()) {
            ssize_t n = recv(sa->sck_fd, pkt, sizeof(pkt), 0);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                break;
            }
            if (n < 6 || pkt[0] != 'P' || pkt[1] != 'S' || pkt[2] != 'C' || pkt[3] != 'K') {
                continue;
            }
            uint16_t count = (uint16_t)(((uint16_t)pkt[4] << 8) | (uint16_t)pkt[5]);
            if (count == 0u || count > 4096u || (size_t)n < (6u + (size_t)count * sizeof(float))) {
                continue;
            }
            if (atomic_load_explicit(&g_active_client_fd, memory_order_relaxed) < 0) {
                continue;
            }
            memcpy(samples, pkt + 6, (size_t)count * sizeof(float));
            atomic_store_explicit(&sa->ctx->last_sck_audio_ms, (unsigned long long)monotonic_ms_now(), memory_order_release);
            pthread_mutex_lock(&sa->ctx->downlink_push_mu);
            phud_downlink_push_float_resampled(
                &sa->ctx->downlink_ring,
                samples,
                (size_t)count,
                (double)PHUD_DOWNLINK_SAMPLE_RATE,
                (double)PHUD_DOWNLINK_SAMPLE_RATE);
            pthread_mutex_unlock(&sa->ctx->downlink_push_mu);
        }
    }
    return NULL;
}
#endif

typedef struct {
    duplex_ctx_t *ctx;
    int listen_fd;
    const char *auth_hex;
    const char *status_file;
    const char *meta_file;
    int accept_count;
} selftest_srv_arg_t;

static void *selftest_accept_fn(void *arg) {
    selftest_srv_arg_t *s = (selftest_srv_arg_t *)arg;
    for (int i = 0; i < s->accept_count; i++) {
        struct sockaddr_in cli;
        socklen_t clen = sizeof(cli);
        int cfd = accept(s->listen_fd, (struct sockaddr *)&cli, &clen);
        if (cfd < 0) break;
        if (!phud_is_intranet_ipv4(ntohl(cli.sin_addr.s_addr))) {
            close(cfd);
            continue;
        }
        spawn_session_worker(s->ctx, cfd, s->auth_hex, s->status_file, s->meta_file);
    }
    return NULL;
}

static bool selftest_handshake_client_ex(
    struct sockaddr_in daddr,
    const char *auth_hex,
    int *out_fd,
    char *out_srv_nonce,
    char *out_srv_pub) {
    int cfd = socket(AF_INET, SOCK_STREAM, 0);
    if (cfd < 0) return false;
    if (connect(cfd, (struct sockaddr *)&daddr, sizeof(daddr)) != 0) {
        close(cfd);
        return false;
    }
    const char *hello = "HELLO PHV2\n";
    if (!send_all_bytes(cfd, (const uint8_t *)hello, strlen(hello))) {
        close(cfd);
        return false;
    }
    char chall_line[160] = {0};
    for (size_t i = 0; i + 1 < sizeof(chall_line); i++) {
        if (recv(cfd, &chall_line[i], 1, 0) <= 0) break;
        if (chall_line[i] == '\n') {
            chall_line[i] = '\0';
            break;
        }
        if (chall_line[i] == '\r') i--;
    }
    if (strncmp(chall_line, "CHALLENGE ", 10) != 0 || strlen(chall_line + 10) < 32u) {
        close(cfd);
        return false;
    }
    char srv_nonce[33];
    memcpy(srv_nonce, chall_line + 10, 32u);
    srv_nonce[32] = '\0';
    char hmac_hex[65];
    phud_compute_auth2_hex(auth_hex, srv_nonce, hmac_hex);
    char auth2_cmd[96];
    snprintf(auth2_cmd, sizeof(auth2_cmd), "AUTH2 %s\n", hmac_hex);
    if (!send_all_bytes(cfd, (const uint8_t *)auth2_cmd, strlen(auth2_cmd))) {
        close(cfd);
        return false;
    }
    char ok_line[260] = {0};
    for (size_t i = 0; i + 1 < sizeof(ok_line); i++) {
        if (recv(cfd, &ok_line[i], 1, 0) <= 0) break;
        if (ok_line[i] == '\n') break;
    }
    const char *pub_tok = strstr(ok_line, "PUB=");
    const char *smac_tok = strstr(ok_line, "SMAC=");
    if (strncmp(ok_line, "OK PHV1", 7) != 0 || strstr(ok_line, "NONCE=") == NULL || pub_tok == NULL || smac_tok == NULL) {
        close(cfd);
        return false;
    }
    if (strlen(pub_tok + 4) < 64u || strlen(smac_tok + 5) < 64u) {
        close(cfd);
        return false;
    }
    char srv_pub[65], srv_smac[65], expected_smac[65];
    memcpy(srv_pub, pub_tok + 4, 64u);
    srv_pub[64] = '\0';
    memcpy(srv_smac, smac_tok + 5, 64u);
    srv_smac[64] = '\0';
    phud_compute_srv_pub_mac_hex(auth_hex, srv_nonce, srv_pub, expected_smac);
    if (!phud_ct_hex_eq_ci(srv_smac, expected_smac, 64u)) {
        close(cfd);
        return false;
    }
    if (out_srv_nonce) memcpy(out_srv_nonce, srv_nonce, 33u);
    if (out_srv_pub) memcpy(out_srv_pub, srv_pub, 65u);
    *out_fd = cfd;
    return true;
}

static bool selftest_handshake_client(struct sockaddr_in daddr, const char *auth_hex, int *out_fd) {
    return selftest_handshake_client_ex(daddr, auth_hex, out_fd, NULL, NULL);
}

typedef struct {
    int listen_fd;
    atomic_int accepted;
    atomic_int fur_count;
    atomic_int advertised_cont_updates;
    atomic_int peer_closed;
} selftest_mock_rfb_t;

static void *selftest_mock_rfb_fn(void *arg) {
    selftest_mock_rfb_t *m = (selftest_mock_rfb_t *)arg;
    struct sockaddr_in cli;
    socklen_t clen = sizeof(cli);
    int fd = accept(m->listen_fd, (struct sockaddr *)&cli, &clen);
    if (fd < 0) return NULL;
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (!send_all_bytes(fd, (const uint8_t *)"RFB 003.008\n", 12u)) { close(fd); return NULL; }
    char cver[12];
    if (!recv_all_bytes(fd, (uint8_t *)cver, 12u)) { close(fd); return NULL; }
    uint8_t sec_list[2] = { 1u, 1u }; /* SecurityType 1 = None (supported by phud_rfb_ard.c for loopback test) */
    if (!send_all_bytes(fd, sec_list, sizeof(sec_list))) { close(fd); return NULL; }
    uint8_t chosen = 0u;
    if (!recv_all_bytes(fd, &chosen, 1u) || chosen != 1u) { close(fd); return NULL; }
    uint8_t sec_ok[4] = { 0, 0, 0, 0 };
    if (!send_all_bytes(fd, sec_ok, sizeof(sec_ok))) { close(fd); return NULL; }
    uint8_t client_init = 0u;
    if (!recv_all_bytes(fd, &client_init, 1u)) { close(fd); return NULL; }

    /* ServerInit: 64x64 32bpp + name "MockMac" */
    uint8_t sinit[24 + 7];
    memset(sinit, 0, sizeof(sinit));
    sinit[0] = 0; sinit[1] = 64;
    sinit[2] = 0; sinit[3] = 64;
    sinit[4] = 32; sinit[5] = 24; sinit[6] = 0; sinit[7] = 1;
    sinit[8] = 0; sinit[9] = 255; sinit[10] = 0; sinit[11] = 255; sinit[12] = 0; sinit[13] = 255;
    sinit[14] = 16; sinit[15] = 8; sinit[16] = 0;
    sinit[23] = 7;
    memcpy(sinit + 24, "MockMac", 7u);
    if (!send_all_bytes(fd, sinit, sizeof(sinit))) { close(fd); return NULL; }
    atomic_store_explicit(&m->accepted, 1, memory_order_release);

    /* Drain client messages (SetPixelFormat=0, SetEncodings=2, FramebufferUpdateRequest=3) until peer closes! */
    for (;;) {
        uint8_t ctype = 0xffu;
        ssize_t n = recv(fd, &ctype, 1u, 0);
        if (n <= 0) {
            atomic_store_explicit(&m->peer_closed, 1, memory_order_release);
            break;
        }
        if (ctype == 0u) {
            uint8_t rest[19];
            if (!recv_all_bytes(fd, rest, sizeof(rest))) break;
        } else if (ctype == 2u) {
            uint8_t eh[3];
            if (!recv_all_bytes(fd, eh, sizeof(eh))) break;
            uint16_t nenc = (uint16_t)(((uint16_t)eh[1] << 8) | eh[2]);
            for (uint16_t k = 0; k < nenc; k++) {
                uint8_t eb[4];
                if (!recv_all_bytes(fd, eb, 4u)) { close(fd); return NULL; }
                int32_t ev = (int32_t)(((uint32_t)eb[0] << 24) | ((uint32_t)eb[1] << 16) | ((uint32_t)eb[2] << 8) | eb[3]);
                if (ev == -313) {
                    atomic_store_explicit(&m->advertised_cont_updates, 1, memory_order_release);
                }
            }
        } else if (ctype == 3u) {
            uint8_t fh[9];
            if (!recv_all_bytes(fd, fh, sizeof(fh))) break;
            int cnt = atomic_fetch_add_explicit(&m->fur_count, 1, memory_order_acq_rel) + 1;
            if (cnt == 1) {
                /* Simulate loginwindow unlock upon initial 1x1 FUR + send 1x1 Raw rect (16bpp = 2 bytes) + Bell(2) + ServerCutText(3) */
                atomic_store_explicit(&g_test_mock_locked, 0, memory_order_release);
                uint8_t fbu[4 + 12 + 2 + 1 + 8 + 4] = {
                    0, 0, 0, 1,             /* FramebufferUpdate: 1 rect */
                    0, 0, 0, 0, 0, 1, 0, 1, /* x=0, y=0, w=1, h=1 */
                    0, 0, 0, 0,             /* Raw(0) */
                    0x00, 0x00,             /* 1 pixel (16bpp) */
                    2,                      /* Bell (RFC 6143 non-visual msg) */
                    3, 0, 0, 0, 0, 0, 0, 4, /* ServerCutText len=4 */
                    't', 'e', 's', 't'
                };
                (void)send_all_bytes(fd, fbu, sizeof(fbu));
            }
        } else if (ctype == 4u) {
            uint8_t kh[7];
            if (!recv_all_bytes(fd, kh, sizeof(kh))) break;
        } else {
            break;
        }
    }
    close(fd);
    return NULL;
}

static int run_self_test(void) {
    signal(SIGPIPE, SIG_IGN);

    /* 0. Verify ARD/RFB crypto & DH parameter gates + close/destroy idempotency */
    int rfb_rc = phud_rfb_crypto_selftest();
    if (rfb_rc != 0) {
        fprintf(stderr, "[FAIL] phud_rfb_crypto_selftest failed: %d\n", rfb_rc);
        return 1;
    }

    /* 0.5 Verify JSON string escaping & private 0700 runtime dir resolution + >100-byte sun_path fallback */
    {
        char esc[128];
        json_escape_string("AirPods \"Pro\" \\ \n\t", esc, sizeof(esc));
        if (strcmp(esc, "AirPods \\\"Pro\\\" \\\\ \\n\\t") != 0) {
            fprintf(stderr, "[FAIL] json_escape_string mismatch: %s\n", esc);
            return 1;
        }
        char resolved_dir[256] = {0};
        const char *overlong_dir = "/tmp/armux_selftest_overlong_0123456789_0123456789_0123456789_0123456789_0123456789_0123456789";
        if (!resolve_private_run_dir(overlong_dir, resolved_dir, sizeof(resolved_dir)) ||
            (strlen(resolved_dir) + strlen("/sck-audio.sock")) > 100u) {
            fprintf(stderr, "[FAIL] Private 0700 run_dir resolution / sun_path <= 100 check failed: %s\n", resolved_dir);
            return 1;
        }
        char clean_tok[65] = {0};
        if (!parse_valid_client_session_token("a1b2c3d4e5f60718293a4b5c6d7e8f90", clean_tok, sizeof(clean_tok)) ||
            strcmp(clean_tok, "a1b2c3d4e5f60718293a4b5c6d7e8f90") != 0 ||
            parse_valid_client_session_token("short15charstkn", clean_tok, sizeof(clean_tok)) ||
            parse_valid_client_session_token("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdefX", clean_tok, sizeof(clean_tok)) ||
            parse_valid_client_session_token("a1b2c3d4e5f60718\"inject\":true", clean_tok, sizeof(clean_tok))) {
            fprintf(stderr, "[FAIL] parse_valid_client_session_token sanitizer check failed\n");
            return 1;
        }
    }

    /* 1. Verify FIPS 180-4 SHA-256 + RFC 7748 X25519 Section 6.1 vectors + ECDH UNLOCK_MAC_ENC roundtrip & tamper rejection */
    {
        uint8_t dig[32];
        char dig_hex[65];
        phud_sha256((const uint8_t *)"abc", 3u, dig);
        phud_hex_encode_lower(dig, 32u, dig_hex);
        if (strcmp(dig_hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") != 0) {
            fprintf(stderr, "[FAIL] FIPS 180-4 SHA-256 vector mismatch: %s\n", dig_hex);
            return 1;
        }
        uint8_t alice_priv[32], bob_priv[32], alice_pub[32], bob_pub[32], shared_ab[32], shared_ba[32];
        size_t dlen = 0u;
        (void)phud_hex_decode("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a", 64u, alice_priv, 32u, &dlen);
        (void)phud_hex_decode("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb", 64u, bob_priv, 32u, &dlen);
        phud_x25519_public_from_private(alice_pub, alice_priv);
        phud_x25519_public_from_private(bob_pub, bob_priv);
        char ap_hex[65], sh_hex[65];
        phud_hex_encode_lower(alice_pub, 32u, ap_hex);
        if (strcmp(ap_hex, "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a") != 0) {
            fprintf(stderr, "[FAIL] RFC 7748 X25519 Alice pub mismatch: %s\n", ap_hex);
            return 1;
        }
        phud_x25519_scalarmult(shared_ab, alice_priv, bob_pub);
        phud_x25519_scalarmult(shared_ba, bob_priv, alice_pub);
        phud_hex_encode_lower(shared_ab, 32u, sh_hex);
        if (memcmp(shared_ab, shared_ba, 32u) != 0 ||
            strcmp(sh_hex, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742") != 0) {
            fprintf(stderr, "[FAIL] RFC 7748 X25519 shared secret mismatch: %s\n", sh_hex);
            return 1;
        }

        const char *t_auth = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const char *t_sn   = "a1b2c3d4e5f60718293a4b5c6d7e8f90";
        const char *sample_cred = "bytedance\tMyS3cr3t!Pass#2026";
        char sealed[680];
        if (!phud_unlock_seal(t_auth, t_sn, bob_pub, alice_priv, (const uint8_t *)sample_cred, strlen(sample_cred), sealed, sizeof(sealed))) {
            fprintf(stderr, "[FAIL] phud_unlock_seal ECDH failed\n");
            return 1;
        }
        if (strstr(sealed, "MyS3cr3t") != NULL) {
            fprintf(stderr, "[FAIL] Plaintext leaked inside UNLOCK_MAC_ENC\n");
            return 1;
        }
        uint8_t opened[228];
        size_t opened_len = 0u;
        if (!phud_unlock_open(t_auth, t_sn, bob_priv, sealed + 15, opened, sizeof(opened), &opened_len) ||
            strcmp((const char *)opened, sample_cred) != 0) {
            fprintf(stderr, "[FAIL] phud_unlock_open ECDH roundtrip mismatch\n");
            return 1;
        }
        if (phud_unlock_open(t_auth, "00000000000000000000000000000000", bob_priv, sealed + 15, opened, sizeof(opened), &opened_len)) {
            fprintf(stderr, "[FAIL] Replay with wrong server nonce was not rejected!\n");
            return 1;
        }
        size_t slen = strlen(sealed);
        sealed[slen - 3] = (sealed[slen - 3] == 'a') ? 'b' : 'a';
        if (phud_unlock_open(t_auth, t_sn, bob_priv, sealed + 15, opened, sizeof(opened), &opened_len)) {
            fprintf(stderr, "[FAIL] Tampered HMAC tag was not rejected!\n");
            return 1;
        }
    }
    if (!phud_is_intranet_ipv4(0x0A257382u) ||
        !phud_is_intranet_ipv4(0x64400001u) ||
        !phud_is_intranet_ipv4(0xC0A80101u) ||
        phud_is_intranet_ipv4(0x08080808u) ||
        phud_is_intranet_ipv4(0x01010101u)) {
        fprintf(stderr, "[FAIL] Intranet IPv4 whitelist check failed\n");
        return 1;
    }

    duplex_ctx_t *ctx = (duplex_ctx_t *)calloc(1, sizeof(duplex_ctx_t));
    if (!ctx) return 1;
    phud_float_ring_init(&ctx->uplink_ring, PHUD_UPLINK_SAMPLE_RATE);
    pthread_mutex_init(&ctx->uplink_push_mu, NULL);
    phud_resampler_state_init(&ctx->uplink_resampler);
    phud_downlink_ring_init(&ctx->downlink_ring);
    pthread_mutex_init(&ctx->downlink_push_mu, NULL);
    pthread_mutex_init(&ctx->downlink_pop_mu, NULL);
    atomic_init(&ctx->duplex_ready, false);
    atomic_init(&ctx->uplink_ready, false);
    atomic_init(&ctx->downlink_ready, false);
    atomic_init(&ctx->duplex_setup_inflight, false);
    atomic_init(&ctx->duplex_force_rebuild, false);
    atomic_init(&ctx->route_check_inflight, false);
    atomic_init(&ctx->missing_bh_cached, false);
    atomic_init(&ctx->pending_hal_teardown, false);
    atomic_init(&ctx->in_render_err_streak, 0u);
    atomic_init(&ctx->last_sck_audio_ms, 0ULL);
    ctx->out_dev_sr = 48000.0;
    ctx->in_dev_sr = 48000.0;

    /* Verify uplink SPSC handover sample cut (0 residual Phone A samples, 100% Phone B samples) & lossless control queue */
    {
        phud_float_ring_t sw_ring;
        phud_resampler_state_t sw_rs;
        phud_float_ring_init(&sw_ring, 16000u);
        phud_resampler_state_init(&sw_rs);
        float old_s[640], new_s[640], out_sw[960];
        for (int i = 0; i < 640; i++) {
            old_s[i] = 0.25f;
            new_s[i] = -0.25f;
        }
        phud_float_ring_ingest_floats_unclamped(&sw_ring, old_s, 640u, 16000u);
        phud_float_ring_mark_handover_cut(&sw_ring);
        phud_float_ring_ingest_floats_unclamped(&sw_ring, new_s, 640u, 16000u);
        phud_resampler_render(&sw_rs, &sw_ring, 48000.0, out_sw, 960u);
        int old_pos = 0, new_neg = 0;
        for (int i = 0; i < 960; i++) {
            if (out_sw[i] > 0.0f) old_pos++;
            if (out_sw[i] < 0.0f) new_neg++;
        }
        if (old_pos != 0 || new_neg != 960) {
            fprintf(stderr, "[FAIL] Handover sample cut leaked residual audio: old_pos=%d new_neg=%d\n", old_pos, new_neg);
            pthread_mutex_destroy(&ctx->uplink_push_mu);
            pthread_mutex_destroy(&ctx->downlink_pop_mu);
            pthread_mutex_destroy(&ctx->downlink_push_mu);
            free(ctx);
            return 1;
        }

        /* Verify non-evicting control queue: fill to PHUD_CTRL_FIFO_CAP with discrete keys, push extra MOUSE_REL,
         * verify zero discrete keys were evicted and deferred mouse motion is preserved cleanly! */
        voice_session_t *qs = (voice_session_t *)calloc(1, sizeof(voice_session_t));
        if (!qs) return 1;
        pthread_mutex_init(&qs->ctrl_mu, NULL);
        pthread_cond_init(&qs->ctrl_cv, NULL);
        pthread_cond_init(&qs->ctrl_space_cv, NULL);
        atomic_init(&qs->alive, 1);
        for (size_t qi = 0; qi < PHUD_CTRL_FIFO_CAP; qi++) {
            char kcmd[32];
            snprintf(kcmd, sizeof(kcmd), "KEY_TEXT:%zu", qi);
            enqueue_session_ctrl_cmd(qs, false, kcmd);
        }
        /* Queue is now full of 512 non-evictable KEY_TEXT commands; send MOUSE_REL bursts -> must NOT evict KEY_TEXT:0! */
        enqueue_session_ctrl_cmd(qs, false, "MOUSE_REL:5,-3");
        enqueue_session_ctrl_cmd(qs, false, "MOUSE_REL:7,10");
        bool ctrl_ok = (qs->ctrl_len == PHUD_CTRL_FIFO_CAP &&
                        qs->ctrl_q[qs->ctrl_head].cmd != NULL &&
                        strcmp(qs->ctrl_q[qs->ctrl_head].cmd, "KEY_TEXT:0") == 0 &&
                        qs->has_deferred_mouse &&
                        qs->deferred_mouse_dx == 12 &&
                        qs->deferred_mouse_dy == 7);
        while (qs->ctrl_len > 0u) {
            free(qs->ctrl_q[qs->ctrl_head].cmd);
            qs->ctrl_q[qs->ctrl_head].cmd = NULL;
            qs->ctrl_head = (qs->ctrl_head + 1u) % PHUD_CTRL_FIFO_CAP;
            qs->ctrl_len--;
        }
        pthread_cond_destroy(&qs->ctrl_space_cv);
        pthread_cond_destroy(&qs->ctrl_cv);
        pthread_mutex_destroy(&qs->ctrl_mu);
        free(qs);
        if (!ctrl_ok) {
            fprintf(stderr, "[FAIL] Non-evicting control queue check failed\n");
            pthread_mutex_destroy(&ctx->uplink_push_mu);
            pthread_mutex_destroy(&ctx->downlink_pop_mu);
            pthread_mutex_destroy(&ctx->downlink_push_mu);
            free(ctx);
            return 1;
        }

        /* Verify pre-session audio volume & mute snapshot + preserve_existing immunity against mid-session volume changes! */
        phud_saved_audio_state_t empty_prev, snap1, snap2, parsed_snap;
        phud_saved_audio_state_init(&empty_prev);
        merge_saved_audio_state_snapshot(
            &snap1, &empty_prev, true,
            "BuiltInMicrophoneDevice",
            "BuiltInSpeakerDevice", 325000, 1,
            "BuiltInSpeakerDevice", 325000, 1,
            "BuiltInSpeakerDevice", 325000, 1);
        /* Mid-session periodic check sees unmuted volume 850000 -> preserve_existing=true MUST keep pre-session mute=1 & vol=325000! */
        merge_saved_audio_state_snapshot(
            &snap2, &snap1, true,
            "BuiltInMicrophoneDevice",
            "BuiltInSpeakerDevice", 850000, 0,
            "BuiltInSpeakerDevice", 850000, 0,
            "BuiltInSpeakerDevice", 850000, 0);
        char audio_state_wire[1600];
        size_t asn = format_saved_audio_state_buf(&snap2, audio_state_wire, sizeof(audio_state_wire));
        parse_saved_audio_state_buf(audio_state_wire, &parsed_snap);
        phud_saved_audio_state_t legacy_snap;
        parse_saved_audio_state_buf("in=MicA\nout=SpkB\nsys=SpkB\n", &legacy_snap);
        bool audio_snap_ok = (asn > 0u &&
                              strcmp(parsed_snap.out_uid, "BuiltInSpeakerDevice") == 0 &&
                              strcmp(parsed_snap.builtin_uid, "BuiltInSpeakerDevice") == 0 &&
                              parsed_snap.out_vol_ppm == 325000 &&
                              parsed_snap.out_mute == 1 &&
                              parsed_snap.sys_vol_ppm == 325000 &&
                              parsed_snap.sys_mute == 1 &&
                              parsed_snap.builtin_vol_ppm == 325000 &&
                              parsed_snap.builtin_mute == 1 &&
                              strcmp(legacy_snap.out_uid, "SpkB") == 0 &&
                              legacy_snap.out_vol_ppm == -1 &&
                              legacy_snap.out_mute == -1);
        if (!audio_snap_ok) {
            fprintf(stderr, "[FAIL] Pre-session audio volume/mute snapshot & preserve check failed\n");
            pthread_mutex_destroy(&ctx->uplink_push_mu);
            pthread_mutex_destroy(&ctx->downlink_pop_mu);
            pthread_mutex_destroy(&ctx->downlink_push_mu);
            free(ctx);
            return 1;
        }
    }
    {
        const double test_rates[2] = { 44100.0, 96000.0 };
        for (size_t r = 0; r < 2u; r++) {
            phud_downlink_ring_init(&ctx->downlink_ring);
            size_t in_n = (size_t)(test_rates[r] * 0.025);
            float wave[2400];
            for (size_t i = 0; i < in_n; i++) {
                wave[i] = 0.55f * sinf((float)i * 0.05f);
            }
            phud_downlink_push_float_resampled(&ctx->downlink_ring, wave, in_n, test_rates[r], 24000.0);
            int16_t out_24k[480];
            if (!phud_downlink_pop_frame(&ctx->downlink_ring, out_24k, 480u)) {
                fprintf(stderr, "[FAIL] Downlink resampler failed at %.0f Hz\n", test_rates[r]);
                pthread_mutex_destroy(&ctx->uplink_push_mu);
                pthread_mutex_destroy(&ctx->downlink_pop_mu);
                pthread_mutex_destroy(&ctx->downlink_push_mu);
                free(ctx);
                return 1;
            }
            int32_t peak = 0;
            for (size_t i = 0; i < 480u; i++) {
                int32_t a = out_24k[i] < 0 ? -(int32_t)out_24k[i] : (int32_t)out_24k[i];
                if (a > peak) peak = a;
            }
            if (peak < 10000) {
                fprintf(stderr, "[FAIL] Downlink resampled peak too low at %.0f Hz: %d\n", test_rates[r], (int)peak);
                pthread_mutex_destroy(&ctx->uplink_push_mu);
                pthread_mutex_destroy(&ctx->downlink_pop_mu);
                pthread_mutex_destroy(&ctx->downlink_push_mu);
                free(ctx);
                return 1;
            }
        }
        phud_downlink_ring_init(&ctx->downlink_ring);
    }

    char test_dir_tpl[] = "/tmp/phud_selftest_dir_XXXXXX";
    char *test_dir = mkdtemp(test_dir_tpl);
    if (!test_dir || chmod(test_dir, 0700) != 0) {
        pthread_mutex_destroy(&ctx->uplink_push_mu);
        pthread_mutex_destroy(&ctx->downlink_pop_mu);
        pthread_mutex_destroy(&ctx->downlink_push_mu);
        free(ctx);
        return 1;
    }
    char meta_tmp[256];
    char status_tmp[256];
    snprintf(meta_tmp, sizeof(meta_tmp), "%s/voice-meta.txt", test_dir);
    snprintf(status_tmp, sizeof(status_tmp), "%s/voice-session.json", test_dir);
    const char *mcontent = "VNC_USER:bytedance\n";
    (void)write_owned_atomic_0600(meta_tmp, mcontent, strlen(mcontent));

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) {
        unlink(meta_tmp); rmdir(test_dir);
        pthread_mutex_destroy(&ctx->uplink_push_mu);
        pthread_mutex_destroy(&ctx->downlink_pop_mu);
        pthread_mutex_destroy(&ctx->downlink_push_mu);
        free(ctx);
        return 1;
    }
    int yes = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in baddr;
    memset(&baddr, 0, sizeof(baddr));
    baddr.sin_family = AF_INET;
    baddr.sin_addr.s_addr = htonl(0x7F000001u);
    baddr.sin_port = 0;
    if (bind(lfd, (struct sockaddr *)&baddr, sizeof(baddr)) != 0 || listen(lfd, 4) != 0) {
        close(lfd);
        unlink(meta_tmp); rmdir(test_dir);
        pthread_mutex_destroy(&ctx->uplink_push_mu);
        pthread_mutex_destroy(&ctx->downlink_pop_mu);
        pthread_mutex_destroy(&ctx->downlink_push_mu);
        free(ctx);
        return 1;
    }
    socklen_t blen = sizeof(baddr);
    getsockname(lfd, (struct sockaddr *)&baddr, &blen);
    uint16_t port = ntohs(baddr.sin_port);

    /* Deterministic mock unlocked desktop for Phone A & Phone B so --self-test passes identically on locked macOS hosts! */
    atomic_store_explicit(&g_test_mock_locked, 0, memory_order_release);

    const char *test_auth = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    selftest_srv_arg_t sarg = {
        .ctx = ctx,
        .listen_fd = lfd,
        .auth_hex = test_auth,
        .status_file = status_tmp,
        .meta_file = meta_tmp,
        .accept_count = 3
    };
    pthread_t stid;
    pthread_create(&stid, NULL, selftest_accept_fn, &sarg);

    /* Phone A connects first and receives VNC_USER meta frame */
    int cfd_a = -1;
    if (!selftest_handshake_client(baddr, test_auth, &cfd_a)) {
        fprintf(stderr, "[FAIL] Phone A handshake failed\n");
        close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    struct timeval tv_selftest = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(cfd_a, SOL_SOCKET, SO_RCVTIMEO, &tv_selftest, sizeof(tv_selftest));

    uint8_t hdr[PHV1_FRAME_HEADER_BYTES];
    uint8_t payload[2048];
    if (!recv_all_bytes(cfd_a, hdr, sizeof(hdr))) {
        fprintf(stderr, "[FAIL] Phone A did not receive initial META header\n");
        close(cfd_a); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    uint8_t mtype = 0;
    uint16_t mlen = 0;
    if (!phv1_parse_header(hdr, &mtype, NULL, &mlen) || mtype != PHV1_TYPE_META || mlen == 0) {
        fprintf(stderr, "[FAIL] Unexpected Phone A frame: type=%u len=%u\n", mtype, mlen);
        close(cfd_a); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    if (!recv_all_bytes(cfd_a, payload, mlen)) {
        close(cfd_a); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    payload[mlen] = '\0';
    if (strcmp((const char *)payload, "VNC_USER:bytedance") != 0) {
        fprintf(stderr, "[FAIL] Unexpected VNC_USER meta payload: %s\n", payload);
        close(cfd_a); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    /* Send CLIENT_SESS token on Phone A first, then verify Phone B preemption clears A's token and records B's token! */
    {
        const char *tok_a = "CLIENT_SESS:aaaa1111bbbb2222cccc3333dddd4444";
        uint8_t tok_a_wire[96];
        size_t tal = strlen(tok_a);
        phv1_write_header(tok_a_wire, PHV1_TYPE_CMD_KEY, 0u, (uint16_t)tal);
        memcpy(tok_a_wire + PHV1_FRAME_HEADER_BYTES, tok_a, tal);
        (void)send_all_bytes(cfd_a, tok_a_wire, PHV1_FRAME_HEADER_BYTES + tal);
    }

    /* Phone A pushes 60ms of POSITIVE (+14000) PCM16 audio BEFORE Phone B preempts Phone A */
    {
        int16_t pos_16k[320];
        for (int i = 0; i < 320; i++) pos_16k[i] = 14000;
        uint8_t pos_wire[PHV1_FRAME_HEADER_BYTES + PHUD_HEADER_BYTES + 640u];
        for (uint32_t s = 0; s < 3; s++) {
            size_t plen = phud_encode_pcm_packet(
                pos_wire + PHV1_FRAME_HEADER_BYTES,
                sizeof(pos_wire) - PHV1_FRAME_HEADER_BYTES,
                s, 16000u, 1u, pos_16k, 320u);
            phv1_write_header(pos_wire, PHV1_TYPE_AUDIO_UP, 0u, (uint16_t)plen);
            (void)send_all_bytes(cfd_a, pos_wire, PHV1_FRAME_HEADER_BYTES + plen);
        }
        for (int w = 0; w < 60 && phud_float_ring_available(&ctx->uplink_ring) < 640u; w++) {
            struct timespec ts_a = { .tv_sec = 0, .tv_nsec = 2000000L };
            nanosleep(&ts_a, NULL);
        }
    }

    /* Phone B connects WITHOUT disconnecting Phone A -> must preempt Phone A cleanly with SUPERSEDED! */
    int cfd_b = -1;
    if (!selftest_handshake_client(baddr, test_auth, &cfd_b)) {
        fprintf(stderr, "[FAIL] Phone B preemption handshake failed\n");
        close(cfd_a); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    setsockopt(cfd_b, SOL_SOCKET, SO_RCVTIMEO, &tv_selftest, sizeof(tv_selftest));

    if (!recv_all_bytes(cfd_a, hdr, sizeof(hdr)) ||
        !phv1_parse_header(hdr, &mtype, NULL, &mlen) ||
        mtype != PHV1_TYPE_META ||
        !recv_all_bytes(cfd_a, payload, mlen)) {
        fprintf(stderr, "[FAIL] Phone A did not receive SUPERSEDED frame on preemption\n");
        close(cfd_a); close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    payload[mlen] = '\0';
    if (strcmp((const char *)payload, "SUPERSEDED") != 0) {
        fprintf(stderr, "[FAIL] Expected SUPERSEDED on Phone A, got: %s\n", payload);
        close(cfd_a); close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }
    close(cfd_a);

    /* Read Phone B's initial VNC_USER meta frame, then test 16kHz up + 24kHz down + offloaded FIFO control commands on Phone B */
    if (!recv_all_bytes(cfd_b, hdr, sizeof(hdr)) ||
        !phv1_parse_header(hdr, &mtype, NULL, &mlen) ||
        mtype != PHV1_TYPE_META ||
        !recv_all_bytes(cfd_b, payload, mlen)) {
        fprintf(stderr, "[FAIL] Phone B did not receive META header\n");
        close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    /* Send back-to-back CMD_KEY commands (CLIENT_SESS + injection attempt + WAKE_OPTION + STOP_SKYDIVE + DOUBLE_ESC + KEY_TEXT:hi) */
    const char *cmds[6] = {
        "CLIENT_SESS:bbbb5555cccc6666dddd7777eeee8888",
        "CLIENT_SESS:bad\"json\\inject_token_12345",
        "WAKE_OPTION",
        "STOP_SKYDIVE",
        "DOUBLE_ESC",
        "KEY_TEXT:hi"
    };
    for (int ci = 0; ci < 6; ci++) {
        uint8_t cmd_wire[96];
        size_t cl = strlen(cmds[ci]);
        phv1_write_header(cmd_wire, PHV1_TYPE_CMD_KEY, 0u, (uint16_t)cl);
        memcpy(cmd_wire + PHV1_FRAME_HEADER_BYTES, cmds[ci], cl);
        (void)send_all_bytes(cfd_b, cmd_wire, PHV1_FRAME_HEADER_BYTES + cl);
    }

    float sim_48k[960];
    for (int i = 0; i < 960; i++) {
        sim_48k[i] = 0.6f * sinf((float)i * 0.08f);
    }
    pthread_mutex_lock(&ctx->downlink_push_mu);
    phud_downlink_push_float_resampled(&ctx->downlink_ring, sim_48k, 960u, 48000.0, 24000.0);
    pthread_mutex_unlock(&ctx->downlink_push_mu);

    int16_t mic_16k[320];
    for (int i = 0; i < 320; i++) {
        mic_16k[i] = -14000;
    }
    uint8_t up_wire[PHV1_FRAME_HEADER_BYTES + PHUD_HEADER_BYTES + 640u];
    for (uint32_t s = 0; s < 3; s++) {
        size_t plen = phud_encode_pcm_packet(
            up_wire + PHV1_FRAME_HEADER_BYTES,
            sizeof(up_wire) - PHV1_FRAME_HEADER_BYTES,
            s, 16000u, 1u, mic_16k, 320u);
        phv1_write_header(up_wire, PHV1_TYPE_AUDIO_UP, 0u, (uint16_t)plen);
        send_all_bytes(cfd_b, up_wire, PHV1_FRAME_HEADER_BYTES + plen);
    }

    /* Verify PING -> PONG liveness roundtrip on Phone B */
    uint8_t ping_frame[PHV1_FRAME_HEADER_BYTES];
    phv1_write_header(ping_frame, PHV1_TYPE_PING, 0u, 0u);
    if (!send_all_bytes(cfd_b, ping_frame, sizeof(ping_frame))) {
        fprintf(stderr, "[FAIL] Phone B failed to send PING\n");
        close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    uint8_t dtype = 0;
    uint16_t dlen = 0;
    bool got_audio = false;
    bool got_pong = false;
    for (int f = 0; f < 8 && (!got_audio || !got_pong); f++) {
        if (!recv_all_bytes(cfd_b, hdr, sizeof(hdr)) ||
            !phv1_parse_header(hdr, &dtype, NULL, &dlen)) {
            fprintf(stderr, "[FAIL] Phone B failed receiving frame %d\n", f);
            close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        if (dtype == PHV1_TYPE_PONG && dlen == 0u) {
            got_pong = true;
        } else if (dtype == PHV1_TYPE_AUDIO_DOWN && dlen == (PHUD_HEADER_BYTES + 960u)) {
            if (!recv_all_bytes(cfd_b, payload, dlen)) {
                close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
                return 1;
            }
            got_audio = true;
        } else if (dtype == PHV1_TYPE_META) {
            if (dlen > 0 && !recv_all_bytes(cfd_b, payload, dlen)) {
                close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
                return 1;
            }
        } else {
            fprintf(stderr, "[FAIL] Unexpected Phone B frame type=%u len=%u\n", dtype, dlen);
            close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
    }
    if (!got_audio || !got_pong) {
        fprintf(stderr, "[FAIL] Missing AUDIO_DOWN (%d) or PONG (%d)\n", (int)got_audio, (int)got_pong);
        close(cfd_b); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    close(cfd_b);

    /* Verify Phone A (+14000) -> Phone B (-14000) handover cut BEFORE Phone C connects and cuts B's ring! */
    float rendered_48k[960];
    phud_resampler_render(&ctx->uplink_resampler, &ctx->uplink_ring, 48000.0, rendered_48k, 960u);
    double energy = 0.0;
    int e2e_old_pos = 0;
    int e2e_new_neg = 0;
    for (int i = 0; i < 960; i++) {
        energy += (double)rendered_48k[i] * (double)rendered_48k[i];
        if (rendered_48k[i] > 0.0f) e2e_old_pos++;
        if (rendered_48k[i] < 0.0f) e2e_new_neg++;
    }
    if (energy < 1.0 || e2e_old_pos != 0 || e2e_new_neg != 960) {
        fprintf(stderr, "[FAIL] Rendered uplink 48kHz handover verification failed: energy=%f old_pos=%d new_neg=%d\n",
                energy, e2e_old_pos, e2e_new_neg);
        pthread_join(stid, NULL);
        close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
        return 1;
    }

    /* Phone C: Verify session-bound :5900 unlock lease stays open (zero follow-up FUR, zero ContinuousUpdates)
     * while session is active, gates WAKE_OPTION while locked, and closes immediately on END_REASON + END_SESSION! */
    {
        int rfb_lfd = socket(AF_INET, SOCK_STREAM, 0);
        if (rfb_lfd < 0) {
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        setsockopt(rfb_lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        struct sockaddr_in raddr;
        memset(&raddr, 0, sizeof(raddr));
        raddr.sin_family = AF_INET;
        raddr.sin_addr.s_addr = htonl(0x7F000001u);
        raddr.sin_port = 0;
        if (bind(rfb_lfd, (struct sockaddr *)&raddr, sizeof(raddr)) != 0 || listen(rfb_lfd, 2) != 0) {
            close(rfb_lfd); close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        socklen_t rlen = sizeof(raddr);
        getsockname(rfb_lfd, (struct sockaddr *)&raddr, &rlen);
        uint16_t mock_rfb_port = ntohs(raddr.sin_port);

        selftest_mock_rfb_t mrfb;
        memset(&mrfb, 0, sizeof(mrfb));
        mrfb.listen_fd = rfb_lfd;
        atomic_init(&mrfb.accepted, 0);
        atomic_init(&mrfb.fur_count, 0);
        atomic_init(&mrfb.advertised_cont_updates, 0);
        atomic_init(&mrfb.peer_closed, 0);

        atomic_store_explicit(&g_test_mock_locked, 1, memory_order_release);
        atomic_store_explicit(&g_test_rfb_port_override, (unsigned int)mock_rfb_port, memory_order_release);

        pthread_t rfb_tid;
        pthread_create(&rfb_tid, NULL, selftest_mock_rfb_fn, &mrfb);

        int cfd_c = -1;
        char c_nonce[33] = {0}, c_srv_pub_hex[65] = {0};
        if (!selftest_handshake_client_ex(baddr, test_auth, &cfd_c, c_nonce, c_srv_pub_hex)) {
            fprintf(stderr, "[FAIL] Phone C handshake failed\n");
            atomic_store_explicit(&g_test_mock_locked, -1, memory_order_release);
            atomic_store_explicit(&g_test_rfb_port_override, 0u, memory_order_release);
            close(rfb_lfd); pthread_join(rfb_tid, NULL);
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        setsockopt(cfd_c, SOL_SOCKET, SO_RCVTIMEO, &tv_selftest, sizeof(tv_selftest));

        /* Send WAKE_OPTION while still locked -> must NOT write AI_MANUAL_WAKE for Phone C! */
        const char *pre_cmds[2] = {
            "CLIENT_SESS:cccc1111dddd2222eeee3333ffff4444",
            "WAKE_OPTION"
        };
        for (int ci = 0; ci < 2; ci++) {
            uint8_t cw[96];
            size_t cl = strlen(pre_cmds[ci]);
            phv1_write_header(cw, PHV1_TYPE_CMD_KEY, 0u, (uint16_t)cl);
            memcpy(cw + PHV1_FRAME_HEADER_BYTES, pre_cmds[ci], cl);
            (void)send_all_bytes(cfd_c, cw, PHV1_FRAME_HEADER_BYTES + cl);
        }

        /* Regression test: simulate `pthread_create` failure inside `try_install_unlock_lease` while a concurrent thread
         * hammers `release_unlock_lease_matching` & `on_session_token_bound_reconcile_lease` — `cli` must never be published
         * before thread creation succeeds, and caller's `close + destroy` must remain 100% exclusive and race-free! */
        unsigned long c_active_sid = 0ul;
        uint64_t c_active_mseq = 0ULL;
        for (int w = 0; w < 80; w++) {
            pthread_mutex_lock(&g_active_mu);
            if (g_active_session != NULL &&
                strcmp(g_active_session->client_sess_token, "cccc1111dddd2222eeee3333ffff4444") == 0) {
                c_active_sid = g_active_session->session_id;
                c_active_mseq = g_active_session->manual_lock_seq;
            }
            pthread_mutex_unlock(&g_active_mu);
            if (c_active_sid > 0ul) break;
            struct timespec ts_w = { .tv_sec = 0, .tv_nsec = 5000000L };
            nanosleep(&ts_w, NULL);
        }
        if (c_active_sid == 0ul) {
            fprintf(stderr, "[FAIL] Phone C active session token did not bind before lease race check\n");
            close(cfd_c); close(rfb_lfd); pthread_join(rfb_tid, NULL);
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        {
            selftest_lease_cancel_race_t rcfg;
            rcfg.target_sid = c_active_sid;
            atomic_init(&rcfg.stop_flag, 0);
            pthread_t cancel_tid;
            pthread_create(&cancel_tid, NULL, selftest_lease_cancel_race_fn, &rcfg);
            bool race_ok = true;
            for (int iter = 0; iter < 48; iter++) {
                phud_rfb_client_t *fail_cli = phud_rfb_create();
                atomic_store_explicit(&g_test_fail_next_lease_thread_create, 1, memory_order_release);
                if (try_install_unlock_lease(fail_cli, c_active_sid, c_active_mseq)) {
                    race_ok = false;
                } else {
                    phud_rfb_close(fail_cli);
                    phud_rfb_destroy(fail_cli);
                }
            }
            atomic_store_explicit(&rcfg.stop_flag, 1, memory_order_release);
            pthread_join(cancel_tid, NULL);
            if (!race_ok ||
                has_active_unlock_lease_for_test(NULL) ||
                atomic_load_explicit(&g_active_lease_workers, memory_order_acquire) != 0) {
                fprintf(stderr, "[FAIL] Concurrent cancel during failed pthread_create check failed\n");
                close(cfd_c); close(rfb_lfd); pthread_join(rfb_tid, NULL);
                close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
                return 1;
            }
        }

        uint8_t srv_pub_bin[32], cli_priv[32];
        size_t dl = 0u;
        (void)phud_hex_decode(c_srv_pub_hex, 64u, srv_pub_bin, 32u, &dl);
        for (size_t i = 0; i < 32u; i++) cli_priv[i] = (uint8_t)(0x41u + i);
        const char *cred = "bytedance\tUnlockLeaseTest#2026";
        char sealed_cmd[680];
        if (!phud_unlock_seal(test_auth, c_nonce, srv_pub_bin, cli_priv, (const uint8_t *)cred, strlen(cred), sealed_cmd, sizeof(sealed_cmd))) {
            fprintf(stderr, "[FAIL] Phone C failed sealing UNLOCK_MAC_ENC\n");
            close(cfd_c); close(rfb_lfd); pthread_join(rfb_tid, NULL);
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
        uint8_t uwire[760];
        size_t ulen = strlen(sealed_cmd);
        phv1_write_header(uwire, PHV1_TYPE_CMD_KEY, 0u, (uint16_t)ulen);
        memcpy(uwire + PHV1_FRAME_HEADER_BYTES, sealed_cmd, ulen);
        (void)send_all_bytes(cfd_c, uwire, PHV1_FRAME_HEADER_BYTES + ulen);

        unsigned long lease_sid = 0ul;
        bool lease_up = false;
        for (int w = 0; w < 80; w++) {
            if (has_active_unlock_lease_for_test(&lease_sid) &&
                atomic_load_explicit(&g_test_mock_locked, memory_order_acquire) == 0) {
                lease_up = true;
                break;
            }
            struct timespec ts_u = { .tv_sec = 0, .tv_nsec = 10000000L };
            nanosleep(&ts_u, NULL);
        }
        /* Verify non-installed lease returns false WITHOUT double-freeing cli, and stale session_id/lease_gen CANNOT close active lease! */
        phud_rfb_client_t *orphan_cli = phud_rfb_create();
        bool bad_install = try_install_unlock_lease(orphan_cli, 999999ul, 0ULL);
        phud_rfb_close(orphan_cli);
        phud_rfb_destroy(orphan_cli);
        release_unlock_lease_matching(1ul, 1ULL, false);

        /* Keep session active 220ms and verify lease stays OPEN, advertised_cont_updates == 0, and fur_count == 1! */
        struct timespec hold_ts = { .tv_sec = 0, .tv_nsec = 220000000L };
        nanosleep(&hold_ts, NULL);

        bool still_up_during_session = !bad_install &&
            has_active_unlock_lease_for_test(NULL) &&
            (atomic_load_explicit(&mrfb.peer_closed, memory_order_acquire) == 0) &&
            (atomic_load_explicit(&mrfb.fur_count, memory_order_acquire) == 1) &&
            (atomic_load_explicit(&mrfb.advertised_cont_updates, memory_order_acquire) == 0);

        /* Send backwards-compatible END_REASON:GLASSES_UNPLUG + bare END_SESSION -> lease must close immediately! */
        const char *end_cmds[2] = {
            "END_REASON:GLASSES_UNPLUG",
            "END_SESSION"
        };
        for (int ci = 0; ci < 2; ci++) {
            uint8_t ew[96];
            size_t el = strlen(end_cmds[ci]);
            phv1_write_header(ew, PHV1_TYPE_CMD_KEY, 0u, (uint16_t)el);
            memcpy(ew + PHV1_FRAME_HEADER_BYTES, end_cmds[ci], el);
            (void)send_all_bytes(cfd_c, ew, PHV1_FRAME_HEADER_BYTES + el);
        }

        bool lease_closed_promptly = false;
        for (int w = 0; w < 60; w++) {
            if (!has_active_unlock_lease_for_test(NULL) &&
                atomic_load_explicit(&mrfb.peer_closed, memory_order_acquire) == 1 &&
                atomic_load_explicit(&g_active_lease_workers, memory_order_acquire) == 0) {
                lease_closed_promptly = true;
                break;
            }
            struct timespec ts_c = { .tv_sec = 0, .tv_nsec = 10000000L };
            nanosleep(&ts_c, NULL);
        }

        close(cfd_c);
        close(rfb_lfd);
        pthread_join(rfb_tid, NULL);
        atomic_store_explicit(&g_test_mock_locked, -1, memory_order_release);
        atomic_store_explicit(&g_test_rfb_port_override, 0u, memory_order_release);

        if (!lease_up || !still_up_during_session || !lease_closed_promptly || lease_sid == 0ul) {
            fprintf(
                stderr,
                "[FAIL] Unlock lease lifecycle check failed: up=%d still_up=%d closed=%d fur=%d cont=%d sid=%lu\n",
                (int)lease_up,
                (int)still_up_during_session,
                (int)lease_closed_promptly,
                atomic_load_explicit(&mrfb.fur_count, memory_order_acquire),
                atomic_load_explicit(&mrfb.advertised_cont_updates, memory_order_acquire),
                lease_sid);
            pthread_join(stid, NULL);
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
    }

    pthread_join(stid, NULL);

    /* Wait for Phone A, Phone B & Phone C detached session workers to finish before toggling g_running */
    for (int w = 0; w < 200 && (atomic_load_explicit(&g_active_worker_count, memory_order_acquire) > 0 ||
                                atomic_load_explicit(&g_active_lease_workers, memory_order_acquire) > 0); w++) {
        struct timespec wait_ts = { .tv_sec = 0, .tv_nsec = 5000000L };
        nanosleep(&wait_ts, NULL);
    }

    /* Verify voice-session.json contains cmdSeq, END_SESSION + disconnect_reason GLASSES_UNPLUG, cleared top-level token, and B/C tokens in events! */
    {
        char sjson[5632];
        if (!read_owned_regular_file(status_tmp, sjson, sizeof(sjson), NULL) ||
            strstr(sjson, "\"cmdSeq\":") == NULL ||
            strstr(sjson, "\"cmd\":\"END_SESSION\"") == NULL ||
            strstr(sjson, "\"disconnect_reason\":\"GLASSES_UNPLUG\"") == NULL ||
            strstr(sjson, "\"client_session_token\":\"\"") == NULL ||
            strstr(sjson, "\"bbbb5555cccc6666dddd7777eeee8888\"") == NULL ||
            strstr(sjson, "\"cccc1111dddd2222eeee3333ffff4444\"") == NULL ||
            strstr(sjson, "inject_token") != NULL ||
            strstr(sjson, "\"events\":[") == NULL ||
            strstr(sjson, "\"AI_MANUAL_WAKE\"") == NULL ||
            strstr(sjson, "\"AI_STOP_SKYDIVE\"") == NULL) {
            fprintf(stderr, "[FAIL] voice-session.json sequenced events / disconnect_reason check failed: %s\n", sjson);
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
    }

    /* Regression test: once g_running == 0, spawn_session_worker MUST reject incoming connections without OK PHV1! */
    atomic_store_explicit(&g_running, 0, memory_order_release);
    int sps[2] = { -1, -1 };
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sps) == 0) {
        spawn_session_worker(ctx, sps[1], test_auth, NULL, NULL);
        const char *late_auth = "AUTH 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n";
        (void)send(sps[0], late_auth, strlen(late_auth), 0);
        char late_resp[32] = {0};
        ssize_t rn = recv(sps[0], late_resp, sizeof(late_resp) - 1, 0);
        close(sps[0]);
        if (rn > 0 && strncmp(late_resp, "OK PHV1", 7) == 0) {
            fprintf(stderr, "[FAIL] Terminating bridge must NOT reply OK PHV1!\n");
            close(lfd); unlink(status_tmp); unlink(meta_tmp); rmdir(test_dir); free(ctx);
            return 1;
        }
    }
    atomic_store_explicit(&g_running, 1, memory_order_release);

    close(lfd);
    unlink(status_tmp);
    unlink(meta_tmp);
    rmdir(test_dir);

    for (int w = 0; w < 200 && (atomic_load_explicit(&g_active_worker_count, memory_order_acquire) > 0 ||
                                atomic_load_explicit(&g_active_lease_workers, memory_order_acquire) > 0); w++) {
        struct timespec wait_ts = { .tv_sec = 0, .tv_nsec = 5000000L };
        nanosleep(&wait_ts, NULL);
    }

    pthread_mutex_destroy(&ctx->uplink_push_mu);
    pthread_mutex_destroy(&ctx->downlink_pop_mu);
    pthread_mutex_destroy(&ctx->downlink_push_mu);
    free(ctx);

    printf("[OK] pockethud-voice-bridge v" PHUD_BRIDGE_VERSION " (16kHz Up + 24kHz Down + X25519 ECDH + Unlock Lease + SCK IPC + Poll Clean Exit + Ping/Pong) self-test passed on port %u.\n", (unsigned)port);
    return 0;
}

int main(int argc, char **argv) {
    uint16_t port = PHUD_VOICE_DEFAULT_PORT;
    const char *auth_hex = "";
    const char *disc_tag = "PHUD";
    const char *explicit_run_dir = NULL;
    const char *explicit_status_file = NULL;
    const char *explicit_meta_file = NULL;
    bool want_self_test = false;
    bool want_status_json = false;
    bool want_configure_audio = false;
    bool want_restore_audio = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--self-test") == 0) {
            want_self_test = true;
        } else if (strcmp(argv[i], "--status-json") == 0) {
            want_status_json = true;
        } else if (strcmp(argv[i], "--configure-audio") == 0) {
            want_configure_audio = true;
        } else if (strcmp(argv[i], "--restore-audio") == 0) {
            want_restore_audio = true;
        } else if (strcmp(argv[i], "--run-dir") == 0 && i + 1 < argc) {
            explicit_run_dir = argv[++i];
        } else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            int p = atoi(argv[++i]);
            if (p >= 1024 && p <= 65534) {
                port = (uint16_t)p;
            }
        } else if (strcmp(argv[i], "--auth-token") == 0 && i + 1 < argc) {
            auth_hex = argv[++i];
        } else if (strcmp(argv[i], "--disc-tag") == 0 && i + 1 < argc) {
            disc_tag = argv[++i];
        } else if (strcmp(argv[i], "--status-file") == 0 && i + 1 < argc) {
            explicit_status_file = argv[++i];
        } else if (strcmp(argv[i], "--meta-file") == 0 && i + 1 < argc) {
            explicit_meta_file = argv[++i];
        }
    }

    if (want_self_test) {
        return run_self_test();
    }

    if (!resolve_private_run_dir(explicit_run_dir, g_run_dir, sizeof(g_run_dir))) {
        fprintf(stderr, "[ARMux] Failed to resolve private 0700 runtime IPC directory\n");
        return 1;
    }
    snprintf(g_sck_sock_path, sizeof(g_sck_sock_path), "%s/sck-audio.sock", g_run_dir);
    snprintf(g_saved_audio_uid_path, sizeof(g_saved_audio_uid_path), "%s/saved-audio-uids.txt", g_run_dir);

    char default_status_file[288];
    char default_meta_file[288];
    snprintf(default_status_file, sizeof(default_status_file), "%s/voice-session.json", g_run_dir);
    snprintf(default_meta_file, sizeof(default_meta_file), "%s/voice-meta.txt", g_run_dir);
    const char *status_file = explicit_status_file ? explicit_status_file : default_status_file;
    const char *meta_file = explicit_meta_file ? explicit_meta_file : default_meta_file;

#ifdef __APPLE__
    if (want_status_json) {
        return print_status_json();
    }
    if (want_configure_audio) {
        return configure_dual_blackhole();
    }
    if (want_restore_audio) {
        return restore_physical_audio();
    }

    if (!auth_hex || strlen(auth_hex) != 64) {
        fprintf(stderr, "[PocketHUD-Voice] Missing 64-hex --auth-token\n");
        return 1;
    }

    if (pipe(g_sig_pipe) == 0) {
        (void)set_fd_nonblocking(g_sig_pipe[0]);
        (void)set_fd_nonblocking(g_sig_pipe[1]);
    }
    g_launch_ppid = getppid();

    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);

    /* Remove stale legacy /tmp/pockethud-sck-audio.sock if owned by current user */
    {
        struct stat lst;
        if (lstat(PHUD_LEGACY_SCK_SOCK_PATH, &lst) == 0 &&
            S_ISSOCK(lst.st_mode) && !S_ISLNK(lst.st_mode) && lst.st_uid == getuid()) {
            unlink(PHUD_LEGACY_SCK_SOCK_PATH);
        }
    }

    duplex_ctx_t *ctx = (duplex_ctx_t *)calloc(1, sizeof(duplex_ctx_t));
    if (!ctx) return 1;
    phud_float_ring_init(&ctx->uplink_ring, PHUD_UPLINK_SAMPLE_RATE);
    pthread_mutex_init(&ctx->uplink_push_mu, NULL);
    phud_resampler_state_init(&ctx->uplink_resampler);
    phud_downlink_ring_init(&ctx->downlink_ring);
    pthread_mutex_init(&ctx->downlink_push_mu, NULL);
    pthread_mutex_init(&ctx->downlink_pop_mu, NULL);
    atomic_init(&ctx->duplex_ready, false);
    atomic_init(&ctx->uplink_ready, false);
    atomic_init(&ctx->downlink_ready, false);
    atomic_init(&ctx->duplex_setup_inflight, false);
    atomic_init(&ctx->duplex_force_rebuild, false);
    atomic_init(&ctx->route_check_inflight, false);
    atomic_init(&ctx->missing_bh_cached, false);
    atomic_init(&ctx->pending_hal_teardown, false);
    atomic_init(&ctx->in_render_err_streak, 0u);
    atomic_init(&ctx->last_sck_audio_ms, 0ULL);
    ctx->manage_system_audio = true;

    /* Bind non-blocking TCP & UDP :48020 + SCK Unix audio socket FIRST before touching CoreAudio! */
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) {
        free(ctx);
        return 1;
    }
    int yes = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    (void)set_fd_nonblocking(lfd);

    struct sockaddr_in baddr;
    memset(&baddr, 0, sizeof(baddr));
    baddr.sin_family = AF_INET;
    baddr.sin_addr.s_addr = htonl(INADDR_ANY);
    baddr.sin_port = htons(port);
    if (bind(lfd, (struct sockaddr *)&baddr, sizeof(baddr)) != 0 || listen(lfd, 8) != 0) {
        perror("bind TCP 48020");
        close(lfd);
        free(ctx);
        return 1;
    }

    int ufd = socket(AF_INET, SOCK_DGRAM, 0);
    pthread_t utid;
    bool udp_started = false;
    udp_disc_arg_t uarg;
    memset(&uarg, 0, sizeof(uarg));
    if (ufd >= 0) {
        setsockopt(ufd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        (void)set_fd_nonblocking(ufd);
        if (bind(ufd, (struct sockaddr *)&baddr, sizeof(baddr)) == 0) {
            uarg.udp_fd = ufd;
            uarg.tcp_port = port;
            snprintf(uarg.disc_tag, sizeof(uarg.disc_tag), "%s", disc_tag);
            udp_started = (pthread_create(&utid, NULL, udp_discovery_thread, &uarg) == 0);
        } else {
            close(ufd);
            ufd = -1;
        }
    }

    int sck_fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    pthread_t sck_tid;
    bool sck_started = false;
    sck_audio_arg_t sck_arg;
    memset(&sck_arg, 0, sizeof(sck_arg));
    if (sck_fd >= 0 && strlen(g_sck_sock_path) < sizeof(((struct sockaddr_un *)0)->sun_path)) {
        struct stat sst;
        if (lstat(g_sck_sock_path, &sst) == 0 && !S_ISLNK(sst.st_mode) && sst.st_uid == getuid()) {
            unlink(g_sck_sock_path);
        }
        (void)set_fd_nonblocking(sck_fd);
        int rcv_buf = 262144;
        setsockopt(sck_fd, SOL_SOCKET, SO_RCVBUF, &rcv_buf, sizeof(rcv_buf));
        struct sockaddr_un un_addr;
        memset(&un_addr, 0, sizeof(un_addr));
        un_addr.sun_family = AF_UNIX;
        snprintf(un_addr.sun_path, sizeof(un_addr.sun_path), "%s", g_sck_sock_path);
        if (bind(sck_fd, (struct sockaddr *)&un_addr, sizeof(un_addr)) == 0) {
            (void)chmod(g_sck_sock_path, 0600);
            sck_arg.sck_fd = sck_fd;
            sck_arg.ctx = ctx;
            sck_started = (pthread_create(&sck_tid, NULL, sck_audio_rx_thread, &sck_arg) == 0);
        } else {
            close(sck_fd);
            sck_fd = -1;
        }
    } else if (sck_fd >= 0) {
        close(sck_fd);
        sck_fd = -1;
    }

    fprintf(stdout, "[ARMux] Full-duplex corporate intranet audio bridge v" PHUD_BRIDGE_VERSION " listening on TCP/UDP :%u (pid=%ld)\n", (unsigned)port, (long)getpid());
    fflush(stdout);

    /* Do NOT start CoreAudio AUHAL I/O while idle so Mac holds zero idle audio assertions until a phone connects! */
    while (!bridge_should_exit()) {
        struct pollfd pfds[2];
        int nfds = 1;
        pfds[0].fd = lfd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (g_sig_pipe[0] >= 0) {
            pfds[1].fd = g_sig_pipe[0];
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }

        int pr = poll(pfds, (nfds_t)nfds, 200);
        if (bridge_should_exit()) {
            break;
        }
        if (pr > 0 && nfds == 2 && (pfds[1].revents & POLLIN)) {
            char drain[32];
            while (read(g_sig_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (bridge_should_exit()) {
            break;
        }
        if (pr <= 0 || !(pfds[0].revents & POLLIN)) {
            bridge_on_idle_tick(ctx);
            continue;
        }

        while (!bridge_should_exit()) {
            struct sockaddr_in cli;
            socklen_t clen = sizeof(cli);
            int cfd = accept(lfd, (struct sockaddr *)&cli, &clen);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (bridge_should_exit()) {
                close(cfd);
                break;
            }
            int cflags = fcntl(cfd, F_GETFL, 0);
            if (cflags >= 0 && (cflags & O_NONBLOCK)) {
                (void)fcntl(cfd, F_SETFL, cflags & ~O_NONBLOCK);
            }
            uint32_t hip = ntohl(cli.sin_addr.s_addr);
            if (!phud_is_intranet_ipv4(hip)) {
                close(cfd);
                continue;
            }
            spawn_session_worker(ctx, cfd, auth_hex, status_file, meta_file);
        }
        bridge_on_idle_tick(ctx);
    }

    atomic_store_explicit(&g_running, 0, memory_order_release);
    wake_signal_pipe();

    /* Close listen socket IMMEDIATELY so TCP :48020 is released before draining workers or CoreAudio! */
    close(lfd);
    release_unlock_lease_matching(0ul, 0ULL, true);

    bool had_active_session_at_exit = false;
    pthread_mutex_lock(&g_active_mu);
    if (g_active_session != NULL) {
        had_active_session_at_exit = true;
        atomic_store_explicit(&g_active_session->alive, 0, memory_order_release);
        pthread_mutex_lock(&g_active_session->ctrl_mu);
        pthread_cond_broadcast(&g_active_session->ctrl_cv);
        pthread_cond_broadcast(&g_active_session->ctrl_space_cv);
        pthread_mutex_unlock(&g_active_session->ctrl_mu);
        shutdown(g_active_session->fd, SHUT_RDWR);
    }
    pthread_mutex_unlock(&g_active_mu);

    for (int w = 0; w < 30 && (atomic_load_explicit(&g_active_worker_count, memory_order_acquire) > 0 ||
                               atomic_load_explicit(&g_active_lease_workers, memory_order_acquire) > 0); w++) {
        struct timespec wait_ts = { .tv_sec = 0, .tv_nsec = 10000000L };
        nanosleep(&wait_ts, NULL);
    }

    if (udp_started) pthread_join(utid, NULL);
    if (ufd >= 0) close(ufd);
    if (sck_started) pthread_join(sck_tid, NULL);
    if (sck_fd >= 0) {
        close(sck_fd);
        unlink(g_sck_sock_path);
    }
    if (g_sig_pipe[0] >= 0) close(g_sig_pipe[0]);
    if (g_sig_pipe[1] >= 0) close(g_sig_pipe[1]);

    pthread_mutex_lock(&g_audio_route_mu);
    bool owns_or_isolated = (g_bridge_owns_isolation ||
                             g_audio_isolation_desired ||
                             saved_audio_uids_file_exists_locked() ||
                             active_default_audio_is_blackhole_locked());
    /* Safety guard: if parent ARMuxSafe died unexpectedly while a session or audio isolation was active,
     * lock macOS screen FIRST via SACLockScreenImmediate before restoring physical speakers! */
    if (atomic_load_explicit(&g_parent_died, memory_order_acquire) != 0 &&
        (had_active_session_at_exit || owns_or_isolated)) {
        trigger_sac_lock_screen_immediate_c();
    }
    if (owns_or_isolated) {
        g_bridge_owns_isolation = false;
        g_audio_isolation_desired = false;
        g_pending_restore_since_ms = 0ULL;
        restore_physical_audio_locked();
    }
    pthread_mutex_unlock(&g_audio_route_mu);

    if (pthread_mutex_trylock(&g_duplex_unit_mu) == 0) {
        teardown_coreaudio_duplex(ctx);
        pthread_mutex_unlock(&g_duplex_unit_mu);
        if (!atomic_load_explicit(&ctx->route_check_inflight, memory_order_acquire) &&
            !atomic_load_explicit(&ctx->duplex_setup_inflight, memory_order_acquire) &&
            atomic_load_explicit(&g_active_worker_count, memory_order_acquire) == 0) {
            pthread_mutex_destroy(&ctx->uplink_push_mu);
            pthread_mutex_destroy(&ctx->downlink_pop_mu);
            pthread_mutex_destroy(&ctx->downlink_push_mu);
            free(ctx);
        }
    } else {
        atomic_store_explicit(&ctx->pending_hal_teardown, true, memory_order_release);
    }
    return 0;
#else
    (void)port;
    (void)auth_hex;
    (void)disc_tag;
    (void)status_file;
    (void)meta_file;
    (void)want_status_json;
    (void)want_configure_audio;
    (void)want_restore_audio;
    fprintf(stderr, "CoreAudio daemon mode is only available on macOS; run with --self-test on Linux.\n");
    return 1;
#endif
}
