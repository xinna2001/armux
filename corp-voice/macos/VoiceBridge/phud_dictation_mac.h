#ifndef PHUD_DICTATION_MAC_H
#define PHUD_DICTATION_MAC_H
#include "phud_dictation.h"
// Only fixed diagnostic codes leave this translation unit, never app identity or text.
static const char *dict_failure = NULL;
#ifdef __APPLE__
#include <Carbon/Carbon.h>
#include <libproc.h>
extern pid_t phud_frontmost_pid(void);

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
static bool dict_allow_app_fn_fallback;
static pid_t dict_fn_pid = -1;
static AXUIElementRef dict_fn_element;
static AXUIElementRef dict_target;
static CGEventRef dict_pending_up;

/* Tri-state boolean attribute query:
 *   1 = attribute explicitly true
 *   0 = attribute explicitly false (or unsupported/absent when missing_default == 0)
 *  -1 = IPC failure / timeout / API disabled / unexpected non-CFBoolean type */
static int dict_query_bool_attr(AXUIElementRef element, CFStringRef key, int missing_default) {
    if (!element) return -1;
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(element, key, &value);
    if (error == kAXErrorAttributeUnsupported || error == kAXErrorNoValue) {
        if (value) CFRelease(value);
        return missing_default;
    }
    if (error != kAXErrorSuccess || !value || CFGetTypeID(value) != CFBooleanGetTypeID()) {
        if (value) CFRelease(value);
        return -1;
    }
    bool b = (bool)CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return b ? 1 : 0;
}

static bool dict_has_flag(AXUIElementRef element, CFStringRef key, bool expected) {
    return dict_query_bool_attr(element, key, -1) == (expected ? 1 : 0);
}

static AXUIElementRef dict_front_focus(void) {
    pid_t pid = phud_frontmost_pid();
    if (pid <= 0 || pid == getpid()) return NULL;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return NULL;
    AXUIElementSetMessagingTimeout(app, 0.15f);
    // Wake Chromium / Electron (e.g. Feishu) accessibility tree for focused input inspection without VoiceOver side-effects.
    (void)AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    CFTypeRef obj = NULL;
    AXError err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &obj);
    pid_t field_pid = -1;
    bool valid = err == kAXErrorSuccess && obj && CFGetTypeID(obj) == AXUIElementGetTypeID();
    if (valid) {
        AXUIElementRef field = (AXUIElementRef)obj;
        AXUIElementSetMessagingTimeout(field, 0.15f);
        valid = AXUIElementGetPid(field, &field_pid) == kAXErrorSuccess && field_pid == pid &&
                dict_has_flag(field, kAXFocusedAttribute, true) &&
                dict_has_flag(app, kAXFrontmostAttribute, true) && pid == phud_frontmost_pid();
    }
    CFRelease(app);
    if (!valid && obj) CFRelease(obj);
    return valid ? (AXUIElementRef)obj : NULL;
}

static AXUIElementRef dict_copy_live_focused_element(AXError *out_status) {
    if (out_status) *out_status = kAXErrorFailure;
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) return NULL;
    AXUIElementSetMessagingTimeout(sys, 0.12f);
    CFTypeRef obj = NULL;
    AXError status = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &obj);
    CFRelease(sys);
    if (out_status) *out_status = status;
    // Fallback is ONLY for a missing system-wide focus result on Electron/Chromium apps.
    if (status != kAXErrorSuccess || !obj || CFGetTypeID(obj) != AXUIElementGetTypeID()) {
        if (obj) CFRelease(obj);
        obj = NULL;
        if (status == kAXErrorCannotComplete || status == kAXErrorNoValue ||
            status == kAXErrorAttributeUnsupported) {
            obj = dict_front_focus();
        }
    }
    return (AXUIElementRef)obj;
}

/* Tri-state security classification:
 *   1 = verified secure / password / SecureEventInput (block as SECURE)
 *  -1 = unknown / unreadable / IPC timeout / unexpected attribute type (fail-closed: block as FOCUS)
 *   0 = positively verified non-secure live AX element (role, subrole & AXProtectedContent readable and non-secure) */
static int dict_classify_element_security(AXUIElementRef field, CFTypeRef *out_role) {
    if (out_role) *out_role = NULL;
    if (IsSecureEventInputEnabled()) return 1;
    if (!field) return -1;
    AXUIElementSetMessagingTimeout(field, 0.12f);
    CFTypeRef subrole = NULL, role = NULL;
    AXError sr = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute, &subrole);
    AXError rr = AXUIElementCopyAttributeValue(field, kAXRoleAttribute, &role);
    int prot_state = dict_query_bool_attr(field, CFSTR("AXProtectedContent"), 0);
    bool subrole_secure = (sr == kAXErrorSuccess && subrole &&
                           CFGetTypeID(subrole) == CFStringGetTypeID() &&
                           CFEqual(subrole, kAXSecureTextFieldSubrole));
    bool subrole_valid = (sr == kAXErrorAttributeUnsupported || sr == kAXErrorNoValue) ||
                         (sr == kAXErrorSuccess && subrole != NULL && CFGetTypeID(subrole) == CFStringGetTypeID());
    if (subrole) CFRelease(subrole);
    if (subrole_secure || prot_state == 1) {
        if (role) CFRelease(role);
        return 1;
    }
    bool role_ok = (rr == kAXErrorSuccess && role != NULL && CFGetTypeID(role) == CFStringGetTypeID());
    if (!subrole_valid || prot_state < 0 || !role_ok) {
        if (role) CFRelease(role);
        return -1;
    }
    if (out_role) *out_role = role;
    else if (role) CFRelease(role);
    return 0;
}

static bool dict_role_forbids_text_entry(CFTypeRef role) {
    if (!role || CFGetTypeID(role) != CFStringGetTypeID()) return true;
    return CFEqual(role, kAXButtonRole) ||
           CFEqual(role, kAXCheckBoxRole) ||
           CFEqual(role, kAXRadioButtonRole) ||
           CFEqual(role, kAXPopUpButtonRole) ||
           CFEqual(role, kAXMenuItemRole) ||
           CFEqual(role, kAXMenuBarItemRole) ||
           CFEqual(role, kAXSliderRole) ||
           CFEqual(role, kAXToolbarRole) ||
           CFEqual(role, kAXWindowRole) ||
           CFEqual(role, kAXApplicationRole);
}

static AXUIElementRef dict_inspect_focus(bool allow_verified_fn_element, AXUIElementRef *out_fn_el) {
    if (out_fn_el) *out_fn_el = NULL;
    if (!AXIsProcessTrusted()) { dict_failure = "ACCESS"; return NULL; }
    if (is_mac_screen_locked_c()) { dict_failure = "LOCKED"; return NULL; }
    if (IsSecureEventInputEnabled()) { dict_failure = "SECURE"; return NULL; }
    AXError status = kAXErrorFailure;
    AXUIElementRef field = dict_copy_live_focused_element(&status);
    if (!field) {
        dict_failure = (status == kAXErrorAPIDisabled) ? "ACCESS" : "FOCUS";
        return NULL;
    }
    CFTypeRef role = NULL;
    int sec_state = dict_classify_element_security(field, &role);
    if (sec_state != 0) {
        dict_failure = (sec_state > 0) ? "SECURE" : "FOCUS";
        if (role) CFRelease(role);
        CFRelease(field);
        return NULL;
    }
    if (dict_query_bool_attr(field, kAXEnabledAttribute, 1) != 1) {
        dict_failure = "FOCUS";
        if (role) CFRelease(role);
        CFRelease(field);
        return NULL;
    }
    int editable_attr = dict_query_bool_attr(field, CFSTR("AXEditable"), 0);
    if (editable_attr < 0) {
        dict_failure = "FOCUS";
        if (role) CFRelease(role);
        CFRelease(field);
        return NULL;
    }
    bool editable = role && (CFEqual(role, kAXTextFieldRole) ||
                             CFEqual(role, kAXTextAreaRole) ||
                             CFEqual(role, kAXComboBoxRole) ||
                             CFEqual(role, CFSTR("AXSearchField")) ||
                             editable_attr == 1);
    Boolean writable = false;
    if (!editable) AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute, &writable);
    if (editable || writable) {
        if (role) CFRelease(role);
        return field;
    }
    if (allow_verified_fn_element && out_fn_el && !dict_role_forbids_text_entry(role)) {
        pid_t fpid = -1;
        pid_t front = phud_frontmost_pid();
        if (front > 0 && front != getpid() &&
            AXUIElementGetPid(field, &fpid) == kAXErrorSuccess && fpid == front) {
            if (role) CFRelease(role);
            *out_fn_el = field;
            return NULL;
        }
    }
    if (role) CFRelease(role);
    dict_failure = "FOCUS";
    CFRelease(field);
    return NULL;
}

static AXUIElementRef dict_current_focus(void) {
    return dict_inspect_focus(false, NULL);
}

static bool dict_capture_focus(void) {
    if (dict_fn_element) {
        CFRelease(dict_fn_element);
        dict_fn_element = NULL;
    }
    dict_fn_pid = -1;
    AXUIElementRef verified_fn_el = NULL;
    dict_target = dict_inspect_focus(dict_allow_app_fn_fallback, &verified_fn_el);
    if (dict_target != NULL) {
        if (verified_fn_el) CFRelease(verified_fn_el);
        dict_fn_pid = phud_frontmost_pid();
        return true;
    }
    // Fail-closed tri-state gate: Fn fallback is ONLY permitted when AX is trusted, Mac is unlocked,
    // SecureEventInput is off, AND AX positively returned a live verified-non-secure focused element (`verified_fn_el`)!
    if (!dict_allow_app_fn_fallback || verified_fn_el == NULL) {
        if (verified_fn_el) CFRelease(verified_fn_el);
        return false;
    }
    if (!CGPreflightPostEventAccess()) {
        CFRelease(verified_fn_el);
        dict_failure = "ACCESS";
        return false;
    }
    if (!dict_ime_enabled() || CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, 63) || !dict_fn_audio_ready) {
        CFRelease(verified_fn_el);
        dict_failure = "FOCUS";
        return false;
    }
    pid_t pid = phud_frontmost_pid();
    if (pid <= 0 || pid == getpid()) {
        CFRelease(verified_fn_el);
        dict_failure = "FOCUS";
        return false;
    }
    dict_failure = NULL;
    dict_fn_element = verified_fn_el;
    dict_fn_pid = pid;
    return true;
}
static bool dict_same_focus(void) {
    if (is_mac_screen_locked_c()) { dict_failure = "LOCKED"; return false; }
    if (IsSecureEventInputEnabled()) { dict_failure = "SECURE"; return false; }
    if (!AXIsProcessTrusted()) { dict_failure = "ACCESS"; return false; }
    if (dict_target != NULL) {
        AXUIElementRef current = dict_current_focus();
        bool match = current && dict_target && CFEqual(current, dict_target);
        if (current) CFRelease(current);
        if (!match && !dict_failure) dict_failure = "CHANGED";
        return match;
    }
    if (dict_fn_element != NULL && dict_fn_pid > 0) {
        if (phud_frontmost_pid() != dict_fn_pid || !CGPreflightPostEventAccess()) {
            dict_failure = "CHANGED";
            return false;
        }
        AXError status = kAXErrorFailure;
        AXUIElementRef current = dict_copy_live_focused_element(&status);
        if (!current) {
            dict_failure = (status == kAXErrorAPIDisabled) ? "ACCESS" : "CHANGED";
            return false;
        }
        int sec_state = dict_classify_element_security(current, NULL);
        bool same_el = (sec_state == 0) && CFEqual(current, dict_fn_element) &&
                       (dict_query_bool_attr(current, kAXEnabledAttribute, 1) == 1);
        CFRelease(current);
        if (!same_el) {
            dict_failure = (sec_state > 0) ? "SECURE" : "CHANGED";
            return false;
        }
        return true;
    }
    if (!dict_failure) dict_failure = "CHANGED";
    return false;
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
    if (dict_fn_element) CFRelease(dict_fn_element);
    dict_fn_element = NULL;
    dict_fn_pid = -1;
}
static bool dict_insert_text(const char *utf8) {
    if (!dict_target || !dict_same_focus()) return false;
    CFStringRef s = CFStringCreateWithCString(NULL, utf8, kCFStringEncodingUTF8);
    if (!s) return false;
    /* Target the exact original element. No clipboard, Return or global key events. */
    bool ok = AXUIElementSetAttributeValue(dict_target, kAXSelectedTextAttribute, s) == kAXErrorSuccess;
    CFRelease(s);
    if (!ok) dict_failure = "WRITE";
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
