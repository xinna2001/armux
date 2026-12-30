#import <AppKit/AppKit.h>

// The window server can report kAXErrorCannotComplete for the system-wide
// focused element even while the front app exposes a valid editor. Resolve
// just the foreground PID here. Never inspect window titles or field values.
pid_t phud_frontmost_pid(void) {
    @autoreleasepool {
        NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
        return front && !front.terminated ? front.processIdentifier : -1;
    }
}
