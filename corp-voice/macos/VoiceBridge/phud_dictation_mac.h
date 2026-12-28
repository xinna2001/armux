#ifndef PHUD_DICTATION_MAC_H
#define PHUD_DICTATION_MAC_H
#include "phud_dictation.h"
#ifdef __APPLE__
#include <libproc.h>

/* Match the actual enabled input method, not the Doubao chat application. */
static bool dict_has_ime(CFStringRef key) {
    CFPropertyListRef sources = CFPreferencesCopyAppValue(key,
                                                         CFSTR("com.apple.HIToolbox"));
    bool enabled = false;
    if (sources && CFGetTypeID(sources) == CFArrayGetTypeID()) {
        CFArrayRef items = (CFArrayRef)sources;
        for (CFIndex i = 0; i < CFArrayGetCount(items); i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
            if (!item || CFGetTypeID(item) != CFDictionaryGetTypeID()) continue;
            CFStringRef bid = CFDictionaryGetValue(item, CFSTR("Bundle ID"));
            if (bid && CFEqual(bid, CFSTR("com.bytedance.inputmethod.doubaoime"))) {
                enabled = true;
                break;
            }
        }
    }
    if (sources) CFRelease(sources);
    return enabled;
}

static bool dict_ime_enabled(void) {
    /* Some hosts list a live DoubaoIme only in SelectedInputSources. */
    if (!dict_has_ime(CFSTR("AppleSelectedInputSources")) &&
        !dict_has_ime(CFSTR("AppleEnabledInputSources"))) return false;
    pid_t pids[4096];
    int count = proc_listallpids(pids, sizeof pids);
    const char *suffix = "/Library/Input Methods/DoubaoIme.app/Contents/MacOS/DoubaoIme";
    for (int i = 0; i < count && i < (int)(sizeof pids / sizeof pids[0]); ++i) {
        char name[64], path[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_name(pids[i], name, sizeof name) <= 0 || strcmp(name, "DoubaoIme")) continue;
        if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
        size_t n = strlen(path), m = strlen(suffix);
        if (n >= m && !strcmp(path + n - m, suffix)) return true;
    }
    return false;
}

static bool dict_fn_audio_ready;
static AXUIElementRef dict_target;
static CGEventRef dict_pending_up;

static AXUIElementRef dict_current_focus(void) {
    if (!AXIsProcessTrusted() || is_mac_screen_locked_c()) return NULL;
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) return NULL;
    AXUIElementSetMessagingTimeout(sys, 0.12f);
    CFTypeRef obj = NULL;
    AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &obj);
    CFRelease(sys);
    if (!obj || CFGetTypeID(obj) != AXUIElementGetTypeID()) {
        if (obj) CFRelease(obj);
        return NULL;
    }
    AXUIElementRef field = (AXUIElementRef)obj;
    AXUIElementSetMessagingTimeout(field, 0.12f);
    CFTypeRef subrole = NULL, role = NULL;
    AXError sr = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute, &subrole);
    AXUIElementCopyAttributeValue(field, kAXRoleAttribute, &role);
    bool secure = (subrole && CFEqual(subrole, kAXSecureTextFieldSubrole)) ||
                  (sr != kAXErrorSuccess && sr != kAXErrorAttributeUnsupported && sr != kAXErrorNoValue);
    bool editable = role && (CFEqual(role, kAXTextFieldRole) || CFEqual(role, kAXTextAreaRole) ||
                             CFEqual(role, kAXComboBoxRole));
    Boolean writable = false;
    if (!editable) AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute, &writable);
    if (role) CFRelease(role);
    if (subrole) CFRelease(subrole);
    if (secure || (!editable && !writable)) {
        CFRelease(field);
        return NULL;
    }
    return field;
}

static bool dict_capture_focus(void) {
    dict_target = dict_current_focus();
    return dict_target != NULL;
}
static bool dict_same_focus(void) {
    AXUIElementRef current = dict_current_focus();
    bool match = current && dict_target && CFEqual(current, dict_target);
    if (current) CFRelease(current);
    return match;
}
static bool dict_try_fn(void) {
    if (!dict_ime_enabled() || !CGPreflightPostEventAccess() ||
        CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, 63) ||
        !dict_fn_audio_ready) return false;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 63, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 63, false);
    if (!down || !up || !dict_same_focus()) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        return false;
    }
    /* Fn is a modifier. Allocate both events before posting either. */
    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
    CGEventSetType(down, kCGEventFlagsChanged);
    CGEventSetFlags(down, flags | kCGEventFlagMaskSecondaryFn);
    CGEventSetType(up, kCGEventFlagsChanged);
    dict_pending_up = up;
    CGEventPost(kCGHIDEventTap, down);
    CFRelease(down);
    return true;
}
static void dict_release_target(void) {
    if (dict_pending_up) {
        CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
        CGEventSetFlags(dict_pending_up, flags & ~kCGEventFlagMaskSecondaryFn);
        CGEventPost(kCGHIDEventTap, dict_pending_up);
        CFRelease(dict_pending_up);
        dict_pending_up = NULL;
    }
    if (dict_target) CFRelease(dict_target);
    dict_target = NULL;
}
static bool dict_insert_text(const char *utf8) {
    if (!dict_target || !dict_same_focus()) return false;
    CFStringRef s = CFStringCreateWithCString(NULL, utf8, kCFStringEncodingUTF8);
    if (!s) return false;
    /* Target the exact original element. No clipboard, Return or global key events. */
    bool ok = AXUIElementSetAttributeValue(dict_target, kAXSelectedTextAttribute, s) == kAXErrorSuccess;
    CFRelease(s);
    return ok;
}
#else
static bool dict_capture_focus(void) { return false; }
static bool dict_same_focus(void) { return false; }
static bool dict_try_fn(void) { return false; }
static bool dict_insert_text(const char *s) { (void)s; return false; }
static void dict_release_target(void) {}
#endif
static const dict_actions_t dict_actions = {
    dict_capture_focus, dict_same_focus, dict_try_fn, dict_insert_text, dict_release_target
};
#endif
