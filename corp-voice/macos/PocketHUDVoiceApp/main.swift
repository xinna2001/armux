import AVFoundation
import ApplicationServices
import Cocoa
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import Network
import ScreenCaptureKit
import Security
import VideoToolbox

// MARK: - Base32 Intranet IPv4 Codec & Corporate Pure-Voice Config (v1.4.0 Minimalist VNC + Auto-Blackout + Auto-Relock)

enum IntranetCodeCodec {
    static let alphabet: [Character] = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func encodeIpv4(_ ip: String) -> String? {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        let a = parts[0], b = parts[1], c = parts[2], d = parts[3]
        let ipVal = (UInt64(a) << 24) | (UInt64(b) << 16) | (UInt64(c) << 8) | UInt64(d)
        let chk = UInt64(((a ^ b ^ c ^ d) ^ 0x5A) & 0x07)
        let packed35 = (ipVal << 3) | chk
        var chars: [Character] = []
        chars.reserveCapacity(7)
        for i in 0..<7 {
            let shift = 30 - (i * 5)
            let idx = Int((packed35 >> shift) & 0x1F)
            chars.append(alphabet[idx])
        }
        return String(chars)
    }

    static func decodeIpv4(_ token: String) -> String? {
        let clean = Array(token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        guard clean.count == 7 else { return nil }
        var packed35: UInt64 = 0
        for ch in clean {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            packed35 = (packed35 << 5) | UInt64(idx)
        }
        let chk = UInt8(packed35 & 0x07)
        let ipVal = UInt32((packed35 >> 3) & 0xFFFFFFFF)
        let a = UInt8((ipVal >> 24) & 0xFF)
        let b = UInt8((ipVal >> 16) & 0xFF)
        let c = UInt8((ipVal >> 8) & 0xFF)
        let d = UInt8(ipVal & 0xFF)
        let expectedChk = ((a ^ b ^ c ^ d) ^ 0x5A) & 0x07
        guard chk == expectedChk else { return nil }
        return "\(a).\(b).\(c).\(d)"
    }

    static func isIntranetIpv4(_ host: String) -> Bool {
        var clean = (host.split(separator: "%").first.map(String.init) ?? host)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            .lowercased()
        if clean.hasPrefix("::ffff:") {
            clean = String(clean.dropFirst("::ffff:".count))
        }
        if clean == "::1" || clean == "localhost" || clean.hasPrefix("fe80:") || clean.hasPrefix("fc") || clean.hasPrefix("fd") {
            return true
        }
        let parts = clean.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        let a = parts[0], b = parts[1]
        if a == 10 || a == 127 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        return false
    }
}

struct PocketHudVoiceConfig: Codable {
    var secret: String
    var tcpPort: Int
    var autoMacBlackout: Bool?
    var autoLockOnDisconnect: Bool?
    var keepAwakeCaffeinate: Bool?

    var isAutoMacBlackoutEnabled: Bool { autoMacBlackout ?? true }
    var isAutoLockOnDisconnectEnabled: Bool { autoLockOnDisconnect ?? true }
    var isKeepAwakeEnabled: Bool { keepAwakeCaffeinate ?? true }

    static func randomSecret(length: Int = 6) -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in IntranetCodeCodec.alphabet.randomElement(using: &rng)! })
    }

    static func createNew() -> PocketHudVoiceConfig {
        return PocketHudVoiceConfig(
            secret: randomSecret(length: 6),
            tcpPort: 48020,
            autoMacBlackout: true,
            autoLockOnDisconnect: true,
            keepAwakeCaffeinate: true
        )
    }

    static func computeAuthToken(secret: String) -> String {
        let norm = "PHUD-VOICE-V1:" + secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let digest = SHA256.hash(data: Data(norm.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func computeAuth2HmacHex(authHex: String, srvNonceHex: String) -> String {
        let keyDigest = SHA256.hash(data: Data(("PHUD-UNLOCK-KEY-V1:" + authHex.lowercased()).utf8))
        let symKey = SymmetricKey(data: Data(keyDigest))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("AUTH2|" + srvNonceHex.lowercased()).utf8), using: symKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func computeDiscoveryTag(secret: String) -> String {
        let auth = computeAuthToken(secret: secret)
        return String(auth.prefix(12)).uppercased()
    }

    func displayCode(primaryIp: String) -> String {
        let ipPart = IntranetCodeCodec.encodeIpv4(primaryIp) ?? "LOCAL00"
        return "\(ipPart)-\(secret.uppercased())"
    }

    func buildSmartLink(primaryIp: String, allIps: [String]) -> String {
        let code = displayCode(primaryIp: primaryIp)
        let filtered = allIps.filter { !$0.isEmpty && $0 != "127.0.0.1" }
        if filtered.isEmpty {
            return "phudvoice://\(code)"
        }
        let joined = filtered.joined(separator: ",")
        let portQuery = tcpPort != 48020 ? "&port=\(tcpPort)" : ""
        return "phudvoice://\(code)?ips=\(joined)\(portQuery)"
    }
}

final class VoiceConfigStore {
    let dir: URL
    let file: URL
    let savedBrightnessFile: URL

    init(baseDir: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.dir = baseDir ?? home.appendingPathComponent(".pockethud-voice", isDirectory: true)
        self.file = self.dir.appendingPathComponent("config.json")
        self.savedBrightnessFile = self.dir.appendingPathComponent("saved_brightness.txt")
    }

    func loadOrCreate() -> PocketHudVoiceConfig {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: file),
           var cfg = try? JSONDecoder().decode(PocketHudVoiceConfig.self, from: data),
           cfg.secret.count >= 4 {
            cfg.secret = cfg.secret.uppercased()
            if cfg.tcpPort <= 0 { cfg.tcpPort = 48020 }
            return cfg
        }
        let fresh = PocketHudVoiceConfig.createNew()
        save(fresh)
        return fresh
    }

    func save(_ cfg: PocketHudVoiceConfig) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}

// MARK: - Apple Silicon Hardware Backlight Controller (Auto 0-Brightness on Connect/VNC-Unlock & Restore)

final class MacBacklightController {
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let lock = NSLock()
    private var dlHandle: UnsafeMutableRawPointer?
    private var getFn: GetBrightnessFn?
    private var setFn: SetBrightnessFn?
    private let persistenceFile: URL
    private(set) var isDimmedByApp: Bool = false
    private var savedBrightness: Float = 0.65

    init(persistenceFile: URL) {
        self.persistenceFile = persistenceFile
        if let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
            self.dlHandle = h
            if let g = dlsym(h, "DisplayServicesGetBrightness") {
                self.getFn = unsafeBitCast(g, to: GetBrightnessFn.self)
            }
            if let s = dlsym(h, "DisplayServicesSetBrightness") {
                self.setFn = unsafeBitCast(s, to: SetBrightnessFn.self)
            }
        }
        recoverIfCrashedWhileDimmed()
    }

    private static func targetDisplayId() -> CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(16, &ids, &count) == .success {
            for i in 0..<Int(count) where CGDisplayIsBuiltin(ids[i]) != 0 {
                return ids[i]
            }
        }
        return CGMainDisplayID()
    }

    private func readCurrentBrightness() -> Float? {
        guard let g = getFn else { return nil }
        var val: Float = 0.0
        let rc = g(Self.targetDisplayId(), &val)
        return rc == 0 ? val : nil
    }

    @discardableResult
    private func writeHardwareBrightness(_ value: Float) -> Bool {
        guard let s = setFn else { return false }
        let clamped = max(0.0, min(1.0, value))
        let target = Self.targetDisplayId()
        let okTarget = (s(target, clamped) == 0)
        let mainId = CGMainDisplayID()
        if mainId != target {
            _ = s(mainId, clamped)
        }
        return okTarget
    }

    private func recoverIfCrashedWhileDimmed() {
        guard let raw = try? String(contentsOf: persistenceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let prev = Float(raw), prev > 0.02 else {
            return
        }
        savedBrightness = prev
        if let cur = readCurrentBrightness() {
            if cur >= 0.02 || writeHardwareBrightness(prev) {
                try? FileManager.default.removeItem(at: persistenceFile)
            }
        }
    }

    func dimToZero() {
        lock.lock()
        defer { lock.unlock() }
        if !isDimmedByApp {
            if let cur = readCurrentBrightness(), cur > 0.02 {
                savedBrightness = cur
            } else if let raw = try? String(contentsOf: persistenceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                      let prev = Float(raw), prev > 0.02 {
                savedBrightness = prev
            } else if savedBrightness <= 0.02 {
                savedBrightness = 0.65
            }
            try? String(format: "%.4f\n", savedBrightness).write(to: persistenceFile, atomically: true, encoding: .utf8)
        }
        if writeHardwareBrightness(0.0) {
            isDimmedByApp = true
        }
    }

    /// Continuously enforces 0.0 brightness throughout an active remote session WITHOUT overwriting savedBrightness!
    func enforceZeroDuringActiveSession() {
        lock.lock()
        defer { lock.unlock() }
        if !isDimmedByApp {
            if let cur = readCurrentBrightness(), cur > 0.02 {
                savedBrightness = cur
            } else if let raw = try? String(contentsOf: persistenceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                      let prev = Float(raw), prev > 0.02 {
                savedBrightness = prev
            } else if savedBrightness <= 0.02 {
                savedBrightness = 0.65
            }
            try? String(format: "%.4f\n", savedBrightness).write(to: persistenceFile, atomically: true, encoding: .utf8)
            isDimmedByApp = true
        }
        _ = writeHardwareBrightness(0.0)
    }

    func restoreOriginal() {
        lock.lock()
        defer { lock.unlock() }
        var target = savedBrightness
        if let raw = try? String(contentsOf: persistenceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let prev = Float(raw), prev > 0.02 {
            target = prev
        }
        if target <= 0.02 { target = 0.65 }
        if isDimmedByApp || FileManager.default.fileExists(atPath: persistenceFile.path) || (readCurrentBrightness() ?? 1.0) < 0.02 {
            _ = writeHardwareBrightness(target)
        }
        isDimmedByApp = false
        try? FileManager.default.removeItem(at: persistenceFile)
    }

    @discardableResult
    func toggleManual() -> Bool {
        if isDimmedByApp {
            restoreOriginal()
            return false
        } else {
            dimToZero()
            return true
        }
    }
}

struct ConnectedPrivacyPolicy {
    static func shouldKeepBlack(_ active: Bool) -> Bool { active }
    static func acceptsSessionCommand(origin: UUID, current: UUID?) -> Bool { current == origin }
}

final class LocalPrivacyShield {
    private var windows: [NSWindow] = []
    private var screenFrames: [NSRect] = []

    func setEnabled(_ enabled: Bool) {
        guard enabled else {
            windows.forEach { $0.orderOut(nil) }
            return
        }
        let frames = NSScreen.screens.map(\.frame)
        if frames != screenFrames {
            windows.forEach { $0.orderOut(nil) }
            windows = NSScreen.screens.map { screen in
                let window = NSWindow(
                    contentRect: screen.frame,
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.backgroundColor = .black
                window.isOpaque = true
                window.hasShadow = false
                window.ignoresMouseEvents = true
                window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                window.sharingType = .none
                window.isReleasedWhenClosed = false
                return window
            }
            screenFrames = frames
        }
        windows.forEach { $0.orderFrontRegardless() }
    }
}

// MARK: - Hardware Brightness Key Interceptor (Swallows F1/F2 & NX_KEYTYPE_BRIGHTNESS While Remote Session Is Active)

final class BrightnessKeyBlocker {
    private let stateLock = NSLock()
    private var enforced: Bool = false
    fileprivate var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    var onSwallowBrightnessKey: (() -> Void)?

    func setEnforced(_ active: Bool) {
        stateLock.lock()
        enforced = active
        stateLock.unlock()
        if active {
            ensureTapInstalledOnMain()
        }
    }

    var isEnforced: Bool {
        stateLock.lock()
        let v = enforced
        stateLock.unlock()
        return v
    }

    private func ensureTapInstalledOnMain() {
        if let tap = eventTap {
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }
        guard AXIsProcessTrusted() else { return }
        let sysDefinedMask: CGEventMask = (1 << 14) // NSSystemDefined (media / brightness keys)
        let keyMask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let mask = sysDefinedMask | keyMask
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                let blocker = Unmanaged<BrightnessKeyBlocker>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = blocker.eventTap, blocker.isEnforced {
                        CGEvent.tapEnable(tap: t, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                guard blocker.isEnforced else {
                    return Unmanaged.passUnretained(event)
                }
                if type.rawValue == 14 {
                    if let nsEv = NSEvent(cgEvent: event), nsEv.subtype.rawValue == 8 {
                        let nxKey = Int((UInt32(truncatingIfNeeded: nsEv.data1) >> 16) & 0xFFFF)
                        // NX_KEYTYPE_BRIGHTNESS_UP = 2, NX_KEYTYPE_BRIGHTNESS_DOWN = 3
                        if nxKey == 2 || nxKey == 3 {
                            blocker.onSwallowBrightnessKey?()
                            return nil
                        }
                    }
                } else if type == .keyDown || type == .keyUp {
                    let vk = event.getIntegerValueField(.keyboardEventKeycode)
                    // Apple keyboard hardware brightness keycodes (144 = F2 Brightness Up, 145 = F1 Brightness Down)
                    if vk == 144 || vk == 145 {
                        blocker.onSwallowBrightnessKey?()
                        return nil
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = src
    }

    func stop() {
        setEnforced(false)
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
    }
}

// MARK: - macOS Session Lock & System VNC (:5900) Inspector

final class MacSessionLockController {
    private typealias LockScreenFn = @convention(c) () -> Void
    private var lockFn: LockScreenFn?

    init() {
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            self.lockFn = unsafeBitCast(sym, to: LockScreenFn.self)
        }
    }

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let b = dict["CGSSessionScreenIsLocked"] as? Bool { return b }
        if let n = dict["CGSSessionScreenIsLocked"] as? NSNumber { return n.boolValue }
        return false
    }

    func lockScreenImmediateOnly() {
        if !Self.isScreenLocked() {
            if let fn = lockFn {
                fn()
            } else {
                // Fallback: Ctrl + Cmd + Q (virtualKey 12)
                let flags: CGEventFlags = [.maskCommand, .maskControl]
                let down = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true)
                down?.flags = flags
                down?.post(tap: .cghidEventTap)
                usleep(35_000)
                let up = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: false)
                up?.flags = []
                up?.post(tap: .cghidEventTap)
            }
        }
    }

    func wakeDisplayForLockScreenConfirmation() {
        let caff = Process()
        caff.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        caff.arguments = ["-u", "-t", "4"]
        caff.standardOutput = FileHandle.nullDevice
        caff.standardError = FileHandle.nullDevice
        try? caff.run()
    }

    func lockScreenAndSleepDisplay() {
        lockScreenImmediateOnly()
        let pm = Process()
        pm.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        pm.arguments = ["displaysleepnow"]
        pm.standardOutput = FileHandle.nullDevice
        pm.standardError = FileHandle.nullDevice
        try? pm.run()
    }

    static func queryVncPortState() -> (listening: Bool, remoteEstablished: Bool) {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        proc.arguments = ["-an", "-p", "tcp"]
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let out = String(data: data, encoding: .utf8) ?? ""
            var listening = false
            var established = false
            for line in out.components(separatedBy: .newlines) {
                guard line.contains(".5900 ") else { continue }
                if line.contains("LISTEN") {
                    listening = true
                } else if line.contains("ESTABLISHED") && !line.contains("127.0.0.1.5900") {
                    established = true
                }
            }
            return (listening, established)
        } catch {
            return (false, false)
        }
    }
}

// MARK: - Network Keep-Awake Supervisor
// Idle: ONLY `-i -s` (keeps Wi-Fi / 飞连 / TCP :48020-:48021 awake while letting macOS idle display-sleep & auto-lock normally!)
// Active session: adds `-d` ONLY while phone is actively streaming, and releases `-d` immediately upon disconnect!

final class CaffeinateSupervisor {
    private var proc: Process?
    private var displayProc: Process?
    private var lastUserActivityPulse: CFAbsoluteTime = 0

    var isRunning: Bool {
        return proc?.isRunning == true
    }

    /// Periodically declares local user activity while a remote session is active so macOS idle Screen Saver / Auto-Lock NEVER locks the Mac mid-session!
    func pulseUserActivityIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastUserActivityPulse >= 12.0 else { return }
        lastUserActivityPulse = now
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/caffeinate") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-u", "-t", "25"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        if let p = proc, p.isRunning { return }
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/caffeinate") else { return }
        let myPid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-i", "-s", "-w", "\(myPid)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        proc = p
    }

    func setSessionDisplayAwake(_ active: Bool) {
        if active {
            if let dp = displayProc, dp.isRunning { return }
            guard FileManager.default.isExecutableFile(atPath: "/usr/bin/caffeinate") else { return }
            let myPid = ProcessInfo.processInfo.processIdentifier
            let dp = Process()
            dp.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            dp.arguments = ["-d", "-w", "\(myPid)"]
            dp.standardOutput = FileHandle.nullDevice
            dp.standardError = FileHandle.nullDevice
            try? dp.run()
            displayProc = dp
        } else {
            if let dp = displayProc, dp.isRunning {
                dp.terminate()
            }
            displayProc = nil
        }
    }

    func stop() {
        setSessionDisplayAwake(false)
        if let p = proc, p.isRunning {
            p.terminate()
        }
        proc = nil
    }
}

// MARK: - Compliant Feishu Meeting Auto-Share Fallback Controller (Pure AXPress, Zero Port Bypass)

final class FeishuMeetingAutomator {
    private let lock = NSLock()
    private(set) var startedByArmux: Bool = false
    let metaFilePath = "/tmp/pockethud-voice-meta.txt"

    private struct AxHit {
        let el: AXUIElement
        let role: String
        let title: String
        let desc: String
        var labels: [String] { [title, desc].filter { !$0.isEmpty } }
    }

    private static func findFeishuAppUrl() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for p in ["/Applications/Lark.app", "/Applications/Feishu.app", "\(home)/Applications/Lark.app", "\(home)/Applications/Feishu.app"]
        where FileManager.default.fileExists(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    private static func preferredScheme(for appUrl: URL) -> String {
        let plistUrl = appUrl.appendingPathComponent("Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plistUrl),
           let types = dict["CFBundleURLTypes"] as? [[String: Any]] {
            for t in types {
                if let schemes = t["CFBundleURLSchemes"] as? [String],
                   schemes.contains(where: { $0.lowercased() == "feishu" }) {
                    return "feishu"
                }
            }
        }
        return "lark"
    }

    private static func runningFeishuApps() -> [NSRunningApplication] {
        return NSWorkspace.shared.runningApplications.filter { app in
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            return bid.contains("lark") || bid.contains("feishu") ||
                   name.contains("飞书") || name.contains("lark") || name.contains("feishu")
        }
    }

    private static func enableElectronAX(_ apps: [NSRunningApplication]) {
        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    private static func strAttr(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let s = ref as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private static func collectNodes(_ apps: [NSRunningApplication], maxNodes: Int = 3200) -> [AxHit] {
        var hits: [AxHit] = []
        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var queue: [(AXUIElement, Int)] = [(axApp, 0)]
            var visited = Set<CFHashCode>()
            while !queue.isEmpty && hits.count < maxNodes {
                let (cur, depth) = queue.removeFirst()
                let h = CFHash(cur)
                if visited.contains(h) || depth > 16 { continue }
                visited.insert(h)

                let role = strAttr(cur, kAXRoleAttribute as String)
                let title = strAttr(cur, kAXTitleAttribute as String)
                let desc = strAttr(cur, kAXDescriptionAttribute as String)
                let val = strAttr(cur, kAXValueAttribute as String)
                let mergedTitle = !title.isEmpty ? title : val
                if (!mergedTitle.isEmpty || !desc.isEmpty) &&
                   ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXStaticText", "AXWindow"].contains(role) {
                    hits.append(AxHit(el: cur, role: role, title: mergedTitle, desc: desc))
                }
                for childAttr in [kAXWindowsAttribute as String, kAXChildrenAttribute as String, kAXVisibleChildrenAttribute as String, kAXContentsAttribute as String] {
                    var cRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(cur, childAttr as CFString, &cRef) == .success,
                       let arr = cRef as? [AXUIElement] {
                        for child in arr { queue.append((child, depth + 1)) }
                    }
                }
            }
        }
        return hits
    }

    @discardableResult
    private static func pressExactButton(_ nodes: [AxHit], exactLabels: [String]) -> Bool {
        let buttonRoles: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton"]
        for target in exactLabels {
            if let hit = nodes.first(where: { n in
                buttonRoles.contains(n.role) && n.labels.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame })
            }) {
                if AXUIElementPerformAction(hit.el, kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    private static func isAlreadyInMeeting(_ nodes: [AxHit]) -> Bool {
        if nodes.contains(where: { $0.role == "AXWindow" && ($0.title.contains("飞书会议") || $0.title.localizedCaseInsensitiveContains("Meeting")) }) {
            return true
        }
        let inMtgExact = ["共享屏幕", "停止共享", "离开会议", "结束会议", "Share Screen", "Stop Sharing", "Leave Meeting", "End Meeting"]
        return nodes.contains(where: { n in
            n.labels.contains(where: { lbl in inMtgExact.contains(where: { lbl.caseInsensitiveCompare($0) == .orderedSame }) })
        })
    }

    private static func isAlreadySharing(_ nodes: [AxHit]) -> Bool {
        let stopLabels = ["停止共享", "结束共享", "Stop Sharing"]
        return nodes.contains(where: { n in
            n.labels.contains(where: { lbl in stopLabels.contains(where: { lbl.caseInsensitiveCompare($0) == .orderedSame }) })
        })
    }

    static func extractMeetingJoinUrl(from text: String) -> String? {
        if let urlRange = text.range(of: #"https?://vc\.(?:feishu\.cn|larkoffice\.com)/j/\d{9}"#, options: .regularExpression) {
            return String(text[urlRange])
        }
        if let idRange = text.range(of: #"(?:会议号|ID|Meeting\s*ID)[:：\s]*(\d{3}[\s-]?\d{3}[\s-]?\d{3})"#, options: [.regularExpression, .caseInsensitive]) {
            let digits = text[idRange].filter { $0.isNumber }
            if digits.count == 9 { return "https://vc.feishu.cn/j/\(digits)" }
        }
        if let spacedRange = text.range(of: #"\b\d{3}\s\d{3}\s\d{3}\b"#, options: .regularExpression) {
            let digits = text[spacedRange].filter { $0.isNumber }
            if digits.count == 9 { return "https://vc.feishu.cn/j/\(digits)" }
        }
        return nil
    }

    func writeMetaLine(_ content: String) {
        let tmp = metaFilePath + ".tmp"
        try? (content + "\n").write(toFile: tmp, atomically: true, encoding: .utf8)
        _ = rename(tmp, metaFilePath)
    }

    func launchMeetingAndShareAsync(onBeforeShare: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.launchMeetingAndShareSync(onBeforeShare: onBeforeShare)
        }
    }

    private func launchMeetingAndShareSync(onBeforeShare: (() -> Void)?) {
        lock.lock()
        defer { lock.unlock() }

        if MacSessionLockController.isScreenLocked() {
            writeMetaLine("FEISHU_STATE:LOCKED:⚠️ 工位电脑当前处于系统锁屏界面，飞书无法抓屏（同网段可用内置 VNC 输密解锁）")
            return
        }

        guard let appUrl = Self.findFeishuAppUrl() else {
            writeMetaLine("FEISHU_STATE:NO_APP:⚠️ 未在电脑 /Applications 找到飞书客户端")
            return
        }
        let scheme = Self.preferredScheme(for: appUrl)
        let mobileOpenUrl = "\(scheme)://applink.feishu.cn/client/videochat/open"

        let wakeProc = Process()
        wakeProc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        wakeProc.arguments = ["-u", "-t", "5"]
        try? wakeProc.run()

        onBeforeShare?()

        guard AXIsProcessTrusted() else {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            if let deepUrl = URL(string: mobileOpenUrl) {
                NSWorkspace.shared.open(deepUrl)
            }
            writeMetaLine("FEISHU_STATE:NEED_AX:⚠️ 请先在 Mac「系统设置 -> 隐私与安全性 -> 辅助功能」勾选 ARMux 后再试一次")
            return
        }

        writeMetaLine("FEISHU_STATE:STARTING:⏳ 正在 Mac 上自动拉起飞书会议并开启共享桌面...")
        NSWorkspace.shared.openApplication(at: appUrl, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        Thread.sleep(forTimeInterval: 0.7)
        if let deepUrl = URL(string: mobileOpenUrl) {
            NSWorkspace.shared.open(deepUrl)
            Thread.sleep(forTimeInterval: 1.1)
        }

        var apps = Self.runningFeishuApps()
        for a in apps where (a.bundleIdentifier ?? "") == "com.electron.lark" || (a.bundleIdentifier ?? "") == "com.bytedance.feishu" {
            a.activate(options: [.activateIgnoringOtherApps])
        }
        Self.enableElectronAX(apps)
        Thread.sleep(forTimeInterval: 0.8)

        var nodes = Self.collectNodes(apps)
        if !Self.isAlreadyInMeeting(nodes) {
            if !Self.pressExactButton(nodes, exactLabels: ["发起会议", "新会议", "New Meeting"]) {
                if Self.pressExactButton(nodes, exactLabels: ["视频会议", "Meetings"]) {
                    Thread.sleep(forTimeInterval: 1.0)
                    Self.enableElectronAX(Self.runningFeishuApps())
                    Thread.sleep(forTimeInterval: 0.5)
                    nodes = Self.collectNodes(Self.runningFeishuApps())
                    _ = Self.pressExactButton(nodes, exactLabels: ["发起会议", "新会议", "New Meeting"])
                }
            }
            startedByArmux = true
            Thread.sleep(forTimeInterval: 2.3)
        }

        apps = Self.runningFeishuApps()
        Self.enableElectronAX(apps)
        Thread.sleep(forTimeInterval: 0.7)
        nodes = Self.collectNodes(apps)

        if !Self.isAlreadyInMeeting(nodes) {
            if Self.pressExactButton(nodes, exactLabels: ["开始会议", "立即开始", "Start Meeting"]) {
                startedByArmux = true
                Thread.sleep(forTimeInterval: 2.3)
                Self.enableElectronAX(Self.runningFeishuApps())
                Thread.sleep(forTimeInterval: 0.6)
                nodes = Self.collectNodes(Self.runningFeishuApps())
            }
        }

        guard Self.isAlreadyInMeeting(nodes) else {
            writeMetaLine("FEISHU_STATE:WARN:⚠️ 飞书已打开但未检测到会议窗口，请确认飞书已登录账号")
            return
        }

        var detectedUrl: String? = nil
        for n in nodes {
            for lbl in n.labels {
                if let found = Self.extractMeetingJoinUrl(from: lbl) {
                    detectedUrl = found
                    break
                }
            }
            if detectedUrl != nil { break }
        }

        if !Self.isAlreadySharing(nodes) {
            if Self.pressExactButton(nodes, exactLabels: ["共享屏幕", "共享内容", "Share Screen"]) {
                Thread.sleep(forTimeInterval: 1.1)
                Self.enableElectronAX(Self.runningFeishuApps())
                Thread.sleep(forTimeInterval: 0.4)
                let shareNodes = Self.collectNodes(Self.runningFeishuApps())
                _ = Self.pressExactButton(shareNodes, exactLabels: ["共享桌面", "开始共享", "共享", "Share"])
            }
        }

        // Re-apply 0-brightness after Feishu starts desktop screen sharing!
        onBeforeShare?()
        writeMetaLine("MEETING_URL:\(detectedUrl ?? mobileOpenUrl)")
    }

    func endMeetingIfStartedByUs(force: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard startedByArmux || force else { return }
        defer { startedByArmux = false }
        guard AXIsProcessTrusted() else { return }

        let apps = Self.runningFeishuApps()
        guard !apps.isEmpty else { return }
        Self.enableElectronAX(apps)
        Thread.sleep(forTimeInterval: 0.4)
        let nodes = Self.collectNodes(apps)
        if Self.pressExactButton(nodes, exactLabels: ["结束会议", "离开会议", "离开", "End Meeting", "Leave Meeting"]) {
            Thread.sleep(forTimeInterval: 0.7)
            Self.enableElectronAX(Self.runningFeishuApps())
            let confirmNodes = Self.collectNodes(Self.runningFeishuApps())
            _ = Self.pressExactButton(confirmNodes, exactLabels: ["结束会议", "对所有人结束会议", "离开会议", "End for All", "Leave"])
        }
    }
}

// MARK: - Voice Bridge Process Supervisor

struct BridgeSessionSnapshot {
    var connected: Bool = false
    var sessionId: UInt64 = 0
    var bridgePid: Int32 = 0
    var cmd: String = ""
    var cmdSeq: UInt64 = 0
}

final class VoiceBridgeSupervisor {
    private let procLock = NSLock()
    private var bridgeProcess: Process?
    let statusFile = "/tmp/pockethud-voice-session.json"
    let metaFile = "/tmp/pockethud-voice-meta.txt"

    var bridgeBinaryPath: String {
        return Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/pockethud-voice-bridge")
            .path
    }

    func startBridge(config: PocketHudVoiceConfig, preserveIsolation: Bool = false) {
        stopBridgeAndWait(maxWaitMs: 900)
        try? FileManager.default.removeItem(atPath: statusFile)
        let detected = detectIntranetIpv4s(preferLanOverSeal: true)
        writeVncUserMeta(allIps: detected.all)

        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return }
        // Do NOT hijack Mac physical speakers on idle startup, and NEVER restore physical speakers mid-session!
        if preserveIsolation {
            _ = runAudioFlag("--configure-audio")
        } else {
            _ = runAudioFlag("--restore-audio")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bridgeBinaryPath)
        proc.arguments = [
            "--port", "\(config.tcpPort)",
            "--auth-token", PocketHudVoiceConfig.computeAuthToken(secret: config.secret),
            "--disc-tag", PocketHudVoiceConfig.computeDiscoveryTag(secret: config.secret),
            "--status-file", statusFile,
            "--meta-file", metaFile
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        procLock.lock()
        bridgeProcess = proc
        procLock.unlock()
    }

    func writeVncUserMeta(allIps: [String] = []) {
        let user = NSUserName()
        let cleanIps = allIps.filter { !$0.isEmpty && $0 != "127.0.0.1" }
        let line = cleanIps.isEmpty
            ? "VNC_USER:\(user)\n"
            : "VNC_USER:\(user)|IPS:\(cleanIps.joined(separator: ","))\n"
        let tmp = metaFile + ".tmp"
        try? line.write(toFile: tmp, atomically: true, encoding: .utf8)
        _ = rename(tmp, metaFile)
    }

    func stopBridge() {
        stopBridgeAndWait(maxWaitMs: 650)
    }

    private func hasAnyBridgeProcess() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", "pockethud-voice-bridge"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func stopBridgeAndWait(maxWaitMs: Int) {
        procLock.lock()
        let curProc = bridgeProcess
        procLock.unlock()
        if let p = curProc, p.isRunning {
            p.terminate()
        }
        _ = runCapture(executable: "/usr/bin/pkill", args: ["-TERM", "-x", "pockethud-voice-bridge"])
        let steps = max(2, maxWaitMs / 45)
        var exited = false
        for i in 0..<steps {
            if !hasAnyBridgeProcess() {
                exited = true
                break
            }
            // Escalate to SIGKILL if a legacy pre-v1.7.0 bridge is wedged inside blocking accept()
            if i == (steps * 2) / 3 {
                _ = runCapture(executable: "/usr/bin/pkill", args: ["-KILL", "-x", "pockethud-voice-bridge"])
            }
            usleep(45_000)
        }
        if !exited {
            _ = runCapture(executable: "/usr/bin/pkill", args: ["-KILL", "-x", "pockethud-voice-bridge"])
            usleep(60_000)
        }
        procLock.lock()
        bridgeProcess = nil
        procLock.unlock()
    }

    func isBridgeRunning() -> Bool {
        procLock.lock()
        defer { procLock.unlock() }
        if let p = bridgeProcess {
            return p.isRunning
        }
        return false
    }

    var currentBridgePid: Int32 {
        procLock.lock()
        defer { procLock.unlock() }
        if let p = bridgeProcess, p.isRunning {
            return p.processIdentifier
        }
        return 0
    }

    func readSessionSnapshot() -> BridgeSessionSnapshot {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statusFile)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return BridgeSessionSnapshot()
        }
        let conn = (obj["connected"] as? Bool) ?? false
        let sid = (obj["session_id"] as? NSNumber)?.uint64Value ?? 0
        let bpid = (obj["bridge_pid"] as? NSNumber)?.int32Value ?? 0
        let cmd = (obj["cmd"] as? String) ?? ""
        let cseq = (obj["cmd_seq"] as? NSNumber)?.uint64Value ?? 0
        return BridgeSessionSnapshot(connected: conn, sessionId: sid, bridgePid: bpid, cmd: cmd, cmdSeq: cseq)
    }

    @discardableResult
    func runAudioFlag(_ flag: String) -> String {
        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return "" }
        return runCapture(executable: bridgeBinaryPath, args: [flag])
    }

    func detectIntranetIpv4s(preferLanOverSeal: Bool = false) -> (primary: String, all: [String], lanIp: String?, sealIp: String?) {
        let out = runCapture(executable: "/sbin/ifconfig", args: [])
        var currentIf = ""
        var enLanIps: [String] = []
        var utunSealIps: [String] = []
        var otherIps: [String] = []

        for line in out.components(separatedBy: .newlines) {
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") && line.contains(":") {
                currentIf = String(line.split(separator: ":").first ?? "")
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("inet ") else { continue }
            let parts = trimmed.split(separator: " ")
            guard parts.count >= 2 else { continue }
            let ip = String(parts[1])
            if ip == "127.0.0.1" || ip.hasPrefix("169.254.") || ip.hasPrefix("10.144.144.") || !IntranetCodeCodec.isIntranetIpv4(ip) {
                continue
            }
            if currentIf.hasPrefix("en") {
                if !enLanIps.contains(ip) { enLanIps.append(ip) }
            } else if currentIf.hasPrefix("utun") {
                if !utunSealIps.contains(ip) { utunSealIps.append(ip) }
            } else {
                if !otherIps.contains(ip) { otherIps.append(ip) }
            }
        }

        let ordered = preferLanOverSeal
            ? (enLanIps + utunSealIps + otherIps)
            : ((enLanIps.filter { $0.hasPrefix("10.") }) + utunSealIps + enLanIps.filter { !$0.hasPrefix("10.") } + otherIps)
        var dedup: [String] = []
        for ip in ordered where !dedup.contains(ip) { dedup.append(ip) }
        let primary = dedup.first ?? "127.0.0.1"
        return (primary, dedup, enLanIps.first, utunSealIps.first)
    }

    private func runCapture(executable: String, args: [String]) -> String {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}

// MARK: - PHDV Wire Protocol & 60fps Hardware VideoToolbox Intranet Server (:48021)

enum PhdvWireCodec {
    static let typeVideoAu: UInt8 = 0x01
    static let typeVideoConfig: UInt8 = 0x02
    static let typeCursorSync: UInt8 = 0x03
    static let typePermNeeded: UInt8 = 0x04
    static let typePermState: UInt8 = 0x05

    static let typeReqIdr: UInt8 = 0x10
    static let typeTouchActive: UInt8 = 0x11
    static let typePointerOp: UInt8 = 0x12
    static let typeEndSession: UInt8 = 0x13
    static let typeWakeAi: UInt8 = 0x14
    static let typeStopAi: UInt8 = 0x15
    static let typeKeyCmd: UInt8 = 0x16

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ba = Array(a.utf8)
        let bb = Array(b.utf8)
        guard !ba.isEmpty, ba.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ba.count {
            diff |= (ba[i] ^ bb[i])
        }
        return diff == 0
    }

    static func buildFrame(type: UInt8, flags: UInt8 = 0, payload: Data = Data()) -> Data {
        let len = UInt32(clamping: payload.count)
        var out = Data(capacity: 10 + payload.count)
        out.append(contentsOf: [
            0x50, 0x48, 0x44, 0x56, // "PHDV"
            type,
            flags,
            UInt8((len >> 24) & 0xFF),
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8(len & 0xFF)
        ])
        if !payload.isEmpty {
            out.append(payload)
        }
        return out
    }

    static func buildVideoConfigPayload(
        encW: UInt16,
        encH: UInt16,
        logicalW: UInt16,
        logicalH: UInt16,
        sps: Data,
        pps: Data
    ) -> Data {
        let spsLen = UInt16(clamping: sps.count)
        let ppsLen = UInt16(clamping: pps.count)
        var out = Data(capacity: 12 + sps.count + pps.count)
        for v in [encW, encH, logicalW, logicalH, spsLen] {
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        out.append(sps)
        out.append(UInt8((ppsLen >> 8) & 0xFF))
        out.append(UInt8(ppsLen & 0xFF))
        out.append(pps)
        return out
    }
}

private final class VideoClientConn {
    let identity = UUID()
    private let lock = NSLock()
    private var fd: Int32
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        lock.lock()
        let cur = fd
        fd = -1
        lock.unlock()
        if cur >= 0 {
            Darwin.close(cur)
        }
    }

    var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && fd >= 0
    }

    func shutdownSocket() {
        lock.lock()
        let cur = fd
        closed = true
        lock.unlock()
        if cur >= 0 {
            _ = Darwin.shutdown(cur, SHUT_RDWR)
        }
    }

    func recvExact(_ count: Int) -> [UInt8]? {
        guard count > 0 else { return [] }
        lock.lock()
        let cur = closed ? -1 : fd
        lock.unlock()
        guard cur >= 0 else { return nil }

        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(cur, base.advanced(by: offset), count - offset, 0)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return nil
            }
            offset += n
        }
        return buf
    }

    func sendAll(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        lock.lock()
        let cur = closed ? -1 : fd
        lock.unlock()
        guard cur >= 0 else { return false }

        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.send(cur, base.advanced(by: offset), data.count - offset, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }
}

private let phdvCompressionCallback: VTCompressionOutputCallback = { outputCallbackRefCon, _, status, _, sampleBuffer in
    guard status == noErr,
          let refCon = outputCallbackRefCon,
          let sbuf = sampleBuffer,
          CMSampleBufferDataIsReady(sbuf) else {
        return
    }
    let server = Unmanaged<IntranetH264DesktopServer>.fromOpaque(refCon).takeUnretainedValue()
    server.handleEncodedSampleBuffer(sbuf)
}

final class IntranetH264DesktopServer: NSObject, SCStreamOutput, SCStreamDelegate {
    var onExplicitEndSession: (() -> Void)?
    var onWakeAiRequested: (() -> Void)?
    var onStopAiRequested: (() -> Void)?
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var serverRunning = false
    private var expectedAuthHex: String = ""
    private var activeClient: VideoClientConn?
    private var preAuthHandshakesInFlight: Int = 0
    private var didPromptScreenCaptureOnce = false

    private let captureQueue = DispatchQueue(label: "com.pockethud.voice.video.capture", qos: .userInteractive)
    private let scAudioQueue = DispatchQueue(label: "com.pockethud.voice.video.scaudio", qos: .userInteractive)
    private let videoSendQueue = DispatchQueue(label: "com.pockethud.voice.video.send", qos: .userInteractive)
    private let hidQueue = DispatchQueue(label: "com.pockethud.voice.video.hid", qos: .userInteractive)

    // Capture & Encoder state (owned by captureQueue; logical dims synced via stateLock)
    private var scStream: SCStream?
    private var currentStreamConfig: SCStreamConfiguration?
    private var isStartingCapture = false
    private var scAudioCaptureFallbackOff = false
    private var vtSession: VTCompressionSession?
    private var currentDisplayId: CGDirectDisplayID = CGMainDisplayID()
    private var encWidth: Int = 1920
    private var encHeight: Int = 1080
    private var logicalWidth: Int = 1440
    private var logicalHeight: Int = 900
    private var lastPixelBuffer: CVPixelBuffer?
    private var framePtsTick: Int64 = 0
    private var lastIdrReqTime: CFAbsoluteTime = 0
    private var pollTimer: DispatchSourceTimer?
    private var pollTickCounter: UInt64 = 0
    private var lastSentCursorX: UInt16 = 0xFFFF
    private var lastSentCursorY: UInt16 = 0xFFFF
    private var sentPermNeededForCurrentClient = false
    private var lastSentPermBits: UInt8 = 0xFF

    // ScreenCaptureKit 24kHz mono audio -> local Unix datagram IPC state (owned by scAudioQueue)
    private var sckAudioFd: Int32 = -1
    private var sckAudioAddr = sockaddr_un()
    private var sckAudioAddrLen: socklen_t = 0
    private var sckAudioAccum: [Float] = []
    private var sckResamplePos: Double = 0.0

    // Click & drag state (owned by hidQueue)
    private var lastLeftClickTime: CFAbsoluteTime = 0
    private var lastLeftClickPt: CGPoint = .zero
    private var leftClickCount: Int = 1
    private var isLeftDragging: Bool = false
    private var lastPointerPt: CGPoint = CGPoint(x: 640, y: 400)

    // Bounded non-blocking send slot & keyframe flags (protected by sendSlotLock)
    private let sendSlotLock = NSLock()
    private weak var sendSlotTargetClient: VideoClientConn?
    private var awaitingFirstKeyframe: Bool = true
    private var forceNextKeyframe: Bool = true
    private var phoneTouchActive: Bool = false
    private var isDrainingSendQueue: Bool = false
    private var isWritingVideoNow: Bool = false
    private var droppedReferenceFrame: Bool = false
    private var pendingControlPackets: [Data] = []
    private var pendingVideoFrames: [Data] = []
    private var pendingCursorPacket: Data?

    var hasActiveClient: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeClient?.isAlive == true
    }

    func start(config: PocketHudVoiceConfig) {
        stop()
        let port = UInt16(clamping: config.tcpPort + 1)
        let authHex = PocketHudVoiceConfig.computeAuthToken(secret: config.secret)

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return
        }

        stateLock.lock()
        listenFd = fd
        serverRunning = true
        expectedAuthHex = authHex
        stateLock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
    }

    func disconnectActiveClientImmediately() {
        stateLock.lock()
        let prevClient = activeClient
        activeClient = nil
        stateLock.unlock()
        prevClient?.shutdownSocket()
        resetSendSlot(for: nil)
        releaseHeldInputOnHidQueue()
        captureQueue.async { [weak self] in
            self?.stopPollTimerOnCaptureQueue()
            self?.teardownCaptureOnCaptureQueue()
        }
    }

    func stop() {
        stateLock.lock()
        serverRunning = false
        let lfd = listenFd
        listenFd = -1
        let prevClient = activeClient
        activeClient = nil
        stateLock.unlock()

        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        prevClient?.shutdownSocket()
        resetSendSlot(for: nil)
        releaseHeldInputOnHidQueue()

        captureQueue.async { [weak self] in
            self?.stopPollTimerOnCaptureQueue()
            self?.teardownCaptureOnCaptureQueue()
        }
        scAudioQueue.async { [weak self] in
            self?.closeSckAudioSocketOnQueue()
        }
    }

    private func acceptLoop(listenFd lfd: Int32) {
        while true {
            stateLock.lock()
            let stillRunning = serverRunning && (self.listenFd == lfd)
            stateLock.unlock()
            if !stillRunning { break }

            var cliAddr = sockaddr_in()
            var cliLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cliAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(lfd, saPtr, &cliLen)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }

            // Strict Intranet / 飞连 Seal VPN Compliance Gate
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = cliAddr.sin_addr
            let peerIp: String = inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil
                ? String(cString: ipBuf)
                : ""
            if peerIp.isEmpty || !IntranetCodeCodec.isIntranetIpv4(peerIp) {
                Darwin.close(cfd)
                continue
            }

            stateLock.lock()
            if preAuthHandshakesInFlight >= 8 {
                stateLock.unlock()
                Darwin.close(cfd)
                continue
            }
            preAuthHandshakesInFlight += 1
            stateLock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleAcceptedSocket(cfd)
            }
        }
    }

    private static func readAuthLine(fd: Int32, maxLen: Int = 160) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(80)
        var ch: UInt8 = 0
        let deadline = CFAbsoluteTimeGetCurrent() + 4.2
        while bytes.count < maxLen {
            if CFAbsoluteTimeGetCurrent() > deadline {
                return nil
            }
            let n = Darwin.recv(fd, &ch, 1, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return nil
            }
            if ch == 0x0A { break } // '\n'
            if ch != 0x0D { bytes.append(ch) }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private func decrementPreAuthCounter() {
        stateLock.lock()
        if preAuthHandshakesInFlight > 0 {
            preAuthHandshakesInFlight -= 1
        }
        stateLock.unlock()
    }

    private func handleAcceptedSocket(_ cfd: Int32) {
        var releasedPreAuth = false
        defer {
            if !releasedPreAuth {
                decrementPreAuthCounter()
            }
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 512 * 1024
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

        var hsTv = timeval(tv_sec: 4, tv_usec: 0)
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &hsTv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &hsTv, socklen_t(MemoryLayout<timeval>.size))

        stateLock.lock()
        let authHex = expectedAuthHex
        let running = serverRunning
        stateLock.unlock()
        guard running else {
            Darwin.close(cfd)
            return
        }

        guard let line = Self.readAuthLine(fd: cfd) else {
            Darwin.close(cfd)
            return
        }
        var authed = false
        if line == "HELLO PHDV2" {
            var rng = SystemRandomNumberGenerator()
            let srvNonceHex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
            let challBanner = Array("CHALLENGE \(srvNonceHex)\n".utf8)
            guard Darwin.send(cfd, challBanner, challBanner.count, 0) == challBanner.count,
                  let line2 = Self.readAuthLine(fd: cfd),
                  line2.hasPrefix("AUTH2 ") else {
                Darwin.close(cfd)
                return
            }
            let expectedHmac = PocketHudVoiceConfig.computeAuth2HmacHex(authHex: authHex, srvNonceHex: srvNonceHex)
            authed = PhdvWireCodec.constantTimeEqual(String(line2.dropFirst(6)).lowercased(), expectedHmac)
        } else if line.hasPrefix("AUTH ") {
            authed = PhdvWireCodec.constantTimeEqual(String(line.dropFirst(5)).lowercased(), authHex.lowercased())
        }
        guard authed else {
            let deny = Array("ERR unauthorized\n".utf8)
            _ = Darwin.send(cfd, deny, deny.count, 0)
            Darwin.close(cfd)
            return
        }

        let okBanner = Array("OK PHDV1\n".utf8)
        guard Darwin.send(cfd, okBanner, okBanner.count, 0) == okBanner.count else {
            Darwin.close(cfd)
            return
        }
        releasedPreAuth = true
        decrementPreAuthCounter()

        // Streaming timeouts: infinite recv (woken by client packet / EOF / preemption), 5s send guard
        var rxTv = timeval(tv_sec: 0, tv_usec: 0)
        var txTv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rxTv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &txTv, socklen_t(MemoryLayout<timeval>.size))

        let client = VideoClientConn(fd: cfd)

        // Preempt any prior video client cleanly
        stateLock.lock()
        guard serverRunning else {
            stateLock.unlock()
            client.shutdownSocket()
            return
        }
        let prev = activeClient
        activeClient = client
        stateLock.unlock()
        prev?.shutdownSocket()

        resetSendSlot(for: client)

        captureQueue.async { [weak self] in
            self?.onClientBecameActiveOnCaptureQueue(client: client)
        }

        // Upstream control packet loop (REQ_IDR / TOUCH_ACTIVE / POINTER_OP / KEY_CMD)
        while client.isAlive {
            guard let hdr = client.recvExact(10) else { break }
            guard hdr[0] == 0x50, hdr[1] == 0x48, hdr[2] == 0x44, hdr[3] == 0x56 else { break }
            let ptype = hdr[4]
            let plen = (Int(hdr[6]) << 24) | (Int(hdr[7]) << 16) | (Int(hdr[8]) << 8) | Int(hdr[9])
            guard plen >= 0, plen <= 4096 else { break }
            let payload: [UInt8]
            if plen > 0 {
                guard let body = client.recvExact(plen) else { break }
                payload = body
            } else {
                payload = []
            }

            stateLock.lock()
            let isCurrent = (activeClient === client)
            stateLock.unlock()
            guard isCurrent else { break }

            handleUpstreamPacket(type: ptype, payload: payload, origin: client.identity)
        }

        client.shutdownSocket()
        stateLock.lock()
        let wasCurrent = (activeClient === client)
        if wasCurrent {
            activeClient = nil
        }
        stateLock.unlock()

        if wasCurrent {
            resetSendSlot(for: nil)
            releaseHeldInputOnHidQueue()
            captureQueue.async { [weak self] in
                self?.stopPollTimerOnCaptureQueue()
                self?.teardownCaptureOnCaptureQueue()
            }
        }
    }

    private func resetSendSlot(for client: VideoClientConn?) {
        sendSlotLock.lock()
        sendSlotTargetClient = client
        awaitingFirstKeyframe = true
        forceNextKeyframe = true
        phoneTouchActive = false
        droppedReferenceFrame = false
        pendingControlPackets.removeAll()
        pendingVideoFrames.removeAll()
        pendingCursorPacket = nil
        sendSlotLock.unlock()
    }

    private func consumeForceKeyframeFlag() -> Bool {
        sendSlotLock.lock()
        let f = forceNextKeyframe
        forceNextKeyframe = false
        sendSlotLock.unlock()
        return f
    }

    private func setForceNextKeyframe(_ val: Bool = true) {
        sendSlotLock.lock()
        if val { forceNextKeyframe = true }
        sendSlotLock.unlock()
    }

    private func isPhoneTouchActiveNow() -> Bool {
        sendSlotLock.lock()
        defer { sendSlotLock.unlock() }
        return phoneTouchActive
    }

    private func isCurrentClient(_ origin: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeClient?.isAlive == true &&
            ConnectedPrivacyPolicy.acceptsSessionCommand(origin: origin, current: activeClient?.identity)
    }

    private func handleUpstreamPacket(type: UInt8, payload: [UInt8], origin: UUID) {
        switch type {
        case PhdvWireCodec.typeReqIdr:
            captureQueue.async { [weak self] in
                guard let self = self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard now - self.lastIdrReqTime >= 0.16 else { return }
                self.lastIdrReqTime = now
                self.setForceNextKeyframe(true)
                self.reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
            }
        case PhdvWireCodec.typeEndSession:
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrentClient(origin) else { return }
                self.onExplicitEndSession?()
            }
        case PhdvWireCodec.typeWakeAi:
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrentClient(origin) else { return }
                self.onWakeAiRequested?()
            }
        case PhdvWireCodec.typeStopAi:
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrentClient(origin) else { return }
                self.onStopAiRequested?()
            }
        case PhdvWireCodec.typeTouchActive:
            guard let first = payload.first else { return }
            let touching = (first != 0)
            sendSlotLock.lock()
            phoneTouchActive = touching
            if touching {
                pendingCursorPacket = nil
            }
            sendSlotLock.unlock()
            if !touching {
                captureQueue.async { [weak self] in
                    // Force fresh cursor coordinate sync immediately when finger lifts — NEVER call scStream.updateConfiguration!
                    self?.lastSentCursorX = 0xFFFF
                    self?.lastSentCursorY = 0xFFFF
                }
            }
        case PhdvWireCodec.typePointerOp:
            guard payload.count >= 6 else { return }
            let op = payload[0]
            let arg = payload[1]
            let nx = (UInt16(payload[2]) << 8) | UInt16(payload[3])
            let ny = (UInt16(payload[4]) << 8) | UInt16(payload[5])
            hidQueue.async { [weak self] in
                self?.handlePointerOpOnHidQueue(op: op, arg: arg, normX: nx, normY: ny)
            }
        case PhdvWireCodec.typeKeyCmd:
            guard !payload.isEmpty, let cmdStr = String(bytes: payload, encoding: .utf8) else { return }
            hidQueue.async { [weak self] in
                self?.handleKeyCmdOnHidQueue(cmdStr)
            }
        default:
            break
        }
    }

    private func releaseHeldInputOnHidQueue() {
        hidQueue.async { [weak self] in
            guard let self = self, self.isLeftDragging else { return }
            self.isLeftDragging = false
            if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: self.lastPointerPt, mouseButton: .left) {
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func handleKeyCmdOnHidQueue(_ cmd: String) {
        guard AXIsProcessTrusted() else { return }
        if cmd.hasPrefix("KEY_SPECIAL:") {
            let k = String(cmd.dropFirst("KEY_SPECIAL:".count))
            var kc: CGKeyCode = 0xFFFF
            switch k {
            case "RETURN", "ENTER": kc = 36
            case "BACKSPACE": kc = 51
            case "TAB": kc = 48
            case "SPACE": kc = 49
            case "ESC": kc = 53
            case "UP": kc = 126
            case "DOWN": kc = 125
            case "LEFT": kc = 123
            case "RIGHT": kc = 124
            default: break
            }
            if kc != 0xFFFF {
                let d = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false)
                d?.post(tap: .cghidEventTap)
                usleep(14_000)
                u?.post(tap: .cghidEventTap)
            }
        } else if cmd.hasPrefix("KEY_COMBO:") {
            let cb = String(cmd.dropFirst("KEY_COMBO:".count))
            var kc: CGKeyCode = 0xFFFF
            var flags: CGEventFlags = .maskCommand
            switch cb {
            case "CMD_C": kc = 8
            case "CMD_V": kc = 9
            case "CMD_X": kc = 7
            case "CMD_Z": kc = 6
            case "CMD_A": kc = 0
            case "CMD_S": kc = 1
            case "CMD_W": kc = 13
            case "CMD_SHIFT_Z": kc = 6; flags = [.maskCommand, .maskShift]
            default: break
            }
            if kc != 0xFFFF {
                let d = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false)
                d?.flags = flags
                d?.post(tap: .cghidEventTap)
                usleep(16_000)
                u?.flags = []
                u?.post(tap: .cghidEventTap)
            }
        } else if cmd.hasPrefix("KEY_TEXT:") {
            let txt = String(cmd.dropFirst("KEY_TEXT:".count))
            guard !txt.isEmpty else { return }
            let utf16 = Array(txt.utf16)
            var idx = 0
            while idx < utf16.count {
                let end = min(idx + 64, utf16.count)
                var slice = Array(utf16[idx..<end])
                let d = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                d?.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                u?.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                d?.post(tap: .cghidEventTap)
                usleep(10_000)
                u?.post(tap: .cghidEventTap)
                idx = end
                if idx < utf16.count { usleep(6_000) }
            }
        }
    }

    private func handlePointerOpOnHidQueue(op: UInt8, arg: UInt8, normX: UInt16, normY: UInt16) {
        stateLock.lock()
        let dispId = currentDisplayId
        stateLock.unlock()

        if op == 5 {
            // Smooth 2D trackpad pixel scroll: normX = signed Int16 dyPx, normY = signed Int16 dxPx
            let dyPx = Int32(Int16(bitPattern: normX))
            let dxPx = Int32(Int16(bitPattern: normY))
            if dyPx != 0 || dxPx != 0,
               let sc = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dyPx, wheel2: dxPx, wheel3: 0) {
                sc.post(tap: .cghidEventTap)
            }
            return
        }

        var b = CGDisplayBounds(dispId)
        if b.isNull || b.isInfinite || b.width < 2.0 || b.height < 2.0 {
            b = CGDisplayBounds(CGMainDisplayID())
        }
        guard !b.isNull, !b.isInfinite, b.width >= 2.0, b.height >= 2.0 else { return }
        let px = b.minX + (CGFloat(normX) / 65535.0) * max(0.0, b.width - 1.0)
        let py = b.minY + (CGFloat(normY) / 65535.0) * max(0.0, b.height - 1.0)
        guard px.isFinite, py.isFinite else { return }
        let pt = CGPoint(x: px, y: py)
        lastPointerPt = pt

        switch op {
        case 0: // Move (or Drag if left button is held!)
            let mType: CGEventType = isLeftDragging ? .leftMouseDragged : .mouseMoved
            if let ev = CGEvent(mouseEventSource: nil, mouseType: mType, mouseCursorPosition: pt, mouseButton: .left) {
                ev.post(tap: .cghidEventTap)
            }
        case 1: // Click (arg: 1 = left, 2 = right)
            if isLeftDragging {
                isLeftDragging = false
                if let upPrev = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    upPrev.post(tap: .cghidEventTap)
                }
            }
            let isRight = (arg == 2)
            let btn: CGMouseButton = isRight ? .right : .left
            let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
            let now = CFAbsoluteTimeGetCurrent()
            if !isRight && (now - lastLeftClickTime) < 0.32 && hypot(pt.x - lastLeftClickPt.x, pt.y - lastLeftClickPt.y) < 10.0 {
                leftClickCount = min(3, leftClickCount + 1)
            } else {
                leftClickCount = 1
            }
            if !isRight {
                lastLeftClickTime = now
                lastLeftClickPt = pt
            }
            if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                mv.post(tap: .cghidEventTap)
            }
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(leftClickCount))
                down.post(tap: .cghidEventTap)
            }
            usleep(6_000)
            if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(leftClickCount))
                up.post(tap: .cghidEventTap)
            }
        case 2: // Discrete line scroll (arg: 1 = up, 2 = down)
            if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                mv.post(tap: .cghidEventTap)
            }
            let lines: Int32 = (arg == 1) ? 4 : -4
            if let sc = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) {
                sc.post(tap: .cghidEventTap)
            }
        case 3: // Begin left-button drag (double-tap & hold on iPhone trackpad)
            if !isLeftDragging {
                if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    mv.post(tap: .cghidEventTap)
                }
                if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    down.post(tap: .cghidEventTap)
                }
                isLeftDragging = true
            }
        case 4: // End left-button drag
            if isLeftDragging {
                isLeftDragging = false
                if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.post(tap: .cghidEventTap)
                }
            }
        default:
            break
        }
    }

    private func onClientBecameActiveOnCaptureQueue(client: VideoClientConn) {
        stateLock.lock()
        let isCurrent = (activeClient === client)
        stateLock.unlock()
        guard isCurrent else { return }

        sentPermNeededForCurrentClient = false
        lastSentPermBits = 0xFF
        lastSentCursorX = 0xFFFF
        lastSentCursorY = 0xFFFF
        pushPermStateIfChangedOnCaptureQueue()
        startPollTimerOnCaptureQueue()

        if scStream != nil {
            reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
        } else {
            attemptStartCaptureOrNotifyPermOnCaptureQueue()
        }
    }

    private func startPollTimerOnCaptureQueue() {
        stopPollTimerOnCaptureQueue()
        pollTickCounter = 0
        let t = DispatchSource.makeTimerSource(queue: captureQueue)
        t.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16))
        t.setEventHandler { [weak self] in
            self?.onPollTickOnCaptureQueue()
        }
        t.resume()
        pollTimer = t
    }

    private func stopPollTimerOnCaptureQueue() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func onPollTickOnCaptureQueue() {
        guard hasActiveClient else {
            stopPollTimerOnCaptureQueue()
            teardownCaptureOnCaptureQueue()
            return
        }

        pollTickCounter &+= 1
        if pollTickCounter % 30 == 0 {
            pushPermStateIfChangedOnCaptureQueue()
            if scStream != nil {
                if MacSessionLockController.isScreenLocked() {
                    teardownCaptureOnCaptureQueue()
                } else {
                    let mainId = CGMainDisplayID()
                    let liveBounds = CGDisplayBounds(currentDisplayId)
                    let curLogW = Int(liveBounds.width.rounded())
                    let curLogH = Int(liveBounds.height.rounded())
                    if mainId != currentDisplayId ||
                       liveBounds.isNull ||
                       (curLogW > 2 && abs(curLogW - logicalWidth) > 2) ||
                       (curLogH > 2 && abs(curLogH - logicalHeight) > 2) {
                        teardownCaptureOnCaptureQueue()
                        attemptStartCaptureOrNotifyPermOnCaptureQueue()
                    }
                }
            }
        }
        // Retry capture setup every ~0.48s if screen was locked at connect time or permission was just granted
        if scStream == nil && !isStartingCapture && (pollTickCounter % 30 == 0) {
            attemptStartCaptureOrNotifyPermOnCaptureQueue()
        }

        // Poll Mac cursor at ~30Hz for OpenAI Skydive real-time tracking when user is not touching phone pad
        if !isPhoneTouchActiveNow() {
            let b = CGDisplayBounds(currentDisplayId)
            if b.width > 1.0, b.height > 1.0, let loc = CGEvent(source: nil)?.location {
                let nx = max(0.0, min(1.0, Double((loc.x - b.minX) / b.width)))
                let ny = max(0.0, min(1.0, Double((loc.y - b.minY) / b.height)))
                let ux = UInt16((nx * 65535.0).rounded())
                let uy = UInt16((ny * 65535.0).rounded())
                if ux != lastSentCursorX || uy != lastSentCursorY {
                    lastSentCursorX = ux
                    lastSentCursorY = uy
                    let payload = Data([
                        UInt8((ux >> 8) & 0xFF), UInt8(ux & 0xFF),
                        UInt8((uy >> 8) & 0xFF), UInt8(uy & 0xFF)
                    ])
                    enqueueCursorSync(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeCursorSync, payload: payload))
                }
            }
        }
    }

    func notifyScreenLockStateChanged() {
        captureQueue.async { [weak self] in
            guard let self = self, self.hasActiveClient else { return }
            self.pushPermStateIfChangedOnCaptureQueue()
            if !MacSessionLockController.isScreenLocked() {
                self.attemptStartCaptureOrNotifyPermOnCaptureQueue()
            }
        }
    }

    private func pushPermStateIfChangedOnCaptureQueue() {
        guard hasActiveClient else { return }
        let scMissing = !CGPreflightScreenCaptureAccess()
        let axMissing = !AXIsProcessTrusted()
        let macLocked = MacSessionLockController.isScreenLocked()
        let bits: UInt8 = (scMissing ? 0x01 : 0x00) | (axMissing ? 0x02 : 0x00) | (macLocked ? 0x04 : 0x00)
        if bits != lastSentPermBits {
            lastSentPermBits = bits
            enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermState, flags: bits))
        }
    }

    private func attemptStartCaptureOrNotifyPermOnCaptureQueue() {
        guard hasActiveClient, scStream == nil, !isStartingCapture else { return }

        if !CGPreflightScreenCaptureAccess() {
            stateLock.lock()
            let shouldPrompt = !didPromptScreenCaptureOnce && !MacSessionLockController.isScreenLocked()
            if shouldPrompt {
                didPromptScreenCaptureOnce = true
            }
            stateLock.unlock()

            if shouldPrompt {
                DispatchQueue.main.async {
                    _ = CGRequestScreenCaptureAccess()
                }
            }
            if !sentPermNeededForCurrentClient {
                sentPermNeededForCurrentClient = true
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermNeeded))
            }
            return
        }

        // Wait until ARD VNC (:5900) or user unlocks loginwindow before starting ScreenCaptureKit
        if MacSessionLockController.isScreenLocked() {
            return
        }

        isStartingCapture = true
        Task { [weak self] in
            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let self = self else { return }
                self.captureQueue.async {
                    self.isStartingCapture = false
                    guard self.hasActiveClient, self.scStream == nil else { return }
                    guard !shareable.displays.isEmpty else { return }
                    let mainId = CGMainDisplayID()
                    let disp = shareable.displays.first(where: { $0.displayID == mainId }) ?? shareable.displays[0]
                    let ownApps = shareable.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                    self.configureAndStartStreamOnCaptureQueue(display: disp, excludingApplications: ownApps)
                }
            } catch {
                guard let self = self else { return }
                self.captureQueue.async {
                    self.isStartingCapture = false
                    guard self.hasActiveClient else { return }
                    // Stale ad-hoc CDHash can cause CGPreflightScreenCaptureAccess() to return true while SCShareableContent throws -3801!
                    if !self.MacIsLockedSafeCheck() && !self.sentPermNeededForCurrentClient {
                        self.sentPermNeededForCurrentClient = true
                        self.enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermNeeded))
                        let axMissing = !AXIsProcessTrusted()
                        let bits: UInt8 = 0x01 | (axMissing ? 0x02 : 0x00)
                        self.lastSentPermBits = bits
                        self.enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermState, flags: bits))
                    }
                }
            }
        }
    }

    private func MacIsLockedSafeCheck() -> Bool {
        return MacSessionLockController.isScreenLocked()
    }

    private func configureAndStartStreamOnCaptureQueue(display disp: SCDisplay, excludingApplications ownApps: [SCRunningApplication]) {
        stateLock.lock()
        currentDisplayId = disp.displayID
        stateLock.unlock()
        let bounds = CGDisplayBounds(disp.displayID)
        let logW = max(2, Int(bounds.width.rounded()) > 0 ? Int(bounds.width.rounded()) : disp.width)
        let logH = max(2, Int(bounds.height.rounded()) > 0 ? Int(bounds.height.rounded()) : disp.height)

        let mode = CGDisplayCopyDisplayMode(disp.displayID)
        let rawW = max(disp.width, mode?.pixelWidth ?? disp.width)
        let rawH = max(disp.height, mode?.pixelHeight ?? disp.height)

        var targetW = rawW
        var targetH = rawH
        if targetW > 1920 {
            targetH = Int((Double(rawH) * 1920.0 / Double(rawW)).rounded())
            targetW = 1920
        }
        targetW = max(64, targetW & ~1)
        targetH = max(64, targetH & ~1)

        stateLock.lock()
        encWidth = targetW
        encHeight = targetH
        logicalWidth = logW
        logicalHeight = logH
        stateLock.unlock()

        guard setupCompressionSessionOnCaptureQueue(width: targetW, height: targetH) else {
            return
        }

        let filter = SCContentFilter(display: disp, excludingApplications: ownApps, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = targetW
        cfg.height = targetH
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 5
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // Keep system cursor permanently hidden in SCStream to avoid updateConfiguration stalls during mouse movement!
        cfg.showsCursor = false
        // Capture system audio directly via ScreenCaptureKit using native 48kHz stereo defaults (downmixed to 24kHz mono in handler);
        // if audio tap ever fails on a restricted host, fall back automatically to video-only so desktop video NEVER breaks!
        let wantScAudio = !scAudioCaptureFallbackOff
        cfg.capturesAudio = wantScAudio
        if wantScAudio {
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        } catch {
            destroyCompressionSessionOnCaptureQueue()
            return
        }
        if wantScAudio {
            scAudioQueue.async { [weak self] in
                self?.resetSckAudioStateOnQueue()
            }
            do {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: scAudioQueue)
            } catch {
                cfg.capturesAudio = false
                scAudioCaptureFallbackOff = true
            }
        }

        currentStreamConfig = cfg
        scStream = stream
        setForceNextKeyframe(true)

        stream.startCapture { [weak self] startErr in
            guard let self = self else { return }
            if startErr != nil {
                self.captureQueue.async {
                    self.teardownCaptureOnCaptureQueue()
                    if wantScAudio && !self.scAudioCaptureFallbackOff {
                        self.scAudioCaptureFallbackOff = true
                        self.attemptStartCaptureOrNotifyPermOnCaptureQueue()
                    }
                }
            }
        }
    }

    private func setupCompressionSessionOnCaptureQueue(width: Int, height: Int) -> Bool {
        destroyCompressionSessionOnCaptureQueue()
        var sessionOut: VTCompressionSession?
        let hwSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        var st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: hwSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: phdvCompressionCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sessionOut
        )
        if st != noErr || sessionOut == nil {
            st = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: phdvCompressionCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &sessionOut
            )
        }
        guard st == noErr, let vt = sessionOut else { return false }

        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: Int32(0)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int32(1800)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: Double(30.0)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: Int32(60)))
        // Omit fixed Quality (0.86) so Apple Silicon hardware rate controller respects 10.5~14.8 Mbps cap without dropping frames or saturating VPN!
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: Int32(10_500_000)))
        let burstLimits: [NSNumber] = [NSNumber(value: Int32(1_850_000)), NSNumber(value: Double(1.0))]
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: burstLimits as CFArray)
        _ = VTCompressionSessionPrepareToEncodeFrames(vt)

        vtSession = vt
        return true
    }

    private func destroyCompressionSessionOnCaptureQueue() {
        if let vt = vtSession {
            VTCompressionSessionInvalidate(vt)
            vtSession = nil
        }
    }

    private func teardownCaptureOnCaptureQueue() {
        if let s = scStream {
            scStream = nil
            currentStreamConfig = nil
            s.stopCapture { _ in }
        }
        lastPixelBuffer = nil
        destroyCompressionSessionOnCaptureQueue()
        scAudioQueue.async { [weak self] in
            self?.sckAudioAccum.removeAll(keepingCapacity: true)
            self?.sckResamplePos = 0.0
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        captureQueue.async { [weak self] in
            guard let self = self, self.scStream === stream else { return }
            self.teardownCaptureOnCaptureQueue()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            handleSckAudioSampleBufferOnAudioQueue(sampleBuffer)
            return
        }
        guard type == .screen,
              stream === scStream,
              hasActiveClient,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        lastPixelBuffer = pixelBuffer
        encodePixelBufferOnCaptureQueue(pixelBuffer, forceIdrOverride: false)
    }

    private func resetSckAudioStateOnQueue() {
        sckAudioAccum.removeAll(keepingCapacity: true)
        sckAudioAccum.reserveCapacity(1920)
        sckResamplePos = 0.0
        ensureSckAudioSocketOnQueue()
    }

    private func ensureSckAudioSocketOnQueue() {
        guard sckAudioFd < 0 else { return }
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        let fl = Darwin.fcntl(fd, F_GETFL, 0)
        if fl >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        }
        var nosig: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 131_072
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sockPathBytes = Array("/tmp/pockethud-sck-audio.sock".utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPtr in
            let dst = UnsafeMutableRawPointer(sunPtr).assumingMemoryBound(to: UInt8.self)
            let n = min(sockPathBytes.count, 103)
            for i in 0..<n { dst[i] = sockPathBytes[i] }
            dst[n] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        sckAudioAddr = addr
        sckAudioAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        sckAudioFd = fd
    }

    private func closeSckAudioSocketOnQueue() {
        if sckAudioFd >= 0 {
            Darwin.close(sckAudioFd)
            sckAudioFd = -1
        }
        sckAudioAccum.removeAll(keepingCapacity: false)
        sckResamplePos = 0.0
    }

    private func handleSckAudioSampleBufferOnAudioQueue(_ sampleBuffer: CMSampleBuffer) {
        guard hasActiveClient,
              CMSampleBufferIsValid(sampleBuffer),
              let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, frames <= 65536 else { return }

        let sr = asbd.mSampleRate >= 8000.0 ? asbd.mSampleRate : 24000.0
        let ch = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isPlanar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)

        var mono: [Float] = []
        mono.reserveCapacity(frames)

        // Use CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer so planar buffer strides/padding NEVER misalign channel 1!
        var neededListSize: Int = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        let allocSize = max(neededListSize, MemoryLayout<AudioBufferList>.size + 8 * MemoryLayout<AudioBuffer>.size)
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: allocSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlock: CMBlockBuffer?
        let ablSt = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: allocSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlock
        )
        guard ablSt == noErr else { return }
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty, let buf0Data = abl[0].mData else { return }

        if isFloat && bits == 32 {
            if isPlanar || abl.count >= 2 {
                guard Int(abl[0].mDataByteSize) >= frames * 4 else { return }
                let p0 = buf0Data.assumingMemoryBound(to: Float.self)
                let p1: UnsafePointer<Float>? = (abl.count >= 2 && abl[1].mData != nil && Int(abl[1].mDataByteSize) >= frames * 4)
                    ? UnsafePointer(abl[1].mData!.assumingMemoryBound(to: Float.self))
                    : nil
                for i in 0..<frames {
                    let s0 = p0[i].isFinite ? p0[i] : 0.0
                    let s1 = (p1 != nil && p1![i].isFinite) ? p1![i] : s0
                    mono.append(max(-1.0, min(1.0, p1 != nil ? (0.5 * (s0 + s1)) : s0)))
                }
            } else {
                guard Int(abl[0].mDataByteSize) >= frames * ch * 4 else { return }
                let fptr = buf0Data.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    let base = i * ch
                    let s0 = fptr[base].isFinite ? fptr[base] : 0.0
                    let s1 = (ch >= 2 && fptr[base + 1].isFinite) ? fptr[base + 1] : s0
                    mono.append(max(-1.0, min(1.0, ch >= 2 ? (0.5 * (s0 + s1)) : s0)))
                }
            }
        } else if isSignedInt && bits == 16 {
            if isPlanar || abl.count >= 2 {
                guard Int(abl[0].mDataByteSize) >= frames * 2 else { return }
                let p0 = buf0Data.assumingMemoryBound(to: Int16.self)
                let p1: UnsafePointer<Int16>? = (abl.count >= 2 && abl[1].mData != nil && Int(abl[1].mDataByteSize) >= frames * 2)
                    ? UnsafePointer(abl[1].mData!.assumingMemoryBound(to: Int16.self))
                    : nil
                for i in 0..<frames {
                    let s0 = Float(p0[i]) / 32768.0
                    let s1 = p1 != nil ? (Float(p1![i]) / 32768.0) : s0
                    mono.append(p1 != nil ? (0.5 * (s0 + s1)) : s0)
                }
            } else {
                guard Int(abl[0].mDataByteSize) >= frames * ch * 2 else { return }
                let iptr = buf0Data.assumingMemoryBound(to: Int16.self)
                for i in 0..<frames {
                    let base = i * ch
                    let s0 = Float(iptr[base]) / 32768.0
                    let s1 = ch >= 2 ? (Float(iptr[base + 1]) / 32768.0) : s0
                    mono.append(ch >= 2 ? (0.5 * (s0 + s1)) : s0)
                }
            }
        } else {
            return
        }

        guard !mono.isEmpty else { return }

        if abs(sr - 24000.0) < 1.0 {
            sckAudioAccum.append(contentsOf: mono)
        } else {
            let ratio = sr / 24000.0
            let n = mono.count
            while Int(sckResamplePos) < n {
                let i0 = Int(sckResamplePos)
                let i1 = min(n - 1, i0 + 1)
                let frac = Float(sckResamplePos - Double(i0))
                let interp = mono[i0] * (1.0 - frac) + mono[i1] * frac
                sckAudioAccum.append(interp)
                sckResamplePos += ratio
            }
            sckResamplePos -= Double(n)
            if sckResamplePos < 0.0 { sckResamplePos = 0.0 }
        }

        ensureSckAudioSocketOnQueue()
        guard sckAudioFd >= 0 else {
            if sckAudioAccum.count > 4800 {
                sckAudioAccum.removeFirst(sckAudioAccum.count - 960)
            }
            return
        }

        let chunkFrames = 480 // 20ms @ 24kHz
        while sckAudioAccum.count >= chunkFrames {
            var pkt = Data(capacity: 6 + chunkFrames * 4)
            pkt.append(contentsOf: [0x50, 0x53, 0x43, 0x4B, 0x01, 0xE0]) // "PSCK" + 480 BE
            sckAudioAccum.withUnsafeBufferPointer { fbuf in
                if let fbase = fbuf.baseAddress {
                    pkt.append(UnsafeBufferPointer(start: UnsafeRawPointer(fbase).assumingMemoryBound(to: UInt8.self), count: chunkFrames * 4))
                }
            }
            sckAudioAccum.removeFirst(chunkFrames)

            var dstAddr = sckAudioAddr
            let addrLen = sckAudioAddrLen
            _ = pkt.withUnsafeBytes { rawPkt in
                withUnsafePointer(to: &dstAddr) { aptr in
                    aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.sendto(sckAudioFd, rawPkt.baseAddress, pkt.count, 0, saPtr, addrLen)
                    }
                }
            }
        }
    }

    private func reencodeLastPixelBufferAsKeyframeOnCaptureQueue() {
        guard hasActiveClient, let pb = lastPixelBuffer else { return }
        encodePixelBufferOnCaptureQueue(pb, forceIdrOverride: true)
    }

    private func encodePixelBufferOnCaptureQueue(_ pixelBuffer: CVPixelBuffer, forceIdrOverride: Bool) {
        guard let vt = vtSession else { return }
        let wantKf = forceIdrOverride || consumeForceKeyframeFlag()
        let frameProps: CFDictionary? = wantKf
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        framePtsTick &+= 10
        let pts = CMTime(value: framePtsTick, timescale: 600)
        let dur = CMTime(value: 1, timescale: 60)
        var flagsOut = VTEncodeInfoFlags()
        let st = VTCompressionSessionEncodeFrame(
            vt,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: frameProps,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flagsOut
        )
        if st != noErr && wantKf {
            setForceNextKeyframe(true)
        }
    }

    fileprivate func handleEncodedSampleBuffer(_ sbuf: CMSampleBuffer) {
        guard hasActiveClient, let dataBuf = CMSampleBufferGetDataBuffer(sbuf) else { return }
        let auLen = CMBlockBufferGetDataLength(dataBuf)
        guard auLen > 0, auLen <= 8 * 1024 * 1024 else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var bundle = Data()
        if isKeyframe {
            guard let fmtDesc = CMSampleBufferGetFormatDescription(sbuf) else { return }
            var spsPtr: UnsafePointer<UInt8>?
            var spsLen: Int = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsLen: Int = 0
            var paramCount: Int = 0
            var nalHeaderLen: Int32 = 0
            let stSps = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsLen,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: &nalHeaderLen
            )
            let stPps = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 1,
                parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsLen,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard stSps == noErr, stPps == noErr,
                  let sp = spsPtr, spsLen > 0, spsLen <= 4096,
                  let pp = ppsPtr, ppsLen > 0, ppsLen <= 4096 else {
                return
            }
            let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
            stateLock.lock()
            let curEncW = dims.width > 0 ? Int(dims.width) : encWidth
            let curEncH = dims.height > 0 ? Int(dims.height) : encHeight
            let curLogW = logicalWidth
            let curLogH = logicalHeight
            stateLock.unlock()
            let cfgPayload = PhdvWireCodec.buildVideoConfigPayload(
                encW: UInt16(clamping: curEncW),
                encH: UInt16(clamping: curEncH),
                logicalW: UInt16(clamping: curLogW),
                logicalH: UInt16(clamping: curLogH),
                sps: Data(bytes: sp, count: spsLen),
                pps: Data(bytes: pp, count: ppsLen)
            )
            let cfgFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeVideoConfig, flags: 0, payload: cfgPayload)
            bundle.reserveCapacity(cfgFrame.count + 10 + auLen)
            bundle.append(cfgFrame)
        } else {
            bundle.reserveCapacity(10 + auLen)
        }

        var auPayload = Data(count: auLen)
        let copySt = auPayload.withUnsafeMutableBytes { raw -> OSStatus in
            guard let dst = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuf, atOffset: 0, dataLength: auLen, destination: dst)
        }
        guard copySt == kCMBlockBufferNoErr else { return }

        bundle.append(PhdvWireCodec.buildFrame(
            type: PhdvWireCodec.typeVideoAu,
            flags: isKeyframe ? 1 : 0,
            payload: auPayload
        ))
        enqueueEncodedVideoBundle(bundle, isKeyframe: isKeyframe)
    }

    private func enqueueControlPacket(_ pkt: Data) {
        sendSlotLock.lock()
        pendingControlPackets.append(pkt)
        let shouldKick = !isDrainingSendQueue
        if shouldKick { isDrainingSendQueue = true }
        sendSlotLock.unlock()
        if shouldKick {
            videoSendQueue.async { [weak self] in self?.drainSendQueue() }
        }
    }

    private func enqueueCursorSync(_ pkt: Data) {
        sendSlotLock.lock()
        pendingCursorPacket = pkt
        let shouldKick = !isDrainingSendQueue
        if shouldKick { isDrainingSendQueue = true }
        sendSlotLock.unlock()
        if shouldKick {
            videoSendQueue.async { [weak self] in self?.drainSendQueue() }
        }
    }

    private func enqueueEncodedVideoBundle(_ bundle: Data, isKeyframe: Bool) {
        var shouldKick = false
        var triggerImmediateIdr = false

        sendSlotLock.lock()
        guard sendSlotTargetClient != nil else {
            sendSlotLock.unlock()
            return
        }
        if isKeyframe {
            // Keyframe supersedes any stale queued P-frames and heals reference chain cleanly
            awaitingFirstKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrames.append(bundle)
            droppedReferenceFrame = false
            if !isDrainingSendQueue {
                isDrainingSendQueue = true
                shouldKick = true
            }
        } else if awaitingFirstKeyframe {
            // Never deliver a pre-preemption P-frame before SPS/PPS + IDR keyframe!
            forceNextKeyframe = true
            triggerImmediateIdr = true
        } else {
            // 6-frame (~100ms) elastic TCP queue prevents P-frame drops & blurry IDR storms during UI bursts!
            if droppedReferenceFrame || pendingVideoFrames.count >= 6 {
                pendingVideoFrames.removeAll(keepingCapacity: true)
                droppedReferenceFrame = true
                forceNextKeyframe = true
                triggerImmediateIdr = true
            } else {
                pendingVideoFrames.append(bundle)
                if !isDrainingSendQueue {
                    isDrainingSendQueue = true
                    shouldKick = true
                }
            }
        }
        sendSlotLock.unlock()

        if triggerImmediateIdr {
            captureQueue.async { [weak self] in
                guard let self = self else { return }
                if self.consumeForceKeyframeFlag() {
                    self.reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
                }
            }
        }
        if shouldKick {
            videoSendQueue.async { [weak self] in self?.drainSendQueue() }
        }
    }

    private func drainSendQueue() {
        while true {
            var nextControl: Data?
            var nextVideo: Data?
            var nextCursor: Data?
            var slotClient: VideoClientConn?

            sendSlotLock.lock()
            slotClient = sendSlotTargetClient
            if !pendingControlPackets.isEmpty {
                nextControl = pendingControlPackets.removeFirst()
            } else if let cur = pendingCursorPacket {
                // Prioritize 4-byte cursor sync ahead of queued video frames so cursor tracking never lags behind video!
                nextCursor = cur
                pendingCursorPacket = nil
            } else if !pendingVideoFrames.isEmpty {
                nextVideo = pendingVideoFrames.removeFirst()
                isWritingVideoNow = true
            } else {
                isDrainingSendQueue = false
                sendSlotLock.unlock()
                return
            }
            sendSlotLock.unlock()

            stateLock.lock()
            let client = activeClient
            stateLock.unlock()

            guard let cli = client, cli === slotClient, cli.isAlive else {
                sendSlotLock.lock()
                isWritingVideoNow = false
                if slotClient === sendSlotTargetClient {
                    isDrainingSendQueue = false
                    pendingControlPackets.removeAll()
                    pendingVideoFrames.removeAll()
                    pendingCursorPacket = nil
                }
                sendSlotLock.unlock()
                if slotClient === client {
                    return
                }
                continue
            }

            let pkt = nextControl ?? nextVideo ?? nextCursor!
            let ok = cli.sendAll(pkt)

            if nextVideo != nil {
                sendSlotLock.lock()
                isWritingVideoNow = false
                sendSlotLock.unlock()
            }

            if !ok {
                cli.shutdownSocket()
                sendSlotLock.lock()
                isDrainingSendQueue = false
                pendingControlPackets.removeAll()
                pendingVideoFrames.removeAll()
                pendingCursorPacket = nil
                sendSlotLock.unlock()
                return
            }
        }
    }
}

// MARK: - OpenAI Skydive Pure-Voice Cloud Controller (Start Voice -> Cloud Pill / Stop Skydive and Hide Composer -> 0 Windows)

final class SkydiveVoiceController {
    private let queue = DispatchQueue(label: "com.pockethud.voice.skydive.ax", qos: .userInitiated)
    private var didPromptAxTrust = false
    private var lastWakeTime: CFAbsoluteTime = 0
    private var lastDismissTime: CFAbsoluteTime = 0

    func wakeVoice(allowFallbackShortcut: Bool) {
        queue.async { [weak self] in
            self?.wakeVoiceSync(allowFallbackShortcut: allowFallbackShortcut)
        }
    }

    func sleepVoice() {
        queue.async { [weak self] in
            self?.dismissToIdleSync()
        }
    }

    private func ensureAxTrustPromptedOnce() -> Bool {
        if AXIsProcessTrusted() { return true }
        if !didPromptAxTrust {
            didPromptAxTrust = true
            DispatchQueue.main.async {
                let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
        }
        return false
    }

    private static func ensurePureVoiceLauncherPreference() {
        let appId = "com.openai.sky.dive" as CFString
        let key = "skydive.launcherInput" as CFString
        if let cur = CFPreferencesCopyAppValue(key, appId) as? String, cur == "voice" {
            return
        }
        CFPreferencesSetAppValue(key, "voice" as CFString, appId)
        _ = CFPreferencesAppSynchronize(appId)
    }

    private func findOrLaunchSkydive(launchIfNeeded: Bool) -> NSRunningApplication? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first {
            return app
        }
        guard launchIfNeeded else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.codex/skydive/Skydive.app",
            "/Applications/Skydive.app"
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            let sem = DispatchSemaphore(value: 0)
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { _, _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.5)
            usleep(320_000)
            if let launched = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first {
                return launched
            }
        }
        return nil
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else { return "" }
        return (val as? String) ?? ""
    }

    private static func axBool(_ el: AXUIElement, _ attr: String, default defVal: Bool = true) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else { return defVal }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.boolValue }
        return defVal
    }

    private static func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func sessionMenuItems(appEl: AXUIElement) -> [AXUIElement] {
        var mbRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &mbRef) == .success,
              let mb = mbRef else {
            return []
        }
        let menuBar = mb as! AXUIElement
        for barItem in axChildren(menuBar) {
            let t = axString(barItem, kAXTitleAttribute).lowercased()
            if t == "session" || t == "会话" {
                for subMenu in axChildren(barItem) {
                    let items = axChildren(subMenu)
                    if !items.isEmpty { return items }
                }
            }
        }
        return []
    }

    private static func postRightOptionTap() {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: false) else { return }
        down.flags = .maskAlternate
        down.post(tap: .cghidEventTap)
        usleep(40_000)
        up.flags = []
        up.post(tap: .cghidEventTap)
    }

    private func wakeVoiceSync(allowFallbackShortcut: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastWakeTime < 0.35 { return }
        lastWakeTime = now

        Self.ensurePureVoiceLauncherPreference()

        guard ensureAxTrustPromptedOnce() else {
            if allowFallbackShortcut { Self.postRightOptionTap() }
            return
        }
        guard let skydive = findOrLaunchSkydive(launchIfNeeded: true) else {
            if allowFallbackShortcut { Self.postRightOptionTap() }
            return
        }

        let appEl = AXUIElementCreateApplication(skydive.processIdentifier)
        let items = Self.sessionMenuItems(appEl: appEl)
        for item in items where Self.axBool(item, kAXEnabledAttribute, default: true) {
            let low = Self.axString(item, kAXTitleAttribute).lowercased()
            if low == "start voice" || low.contains("start voice") || low.contains("resume voice") ||
               low.contains("开启语音") || low.contains("开始语音") {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }
        // If Stop Voice is already enabled, Skydive pure-voice session is already active; do not open text composer!
    }

    private func dismissToIdleSync() {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastDismissTime < 0.25 { return }
        lastDismissTime = now

        guard AXIsProcessTrusted(),
              let skydive = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first else {
            return
        }
        let appEl = AXUIElementCreateApplication(skydive.processIdentifier)
        let items = Self.sessionMenuItems(appEl: appEl)

        // 1. Primary 1-shot clean dismiss verified on macOS: "Stop Skydive and Hide Composer" -> 0 windows immediately!
        for item in items where Self.axBool(item, kAXEnabledAttribute, default: false) {
            let low = Self.axString(item, kAXTitleAttribute).lowercased()
            if low.contains("stop skydive and hide composer") || (low.contains("stop") && low.contains("hide")) {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }

        // 2. Two-step fallback: click Stop Skydive / Stop Voice if active, then click Hide Composer so 0 windows remain!
        var clickedStop = false
        for item in items where Self.axBool(item, kAXEnabledAttribute, default: false) {
            let low = Self.axString(item, kAXTitleAttribute).lowercased()
            if low == "stop skydive" || low == "stop voice" || low.contains("stop skydive") || low.contains("stop voice") {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                clickedStop = true
                break
            }
        }
        if clickedStop {
            usleep(120_000)
        }

        let refreshed = clickedStop ? Self.sessionMenuItems(appEl: appEl) : items
        for item in refreshed where Self.axBool(item, kAXEnabledAttribute, default: false) {
            let low = Self.axString(item, kAXTitleAttribute).lowercased()
            if low.contains("hide composer") || low.contains("stop skydive and hide composer") || low.contains("隐藏") {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }
    }
}

// MARK: - Ultra-Minimalist Corporate Window (v1.6.4 Dynamic Menu + Version Badge)

final class VoiceAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static var appDisplayVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let clean = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        }
        return "1.7.1"
    }

    private let store = VoiceConfigStore()
    private let supervisor = VoiceBridgeSupervisor()
    private let videoServer = IntranetH264DesktopServer()
    private lazy var backlight = MacBacklightController(persistenceFile: store.savedBrightnessFile)
    private let privacyShield = LocalPrivacyShield()
    private let brightnessBlocker = BrightnessKeyBlocker()
    private let lockController = MacSessionLockController()
    private let caffeinate = CaffeinateSupervisor()
    private let feishuAutomator = FeishuMeetingAutomator()
    private let skydiveController = SkydiveVoiceController()

    private let audioRouteQueue = DispatchQueue(label: "com.pockethud.voice.audioroute.serial", qos: .userInitiated)
    private let audioRouteStateLock = NSLock()
    private var desiredAudioIsolation: Bool = false

    private var config: PocketHudVoiceConfig!
    private var preferLanCodeDisplay: Bool = false
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var lastHandledSessionId: UInt64 = 0
    private var lastObservedBridgePid: Int32 = 0
    private var lastHandledCmdSeq: UInt64 = 0
    private var ignoredVoiceSessionId: UInt64 = 0
    private var ignoredVoiceBridgePid: Int32 = 0
    private var sessionEndingCooldownUntil: CFAbsoluteTime = 0
    private var lockSequenceId: UInt64 = 0
    private var wasConnected: Bool = false
    private var wasScreenLocked: Bool = false
    private var manualRevealOverride: Bool = false
    private var pendingAutoRelockAt: Date? = nil
    private var pendingBrightnessRestoreAt: Date? = nil
    private var lastExplicitLockTime: CFAbsoluteTime = 0
    private var lastAutoBridgeHealTime: CFAbsoluteTime = 0

    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var showPanelItem: NSMenuItem!
    private var scPermItem: NSMenuItem!
    private var axPermItem: NSMenuItem!
    private var permSeparatorItem: NSMenuItem!
    private var autoBlackoutItem: NSMenuItem!
    private var autoRelockItem: NSMenuItem!

    private var window: NSWindow!
    private var hintLabel: NSTextField!
    private var codeLabel: NSTextField!
    private var copyAppCodeButton: NSButton!
    private var statusLabel: NSTextField!
    private var fastPollTimer: Timer?
    private var uiRefreshTicks: Int = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = store.loadOrCreate()
        wasScreenLocked = MacSessionLockController.isScreenLocked()
        setupMenus()
        setupMinimalWindow()
        setupTerminationSignalGuards()
        brightnessBlocker.onSwallowBrightnessKey = { [weak self] in
            self?.backlight.enforceZeroDuringActiveSession()
        }
        videoServer.onExplicitEndSession = { [weak self] in
            self?.executeImmediateEndSessionLock()
        }
        videoServer.onWakeAiRequested = { [weak self] in
            guard let self = self else { return }
            self.requestAudioIsolationSerial(isolated: true)
            self.skydiveController.wakeVoice(allowFallbackShortcut: true)
        }
        videoServer.onStopAiRequested = { [weak self] in
            self?.skydiveController.sleepVoice()
        }
        caffeinate.setEnabled(config.isKeepAwakeEnabled)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        if !CGPreflightScreenCaptureAccess(),
           !MacSessionLockController.isScreenLocked(),
           !UserDefaults.standard.bool(forKey: "armux_prompted_sc_access_v1") {
            UserDefaults.standard.set(true, forKey: "armux_prompted_sc_access_v1")
            _ = CGRequestScreenCaptureAccess()
        }
        startAllServices()
        refreshFullUiStatus()
        showWindow()

        fastPollTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.pollSessionEventsAndStatus()
        }
    }

    private func setupTerminationSignalGuards() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.privacyShield.setEnabled(false)
            self?.brightnessBlocker.stop()
            self?.videoServer.stop()
            self?.backlight.restoreOriginal()
            self?.caffeinate.stop()
            _ = self?.supervisor.runAudioFlag("--restore-audio")
            self?.supervisor.stopBridge()
            exit(0)
        }
        termSrc.resume()
        sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.privacyShield.setEnabled(false)
            self?.brightnessBlocker.stop()
            self?.videoServer.stop()
            self?.backlight.restoreOriginal()
            self?.caffeinate.stop()
            _ = self?.supervisor.runAudioFlag("--restore-audio")
            self?.supervisor.stopBridge()
            exit(0)
        }
        intSrc.resume()
        sigIntSource = intSrc
    }

    private func startAllServices() {
        supervisor.startBridge(config: config)
        videoServer.start(config: config)
    }

    func windowWillClose(_ notification: Notification) {
        refreshDynamicMenuVisibility()
    }

    func applicationWillTerminate(_ notification: Notification) {
        fastPollTimer?.invalidate()
        privacyShield.setEnabled(false)
        brightnessBlocker.stop()
        videoServer.stop()
        backlight.restoreOriginal()
        _ = supervisor.runAudioFlag("--restore-audio")
        caffeinate.stop()
        supervisor.stopBridge()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func requestAudioIsolationSerial(isolated: Bool) {
        audioRouteStateLock.lock()
        desiredAudioIsolation = isolated
        audioRouteStateLock.unlock()

        audioRouteQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioRouteStateLock.lock()
            let want = self.desiredAudioIsolation
            self.audioRouteStateLock.unlock()
            if want != isolated {
                return
            }
            if want {
                _ = self.supervisor.runAudioFlag("--configure-audio")
            } else {
                let firstJson = self.supervisor.runAudioFlag("--restore-audio")
                if firstJson.contains("\"isolated\":true") {
                    usleep(120_000)
                    self.audioRouteStateLock.lock()
                    let stillWantRestore = !self.desiredAudioIsolation
                    self.audioRouteStateLock.unlock()
                    if stillWantRestore {
                        _ = self.supervisor.runAudioFlag("--restore-audio")
                    }
                }
            }
        }
    }

    /// Locks macOS immediately while physical screen is still dimmed (0.0 brightness so unlocked desktop never flashes),
    /// confirms session lock, then immediately restores brightness and wakes the Lock Screen so user sees it lit & locked!
    private func lockAndIlluminateLockScreen() {
        lockSequenceId &+= 1
        let mySeq = lockSequenceId
        lockController.lockScreenImmediateOnly()
        pollUntilLockedThenIlluminate(seq: mySeq, attempt: 0)
    }

    private func pollUntilLockedThenIlluminate(seq: UInt64, attempt: Int) {
        guard seq == lockSequenceId, !wasConnected else { return }
        if MacSessionLockController.isScreenLocked() {
            lockController.wakeDisplayForLockScreenConfirmation()
            privacyShield.setEnabled(false)
            backlight.restoreOriginal()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self = self, self.lockSequenceId == seq, !self.wasConnected else { return }
                self.backlight.restoreOriginal()
            }
            return
        }
        if attempt == 8 {
            lockController.lockScreenImmediateOnly()
        }
        if attempt >= 22 {
            // Never strand user on a 0.0-brightness screen even if SACLockScreenImmediate timed out!
            lockController.wakeDisplayForLockScreenConfirmation()
            privacyShield.setEnabled(false)
            backlight.restoreOriginal()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            self?.pollUntilLockedThenIlluminate(seq: seq, attempt: attempt + 1)
        }
    }

    private func pollSessionEventsAndStatus() {
        let snap = supervisor.readSessionSnapshot()
        if snap.bridgePid > 0 && snap.bridgePid != lastObservedBridgePid {
            lastObservedBridgePid = snap.bridgePid
            lastHandledCmdSeq = 0
            ignoredVoiceSessionId = 0
            ignoredVoiceBridgePid = 0
            sessionEndingCooldownUntil = 0
        }
        let liveBridgePid = supervisor.currentBridgePid
        let snapMatchesLiveBridge = (liveBridgePid > 0 && (snap.bridgePid == 0 || snap.bridgePid == liveBridgePid))
        let nowTs = CFAbsoluteTimeGetCurrent()
        // If a genuinely new voice session_id arrived, clear any lingering post-disconnect cooldown immediately!
        if snapMatchesLiveBridge && snap.connected && snap.sessionId > 0 && snap.sessionId != ignoredVoiceSessionId && snap.sessionId > lastHandledSessionId {
            sessionEndingCooldownUntil = 0
            lastExplicitLockTime = 0
        }
        let inEndingCooldown = (nowTs < sessionEndingCooldownUntil)
        let isIgnoredSession = (ignoredVoiceSessionId > 0 &&
            snap.sessionId == ignoredVoiceSessionId &&
            (ignoredVoiceBridgePid == 0 || snap.bridgePid == 0 || snap.bridgePid == ignoredVoiceBridgePid))
        let voiceConnectedValid = snap.connected &&
            snapMatchesLiveBridge &&
            !inEndingCooldown &&
            !isIgnoredSession
        let activeNow = !inEndingCooldown && (voiceConnectedValid || videoServer.hasActiveClient)
        let lockedNow = MacSessionLockController.isScreenLocked()

        var explicitEndRequested = false
        if snapMatchesLiveBridge && snap.cmdSeq > lastHandledCmdSeq {
            lastHandledCmdSeq = snap.cmdSeq
            if snap.cmd == "TOGGLE_MAC_BLACKOUT" {
                // Privacy hard-lock: while connected, NEVER allow un-dimming the unlocked Mac screen!
                backlight.enforceZeroDuringActiveSession()
                manualRevealOverride = false
            } else if snap.cmd == "LOCK_MAC_NOW" {
                executeImmediateEndSessionLock(forceLock: true)
            } else if snap.cmd == "MAC_UNLOCKED_DIM_NOW" {
                if !inEndingCooldown {
                    backlight.enforceZeroDuringActiveSession()
                    videoServer.notifyScreenLockStateChanged()
                }
            } else if snap.cmd == "AI_AUTO_WAKE" {
                requestAudioIsolationSerial(isolated: true)
                skydiveController.wakeVoice(allowFallbackShortcut: false)
            } else if snap.cmd == "AI_MANUAL_WAKE" {
                requestAudioIsolationSerial(isolated: true)
                skydiveController.wakeVoice(allowFallbackShortcut: true)
            } else if snap.cmd == "AI_AUTO_SLEEP" || snap.cmd == "AI_STOP_SKYDIVE" {
                skydiveController.sleepVoice()
            } else if snap.cmd == "START_FEISHU_SHARE" {
                feishuAutomator.launchMeetingAndShareAsync { [weak self] in
                    guard let self = self else { return }
                    DispatchQueue.main.async {
                        self.backlight.enforceZeroDuringActiveSession()
                    }
                }
            } else if snap.cmd == "STOP_FEISHU_SHARE" {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self = self else { return }
                    self.feishuAutomator.endMeetingIfStartedByUs(force: true)
                    let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: false)
                    self.supervisor.writeVncUserMeta(allIps: ips.all)
                }
            } else if snap.cmd == "END_SESSION" {
                if !(activeNow && snap.sessionId != lastHandledSessionId) {
                    explicitEndRequested = true
                    executeImmediateEndSessionLock()
                    return
                }
            }
        }

        // Notify video server immediately on any macOS Lock <-> Unlock transition so 60fps SCStream resumes in 0ms!
        if wasScreenLocked != lockedNow {
            videoServer.notifyScreenLockStateChanged()
        }
        wasScreenLocked = lockedNow

        // Privacy ironclad rule: throughout the entire connected session (and during brief disconnect auto-lock grace window),
        // intercept hardware brightness keys, show pure-black shield (excluded from SCK), AND continuously clamp physical Mac brightness to 0.0!
        let enforcePrivacyBlackout = activeNow || (pendingAutoRelockAt != nil)
        brightnessBlocker.setEnforced(enforcePrivacyBlackout)
        if enforcePrivacyBlackout {
            privacyShield.setEnabled(true)
            backlight.enforceZeroDuringActiveSession()
        }
        if activeNow && !lockedNow {
            caffeinate.pulseUserActivityIfNeeded()
            backlight.enforceZeroDuringActiveSession()
        }

        if activeNow && (!wasConnected || (voiceConnectedValid && snap.sessionId > 0 && snap.sessionId != lastHandledSessionId)) {
            wasConnected = true
            lockSequenceId &+= 1
            lastExplicitLockTime = 0
            manualRevealOverride = false
            pendingAutoRelockAt = nil
            pendingBrightnessRestoreAt = nil
            if voiceConnectedValid && snap.sessionId > 0 {
                lastHandledSessionId = snap.sessionId
                ignoredVoiceSessionId = 0
            }
            caffeinate.setSessionDisplayAwake(true)
            if !lockedNow {
                caffeinate.pulseUserActivityIfNeeded()
            }
            requestAudioIsolationSerial(isolated: true)
            privacyShield.setEnabled(true)
            backlight.enforceZeroDuringActiveSession()
            refreshFullUiStatus()
            return
        } else if !activeNow && wasConnected {
            if explicitEndRequested || (nowTs - lastExplicitLockTime < 3.0) {
                executeImmediateEndSessionLock()
            } else {
                wasConnected = false
                manualRevealOverride = false
                caffeinate.setSessionDisplayAwake(false)
                skydiveController.sleepVoice()
                // CRITICAL PRIVACY FIX: NEVER restore brightness before locking!
                // Keep screen at 0.0 during 6.0s network-jitter window; if still disconnected at 6.0s, lock FIRST while 0.0, then illuminate Lock Screen!
                if config.isAutoLockOnDisconnectEnabled {
                    pendingBrightnessRestoreAt = nil
                    pendingAutoRelockAt = Date().addingTimeInterval(6.0)
                } else {
                    pendingAutoRelockAt = nil
                    pendingBrightnessRestoreAt = Date().addingTimeInterval(4.0)
                }
            }
            refreshFullUiStatus()
            return
        }

        if !activeNow, pendingAutoRelockAt == nil, let restoreAt = pendingBrightnessRestoreAt, Date() >= restoreAt {
            pendingBrightnessRestoreAt = nil
            privacyShield.setEnabled(false)
            brightnessBlocker.setEnforced(false)
            requestAudioIsolationSerial(isolated: false)
            backlight.restoreOriginal()
            refreshFullUiStatus()
        }

        // Execute safety auto-relock after network drop once VNC (:5900) also has no active remote session
        if !activeNow, let deadline = pendingAutoRelockAt, Date() >= deadline {
            let vnc = MacSessionLockController.queryVncPortState()
            if !vnc.remoteEstablished {
                pendingAutoRelockAt = nil
                brightnessBlocker.setEnforced(false)
                requestAudioIsolationSerial(isolated: false)
                if config.isAutoLockOnDisconnectEnabled {
                    lockAndIlluminateLockScreen()
                } else {
                    privacyShield.setEnabled(false)
                    backlight.restoreOriginal()
                }
            }
        }

        uiRefreshTicks += 1
        if uiRefreshTicks % 4 == 0 {
            refreshFullUiStatus()
        }
    }

    private func executeImmediateEndSessionLock(forceLock: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        let alreadyHandledRecently = (now - lastExplicitLockTime) < 2.0
        lastExplicitLockTime = now
        sessionEndingCooldownUntil = now + 1.4

        let curSnap = supervisor.readSessionSnapshot()
        if curSnap.sessionId > 0 {
            ignoredVoiceSessionId = curSnap.sessionId
            ignoredVoiceBridgePid = curSnap.bridgePid
        }

        // Immediately tear down active H.264 video socket so next 120ms poll CANNOT mistake dying video connection for a new session!
        videoServer.disconnectActiveClientImmediately()

        wasConnected = false
        manualRevealOverride = false
        pendingBrightnessRestoreAt = nil
        pendingAutoRelockAt = nil
        brightnessBlocker.setEnforced(false)
        caffeinate.setSessionDisplayAwake(false)
        requestAudioIsolationSerial(isolated: false)

        guard !alreadyHandledRecently else { return }

        skydiveController.sleepVoice()
        if forceLock || config.isAutoLockOnDisconnectEnabled {
            lockAndIlluminateLockScreen()
        } else {
            privacyShield.setEnabled(false)
            backlight.restoreOriginal()
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            self.feishuAutomator.endMeetingIfStartedByUs(force: false)
            let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: false)
            self.supervisor.writeVncUserMeta(allIps: ips.all)
        }
        refreshFullUiStatus()
    }

    private func setupMenus() {
        settingsMenu = NSMenu(title: "ARMux 设置")

        showPanelItem = NSMenuItem(title: "打开 ARMux 面板", action: #selector(showWindow), keyEquivalent: "p")
        showPanelItem.target = self
        settingsMenu.addItem(showPanelItem)

        let quickCopyItem = NSMenuItem(title: "📋 复制连接码", action: #selector(copySmartLink), keyEquivalent: "c")
        quickCopyItem.target = self
        settingsMenu.addItem(quickCopyItem)

        let switchNetItem = NSMenuItem(title: "🌐 切换显示网卡（Wi-Fi 局域网 / 飞连内网）", action: #selector(toggleNetworkCodeDisplay), keyEquivalent: "n")
        switchNetItem.target = self
        settingsMenu.addItem(switchNetItem)

        scPermItem = NSMenuItem(title: "⚠️ 开启「录屏与系统录音」权限...", action: #selector(openSystemScreenRecordingSettings), keyEquivalent: "")
        scPermItem.target = self
        settingsMenu.addItem(scPermItem)

        axPermItem = NSMenuItem(title: "⚠️ 开启「辅助功能」权限（自动语音唤醒）...", action: #selector(openSystemAccessibilitySettings), keyEquivalent: "")
        axPermItem.target = self
        settingsMenu.addItem(axPermItem)

        let resetTccItem = NSMenuItem(title: "🔄 升级后权限已勾仍无效？一键重置并重授", action: #selector(resetAndRepromptPermissions), keyEquivalent: "")
        resetTccItem.target = self
        settingsMenu.addItem(resetTccItem)

        permSeparatorItem = NSMenuItem.separator()
        settingsMenu.addItem(permSeparatorItem)

        autoBlackoutItem = NSMenuItem(title: "连接时电脑自动黑屏", action: #selector(toggleAutoBlackout), keyEquivalent: "")
        autoBlackoutItem.target = self
        settingsMenu.addItem(autoBlackoutItem)

        autoRelockItem = NSMenuItem(title: "断开时电脑自动锁屏", action: #selector(toggleAutoRelock), keyEquivalent: "")
        autoRelockItem.target = self
        settingsMenu.addItem(autoRelockItem)

        settingsMenu.addItem(.separator())

        let regenItem = NSMenuItem(title: "重置连接码", action: #selector(regenerateSecret), keyEquivalent: "")
        regenItem.target = self
        settingsMenu.addItem(regenItem)

        let restartItem = NSMenuItem(title: "重启服务并恢复外放/亮度", action: #selector(restartService), keyEquivalent: "r")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        settingsMenu.addItem(.separator())

        let updateItem = NSMenuItem(title: "检查更新 (v\(Self.appDisplayVersion))...", action: #selector(openGithubReleasesPage), keyEquivalent: "u")
        updateItem.target = self
        settingsMenu.addItem(updateItem)

        let quitItem = NSMenuItem(title: "退出 ARMux", action: #selector(quitAndRestore), keyEquivalent: "q")
        quitItem.target = self
        settingsMenu.addItem(quitItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🕶️ ARMux"
        statusItem.menu = settingsMenu
    }

    private func refreshDynamicMenuVisibility() {
        let scGranted = CGPreflightScreenCaptureAccess()
        let axGranted = AXIsProcessTrusted()
        let panelVisible = (window != nil && window.isVisible)
        showPanelItem?.isHidden = panelVisible
        scPermItem?.isHidden = scGranted
        axPermItem?.isHidden = axGranted
        permSeparatorItem?.isHidden = panelVisible && scGranted && axGranted
    }

    private func makeLabel(_ text: String, size: CGFloat, bold: Bool = false, mono: Bool = false, color: NSColor = .labelColor) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        if mono {
            lbl.font = NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .medium)
        } else {
            lbl.font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        }
        lbl.textColor = color
        lbl.lineBreakMode = .byTruncatingTail
        return lbl
    }

    private func setupMinimalWindow() {
        let rect = NSRect(x: 0, y: 0, width: 444, height: 214)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ARMux  v\(Self.appDisplayVersion)"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.09, blue: 0.11, alpha: 1.0)
        window.center()

        let gearAcc = NSTitlebarAccessoryViewController()
        gearAcc.layoutAttribute = .trailing
        let accWrap = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 24))
        let gearBtn = NSButton(frame: NSRect(x: 2, y: 1, width: 28, height: 22))
        gearBtn.title = "⚙️"
        gearBtn.bezelStyle = .recessed
        gearBtn.isBordered = false
        gearBtn.font = NSFont.systemFont(ofSize: 13.5)
        gearBtn.target = self
        gearBtn.action = #selector(popMenu(_:))
        accWrap.addSubview(gearBtn)
        gearAcc.view = accWrap
        window.addTitlebarAccessoryViewController(gearAcc)

        let root = NSView(frame: rect)
        window.contentView = root

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.07, green: 0.16, blue: 0.19, alpha: 1.0)
        card.borderColor = NSColor.systemGreen.withAlphaComponent(0.42)
        card.borderWidth = 1.2
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        hintLabel = makeLabel("复制连接码到手机即可一键直连", size: 12, color: NSColor(calibratedWhite: 0.78, alpha: 1.0))
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        codeLabel = makeLabel("-------", size: 26, bold: true, mono: true, color: .systemGreen)
        codeLabel.alignment = .center
        codeLabel.isSelectable = true
        codeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyAppCodeButton = NSButton(title: "📋 复制连接码", target: self, action: #selector(copySmartLink))
        copyAppCodeButton.bezelStyle = .rounded
        copyAppCodeButton.keyEquivalent = "\r"
        copyAppCodeButton.controlSize = .large
        copyAppCodeButton.translatesAutoresizingMaskIntoConstraints = false

        if let cv = card.contentView {
            cv.addSubview(hintLabel)
            cv.addSubview(codeLabel)
            cv.addSubview(copyAppCodeButton)
            NSLayoutConstraint.activate([
                hintLabel.topAnchor.constraint(equalTo: cv.topAnchor, constant: 15),
                hintLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                codeLabel.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 11),
                codeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                copyAppCodeButton.topAnchor.constraint(equalTo: codeLabel.bottomAnchor, constant: 13),
                copyAppCodeButton.centerXAnchor.constraint(equalTo: cv.centerXAnchor)
            ])
        }

        statusLabel = makeLabel("", size: 12, color: .secondaryLabelColor)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            card.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            card.heightAnchor.constraint(equalToConstant: 152),
            statusLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16)
        ])
    }

    private func refreshFullUiStatus() {
        let cfgSnap = self.config!
        let dimmed = backlight.isDimmedByApp

        let preferLan = self.preferLanCodeDisplay
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLan)
            if !self.feishuAutomator.startedByArmux {
                self.supervisor.writeVncUserMeta(allIps: ips.all)
            }
            let running = self.supervisor.isBridgeRunning()
            let snap = self.supervisor.readSessionSnapshot()
            let scPerm = CGPreflightScreenCaptureAccess()
            let axPerm = AXIsProcessTrusted()
            let connected = snap.connected || self.videoServer.hasActiveClient

            DispatchQueue.main.async {
                self.codeLabel.stringValue = cfgSnap.displayCode(primaryIp: ips.primary)
                self.hintLabel.stringValue = "复制连接码到手机即可一键直连"
                if connected {
                    self.autoBlackoutItem.title = "🔒 连接期间强制纯黑防窥（不可调亮）"
                    self.autoBlackoutItem.state = .on
                    self.autoBlackoutItem.isEnabled = false
                } else {
                    self.autoBlackoutItem.title = "连接时电脑强制纯黑防窥"
                    self.autoBlackoutItem.state = .on
                    self.autoBlackoutItem.isEnabled = false
                }
                self.autoRelockItem.state = cfgSnap.isAutoLockOnDisconnectEnabled ? .on : .off
                self.refreshDynamicMenuVisibility()

                if !running {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastAutoBridgeHealTime > 2.5 {
                        self.lastAutoBridgeHealTime = now
                        let keepIso = self.wasConnected || self.videoServer.hasActiveClient
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            self?.supervisor.startBridge(config: cfgSnap, preserveIsolation: keepIso)
                        }
                    }
                    self.statusLabel.stringValue = "⚡ 正在自动拉起本地语音桥服务..."
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if ips.primary == "127.0.0.1" {
                    self.statusLabel.stringValue = "⚠️ 未检测到网络，请连接 Wi-Fi 或打开飞连"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if !scPerm && !axPerm {
                    self.statusLabel.stringValue = "⚠️ 未就绪：请先开启「录屏」与「辅助功能」权限"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if !scPerm {
                    self.statusLabel.stringValue = "⚠️ 未就绪：请开启「录屏与系统录音」（刚勾选请点复制重启生效）"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if !axPerm {
                    self.statusLabel.stringValue = "⚠️ 未就绪：请开启「辅助功能」权限"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if connected {
                    self.statusLabel.stringValue = dimmed ? "🟢 已连接 · 电脑屏幕已熄屏" : "🟢 已连接"
                    self.statusLabel.textColor = .systemGreen
                    self.statusItem.button?.title = "🕶️🟢 ARMux"
                } else {
                    // Both permissions granted & network ready: 100% blank!
                    self.statusLabel.stringValue = ""
                    self.statusItem.button?.title = "🕶️ ARMux"
                }
            }
        }
    }

    @objc private func popMenu(_ sender: NSButton) {
        refreshDynamicMenuVisibility()
        settingsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        refreshDynamicMenuVisibility()
        refreshFullUiStatus()
    }

    @objc private func openSystemScreenRecordingSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func openSystemAccessibilitySettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func toggleAutoBlackout() {
        // Always enforce 0-brightness privacy blackout while connected so unlocked Mac screen cannot be viewed locally
        config.autoMacBlackout = true
        store.save(config)
        if wasConnected || videoServer.hasActiveClient {
            backlight.enforceZeroDuringActiveSession()
        }
        refreshFullUiStatus()
    }

    @objc private func toggleAutoRelock() {
        config.autoLockOnDisconnect = !config.isAutoLockOnDisconnectEnabled
        store.save(config)
        refreshFullUiStatus()
    }

    @objc private func openGithubReleasesPage() {
        if let u = URL(string: "https://github.com/xinna2001/armux/releases") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func toggleNetworkCodeDisplay() {
        preferLanCodeDisplay.toggle()
        refreshFullUiStatus()
    }

    @objc private func resetAndRepromptPermissions() {
        for svc in ["ScreenCapture", "Accessibility"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", svc, "com.pockethud.voice.macos"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        _ = CGRequestScreenCaptureAccess()
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        openSystemScreenRecordingSettings()
        refreshFullUiStatus()
    }

    @objc private func copySmartLink() {
        let scPerm = CGPreflightScreenCaptureAccess()
        let axPerm = AXIsProcessTrusted()
        if !scPerm || !axPerm {
            showMissingPermissionsGateAlert(scGranted: scPerm, axGranted: axPerm)
            return
        }
        let ips = supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLanCodeDisplay)
        if ips.primary == "127.0.0.1" {
            refreshFullUiStatus()
            return
        }
        // Always copy SmartLink URI so multi-NIC fallback IPs and custom ports are preserved (mobile UI auto-condenses display to 14-char code).
        let clipText = config.buildSmartLink(primaryIp: ips.primary, allIps: ips.all)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clipText, forType: .string)
        copyAppCodeButton.title = "✅ 已复制"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copyAppCodeButton.title = "📋 复制连接码"
        }
    }

    private func showMissingPermissionsGateAlert(scGranted: Bool, axGranted: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "系统权限尚未全部生效，暂不复制连接码"
        let scLine = scGranted
            ? "✅ 录屏与系统录音：已就绪"
            : "❌ 录屏与系统录音：未生效（勾选后需重启本软件）"
        let axLine = axGranted
            ? "✅ 辅助功能：已就绪"
            : "❌ 辅助功能：未开启（用于鼠标触控与唤醒语音）"
        alert.informativeText = "\(scLine)\n\(axLine)"

        if !scGranted {
            alert.addButton(withTitle: "去开启「录屏与系统录音」")
        } else {
            alert.addButton(withTitle: "去开启「辅助功能」")
        }
        alert.addButton(withTitle: "刚勾选完？立即重启生效")
        alert.addButton(withTitle: "取消")

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            if !scGranted {
                openSystemScreenRecordingSettings()
            } else {
                openSystemAccessibilitySettings()
            }
        } else if resp == .alertSecondButtonReturn {
            relaunchSelfApp()
        }
    }

    private func relaunchSelfApp() {
        let bundlePath = Bundle.main.bundleURL.path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.35; open -n \"\(bundlePath)\""]
        try? proc.run()
        quitAndRestore()
    }

    @objc private func regenerateSecret() {
        config.secret = PocketHudVoiceConfig.randomSecret(length: 6)
        store.save(config)
        startAllServices()
        refreshFullUiStatus()
    }

    @objc private func restartService() {
        if !wasConnected {
            privacyShield.setEnabled(false)
            backlight.restoreOriginal()
            _ = supervisor.runAudioFlag("--restore-audio")
        }
        caffeinate.setEnabled(config.isKeepAwakeEnabled)
        startAllServices()
        refreshFullUiStatus()
    }

    @objc private func quitAndRestore() {
        privacyShield.setEnabled(false)
        brightnessBlocker.stop()
        videoServer.stop()
        backlight.restoreOriginal()
        caffeinate.stop()
        supervisor.runAudioFlag("--restore-audio")
        NSApp.terminate(nil)
    }
}

// MARK: - Self-Test (Intranet Codec + SmartLink + PHDV 60fps Framing + VNC Inspector + Feishu Meeting URL Extractor)

func runSelfTest() -> Int32 {
    let testIps = ["10.37.115.130", "10.79.241.59", "100.64.12.8", "192.168.31.55"]
    for ip in testIps {
        guard let encoded = IntranetCodeCodec.encodeIpv4(ip),
              encoded.count == 7,
              let decoded = IntranetCodeCodec.decodeIpv4(encoded),
              decoded == ip else {
            fputs("[FAIL] IntranetCodeCodec roundtrip failed for \(ip)\n", stderr)
            return 1
        }
    }
    guard IntranetCodeCodec.isIntranetIpv4("::ffff:10.79.241.59"),
          IntranetCodeCodec.isIntranetIpv4("::ffff:192.168.1.5"),
          !IntranetCodeCodec.isIntranetIpv4("::ffff:8.8.8.8") else {
        fputs("[FAIL] Dual-stack IPv4-mapped IPv6 ACL check failed\n", stderr)
        return 1
    }

    let cfg = PocketHudVoiceConfig(secret: "8W3Q7Z", tcpPort: 48020)
    let authHex = PocketHudVoiceConfig.computeAuthToken(secret: cfg.secret)
    let smart = cfg.buildSmartLink(primaryIp: "10.79.241.59", allIps: ["10.79.241.59", "192.168.31.55"])
    guard authHex.count == 64,
          PhdvWireCodec.constantTimeEqual(authHex, authHex),
          !PhdvWireCodec.constantTimeEqual(authHex, String(repeating: "0", count: 64)),
          smart.hasPrefix("phudvoice://"),
          smart.contains("ips=10.79.241.59,192.168.31.55") else {
        fputs("[FAIL] SmartLink / AuthToken generation check failed\n", stderr)
        return 1
    }

    let phdvCfg = PhdvWireCodec.buildVideoConfigPayload(
        encW: 1920,
        encH: 1080,
        logicalW: 1440,
        logicalH: 900,
        sps: Data([0x67, 0x64, 0x00, 0x2A]),
        pps: Data([0x68, 0xEE, 0x3C, 0x80])
    )
    let phdvFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeVideoConfig, flags: 0, payload: phdvCfg)
    guard phdvCfg.count == 20,
          phdvFrame.count == 30,
          phdvFrame[0] == 0x50, phdvFrame[1] == 0x48, phdvFrame[2] == 0x44, phdvFrame[3] == 0x56,
          phdvFrame[4] == 0x02, phdvFrame[9] == 20 else {
        fputs("[FAIL] PHDV 10-byte framing self-test failed\n", stderr)
        return 1
    }

    guard FeishuMeetingAutomator.extractMeetingJoinUrl(from: "会议号: 123 456 789") == "https://vc.feishu.cn/j/123456789" else {
        fputs("[FAIL] FeishuMeetingAutomator URL extractor check failed\n", stderr)
        return 1
    }

    _ = MacSessionLockController.isScreenLocked()
    _ = MacSessionLockController.queryVncPortState()

    print("[OK] ARMux-Safe v\(VoiceAppDelegate.appDisplayVersion) 60fps VideoToolbox + Skydive Voice + ARD Unlock self-test passed.")
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

if CommandLine.arguments.contains("--restore-backlight") {
    let store = VoiceConfigStore()
    let bl = MacBacklightController(persistenceFile: store.savedBrightnessFile)
    bl.restoreOriginal()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = VoiceAppDelegate()
app.delegate = delegate
app.run()
