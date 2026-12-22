import ApplicationServices
import Cocoa
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Network
import Security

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
    var httpsPort: Int?
    var autoMacBlackout: Bool?
    var autoLockOnDisconnect: Bool?
    var keepAwakeCaffeinate: Bool?

    var effectiveHttpsPort: Int { httpsPort ?? 48443 }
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
            httpsPort: 48443,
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

    func buildIphoneWebLink(primaryIp: String) -> String {
        let ip = (primaryIp.isEmpty || primaryIp == "127.0.0.1") ? "127.0.0.1" : primaryIp
        return "https://\(ip):\(effectiveHttpsPort)/#\(secret.uppercased())"
    }
}

final class VoiceConfigStore {
    let dir: URL
    let file: URL
    let tlsDir: URL
    let savedBrightnessFile: URL

    init(baseDir: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.dir = baseDir ?? home.appendingPathComponent(".pockethud-voice", isDirectory: true)
        self.file = self.dir.appendingPathComponent("config.json")
        self.tlsDir = self.dir.appendingPathComponent("tls", isDirectory: true)
        self.savedBrightnessFile = self.dir.appendingPathComponent("saved_brightness.txt")
    }

    func loadOrCreate() -> PocketHudVoiceConfig {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: file),
           var cfg = try? JSONDecoder().decode(PocketHudVoiceConfig.self, from: data),
           cfg.secret.count >= 4 {
            cfg.secret = cfg.secret.uppercased()
            if cfg.tcpPort <= 0 { cfg.tcpPort = 48020 }
            if cfg.httpsPort == nil || (cfg.httpsPort ?? 0) <= 0 { cfg.httpsPort = 48443 }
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

    private func readCurrentBrightness() -> Float? {
        guard let g = getFn else { return nil }
        var val: Float = 0.0
        let rc = g(CGMainDisplayID(), &val)
        return rc == 0 ? val : nil
    }

    @discardableResult
    private func writeHardwareBrightness(_ value: Float) -> Bool {
        guard let s = setFn else { return false }
        let clamped = max(0.0, min(1.0, value))
        return s(CGMainDisplayID(), clamped) == 0
    }

    private func recoverIfCrashedWhileDimmed() {
        guard let raw = try? String(contentsOf: persistenceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let prev = Float(raw), prev > 0.02 else {
            return
        }
        savedBrightness = prev
        if let cur = readCurrentBrightness(), cur < 0.02 {
            _ = writeHardwareBrightness(prev)
        }
        try? FileManager.default.removeItem(at: persistenceFile)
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

    func lockScreenAndSleepDisplay() {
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

// MARK: - Network Keep-Awake Supervisor (/usr/bin/caffeinate -i -s)
// Keeps Seal VPN + TCP :5900 VNC + TCP :48020 Voice online 24/7 even when Mac is securely locked via Ctrl+Cmd+Q!

final class CaffeinateSupervisor {
    private var proc: Process?

    var isRunning: Bool {
        return proc?.isRunning == true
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
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-d", "-i", "-s"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        proc = p
    }

    func stop() {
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

// MARK: - Built-in Zero-Sign iPhone HTTPS + WSS Full-Duplex Gateway (:48443 <-> 127.0.0.1:48020)

final class HttpsVoiceGateway {
    private let lock = NSLock()
    private var listener: NWListener?
    private var expectedAuthHex: String = ""
    private var backendTcpPort: Int = 48020
    private var certPemData: Data = Data()
    private(set) var boundPort: Int = 0
    private var _activeWebClients: Int = 0

    var hasActiveWebClient: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _activeWebClients > 0
    }

    func updateCredentials(secret: String, backendTcpPort: Int) {
        lock.lock()
        self.expectedAuthHex = PocketHudVoiceConfig.computeAuthToken(secret: secret).lowercased()
        self.backendTcpPort = backendTcpPort
        lock.unlock()
    }

    private func adjustClientCount(_ delta: Int) {
        lock.lock()
        _activeWebClients = max(0, _activeWebClients + delta)
        lock.unlock()
    }

    private static func generateSelfSignedIdentity(tlsDir: URL, sanIps: [String]) -> (SecIdentity, Data)? {
        try? FileManager.default.createDirectory(at: tlsDir, withIntermediateDirectories: true)
        let keyFile = tlsDir.appendingPathComponent("server.key")
        let certFile = tlsDir.appendingPathComponent("server.crt")
        let p12File = tlsDir.appendingPathComponent("server.p12")
        let cnfFile = tlsDir.appendingPathComponent("openssl.cnf")
        let p12Pass = "phudlocaltls"

        var altLines = ["DNS.1 = localhost", "IP.1 = 127.0.0.1"]
        var ipIdx = 2
        for ip in sanIps where !ip.isEmpty && ip != "127.0.0.1" && !ip.contains(":") {
            altLines.append("IP.\(ipIdx) = \(ip)")
            ipIdx += 1
        }
        let cnf = """
        [req]
        distinguished_name = req_dn
        x509_extensions = v3_req
        prompt = no

        [req_dn]
        CN = PocketHUD Voice Intranet

        [v3_req]
        basicConstraints = CA:TRUE
        keyUsage = digitalSignature, keyEncipherment, keyCertSign
        extendedKeyUsage = serverAuth
        subjectAltName = @alt_names

        [alt_names]
        \(altLines.joined(separator: "\n"))
        """
        try? cnf.write(to: cnfFile, atomically: true, encoding: .utf8)

        let reqProc = Process()
        reqProc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        reqProc.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyFile.path,
            "-out", certFile.path,
            "-days", "3650",
            "-config", cnfFile.path,
            "-extensions", "v3_req"
        ]
        reqProc.standardOutput = FileHandle.nullDevice
        reqProc.standardError = FileHandle.nullDevice
        try? reqProc.run()
        reqProc.waitUntilExit()

        let p12Proc = Process()
        p12Proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p12Proc.arguments = [
            "pkcs12", "-export",
            "-out", p12File.path,
            "-inkey", keyFile.path,
            "-in", certFile.path,
            "-passout", "pass:\(p12Pass)"
        ]
        p12Proc.standardOutput = FileHandle.nullDevice
        p12Proc.standardError = FileHandle.nullDevice
        try? p12Proc.run()
        p12Proc.waitUntilExit()

        guard let p12Data = try? Data(contentsOf: p12File),
               let certPem = try? Data(contentsOf: certFile) else {
            return nil
        }

        let options: [String: Any] = [kSecImportExportPassphrase as String: p12Pass]
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let first = arr.first,
              let identRef = first[kSecImportItemIdentity as String] else {
            return nil
        }
        let identity = identRef as! SecIdentity
        return (identity, certPem)
    }

    func start(port: UInt16, tlsDir: URL, sanIps: [String]) -> Bool {
        stop()
        guard let (identity, certPem) = Self.generateSelfSignedIdentity(tlsDir: tlsDir, sanIps: sanIps),
              let secIdent = sec_identity_create(identity) else {
            return false
        }
        self.certPemData = certPem

        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, secIdent)
        sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? 48443)
        guard let lst = try? NWListener(using: params, on: nwPort) else {
            return false
        }

        let readySem = DispatchSemaphore(value: 0)
        var startedOk = false

        lst.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let p = lst.port?.rawValue {
                    self?.boundPort = Int(p)
                }
                startedOk = true
                readySem.signal()
            case .failed, .cancelled:
                readySem.signal()
            default:
                break
            }
        }

        lst.newConnectionHandler = { [weak self] conn in
            self?.handleIncomingConnection(conn)
        }

        self.listener = lst
        lst.start(queue: DispatchQueue.global(qos: .userInitiated))
        _ = readySem.wait(timeout: .now() + 4.0)
        return startedOk
    }

    func stop() {
        listener?.cancel()
        listener = nil
        boundPort = 0
    }

    private func handleIncomingConnection(_ conn: NWConnection) {
        if case let .hostPort(host, _) = conn.endpoint {
            let hostStr = "\(host)"
            if !IntranetCodeCodec.isIntranetIpv4(hostStr) {
                conn.cancel()
                return
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .userInitiated))
        readHttpHeader(conn: conn, accumulated: Data())
    }

    private func readHttpHeader(conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = accumulated
            if let d = data, !d.isEmpty { buf.append(d) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buf.subdata(in: 0..<range.lowerBound)
                let leftover = buf.subdata(in: range.upperBound..<buf.count)
                self.routeHttpRequest(conn: conn, headerData: headerData, leftover: leftover)
                return
            }
            if isComplete || buf.count > 16384 {
                conn.cancel()
                return
            }
            self.readHttpHeader(conn: conn, accumulated: buf)
        }
    }

    private func routeHttpRequest(conn: NWConnection, headerData: Data, leftover: Data) {
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            conn.cancel()
            return
        }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { conn.cancel(); return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        if rawTarget.hasPrefix("/ws") {
            handleWebSocketUpgrade(conn: conn, rawTarget: rawTarget, headers: headers, leftover: leftover)
            return
        }

        if rawTarget.hasPrefix("/ca.pem") {
            sendSimpleHttp(conn: conn, status: "200 OK", contentType: "application/x-x509-ca-cert", body: certPemData)
            return
        }

        let html = Self.iphoneWebAppHtml.data(using: .utf8) ?? Data()
        sendSimpleHttp(conn: conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: html)
    }

    private func sendSimpleHttp(conn: NWConnection, status: String, contentType: String, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func handleWebSocketUpgrade(conn: NWConnection, rawTarget: String, headers: [String: String], leftover: Data) {
        guard let wsKey = headers["sec-websocket-key"], !wsKey.isEmpty else {
            sendSimpleHttp(conn: conn, status: "400 Bad Request", contentType: "text/plain", body: Data("Missing Sec-WebSocket-Key".utf8))
            return
        }

        var token = ""
        if let comps = URLComponents(string: "https://localhost" + rawTarget),
           let items = comps.queryItems {
            token = (items.first(where: { $0.name == "token" })?.value ?? "").lowercased()
        }

        lock.lock()
        let expected = self.expectedAuthHex
        let tcpPort = self.backendTcpPort
        lock.unlock()

        guard !expected.isEmpty, Self.constantTimeEq(expected, token) else {
            sendSimpleHttp(conn: conn, status: "403 Forbidden", contentType: "text/plain", body: Data("Invalid token".utf8))
            return
        }

        guard let backendFd = connectLocalBackend(port: tcpPort, authHex: expected) else {
            sendSimpleHttp(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data("Voice bridge unavailable".utf8))
            return
        }

        let magic = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let sha1Digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let acceptVal = Data(sha1Digest).base64EncodedString()
        let upgradeResp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptVal)\r\n\r\n"

        conn.send(content: Data(upgradeResp.utf8), completion: .contentProcessed { [weak self] err in
            guard let self = self else { close(backendFd); conn.cancel(); return }
            if err != nil { close(backendFd); conn.cancel(); return }
            self.startWsBridgeLoops(conn: conn, backendFd: backendFd, initialBuffer: leftover)
        })
    }

    private func connectLocalBackend(port: Int, authHex: String) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { close(fd); return nil }

        let authLine = Array("AUTH \(authHex)\n".utf8)
        let sentOk = authLine.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, authLine.count, 0) == authLine.count
        }
        guard sentOk else { close(fd); return nil }

        var resp = [UInt8]()
        var ch: UInt8 = 0
        for _ in 0..<64 {
            let n = recv(fd, &ch, 1, 0)
            if n <= 0 { break }
            if ch == 10 { break }
            if ch != 13 { resp.append(ch) }
        }
        let line = String(bytes: resp, encoding: .utf8) ?? ""
        guard line.hasPrefix("OK PHV1") else {
            close(fd)
            return nil
        }

        var streamTv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &streamTv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func startWsBridgeLoops(conn: NWConnection, backendFd: Int32, initialBuffer: Data) {
        adjustClientCount(1)
        let closedLock = NSLock()
        var isClosed = false

        let cleanup: () -> Void = { [weak self] in
            closedLock.lock()
            let already = isClosed
            isClosed = true
            closedLock.unlock()
            if !already {
                shutdown(backendFd, SHUT_RDWR)
                close(backendFd)
                conn.cancel()
                self?.adjustClientCount(-1)
            }
        }

        DispatchQueue.global(qos: .userInteractive).async {
            var hdr = [UInt8](repeating: 0, count: 8)
            var payload = [UInt8](repeating: 0, count: 4096)
            while true {
                if !Self.recvExact(fd: backendFd, buf: &hdr, count: 8) { break }
                guard hdr[0] == 0x50, hdr[1] == 0x48, hdr[2] == 0x56, hdr[3] == 0x31 else { break }
                let plen = (Int(hdr[6]) << 8) | Int(hdr[7])
                if plen < 0 || plen > payload.count { break }
                if plen > 0 && !Self.recvExact(fd: backendFd, buf: &payload, count: plen) { break }

                let totalLen = 8 + plen
                var wsFrame = Data(capacity: totalLen + 4)
                wsFrame.append(0x82)
                if totalLen < 126 {
                    wsFrame.append(UInt8(totalLen))
                } else {
                    wsFrame.append(126)
                    wsFrame.append(UInt8((totalLen >> 8) & 0xFF))
                    wsFrame.append(UInt8(totalLen & 0xFF))
                }
                wsFrame.append(contentsOf: hdr)
                if plen > 0 {
                    wsFrame.append(contentsOf: payload[0..<plen])
                }
                conn.send(content: wsFrame, completion: .contentProcessed { sendErr in
                    if sendErr != nil { cleanup() }
                })
            }
            cleanup()
        }

        func pumpWsIncoming(_ carry: Data) {
            var buf = carry
            while let parsed = Self.parseOneWsFrame(&buf) {
                if parsed.opcode == 0x08 {
                    cleanup()
                    return
                } else if parsed.opcode == 0x09 {
                    var pong = Data([0x8A, UInt8(min(parsed.payload.count, 125))])
                    pong.append(parsed.payload.prefix(125))
                    conn.send(content: pong, completion: .contentProcessed { _ in })
                } else if parsed.opcode == 0x02 && !parsed.payload.isEmpty {
                    let ok = parsed.payload.withUnsafeBytes { rawPtr -> Bool in
                        guard let base = rawPtr.baseAddress else { return false }
                        return Self.sendExact(fd: backendFd, base: base, count: parsed.payload.count)
                    }
                    if !ok { cleanup(); return }
                }
            }
            conn.receive(minimumIncompleteLength: 2, maximumLength: 8192) { data, _, isComplete, err in
                if err != nil { cleanup(); return }
                if let d = data, !d.isEmpty {
                    buf.append(d)
                    pumpWsIncoming(buf)
                } else if isComplete {
                    cleanup()
                } else {
                    pumpWsIncoming(buf)
                }
            }
        }

        pumpWsIncoming(initialBuffer)
    }

    private static func parseOneWsFrame(_ buffer: inout Data) -> (opcode: UInt8, payload: Data)? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        let opcode = bytes[0] & 0x0F
        let masked = (bytes[1] & 0x80) != 0
        var len = Int(bytes[1] & 0x7F)
        var idx = 2
        if len == 126 {
            guard bytes.count >= 4 else { return nil }
            len = (Int(bytes[2]) << 8) | Int(bytes[3])
            idx = 4
        } else if len == 127 {
            guard bytes.count >= 10 else { return nil }
            var l64 = 0
            for k in 2..<10 { l64 = (l64 << 8) | Int(bytes[k]) }
            len = l64
            idx = 10
        }
        if len < 0 || len > 65536 { return nil }
        var maskKey = [UInt8](repeating: 0, count: 4)
        if masked {
            guard bytes.count >= idx + 4 else { return nil }
            maskKey = Array(bytes[idx..<(idx + 4)])
            idx += 4
        }
        guard bytes.count >= idx + len else { return nil }
        var out = [UInt8](repeating: 0, count: len)
        if masked {
            for i in 0..<len {
                out[i] = bytes[idx + i] ^ maskKey[i & 3]
            }
        } else if len > 0 {
            out = Array(bytes[idx..<(idx + len)])
        }
        buffer.removeFirst(idx + len)
        return (opcode, Data(out))
    }

    private static func recvExact(fd: Int32, buf: inout [UInt8], count: Int) -> Bool {
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { ptr in
                recv(fd, ptr.baseAddress!.advanced(by: off), count - off, 0)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            off += n
        }
        return true
    }

    private static func sendExact(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var off = 0
        while off < count {
            let n = send(fd, base.advanced(by: off), count - off, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            off += n
        }
        return true
    }

    private static func constantTimeEq(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count && !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    static let iphoneWebAppHtml: String = """
    <!DOCTYPE html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
    <meta name="theme-color" content="#000000">
    <title>ARMux v1.6.1</title>
    <style>
      * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; user-select: none; -webkit-user-select: none; }
      html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #061217; color: #fff; font-family: -apple-system, BlinkMacSystemFont, sans-serif; overflow: hidden; }
      .wrap { display: flex; flex-direction: column; align-items: center; justify-content: center; height: 100%; padding: 18px; }
      .card { width: 100%; max-width: 406px; background: #0d2129; border: 1px solid rgba(52,211,153,0.35); border-radius: 22px; padding: 24px 20px; text-align: center; }
      h1 { margin: 0; font-size: 21px; }
      .sub { color: #94a3b8; font-size: 12.5px; margin-top: 6px; line-height: 1.45; }
      input { width: 100%; margin-top: 18px; padding: 13px; border-radius: 12px; border: 1px solid #1e3a44; background: #061217; color: #fff; font-size: 17px; font-family: ui-monospace, Menlo, monospace; text-align: center; text-transform: uppercase; }
      .btn { width: 100%; border: none; border-radius: 14px; color: #fff; font-weight: 700; font-size: 15.5px; padding: 14px; margin-top: 11px; cursor: pointer; display: block; text-decoration: none; }
      .btn-green { background: #10b981; }
      .btn-blue { background: #0ea5e9; padding: 22px 12px; font-size: 17.5px; }
      .btn-vnc { background: #2563eb; }
      .btn-dark { background: #1e293b; font-size: 13.5px; }
      .btn-red { background: #7f1d1d; font-size: 13.5px; }
      .btn-blackout { background: #000; border: 1px solid #334155; font-size: 14px; color: #cbd5e1; }
      .row { display: flex; gap: 9px; width: 100%; }
      .row .btn { flex: 1; }
      #status { margin-top: 12px; font-size: 12.5px; color: #34d399; min-height: 18px; }
      #deck { display: none; }
      #blackout { display: none; position: fixed; inset: 0; background: #000000; z-index: 9999; flex-direction: column; align-items: center; justify-content: center; touch-action: none; }
      .ring { width: 196px; height: 196px; border-radius: 98px; border: 1px dashed #1e293b; display: flex; align-items: center; justify-content: center; color: #334155; font-size: 12px; text-align: center; padding: 20px; line-height: 1.5; }
    </style>
    </head>
    <body>
    <div class="wrap">
      <div class="card" id="setup">
        <h1>🕶️ ARMux 安全版 v1.6.1</h1>
        <div class="sub">同网段原生 VNC 桌面 · 跨飞连一键拉起飞书会议投屏<br>全双工蓝牙耳机 AI 语音 · 自动压黑电脑屏幕</div>
        <input id="secInput" placeholder="输入 6 位密钥或完整连接码" autocomplete="off" />
        <button class="btn btn-green" id="connectBtn">🚀 一键连接语音与远程控制</button>
        <div id="status"></div>
      </div>

      <div class="card" id="deck">
        <div style="color:#34d399;font-weight:700;font-size:14.5px;" id="liveTitle">🟢 全双工在线 · 电脑屏幕已压暗</div>
        <button class="btn btn-green" id="feishuShareBtn" onclick="sendCmd('START_FEISHU_SHARE')">📹 跨网一键拉起 Mac 飞书会议投屏</button>
        <a class="btn btn-vnc" id="vncJumpBtn" href="#">🖥️ 同网段打开 Mac 桌面 (VNC)</a>
        <button class="btn btn-blue" onclick="sendCmd('WAKE_OPTION')">⌥ 唤醒 AI 语音 (Right Option)</button>
        <div class="row">
          <button class="btn btn-red" onclick="sendCmd('DOUBLE_ESC')">⏹ 双击 Esc 打断</button>
          <button class="btn btn-blackout" style="margin-top:11px;" onclick="enterBlackout()">🌑 纯黑 OLED 揣兜防误触锁</button>
        </div>
        <div class="row">
          <button class="btn btn-green" id="muteBtn" onclick="toggleMute()">🎙️ 麦克风开启中</button>
          <button class="btn btn-dark" style="flex:0.75" onclick="userDisconnect()">🔒 断开并锁屏</button>
        </div>
      </div>
    </div>

    <div id="blackout">
      <div class="ring" id="blackoutZone">纯黑省电揣兜中<br>双击圆圈 = ⌥ 唤醒 AI<br>长按 1.5 秒 = 解锁界面</div>
    </div>

    <script>
    let ws = null, audioCtx = null, mediaStream = null, procNode = null, muted = false, upSeq = 0, nextPlayTime = 0, superseded = false;
    const vncHref = 'vnc://' + location.hostname + ':5900';
    document.getElementById('vncJumpBtn').href = vncHref;

    (function initHash() {
      const h = (location.hash || '').replace(/^#/, '').trim();
      if (h) document.getElementById('secInput').value = h;
    })();

    async function sha256Hex(str) {
      const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(str));
      return Array.from(new Uint8Array(buf)).map(b => b.toString(16).padStart(2, '0')).join('');
    }

    function extractSecret(raw) {
      const t = raw.trim().toUpperCase();
      if (t.includes('-')) return t.split('-').pop();
      return t;
    }

    function buildPhv1AudioUp(pcm16) {
      const phudLen = 12 + pcm16.length * 2;
      const buf = new ArrayBuffer(8 + phudLen);
      const dv = new DataView(buf);
      dv.setUint8(0, 0x50); dv.setUint8(1, 0x48); dv.setUint8(2, 0x56); dv.setUint8(3, 0x31);
      dv.setUint8(4, 0x01); dv.setUint8(5, 0x00); dv.setUint16(6, phudLen, false);
      dv.setUint8(8, 0x50); dv.setUint8(9, 0x48); dv.setUint8(10, 0x55); dv.setUint8(11, 0x44);
      dv.setUint32(12, upSeq >>> 0, false); upSeq = (upSeq + 1) >>> 0;
      dv.setUint16(16, 16000, false); dv.setUint16(18, 1, false);
      for (let i = 0; i < pcm16.length; i++) dv.setInt16(20 + i * 2, pcm16[i], true);
      return buf;
    }

    function handleIncomingFrame(ab) {
      if (ab.byteLength < 8) return;
      const dv = new DataView(ab);
      const ftype = dv.getUint8(4);
      if (ftype === 0x06) {
        const msg = new TextDecoder().decode(new Uint8Array(ab, 8)).trim();
        if (msg === 'SUPERSEDED') {
          superseded = true;
          disconnectAll('已在另一台手机接管语音，本机已自动释放');
        } else if (msg.startsWith('VNC_USER:')) {
          const u = msg.slice('VNC_USER:'.length).trim();
          if (u) document.getElementById('vncJumpBtn').textContent = '🖥️ 同网段打开 Mac 桌面 (VNC · 账号 ' + u + ')';
        } else if (msg.startsWith('MEETING_URL:')) {
          const murl = msg.slice('MEETING_URL:'.length).trim();
          if (murl) {
            document.getElementById('feishuShareBtn').textContent = '🎥 重新跳入飞书会议看桌面';
            document.getElementById('feishuShareBtn').onclick = () => { window.location.href = murl; };
            window.location.href = murl;
          }
        } else if (msg.startsWith('FEISHU_STATE:')) {
          const parts = msg.slice('FEISHU_STATE:'.length);
          const idx = parts.indexOf(':');
          document.getElementById('liveTitle').textContent = idx >= 0 ? parts.slice(idx + 1) : parts;
        }
        return;
      }
      if (ftype !== 0x02 || !audioCtx || ab.byteLength <= 20) return;
      const sr = dv.getUint16(16, false) || 24000;
      const samples = (ab.byteLength - 20) >> 1;
      if (samples <= 0) return;
      const audioBuf = audioCtx.createBuffer(1, samples, sr);
      const ch = audioBuf.getChannelData(0);
      for (let i = 0; i < samples; i++) ch[i] = dv.getInt16(20 + i * 2, true) / 32768.0;
      const src = audioCtx.createBufferSource();
      src.buffer = audioBuf;
      src.connect(audioCtx.destination);
      const now = audioCtx.currentTime;
      if (nextPlayTime < now || nextPlayTime - now > 0.12) nextPlayTime = now + 0.025;
      src.start(nextPlayTime);
      nextPlayTime += samples / sr;
    }

    document.getElementById('connectBtn').onclick = async () => {
      const st = document.getElementById('status');
      const sec = extractSecret(document.getElementById('secInput').value);
      if (!sec) { st.textContent = '请先输入电脑显示的密钥'; return; }
      superseded = false;
      try {
        st.textContent = '正在启动耳机双工语音并拉起 VNC 桌面...';
        const AC = window.AudioContext || window.webkitAudioContext;
        audioCtx = new AC();
        await audioCtx.resume();
        mediaStream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true }
        });
        const authHex = await sha256Hex('PHUD-VOICE-V1:' + sec);
        ws = new WebSocket('wss://' + location.host + '/ws?token=' + authHex);
        ws.binaryType = 'arraybuffer';
        ws.onopen = () => {
          document.getElementById('setup').style.display = 'none';
          document.getElementById('deck').style.display = 'block';
          startMicPump();
        };
        ws.onmessage = (ev) => { if (ev.data instanceof ArrayBuffer) handleIncomingFrame(ev.data); };
        ws.onclose = () => { if (!superseded) disconnectAll('已断开连接'); };
        ws.onerror = () => { if (!superseded) disconnectAll('连接失败：请确认手机已开启飞连 VPN'); };
      } catch (e) {
        st.textContent = '麦克风或连接受阻: ' + e.message;
      }
    };

    function startMicPump() {
      const src = audioCtx.createMediaStreamSource(mediaStream);
      procNode = audioCtx.createScriptProcessor(2048, 1, 1);
      const inSr = audioCtx.sampleRate;
      let carry = [], pos = 0;
      const ratio = inSr / 16000;
      procNode.onaudioprocess = (e) => {
        if (muted || !ws || ws.readyState !== 1) return;
        const input = e.inputBuffer.getChannelData(0);
        while (pos < input.length) {
          const s = Math.max(-1, Math.min(1, input[Math.floor(pos)]));
          carry.push((s * 32767) | 0);
          pos += ratio;
          if (carry.length === 320) {
            ws.send(buildPhv1AudioUp(carry));
            carry = [];
          }
        }
        pos -= input.length;
      };
      const zeroGain = audioCtx.createGain();
      zeroGain.gain.value = 0;
      src.connect(procNode);
      procNode.connect(zeroGain);
      zeroGain.connect(audioCtx.destination);
    }

    function sendCmd(name) {
      if (!ws || ws.readyState !== 1) return;
      const bytes = new TextEncoder().encode(name);
      const buf = new ArrayBuffer(8 + bytes.length);
      const dv = new DataView(buf);
      dv.setUint8(0, 0x50); dv.setUint8(1, 0x48); dv.setUint8(2, 0x56); dv.setUint8(3, 0x31);
      dv.setUint8(4, 0x03); dv.setUint8(5, 0x00); dv.setUint16(6, bytes.length, false);
      new Uint8Array(buf, 8).set(bytes);
      ws.send(buf);
    }

    function userDisconnect() {
      sendCmd('END_SESSION');
      setTimeout(() => disconnectAll('已断开，电脑已自动重新锁屏'), 120);
    }

    function toggleMute() {
      muted = !muted;
      const b = document.getElementById('muteBtn');
      b.textContent = muted ? '🔇 已静音（点此开麦）' : '🎙️ 麦克风开启中';
      b.style.background = muted ? '#475569' : '#10b981';
    }

    function disconnectAll(msg) {
      try { if (procNode) procNode.disconnect(); } catch (_) {}
      try { if (mediaStream) mediaStream.getTracks().forEach(t => t.stop()); } catch (_) {}
      try { if (ws) ws.close(); } catch (_) {}
      try { if (audioCtx) audioCtx.close(); } catch (_) {}
      ws = null; audioCtx = null; mediaStream = null; procNode = null;
      document.getElementById('blackout').style.display = 'none';
      document.getElementById('deck').style.display = 'none';
      document.getElementById('setup').style.display = 'block';
      if (msg) document.getElementById('status').textContent = msg;
    }

    function enterBlackout() { document.getElementById('blackout').style.display = 'flex'; }

    (function setupBlackoutGestures() {
      const ov = document.getElementById('blackout');
      let lastTap = 0, pressTimer = null;
      ov.addEventListener('touchstart', (e) => {
        e.preventDefault();
        pressTimer = setTimeout(() => { ov.style.display = 'none'; }, 1400);
      }, { passive: false });
      ov.addEventListener('touchend', (e) => {
        e.preventDefault();
        if (pressTimer) { clearTimeout(pressTimer); pressTimer = null; }
        const now = Date.now();
        if (now - lastTap < 360) { sendCmd('WAKE_OPTION'); lastTap = 0; }
        else { lastTap = now; }
      }, { passive: false });
    })();
    </script>
    </body>
    </html>
    """
}

// MARK: - Voice Bridge Process Supervisor

struct BridgeSessionSnapshot {
    var connected: Bool = false
    var sessionId: UInt64 = 0
    var cmd: String = ""
    var cmdSeq: UInt64 = 0
}

final class VoiceBridgeSupervisor {
    private var bridgeProcess: Process?
    let statusFile = "/tmp/pockethud-voice-session.json"
    let metaFile = "/tmp/pockethud-voice-meta.txt"

    var bridgeBinaryPath: String {
        return Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/pockethud-voice-bridge")
            .path
    }

    func startBridge(config: PocketHudVoiceConfig) {
        stopBridge()
        _ = runCapture(executable: "/usr/bin/pkill", args: ["-x", "pockethud-voice-bridge"])
        try? FileManager.default.removeItem(atPath: statusFile)
        writeVncUserMeta()

        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return }
        // Do NOT hijack Mac physical speakers on idle startup! Heal any leftover BlackHole routing from older versions:
        _ = runAudioFlag("--restore-audio")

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
        bridgeProcess = proc
    }

    func writeVncUserMeta() {
        let user = NSUserName()
        let tmp = metaFile + ".tmp"
        try? "VNC_USER:\(user)\n".write(toFile: tmp, atomically: true, encoding: .utf8)
        _ = rename(tmp, metaFile)
    }

    func stopBridge() {
        if let p = bridgeProcess, p.isRunning {
            p.terminate()
        }
        bridgeProcess = nil
    }

    func isBridgeRunning() -> Bool {
        if let p = bridgeProcess, p.isRunning { return true }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", "pockethud-voice-bridge"]
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    func readSessionSnapshot() -> BridgeSessionSnapshot {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statusFile)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return BridgeSessionSnapshot()
        }
        let conn = (obj["connected"] as? Bool) ?? false
        let sid = (obj["session_id"] as? NSNumber)?.uint64Value ?? 0
        let cmd = (obj["cmd"] as? String) ?? ""
        let cseq = (obj["cmd_seq"] as? NSNumber)?.uint64Value ?? 0
        return BridgeSessionSnapshot(connected: conn, sessionId: sid, cmd: cmd, cmdSeq: cseq)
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

// MARK: - Ultra-Minimalist Corporate Window (v1.4.0 VNC + Auto-Blackout + Auto-Relock)

final class VoiceAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store = VoiceConfigStore()
    private let supervisor = VoiceBridgeSupervisor()
    private let httpsGateway = HttpsVoiceGateway()
    private lazy var backlight = MacBacklightController(persistenceFile: store.savedBrightnessFile)
    private let lockController = MacSessionLockController()
    private let caffeinate = CaffeinateSupervisor()
    private let feishuAutomator = FeishuMeetingAutomator()

    private var config: PocketHudVoiceConfig!
    private var preferLanCodeDisplay: Bool = true
    private var manualAudioIsolationPinned: Bool = false
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var lastHandledSessionId: UInt64 = 0
    private var lastHandledCmdSeq: UInt64 = 0
    private var wasConnected: Bool = false
    private var wasScreenLocked: Bool = false
    private var manualRevealOverride: Bool = false
    private var pendingAutoRelockAt: Date? = nil
    private var pendingBrightnessRestoreAt: Date? = nil

    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var autoBlackoutItem: NSMenuItem!
    private var autoRelockItem: NSMenuItem!
    private var keepAwakeItem: NSMenuItem!
    private var audioIsolatedItem: NSMenuItem!

    private var window: NSWindow!
    private var hintLabel: NSTextField!
    private var codeLabel: NSTextField!
    private var copyIphoneButton: NSButton!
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
        caffeinate.setEnabled(config.isKeepAwakeEnabled)
        startAllServices()
        refreshFullUiStatus()
        showWindow()

        fastPollTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.pollSessionEventsAndStatus()
        }
    }

    private func setupTerminationSignalGuards() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.backlight.restoreOriginal()
            _ = self?.supervisor.runAudioFlag("--restore-audio")
            NSApp.terminate(nil)
        }
        termSrc.resume()
        sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.backlight.restoreOriginal()
            _ = self?.supervisor.runAudioFlag("--restore-audio")
            NSApp.terminate(nil)
        }
        intSrc.resume()
        sigIntSource = intSrc
    }

    private func startAllServices() {
        supervisor.startBridge(config: config)
        let ips = supervisor.detectIntranetIpv4s()
        httpsGateway.updateCredentials(secret: config.secret, backendTcpPort: config.tcpPort)
        _ = httpsGateway.start(port: UInt16(config.effectiveHttpsPort), tlsDir: store.tlsDir, sanIps: ips.all)
    }

    func windowWillClose(_ notification: Notification) {
        if !wasConnected && manualAudioIsolationPinned {
            manualAudioIsolationPinned = false
            _ = supervisor.runAudioFlag("--restore-audio")
            refreshFullUiStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        fastPollTimer?.invalidate()
        backlight.restoreOriginal()
        _ = supervisor.runAudioFlag("--restore-audio")
        caffeinate.stop()
        httpsGateway.stop()
        supervisor.stopBridge()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func pollSessionEventsAndStatus() {
        let snap = supervisor.readSessionSnapshot()
        let activeNow = snap.connected || httpsGateway.hasActiveWebClient
        let lockedNow = MacSessionLockController.isScreenLocked()

        var explicitEndRequested = false
        if snap.cmdSeq > lastHandledCmdSeq {
            lastHandledCmdSeq = snap.cmdSeq
            if snap.cmd == "TOGGLE_MAC_BLACKOUT" {
                let nowDimmed = backlight.toggleManual()
                manualRevealOverride = !nowDimmed
            } else if snap.cmd == "LOCK_MAC_NOW" {
                feishuAutomator.endMeetingIfStartedByUs(force: false)
                backlight.restoreOriginal()
                lockController.lockScreenAndSleepDisplay()
            } else if snap.cmd == "START_FEISHU_SHARE" {
                feishuAutomator.launchMeetingAndShareAsync { [weak self] in
                    guard let self = self else { return }
                    DispatchQueue.main.async {
                        if self.config.isAutoMacBlackoutEnabled && !self.manualRevealOverride {
                            self.backlight.dimToZero()
                        }
                    }
                }
            } else if snap.cmd == "STOP_FEISHU_SHARE" {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.feishuAutomator.endMeetingIfStartedByUs(force: true)
                    self?.supervisor.writeVncUserMeta()
                }
            } else if snap.cmd == "END_SESSION" {
                explicitEndRequested = true
            }
        }

        // Re-clamp physical MacBook screen to 0 brightness the instant VNC password unlock wakes WindowServer!
        if activeNow && config.isAutoMacBlackoutEnabled && !manualRevealOverride {
            if wasScreenLocked && !lockedNow {
                backlight.dimToZero()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self, self.wasConnected, self.config.isAutoMacBlackoutEnabled, !self.manualRevealOverride else { return }
                    self.backlight.dimToZero()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    guard let self = self, self.wasConnected, self.config.isAutoMacBlackoutEnabled, !self.manualRevealOverride else { return }
                    self.backlight.dimToZero()
                }
            }
        }
        wasScreenLocked = lockedNow

        if activeNow && (!wasConnected || (snap.sessionId > 0 && snap.sessionId != lastHandledSessionId)) {
            wasConnected = true
            manualRevealOverride = false
            pendingAutoRelockAt = nil
            pendingBrightnessRestoreAt = nil
            if snap.sessionId > 0 { lastHandledSessionId = snap.sessionId }
            _ = supervisor.runAudioFlag("--configure-audio")
            if config.isAutoMacBlackoutEnabled {
                backlight.dimToZero()
            }
            refreshFullUiStatus()
            return
        } else if !activeNow && wasConnected {
            wasConnected = false
            manualRevealOverride = false
            if explicitEndRequested {
                pendingBrightnessRestoreAt = nil
                pendingAutoRelockAt = nil
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.feishuAutomator.endMeetingIfStartedByUs(force: false)
                    self?.supervisor.writeVncUserMeta()
                }
                if !manualAudioIsolationPinned {
                    _ = supervisor.runAudioFlag("--restore-audio")
                }
                backlight.restoreOriginal()
                if config.isAutoLockOnDisconnectEnabled {
                    lockController.lockScreenAndSleepDisplay()
                }
            } else {
                // Debounce unexpected brief network/socket jitter by 3.0s so Mac screen & audio never flicker on transient reconnect!
                pendingBrightnessRestoreAt = Date().addingTimeInterval(3.0)
                if config.isAutoLockOnDisconnectEnabled {
                    pendingAutoRelockAt = Date().addingTimeInterval(10.0)
                }
            }
            refreshFullUiStatus()
            return
        }

        if !activeNow, let restoreAt = pendingBrightnessRestoreAt, Date() >= restoreAt {
            pendingBrightnessRestoreAt = nil
            if !manualAudioIsolationPinned {
                _ = supervisor.runAudioFlag("--restore-audio")
            }
            backlight.restoreOriginal()
            refreshFullUiStatus()
        }

        // Execute safety auto-relock after network drop once VNC (:5900) also has no active remote session
        if !activeNow, let deadline = pendingAutoRelockAt, Date() >= deadline {
            let vnc = MacSessionLockController.queryVncPortState()
            if !vnc.remoteEstablished {
                pendingAutoRelockAt = nil
                if config.isAutoLockOnDisconnectEnabled {
                    backlight.restoreOriginal()
                    lockController.lockScreenAndSleepDisplay()
                }
            }
        }

        uiRefreshTicks += 1
        if uiRefreshTicks % 4 == 0 {
            refreshFullUiStatus()
        }
    }

    private func setupMenus() {
        settingsMenu = NSMenu(title: "ARMux 安全版设置")

        let showItem = NSMenuItem(title: "打开 ARMux 连接面板", action: #selector(showWindow), keyEquivalent: "p")
        showItem.target = self
        settingsMenu.addItem(showItem)

        let switchIpItem = NSMenuItem(title: "切换面板显示：局域网码 / 飞连内网码", action: #selector(toggleDisplayedIpMode), keyEquivalent: "i")
        switchIpItem.target = self
        settingsMenu.addItem(switchIpItem)

        let feishuTestItem = NSMenuItem(title: "📹 测试一键发起飞书会议桌面共享", action: #selector(manualTestFeishuShare), keyEquivalent: "f")
        feishuTestItem.target = self
        settingsMenu.addItem(feishuTestItem)

        let vncPrefItem = NSMenuItem(title: "打开系统「屏幕共享 (VNC)」设置...", action: #selector(openSystemScreenSharingSettings), keyEquivalent: "")
        vncPrefItem.target = self
        settingsMenu.addItem(vncPrefItem)

        let updateItem = NSMenuItem(title: "🔄 检查 GitHub 新版本 (当前 v1.6.1)...", action: #selector(openGithubReleasesPage), keyEquivalent: "u")
        updateItem.target = self
        settingsMenu.addItem(updateItem)

        settingsMenu.addItem(.separator())

        autoBlackoutItem = NSMenuItem(title: "连接及远程解锁时自动把电脑压至 0 亮度", action: #selector(toggleAutoBlackout), keyEquivalent: "")
        autoBlackoutItem.target = self
        settingsMenu.addItem(autoBlackoutItem)

        autoRelockItem = NSMenuItem(title: "手机断开或断网失联时自动重新锁屏", action: #selector(toggleAutoRelock), keyEquivalent: "")
        autoRelockItem.target = self
        settingsMenu.addItem(autoRelockItem)

        keepAwakeItem = NSMenuItem(title: "锁屏不断网保活守护 (caffeinate -i -s)", action: #selector(toggleKeepAwake), keyEquivalent: "")
        keepAwakeItem.target = self
        settingsMenu.addItem(keepAwakeItem)

        settingsMenu.addItem(.separator())

        audioIsolatedItem = NSMenuItem(title: "开启零回声静音模式（输入 2ch / 输出 16ch）", action: #selector(applyAudioIsolation), keyEquivalent: "")
        audioIsolatedItem.target = self
        settingsMenu.addItem(audioIsolatedItem)

        let restoreItem = NSMenuItem(title: "恢复电脑外放与屏幕原亮度", action: #selector(restorePhysicalAudioAndBrightness), keyEquivalent: "")
        restoreItem.target = self
        settingsMenu.addItem(restoreItem)

        let regenItem = NSMenuItem(title: "重新生成语音密钥", action: #selector(regenerateSecret), keyEquivalent: "")
        regenItem.target = self
        settingsMenu.addItem(regenItem)

        let restartItem = NSMenuItem(title: "重启本地语音服务", action: #selector(restartService), keyEquivalent: "r")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        settingsMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出并恢复默认声卡与亮度", action: #selector(quitAndRestore), keyEquivalent: "q")
        quitItem.target = self
        settingsMenu.addItem(quitItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🕶️ ARMux"
        statusItem.menu = settingsMenu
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
        let rect = NSRect(x: 0, y: 0, width: 456, height: 274)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ARMux 安全版 v1.6.1（AR 头显桌面 + 飞书回退 + AI 语音）"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.09, blue: 0.11, alpha: 1.0)
        window.center()

        let root = NSView(frame: rect)
        window.contentView = root

        let titleLbl = makeLabel("🕶️ ARMux 安全版 v1.6.1", size: 16, bold: true, color: .white)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLbl)

        let gearBtn = NSButton(title: "⚙️ 设置", target: self, action: #selector(popMenu(_:)))
        gearBtn.bezelStyle = .rounded
        gearBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(gearBtn)

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.07, green: 0.16, blue: 0.19, alpha: 1.0)
        card.borderColor = NSColor.systemGreen.withAlphaComponent(0.42)
        card.borderWidth = 1.2
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        hintLabel = makeLabel("手机只装 ARMux 一个软件即可 · 电脑账号: \(NSUserName())", size: 11.5, color: NSColor(calibratedWhite: 0.78, alpha: 1.0))
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        codeLabel = makeLabel("-------", size: 26, bold: true, mono: true, color: .systemGreen)
        codeLabel.alignment = .center
        codeLabel.isSelectable = true
        codeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyIphoneButton = NSButton(title: "🍎 复制 iPhone 直连链接", target: self, action: #selector(copyIphoneWebLink))
        copyIphoneButton.bezelStyle = .rounded
        copyIphoneButton.keyEquivalent = "\r"
        copyIphoneButton.controlSize = .large
        copyIphoneButton.translatesAutoresizingMaskIntoConstraints = false

        copyAppCodeButton = NSButton(title: "📋 复制 App 连接码", target: self, action: #selector(copySmartLink))
        copyAppCodeButton.bezelStyle = .rounded
        copyAppCodeButton.controlSize = .large
        copyAppCodeButton.translatesAutoresizingMaskIntoConstraints = false

        let btnRow = NSStackView(views: [copyIphoneButton, copyAppCodeButton])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        if let cv = card.contentView {
            cv.addSubview(hintLabel)
            cv.addSubview(codeLabel)
            cv.addSubview(btnRow)
            NSLayoutConstraint.activate([
                hintLabel.topAnchor.constraint(equalTo: cv.topAnchor, constant: 15),
                hintLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                codeLabel.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 12),
                codeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                btnRow.topAnchor.constraint(equalTo: codeLabel.bottomAnchor, constant: 14),
                btnRow.centerXAnchor.constraint(equalTo: cv.centerXAnchor)
            ])
        }

        statusLabel = makeLabel("正在检测飞连内网与屏幕共享状态...", size: 12.5, color: .secondaryLabelColor)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            titleLbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            titleLbl.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            gearBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            gearBtn.centerYAnchor.constraint(equalTo: titleLbl.centerYAnchor),
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            card.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 14),
            card.heightAnchor.constraint(equalToConstant: 158),
            statusLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18)
        ])
    }

    private func refreshFullUiStatus() {
        let cfgSnap = self.config!
        let webConnected = httpsGateway.hasActiveWebClient
        let keepAwakeOn = caffeinate.isRunning
        let dimmed = backlight.isDimmedByApp
        let localUser = NSUserName()

        let preferLan = self.preferLanCodeDisplay
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLan)
            let running = self.supervisor.isBridgeRunning()
            let snap = self.supervisor.readSessionSnapshot()
            let vnc = MacSessionLockController.queryVncPortState()
            let connected = webConnected || snap.connected
            let audioJson = self.supervisor.runAudioFlag("--status-json")
            let isolated = audioJson.contains("\"isolated\":true")

            DispatchQueue.main.async {
                self.codeLabel.stringValue = cfgSnap.displayCode(primaryIp: ips.primary)
                let modeTag = (ips.sealIp != nil && ips.primary == ips.sealIp) ? "飞连IP" : "局域网IP"
                self.hintLabel.stringValue = "同网段原生VNC / 跨网飞书投屏 · 账号 \(localUser) (\(modeTag): \(ips.primary))"
                self.autoBlackoutItem.state = cfgSnap.isAutoMacBlackoutEnabled ? .on : .off
                self.autoRelockItem.state = cfgSnap.isAutoLockOnDisconnectEnabled ? .on : .off
                self.keepAwakeItem.state = keepAwakeOn ? .on : .off
                self.audioIsolatedItem.state = isolated ? .on : .off

                if connected {
                    let dimTag = dimmed ? "电脑屏幕已压至 0 亮度" : "电脑外放已静音"
                    let lockTag = cfgSnap.isAutoLockOnDisconnectEnabled ? "断开自动回锁" : "断开自动恢复亮度"
                    self.statusLabel.stringValue = "🟢 全双工在线 · \(dimTag)（\(lockTag)）"
                    self.statusLabel.textColor = .systemGreen
                    self.statusItem.button?.title = "🕶️🟢 ARMux"
                } else if running && ips.primary != "127.0.0.1" {
                    if vnc.listening {
                        self.statusLabel.stringValue = "🔵 待命中 (\(ips.primary)) · 电脑外放正常，手机连上自动切静音双工"
                        self.statusLabel.textColor = .systemCyan
                    } else {
                        self.statusLabel.stringValue = "🟡 语音已就绪 (\(ips.primary)) · 请点 ⚙️ 开启系统「屏幕共享」"
                        self.statusLabel.textColor = .systemYellow
                    }
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if running {
                    self.statusLabel.stringValue = "🟡 语音服务已启动 · 请连接公司 Wi-Fi 或打开飞连 (Seal)"
                    self.statusLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else {
                    self.statusLabel.stringValue = "🟠 语音桥未运行 · 请点右上角 ⚙️ 选择「重启本地语音服务」"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                }
            }
        }
    }

    @objc private func popMenu(_ sender: NSButton) {
        settingsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func showWindow() {
        refreshFullUiStatus()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @objc private func openSystemScreenSharingSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func toggleAutoBlackout() {
        config.autoMacBlackout = !config.isAutoMacBlackoutEnabled
        store.save(config)
        if !config.isAutoMacBlackoutEnabled {
            backlight.restoreOriginal()
        } else if wasConnected {
            backlight.dimToZero()
        }
        refreshFullUiStatus()
    }

    @objc private func toggleAutoRelock() {
        config.autoLockOnDisconnect = !config.isAutoLockOnDisconnectEnabled
        store.save(config)
        refreshFullUiStatus()
    }

    @objc private func toggleKeepAwake() {
        let next = !config.isKeepAwakeEnabled
        config.keepAwakeCaffeinate = next
        store.save(config)
        caffeinate.setEnabled(next)
        refreshFullUiStatus()
    }

    @objc private func toggleDisplayedIpMode() {
        preferLanCodeDisplay.toggle()
        refreshFullUiStatus()
    }

    @objc private func manualTestFeishuShare() {
        feishuAutomator.launchMeetingAndShareAsync(onBeforeShare: nil)
    }

    @objc private func openGithubReleasesPage() {
        if let u = URL(string: "https://github.com/xinna2001/armux/releases") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func copyIphoneWebLink() {
        let ips = supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLanCodeDisplay)
        let link = config.buildIphoneWebLink(primaryIp: ips.primary)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyIphoneButton.title = "✅ 已复制（iPhone Safari 粘贴）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyIphoneButton.title = "🍎 复制 iPhone 直连链接"
        }
    }

    @objc private func copySmartLink() {
        let ips = supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLanCodeDisplay)
        let link = config.buildSmartLink(primaryIp: ips.primary, allIps: ips.all)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyAppCodeButton.title = "✅ 已复制连接码"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyAppCodeButton.title = "📋 复制 App 连接码"
        }
    }

    @objc private func applyAudioIsolation() {
        manualAudioIsolationPinned = true
        supervisor.runAudioFlag("--configure-audio")
        refreshFullUiStatus()
    }

    @objc private func restorePhysicalAudioAndBrightness() {
        manualAudioIsolationPinned = false
        backlight.restoreOriginal()
        supervisor.runAudioFlag("--restore-audio")
        refreshFullUiStatus()
    }

    @objc private func regenerateSecret() {
        config.secret = PocketHudVoiceConfig.randomSecret(length: 6)
        store.save(config)
        startAllServices()
        refreshFullUiStatus()
    }

    @objc private func restartService() {
        startAllServices()
        refreshFullUiStatus()
    }

    @objc private func quitAndRestore() {
        backlight.restoreOriginal()
        caffeinate.stop()
        httpsGateway.stop()
        supervisor.runAudioFlag("--restore-audio")
        NSApp.terminate(nil)
    }
}

// MARK: - Self-Test (Intranet Codec + VNC Inspector + Live TLS HTTPS + WSS Binary PHV1 Bridge)

private final class SelfTestTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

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

    _ = MacSessionLockController.isScreenLocked()
    _ = MacSessionLockController.queryVncPortState()

    let mockFd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard mockFd >= 0 else { return 1 }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(mockFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard bound, listen(mockFd, 4) == 0 else { close(mockFd); return 1 }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(mockFd, $0, &len)
        }
    }
    let mockTcpPort = Int(UInt16(bigEndian: addr.sin_port))

    let cfg = PocketHudVoiceConfig(secret: "8W3Q7Z", tcpPort: mockTcpPort, httpsPort: 0)
    let authHex = PocketHudVoiceConfig.computeAuthToken(secret: cfg.secret)
    var receivedCmdOnBackend = ""
    let mockDoneSem = DispatchSemaphore(value: 0)

    DispatchQueue.global().async {
        let cfd = accept(mockFd, nil, nil)
        guard cfd >= 0 else { return }
        defer { close(cfd) }
        var ch: UInt8 = 0
        while recv(cfd, &ch, 1, 0) == 1 {
            if ch == 10 { break }
        }
        let ok = Array("OK PHV1 16000 24000\n".utf8)
        _ = ok.withUnsafeBytes { send(cfd, $0.baseAddress, ok.count, 0) }

        var hdr = [UInt8](repeating: 0, count: 8)
        if recv(cfd, &hdr, 8, MSG_WAITALL) == 8 {
            let plen = (Int(hdr[6]) << 8) | Int(hdr[7])
            var body = [UInt8](repeating: 0, count: plen)
            if plen > 0 && recv(cfd, &body, plen, MSG_WAITALL) == plen {
                receivedCmdOnBackend = String(bytes: body, encoding: .utf8) ?? ""
            }
            let pong: [UInt8] = [0x50, 0x48, 0x56, 0x31, 0x05, 0x00, 0x00, 0x00]
            _ = pong.withUnsafeBytes { send(cfd, $0.baseAddress, pong.count, 0) }
            _ = mockDoneSem.wait(timeout: .now() + 4.0)
        }
    }

    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("phud_voice_tls_\(ProcessInfo.processInfo.globallyUniqueString)", isDirectory: true)
    defer {
        close(mockFd)
        try? FileManager.default.removeItem(at: tmpDir)
    }

    let gateway = HttpsVoiceGateway()
    gateway.updateCredentials(secret: cfg.secret, backendTcpPort: mockTcpPort)
    guard gateway.start(port: 0, tlsDir: tmpDir, sanIps: ["127.0.0.1"]), gateway.boundPort > 0 else {
        fputs("[FAIL] Could not start HttpsVoiceGateway TLS listener\n", stderr)
        return 1
    }
    defer { gateway.stop() }

    let session = URLSession(configuration: .ephemeral, delegate: SelfTestTrustDelegate(), delegateQueue: nil)

    let htmlSem = DispatchSemaphore(value: 0)
    var htmlStr = ""
    session.dataTask(with: URL(string: "https://127.0.0.1:\(gateway.boundPort)/")!) { data, _, _ in
        if let d = data { htmlStr = String(data: d, encoding: .utf8) ?? "" }
        htmlSem.signal()
    }.resume()
    _ = htmlSem.wait(timeout: .now() + 4.0)
    guard htmlStr.contains("纯黑 OLED 揣兜防误触锁") && htmlStr.contains("vnc://") else {
        fputs("[FAIL] HTTPS iPhone WebApp HTML verification failed\n", stderr)
        return 1
    }

    let wsTask = session.webSocketTask(with: URL(string: "wss://127.0.0.1:\(gateway.boundPort)/ws?token=\(authHex)")!)
    wsTask.resume()
    let cmdBytes = Array("WAKE_OPTION".utf8)
    var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(cmdBytes.count)])
    frame.append(contentsOf: cmdBytes)

    let wsSem = DispatchSemaphore(value: 0)
    var gotPong = false
    wsTask.send(.data(frame)) { err in
        if err != nil { wsSem.signal(); return }
        wsTask.receive { res in
            if case let .success(.data(rx)) = res, rx.count == 8, rx[4] == 0x05 {
                gotPong = true
            }
            wsSem.signal()
        }
    }
    _ = wsSem.wait(timeout: .now() + 4.0)
    mockDoneSem.signal()
    wsTask.cancel(with: .normalClosure, reason: nil)

    guard gotPong && receivedCmdOnBackend == "WAKE_OPTION" else {
        fputs("[FAIL] WSS <-> TCP PHV1 bridge roundtrip failed: gotPong=\(gotPong), cmd='\(receivedCmdOnBackend)'\n", stderr)
        return 1
    }

    print("[OK] ARMux-Safe v1.6.0 VNC + Feishu Fallback + Auto-Blackout + Auto-Relock + HTTPS/WSS Gateway self-test passed (httpsPort=\(gateway.boundPort)).")
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = VoiceAppDelegate()
app.delegate = delegate
app.run()
