import ApplicationServices
import Cocoa
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Network
import Security

// MARK: - Configuration & Multi-Node Live Bootstrap (v1.4.0 Auto-Blackout + iPhone 17 + Android + Mac Suite)

struct PocketHudAppConfig: Codable {
    static let defaultBootstrapPeers: [String] = [
        "tcp://183.230.36.171:11010",
        "tcp://easytier.weiai.org.cn:11010",
        "wss://eo.w0m.top",
        "https://et.chinokou.cn",
        "tcp://225284.xyz:11010",
        "https://etnode.zkitefly.eu.org/node1",
        "wss://easytier-web-example.zkf.workers.dev"
    ]

    static let deprecatedDeadPeers: Set<String> = [
        "tcp://public.easytier.top:11010",
        "udp://public.easytier.top:11010",
        "tcp://public.easytier.cn:11010",
        "tcp://public2.easytier.cn:54321"
    ]

    var roomId: String
    var roomSecret: String
    var relayPeer: String
    var virtualIpv4: String
    var micUdpPort: Int
    var autoPairPort: Int?
    var iphoneHttpsPort: Int?
    var autoMacBlackout: Bool?
    var autoLockOnDisconnect: Bool?
    var keepAwakeCaffeinate: Bool?

    var effectiveAutoPairPort: Int {
        return autoPairPort ?? 48011
    }

    var effectiveIphoneHttpsPort: Int {
        return iphoneHttpsPort ?? 48444
    }

    var isAutoMacBlackoutEnabled: Bool {
        return autoMacBlackout ?? true
    }

    var isAutoLockOnDisconnectEnabled: Bool {
        return autoLockOnDisconnect ?? false
    }

    var isKeepAwakeEnabled: Bool {
        return keepAwakeCaffeinate ?? true
    }

    var shortDisplayCode: String {
        return "\(roomId.uppercased())-\(roomSecret.uppercased())"
    }

    var fullRoomCode: String {
        return "PHUD-\(roomId.uppercased())-\(roomSecret.uppercased())"
    }

    func buildSmartLink(lanIp: String, ipv6: String?) -> String {
        var items: [String] = []
        if !lanIp.isEmpty && lanIp != "127.0.0.1" {
            items.append("lan=\(Self.urlEncode(lanIp))")
        }
        if let v6 = ipv6, !v6.isEmpty {
            items.append("v6=\(Self.urlEncode(v6))")
        }
        let customPeers = customRelayPeers()
        if !customPeers.isEmpty {
            items.append("peer=\(Self.urlEncode(customPeers.joined(separator: ";")))")
        }
        let query = items.isEmpty ? "" : "?" + items.joined(separator: "&")
        return "pockethud://\(shortDisplayCode)\(query)"
    }

    func buildIphoneWebLink(preferredHost: String) -> String {
        let host = (preferredHost.isEmpty || preferredHost == "127.0.0.1") ? "10.144.144.1" : preferredHost
        return "https://\(host):\(effectiveIphoneHttpsPort)/#\(shortDisplayCode)"
    }

    func customRelayPeers() -> [String] {
        return relayPeer
            .split(whereSeparator: { $0 == ";" || $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.deprecatedDeadPeers.contains($0.lowercased()) }
    }

    func effectiveBootstrapPeers() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for p in customRelayPeers() + Self.defaultBootstrapPeers {
            if !seen.contains(p) {
                seen.insert(p)
                result.append(p)
            }
        }
        return result
    }

    static func urlEncode(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    static func computeAuthToken(secret: String) -> String {
        let normalized = "PHUD-V1:" + secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomToken(length: Int) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet.randomElement(using: &rng)! })
    }

    static func createNew() -> PocketHudAppConfig {
        return PocketHudAppConfig(
            roomId: randomToken(length: 6),
            roomSecret: randomToken(length: 8),
            relayPeer: "",
            virtualIpv4: "10.144.144.1/24",
            micUdpPort: 48010,
            autoPairPort: 48011,
            iphoneHttpsPort: 48444,
            autoMacBlackout: true,
            keepAwakeCaffeinate: true
        )
    }

    mutating func migrateIfNeeded() -> Bool {
        var changed = false
        let upperId = roomId.uppercased()
        let upperSecret = roomSecret.uppercased()
        if roomId != upperId {
            roomId = upperId
            changed = true
        }
        if roomSecret != upperSecret {
            roomSecret = upperSecret
            changed = true
        }
        let filtered = customRelayPeers().joined(separator: ";")
        if relayPeer != filtered {
            relayPeer = filtered
            changed = true
        }
        if autoPairPort == nil {
            autoPairPort = 48011
            changed = true
        }
        if iphoneHttpsPort == nil {
            iphoneHttpsPort = 48444
            changed = true
        }
        return changed
    }

    func buildEasyTierToml() -> String {
        let netName = "pockethud_\(roomId.lowercased())"
        let cleanSecret = roomSecret.uppercased()
        var peerBlocks = ""
        for p in effectiveBootstrapPeers() {
            let safePeer = p.replacingOccurrences(of: "\"", with: "")
            peerBlocks += "\n[[peer]]\nuri = \"\(safePeer)\"\n"
        }
        return """
        instance_name = "pockethud_mac"
        hostname = "pockethud-mac"
        ipv4 = "\(virtualIpv4)"
        dhcp = false
        listeners = ["tcp://0.0.0.0:11010", "udp://0.0.0.0:11010", "tcp://[::]:11012", "udp://[::]:11012"]

        [network_identity]
        network_name = "\(netName)"
        network_secret = "\(cleanSecret)"
        \(peerBlocks)
        [flags]
        mtu = 1200
        enable_encryption = true
        enable_ipv6 = true
        latency_first = false
        enable_kcp_proxy = true
        enable_quic_proxy = true
        multi_thread = true
        """ + "\n"
    }

    func buildIosEasyTierToml() -> String {
        let netName = "pockethud_\(roomId.lowercased())"
        let cleanSecret = roomSecret.uppercased()
        var peerBlocks = ""
        for p in effectiveBootstrapPeers() {
            let safePeer = p.replacingOccurrences(of: "\"", with: "")
            peerBlocks += "\n[[peer]]\nuri = \"\(safePeer)\"\n"
        }
        return """
        instance_name = "pockethud_iphone"
        hostname = "pockethud-iphone"
        ipv4 = "10.144.144.3/24"
        dhcp = false
        listeners = ["tcp://0.0.0.0:0", "udp://0.0.0.0:0"]

        [network_identity]
        network_name = "\(netName)"
        network_secret = "\(cleanSecret)"
        \(peerBlocks)
        [flags]
        mtu = 1200
        enable_encryption = true
        enable_ipv6 = true
        latency_first = false
        enable_kcp_proxy = true
        enable_quic_proxy = true
        multi_thread = true
        """ + "\n"
    }
}

// MARK: - macOS CGEvent Key Injector (Right Option / Option+Space / Double Esc)

enum MacKeyInjector {
    static func trigger(_ cmd: String) {
        switch cmd.uppercased() {
        case "WAKE_OPTION":
            DispatchQueue.global(qos: .userInteractive).async {
                postKey(code: 61, flags: .maskAlternate, holdMs: 45)
            }
        case "OPT_SPACE":
            DispatchQueue.global(qos: .userInteractive).async {
                postKey(code: 49, flags: .maskAlternate, holdMs: 40)
            }
        case "DOUBLE_ESC":
            DispatchQueue.global(qos: .userInteractive).async {
                postKey(code: 53, flags: [], holdMs: 30)
                Thread.sleep(forTimeInterval: 0.055)
                postKey(code: 53, flags: [], holdMs: 30)
            }
        default:
            break
        }
    }

    private static func postKey(code: CGKeyCode, flags: CGEventFlags, holdMs: UInt32) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleep(holdMs * 1000)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        up?.flags = []
        up?.post(tap: .cghidEventTap)
    }
}

final class ConfigStore {
    let configDir: URL
    let configFile: URL
    let credsFile: URL
    let tlsDir: URL
    let sharedDir: URL
    let savedBrightnessFile: URL

    init(baseDir: URL? = nil, sharedOverride: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = baseDir ?? home.appendingPathComponent(".pockethud", isDirectory: true)
        self.configFile = self.configDir.appendingPathComponent("config.json")
        self.credsFile = self.configDir.appendingPathComponent("sunshine_creds.json")
        self.tlsDir = self.configDir.appendingPathComponent("tls", isDirectory: true)
        self.sharedDir = sharedOverride ?? URL(fileURLWithPath: "/Users/Shared/PocketHUD", isDirectory: true)
        self.savedBrightnessFile = self.configDir.appendingPathComponent("saved_brightness.txt")
    }

    func loadOrCreate() -> PocketHudAppConfig {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: configFile),
           var decoded = try? JSONDecoder().decode(PocketHudAppConfig.self, from: data),
           !decoded.roomId.isEmpty,
           !decoded.roomSecret.isEmpty {
            if decoded.migrateIfNeeded() {
                save(decoded)
            } else {
                syncEasyTierConfig(decoded)
            }
            return decoded
        }
        let fresh = PocketHudAppConfig.createNew()
        save(fresh)
        return fresh
    }

    func save(_ cfg: PocketHudAppConfig) {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cfg) {
            try? data.write(to: configFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
        }
        syncEasyTierConfig(cfg)
    }

    @discardableResult
    func syncEasyTierConfig(_ cfg: PocketHudAppConfig) -> URL {
        let toml = cfg.buildEasyTierToml()
        let localToml = configDir.appendingPathComponent("easytier.toml")
        try? toml.write(to: localToml, atomically: true, encoding: .utf8)

        if (try? FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)) != nil {
            let sharedToml = sharedDir.appendingPathComponent("easytier.toml")
            if (try? toml.write(to: sharedToml, atomically: true, encoding: .utf8)) != nil {
                return sharedToml
            }
        }
        return localToml
    }

    func loadOrCreateSunshineCreds() -> (username: String, password: String) {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: credsFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let u = obj["username"], !u.isEmpty,
           let p = obj["password"], !p.isEmpty {
            return (u, p)
        }
        let u = "pockethud"
        let p = "Phud!" + PocketHudAppConfig.randomToken(length: 16) + "9a"
        let payload = ["username": u, "password": p]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: credsFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credsFile.path)
        }
        return (u, p)
    }
}

// MARK: - Apple Silicon Hardware Backlight Controller & Zero-Password Caffeinate Supervisor

final class MacPersonalBacklightController {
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
        if isDimmedByApp || (readCurrentBrightness() ?? 1.0) < 0.02 {
            _ = writeHardwareBrightness(max(0.08, target))
        }
        isDimmedByApp = false
        try? FileManager.default.removeItem(at: persistenceFile)
    }

    @discardableResult
    func toggleManual() -> Bool {
        if isDimmedByApp || (readCurrentBrightness() ?? 1.0) < 0.02 {
            restoreOriginal()
            return false
        } else {
            dimToZero()
            return true
        }
    }
}

final class PersonalCaffeinateSupervisor {
    private var proc: Process?

    var isRunning: Bool {
        return proc?.isRunning ?? false
    }

    func sync(enabled: Bool) {
        if enabled {
            if let p = proc, p.isRunning { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-d", "-i"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            proc = p
        } else {
            stop()
        }
    }

    func stop() {
        if let p = proc, p.isRunning {
            p.terminate()
        }
        proc = nil
    }
}

// MARK: - Localhost Self-Signed TLS Trust & Zero-PIN Sunshine Auto-Pair + Key Broker

final class LocalhostTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host.lowercased()
        if (host == "127.0.0.1" || host == "localhost" || host == "::1"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

final class SunshineAutoPairBroker {
    private let lock = NSLock()
    private var serverFd: Int32 = -1
    private var udpFd: Int32 = -1
    private var running = false
    private var roomId: String = ""
    private var roomSecret: String = ""
    private var sunshineBaseUrl: String
    private var credsProvider: () -> (username: String, password: String)
    private var ensureCredsReady: (() -> Void)?
    private var keyHandler: (String) -> Void
    private let urlSession: URLSession
    private(set) var boundPort: Int = 0
    private var _lastClientSeenAt: Date?

    var lastClientSeenAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return _lastClientSeenAt
    }

    init(
        sunshineBaseUrl: String = "https://127.0.0.1:47990",
        credsProvider: @escaping () -> (username: String, password: String),
        ensureCredsReady: (() -> Void)? = nil,
        keyHandler: @escaping (String) -> Void = { MacKeyInjector.trigger($0) }
    ) {
        self.sunshineBaseUrl = sunshineBaseUrl
        self.credsProvider = credsProvider
        self.ensureCredsReady = ensureCredsReady
        self.keyHandler = keyHandler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 12.0
        self.urlSession = URLSession(configuration: cfg, delegate: LocalhostTrustDelegate(), delegateQueue: nil)
    }

    func updateRoom(roomId: String, roomSecret: String) {
        lock.lock()
        self.roomId = roomId.uppercased()
        self.roomSecret = roomSecret.uppercased()
        lock.unlock()
    }

    func markClientSeen() {
        lock.lock()
        _lastClientSeenAt = Date()
        lock.unlock()
    }

    func clearClientSeen() {
        lock.lock()
        _lastClientSeenAt = nil
        lock.unlock()
    }

    @discardableResult
    func start(port: UInt16) -> Bool {
        stop()

        var fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        var isIPv6 = true
        if fd < 0 {
            fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            isIPv6 = false
        }
        guard fd >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var bindOk = false
        if isIPv6 {
            var v6Only: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any
            bindOk = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
            if bindOk {
                var assigned = sockaddr_in6()
                var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                _ = withUnsafeMutablePointer(to: &assigned) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                boundPort = Int(UInt16(bigEndian: assigned.sin6_port))
            }
        } else {
            var addr4 = sockaddr_in()
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_port = port.bigEndian
            addr4.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            bindOk = withUnsafePointer(to: &addr4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if bindOk {
                var assigned = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &assigned) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                boundPort = Int(UInt16(bigEndian: assigned.sin_port))
            }
        }

        guard bindOk, listen(fd, 16) == 0 else {
            close(fd)
            return false
        }

        serverFd = fd
        running = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        startUdpDiscoveryListener(port: UInt16(boundPort))
        return true
    }

    private func startUdpDiscoveryListener(port: UInt16) {
        var ufd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        var v6 = true
        if ufd < 0 {
            ufd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            v6 = false
        }
        guard ufd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(ufd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(ufd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var bound = false
        if v6 {
            var v6Only: Int32 = 0
            setsockopt(ufd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any
            bound = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(ufd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        } else {
            var addr4 = sockaddr_in()
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_port = port.bigEndian
            addr4.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            bound = withUnsafePointer(to: &addr4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(ufd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        guard bound else {
            close(ufd)
            return
        }
        udpFd = ufd
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.udpDiscoveryLoop(fd: ufd)
        }
    }

    private func udpDiscoveryLoop(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        while running {
            var peerAddr = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &peerAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &peerLen)
                }
            }
            if n <= 0 {
                if !running { break }
                continue
            }
            guard let msg = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  msg.uppercased().hasPrefix("PHUD_DISCOVER:") else {
                continue
            }
            let queriedRoom = String(msg.dropFirst("PHUD_DISCOVER:".count)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            lock.lock()
            let myRoom = self.roomId
            let myPort = self.boundPort
            lock.unlock()

            if !myRoom.isEmpty && queriedRoom == myRoom {
                let reply = Array("PHUD_HERE:\(myRoom):\(myPort)".utf8)
                _ = reply.withUnsafeBytes { rawPtr in
                    withUnsafePointer(to: &peerAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(fd, rawPtr.baseAddress, reply.count, 0, sa, peerLen)
                        }
                    }
                }
            }
        }
    }

    func stop() {
        running = false
        if serverFd >= 0 {
            close(serverFd)
            serverFd = -1
        }
        if udpFd >= 0 {
            close(udpFd)
            udpFd = -1
        }
    }

    private func acceptLoop(listenFd: Int32) {
        while running {
            var clientAddr = sockaddr_storage()
            var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFd, $0, &addrLen)
                }
            }
            if clientFd < 0 {
                if !running { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while raw.count < 16384 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(buf, count: n)
            if let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)) {
                let headerStr = String(data: raw.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) ?? ""
                let contentLen = Self.extractContentLength(headerStr)
                let bodyHave = raw.count - headerEnd.upperBound
                if bodyHave >= contentLen {
                    break
                }
            }
        }

        guard let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)),
              let headerStr = String(data: raw.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) else {
            sendHttpResponse(fd: fd, status: 400, json: ["ok": false, "error": "bad_request"])
            return
        }

        let bodyData = raw.subdata(in: headerEnd.upperBound..<raw.count)
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else {
            sendHttpResponse(fd: fd, status: 400, json: ["ok": false, "error": "empty_request"])
            return
        }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendHttpResponse(fd: fd, status: 400, json: ["ok": false, "error": "invalid_request_line"])
            return
        }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        lock.lock()
        let currentRoom = self.roomId
        let currentSecret = self.roomSecret
        lock.unlock()

        let expectedAuth = PocketHudAppConfig.computeAuthToken(secret: currentSecret)
        let providedAuth = (headers["x-pockethud-auth"] ?? "").lowercased()
        let authMatched = !currentSecret.isEmpty && Self.constantTimeEquals(expectedAuth, providedAuth)

        if path == "/phud/ping" && method == "GET" {
            if authMatched {
                markClientSeen()
            }
            sendHttpResponse(fd: fd, status: 200, json: [
                "ok": true,
                "authenticated": authMatched,
                "room": currentRoom
            ])
            return
        }

        if path == "/phud/autopair" && method == "POST" {
            guard authMatched else {
                sendHttpResponse(fd: fd, status: 403, json: ["ok": false, "error": "invalid_room_secret"])
                return
            }
            guard let jsonObj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let pin = jsonObj["pin"] as? String,
                  pin.range(of: #"^\d{4}$"#, options: .regularExpression) != nil else {
                sendHttpResponse(fd: fd, status: 400, json: ["ok": false, "error": "invalid_pin"])
                return
            }
            let clientName = ((jsonObj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "PocketHUD"
            markClientSeen()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.approvePendingSunshinePin(pin: pin, clientName: clientName)
            }

            sendHttpResponse(fd: fd, status: 200, json: ["ok": true, "accepted": true])
            return
        }

        if path == "/phud/key" && method == "POST" {
            guard authMatched else {
                sendHttpResponse(fd: fd, status: 403, json: ["ok": false, "error": "invalid_room_secret"])
                return
            }
            guard let jsonObj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let cmd = (jsonObj["cmd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  ["WAKE_OPTION", "OPT_SPACE", "DOUBLE_ESC", "TOGGLE_MAC_BLACKOUT", "LOCK_MAC_NOW", "CLIENT_DISCONNECT"].contains(cmd) else {
                sendHttpResponse(fd: fd, status: 400, json: ["ok": false, "error": "invalid_cmd"])
                return
            }
            if cmd == "CLIENT_DISCONNECT" || cmd == "LOCK_MAC_NOW" {
                clearClientSeen()
            } else {
                markClientSeen()
            }
            keyHandler(cmd)
            sendHttpResponse(fd: fd, status: 200, json: ["ok": true, "cmd": cmd])
            return
        }

        sendHttpResponse(fd: fd, status: 404, json: ["ok": false, "error": "not_found"])
    }

    func probeSunshinePinApiStatus() -> Int {
        let creds = credsProvider()
        guard let url = URL(string: "\(sunshineBaseUrl)/api/pin") else { return 0 }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let basic = Data("\(creds.username):\(creds.password)".utf8).base64EncodedString()
        req.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        req.setValue("https://localhost:47990", forHTTPHeaderField: "Origin")

        let sem = DispatchSemaphore(value: 0)
        var status = 0
        urlSession.dataTask(with: req) { _, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3.0)
        return status
    }

    func approvePendingSunshinePin(pin: String, clientName: String, maxWaitAttempts: Int = 25) -> Bool {
        ensureCredsReady?()
        let creds = credsProvider()
        let basic = Data("\(creds.username):\(creds.password)".utf8).base64EncodedString()
        guard let listUrl = URL(string: "\(sunshineBaseUrl)/api/pin"),
               let postUrl = URL(string: "\(sunshineBaseUrl)/api/pin") else {
            return false
        }

        var submittedIds = Set<String>()
        for _ in 0..<maxWaitAttempts {
            var getReq = URLRequest(url: listUrl)
            getReq.httpMethod = "GET"
            getReq.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
            getReq.setValue("https://localhost:47990", forHTTPHeaderField: "Origin")

            let sem = DispatchSemaphore(value: 0)
            var pairings: [[String: Any]] = []
            urlSession.dataTask(with: getReq) { data, resp, _ in
                if (resp as? HTTPURLResponse)?.statusCode == 200,
                   let d = data,
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let arr = obj["pairings"] as? [[String: Any]] {
                    pairings = arr
                }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 3.0)

            for item in pairings {
                guard let pid = item["id"] as? String, !pid.isEmpty, !submittedIds.contains(pid) else {
                    continue
                }
                submittedIds.insert(pid)
                var postReq = URLRequest(url: postUrl)
                postReq.httpMethod = "POST"
                postReq.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
                postReq.setValue("https://localhost:47990", forHTTPHeaderField: "Origin")
                postReq.setValue("https://localhost:47990/pin", forHTTPHeaderField: "Referer")
                postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let payload: [String: String] = [
                    "pairing_id": pid,
                    "pin": pin,
                    "name": clientName
                ]
                postReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)

                let postSem = DispatchSemaphore(value: 0)
                var pairedOk = false
                urlSession.dataTask(with: postReq) { data, resp, _ in
                    if (resp as? HTTPURLResponse)?.statusCode == 200,
                       let d = data,
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       (obj["status"] as? Bool) == true {
                        pairedOk = true
                    }
                    postSem.signal()
                }.resume()
                _ = postSem.wait(timeout: .now() + 10.0)
                if pairedOk {
                    markClientSeen()
                    return true
                }
            }
            Thread.sleep(forTimeInterval: 0.14)
        }
        return false
    }

    private static func extractContentLength(_ headers: String) -> Int {
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(val) ?? 0
            }
        }
        return 0
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count && !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private func sendHttpResponse(fd: Int32, status: Int, json: [String: Any]) {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 400: statusText = "Bad Request"
        case 403: statusText = "Forbidden"
        default: statusText = "Not Found"
        }
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = send(fd, base.advanced(by: sent), out.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - Built-in Personal Edition iPhone 17 HTTPS + WSS Companion Gateway (:48444)
// Bridges Safari AirPods 16kHz Mic -> UDP 127.0.0.1:48010 (BlackHole 2ch) + Moonlight Zero-PIN + Wake Keys + Pure-Black OLED Lock

final class IphonePersonalGateway {
    private let lock = NSLock()
    private var listener: NWListener?
    private var udpForwardFd: Int32 = -1
    private var expectedAuthHex: String = ""
    private var micUdpPort: Int = 48010
    private var iosEasyTierToml: String = ""
    private weak var broker: SunshineAutoPairBroker?
    private var keyHandler: (String) -> Void
    private(set) var boundPort: Int = 0
    private var _activeWebClients: Int = 0

    var hasActiveWebClient: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _activeWebClients > 0
    }

    init(
        broker: SunshineAutoPairBroker,
        keyHandler: @escaping (String) -> Void = { MacKeyInjector.trigger($0) }
    ) {
        self.broker = broker
        self.keyHandler = keyHandler
    }

    func updateConfig(_ config: PocketHudAppConfig) {
        lock.lock()
        self.expectedAuthHex = PocketHudAppConfig.computeAuthToken(secret: config.roomSecret).lowercased()
        self.micUdpPort = config.micUdpPort
        self.iosEasyTierToml = config.buildIosEasyTierToml()
        lock.unlock()
    }

    private func adjustClientCount(_ delta: Int) {
        lock.lock()
        _activeWebClients = max(0, _activeWebClients + delta)
        lock.unlock()
    }

    private static func generateSelfSignedIdentity(tlsDir: URL, sanIps: [String]) -> SecIdentity? {
        try? FileManager.default.createDirectory(at: tlsDir, withIntermediateDirectories: true)
        let keyFile = tlsDir.appendingPathComponent("personal_server.key")
        let certFile = tlsDir.appendingPathComponent("personal_server.crt")
        let p12File = tlsDir.appendingPathComponent("personal_server.p12")
        let cnfFile = tlsDir.appendingPathComponent("personal_openssl.cnf")
        let p12Pass = "phudpersonaltls"

        var altLines = ["DNS.1 = localhost", "IP.1 = 127.0.0.1", "IP.2 = 10.144.144.1"]
        var ipIdx = 3
        for ip in sanIps where !ip.isEmpty && ip != "127.0.0.1" && ip != "10.144.144.1" && !ip.contains(":") {
            altLines.append("IP.\(ipIdx) = \(ip)")
            ipIdx += 1
        }
        let cnf = """
        [req]
        distinguished_name = req_dn
        x509_extensions = v3_req
        prompt = no

        [req_dn]
        CN = PocketHUD iPhone Companion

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

        guard let p12Data = try? Data(contentsOf: p12File) else { return nil }
        let options: [String: Any] = [kSecImportExportPassphrase as String: p12Pass]
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let first = arr.first,
              let identRef = first[kSecImportItemIdentity as String] else {
            return nil
        }
        return (identRef as! SecIdentity)
    }

    @discardableResult
    func start(port: UInt16, tlsDir: URL, sanIps: [String]) -> Bool {
        stop()
        let ufd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard ufd >= 0 else { return false }
        self.udpForwardFd = ufd

        guard let identity = Self.generateSelfSignedIdentity(tlsDir: tlsDir, sanIps: sanIps),
              let secIdent = sec_identity_create(identity) else {
            close(ufd)
            self.udpForwardFd = -1
            return false
        }

        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, secIdent)
        sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? 48444)
        guard let lst = try? NWListener(using: params, on: nwPort) else {
            close(ufd)
            self.udpForwardFd = -1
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
            conn.start(queue: DispatchQueue.global(qos: .userInitiated))
            self?.readHttpHeader(conn: conn, accumulated: Data())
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
        if udpForwardFd >= 0 {
            close(udpForwardFd)
            udpForwardFd = -1
        }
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
        guard let headerStr = String(data: headerData, encoding: .utf8) else { conn.cancel(); return }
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

        if rawTarget.hasPrefix("/easytier.toml") {
            var token = ""
            if let comps = URLComponents(string: "https://localhost" + rawTarget),
               let items = comps.queryItems {
                token = (items.first(where: { $0.name == "token" })?.value ?? "").lowercased()
            }
            lock.lock()
            let expected = self.expectedAuthHex
            let toml = self.iosEasyTierToml
            lock.unlock()
            guard SunshineAutoPairBroker.constantTimeEquals(expected, token) else {
                sendSimpleHttp(conn: conn, status: "403 Forbidden", contentType: "text/plain", body: Data("Forbidden".utf8))
                return
            }
            sendSimpleHttp(conn: conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data(toml.utf8))
            return
        }

        let html = Self.iphonePersonalWebHtml.data(using: .utf8) ?? Data()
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
        lock.unlock()

        guard SunshineAutoPairBroker.constantTimeEquals(expected, token) else {
            sendSimpleHttp(conn: conn, status: "403 Forbidden", contentType: "text/plain", body: Data("Invalid token".utf8))
            return
        }

        let magic = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let sha1Digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let acceptVal = Data(sha1Digest).base64EncodedString()
        let upgradeResp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptVal)\r\n\r\n"

        conn.send(content: Data(upgradeResp.utf8), completion: .contentProcessed { [weak self] err in
            guard let self = self else { conn.cancel(); return }
            if err != nil { conn.cancel(); return }
            self.startWsLoop(conn: conn, initialBuffer: leftover)
        })
    }

    private func startWsLoop(conn: NWConnection, initialBuffer: Data) {
        adjustClientCount(1)
        broker?.markClientSeen()

        let closedLock = NSLock()
        var closed = false
        let cleanup: () -> Void = { [weak self] in
            closedLock.lock()
            let wasClosed = closed
            closed = true
            closedLock.unlock()
            if !wasClosed {
                conn.cancel()
                self?.adjustClientCount(-1)
            }
        }

        func sendWsText(_ text: String) {
            let bytes = Array(text.utf8)
            var frame = Data([0x81])
            if bytes.count < 126 {
                frame.append(UInt8(bytes.count))
            } else {
                frame.append(126)
                frame.append(UInt8((bytes.count >> 8) & 0xFF))
                frame.append(UInt8(bytes.count & 0xFF))
            }
            frame.append(contentsOf: bytes)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }

        func pump(_ carry: Data) {
            var buf = carry
            while let parsed = Self.parseOneWsFrame(&buf) {
                broker?.markClientSeen()
                if parsed.opcode == 0x08 {
                    cleanup()
                    return
                } else if parsed.opcode == 0x09 {
                    var pong = Data([0x8A, UInt8(min(parsed.payload.count, 125))])
                    pong.append(parsed.payload.prefix(125))
                    conn.send(content: pong, completion: .contentProcessed { _ in })
                } else if parsed.opcode == 0x02 {
                    // Binary 652-byte PHUD 16kHz PCM frame -> forward to 127.0.0.1:<micUdpPort>
                    if parsed.payload.count >= 14 && parsed.payload.starts(with: [0x50, 0x48, 0x55, 0x44]) {
                        forwardUdpMicPacket(parsed.payload)
                    }
                } else if parsed.opcode == 0x01, let txt = String(data: parsed.payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if txt.hasPrefix("CMD:") {
                        let cmd = String(txt.dropFirst(4)).uppercased()
                        if cmd == "CLIENT_DISCONNECT" {
                            broker?.clearClientSeen()
                            keyHandler("CLIENT_DISCONNECT")
                            sendWsText("ACK:CLIENT_DISCONNECT")
                            cleanup()
                            return
                        }
                        keyHandler(cmd)
                        sendWsText("ACK:\(cmd)")
                    } else if txt.hasPrefix("PIN:") {
                        let pin = String(txt.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                        if pin.range(of: #"^\d{4}$"#, options: .regularExpression) != nil {
                            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                                let ok = self?.broker?.approvePendingSunshinePin(pin: pin, clientName: "PocketHUD-iPhone") ?? false
                                sendWsText(ok ? "PIN_OK:\(pin)" : "PIN_WAIT:\(pin)")
                            }
                        }
                    } else if txt == "PING" {
                        sendWsText("PONG")
                    }
                }
            }

            conn.receive(minimumIncompleteLength: 2, maximumLength: 8192) { data, _, isComplete, err in
                if err != nil { cleanup(); return }
                if let d = data, !d.isEmpty {
                    buf.append(d)
                    pump(buf)
                } else if isComplete {
                    cleanup()
                } else {
                    pump(buf)
                }
            }
        }

        pump(initialBuffer)
    }

    private func forwardUdpMicPacket(_ phudPacket: Data) {
        lock.lock()
        let ufd = self.udpForwardFd
        let port = self.micUdpPort
        lock.unlock()
        guard ufd >= 0 else { return }

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(port).bigEndian
        dst.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        phudPacket.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            _ = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(ufd, base, phudPacket.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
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
            for i in 0..<len { out[i] = bytes[idx + i] ^ maskKey[i & 3] }
        } else if len > 0 {
            out = Array(bytes[idx..<(idx + len)])
        }
        buffer.removeFirst(idx + len)
        return (opcode, Data(out))
    }

    static let iphonePersonalWebHtml: String = """
    <!DOCTYPE html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="theme-color" content="#000000">
    <title>PocketHUD 个人版 · iPhone 17 伴侣</title>
    <style>
      * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; user-select: none; -webkit-user-select: none; }
      html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #070d19; color: #fff; font-family: -apple-system, BlinkMacSystemFont, sans-serif; overflow: hidden; }
      .wrap { display: flex; flex-direction: column; align-items: center; justify-content: center; height: 100%; padding: 18px; }
      .card { width: 100%; max-width: 410px; background: #0f1b31; border: 1px solid rgba(56,189,248,0.4); border-radius: 22px; padding: 22px 20px; text-align: center; }
      h1 { margin: 0; font-size: 21px; }
      .sub { color: #94a3b8; font-size: 12.5px; margin-top: 6px; line-height: 1.45; }
      input { width: 100%; margin-top: 14px; padding: 13px; border-radius: 12px; border: 1px solid #1e3a5f; background: #070d19; color: #fff; font-size: 16px; font-family: ui-monospace, Menlo, monospace; text-align: center; text-transform: uppercase; }
      .btn { width: 100%; border: none; border-radius: 14px; color: #fff; font-weight: 700; font-size: 15.5px; padding: 14px; margin-top: 11px; cursor: pointer; display: block; text-decoration: none; }
      .btn-cyan { background: #0284c7; }
      .btn-green { background: #10b981; }
      .btn-wake { background: #0ea5e9; padding: 22px 12px; font-size: 17.5px; }
      .btn-dark { background: #1e293b; font-size: 13.5px; }
      .btn-red { background: #7f1d1d; font-size: 13.5px; }
      .btn-blackout { background: #000; border: 1px solid #334155; font-size: 14px; color: #cbd5e1; }
      .row { display: flex; gap: 9px; width: 100%; align-items: center; }
      .row .btn { flex: 1; }
      #status { margin-top: 10px; font-size: 12.5px; color: #38bdf8; min-height: 18px; }
      #deck { display: none; }
      #blackout { display: none; position: fixed; inset: 0; background: #000000; z-index: 9999; flex-direction: column; align-items: center; justify-content: center; touch-action: none; }
      .ring { width: 190px; height: 190px; border-radius: 95px; border: 1px dashed #1e293b; display: flex; align-items: center; justify-content: center; color: #334155; font-size: 12px; text-align: center; padding: 20px; line-height: 1.5; }
    </style>
    </head>
    <body>
    <div class="wrap">
      <div class="card" id="setup">
        <h1>🕶️ PocketHUD · iPhone 17 个人版</h1>
        <div class="sub">配合 App Store「Moonlight」高刷投头显 +「EasyTier」跨网直连<br>本页提供免碰电脑一键过 PIN、AirPods 麦克风回传与揣兜盲按</div>
        <input id="codeInput" placeholder="输入连接码（如 U62LQ9-2GZ9Q4U7）" autocomplete="off" />
        <button class="btn btn-cyan" id="connectBtn">🔗 连接 Mac 伴侣（开麦 + 远程唤醒）</button>
        <div id="status"></div>
      </div>

      <div class="card" id="deck">
        <div style="color:#4ade80;font-weight:700;font-size:14.5px;" id="liveHdr">🟢 AirPods 麦克风回传与快捷键已就绪</div>
        <div class="row" style="margin-top:8px;">
          <input id="pinInput" style="margin-top:0;flex:1;padding:11px;" placeholder="Moonlight 4位PIN" maxlength="4" inputmode="numeric" />
          <button class="btn btn-green" style="margin-top:0;flex:0.95;padding:12px;" onclick="submitPin()">一键秒过 PIN</button>
        </div>
        <a class="btn btn-dark" href="moonlight://">🚀 切到 Moonlight 看高刷桌面（头显全屏）</a>
        <button class="btn btn-wake" onclick="sendCmd('WAKE_OPTION')">⌥ 唤醒语音助手 (Right Option)</button>
        <div class="row">
          <button class="btn btn-dark" onclick="sendCmd('OPT_SPACE')">⌥+Space 对话</button>
          <button class="btn btn-red" onclick="sendCmd('DOUBLE_ESC')">⏹ 双击 Esc 打断</button>
        </div>
        <div class="row">
          <button class="btn btn-dark" onclick="sendCmd('TOGGLE_MAC_BLACKOUT')">💻 切换电脑黑屏</button>
          <button class="btn btn-blackout" onclick="enterBlackout()">🌑 纯黑 OLED 揣兜防误触锁</button>
        </div>
        <div class="row">
          <button class="btn btn-green" id="muteBtn" onclick="toggleMute()">🎙️ 麦回传开启中</button>
          <button class="btn btn-dark" style="flex:0.55" onclick="disconnectAll()">断开</button>
        </div>
        <div id="deckMsg" style="margin-top:8px;font-size:12px;color:#38bdf8;min-height:16px;"></div>
      </div>
    </div>

    <div id="blackout">
      <div class="ring">纯黑省电揣兜中<br>双击圆圈 = ⌥ 唤醒 AI<br>长按 1.5 秒 = 解锁界面</div>
    </div>

    <script>
    let ws = null, audioCtx = null, mediaStream = null, procNode = null, muted = false, upSeq = 0;

    (function initHash() {
      const h = (location.hash || '').replace(/^#/, '').trim();
      if (h) document.getElementById('codeInput').value = h;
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

    function buildPhudMicPacket(pcm16) {
      const buf = new ArrayBuffer(12 + pcm16.length * 2);
      const dv = new DataView(buf);
      dv.setUint8(0, 0x50); dv.setUint8(1, 0x48); dv.setUint8(2, 0x55); dv.setUint8(3, 0x44);
      dv.setUint32(4, upSeq >>> 0, false); upSeq = (upSeq + 1) >>> 0;
      dv.setUint16(8, 16000, false); dv.setUint16(10, 1, false);
      for (let i = 0; i < pcm16.length; i++) dv.setInt16(12 + i * 2, pcm16[i], true);
      return buf;
    }

    document.getElementById('connectBtn').onclick = async () => {
      const st = document.getElementById('status');
      const sec = extractSecret(document.getElementById('codeInput').value);
      if (!sec) { st.textContent = '请输入电脑 PocketHUD 显示的连接码'; return; }
      try {
        st.textContent = '正在连接 Mac 伴侣并启动 AirPods 麦克风...';
        const AC = window.AudioContext || window.webkitAudioContext;
        audioCtx = new AC();
        await audioCtx.resume();
        mediaStream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true }
        });
        const authHex = await sha256Hex('PHUD-V1:' + sec);
        ws = new WebSocket('wss://' + location.host + '/ws?token=' + authHex);
        ws.binaryType = 'arraybuffer';
        ws.onopen = () => {
          document.getElementById('setup').style.display = 'none';
          document.getElementById('deck').style.display = 'block';
          startMicPump();
        };
        ws.onmessage = (ev) => {
          if (typeof ev.data === 'string') {
            if (ev.data.startsWith('PIN_OK:')) document.getElementById('deckMsg').textContent = '✅ Moonlight PIN 已自动放行！切回 Moonlight 即可进桌面';
            else if (ev.data.startsWith('PIN_WAIT:')) document.getElementById('deckMsg').textContent = '⚠️ 未检测到待配对请求，请先在 Moonlight 点击 Mac 弹出 PIN 码';
            else if (ev.data.startsWith('ACK:')) document.getElementById('deckMsg').textContent = '⚡ 已发送快捷键: ' + ev.data.slice(4);
          }
        };
        ws.onclose = () => disconnectAll('连接已断开');
        ws.onerror = () => disconnectAll('连接失败：请确认连接码正确（异地请先开 EasyTier）');
      } catch (e) {
        st.textContent = '异常: ' + e.message;
      }
    };

    function startMicPump() {
      const src = audioCtx.createMediaStreamSource(mediaStream);
      procNode = audioCtx.createScriptProcessor(2048, 1, 1);
      const ratio = audioCtx.sampleRate / 16000;
      let carry = [], pos = 0;
      procNode.onaudioprocess = (e) => {
        if (muted || !ws || ws.readyState !== 1) return;
        const input = e.inputBuffer.getChannelData(0);
        while (pos < input.length) {
          const s = Math.max(-1, Math.min(1, input[Math.floor(pos)]));
          carry.push((s * 32767) | 0);
          pos += ratio;
          if (carry.length === 320) {
            ws.send(buildPhudMicPacket(carry));
            carry = [];
          }
        }
        pos -= input.length;
      };
      const zero = audioCtx.createGain();
      zero.gain.value = 0;
      src.connect(procNode);
      procNode.connect(zero);
      zero.connect(audioCtx.destination);
    }

    function sendCmd(c) { if (ws && ws.readyState === 1) ws.send('CMD:' + c); }
    function submitPin() {
      const pin = document.getElementById('pinInput').value.trim();
      if (!/^\\d{4}$/.test(pin)) { document.getElementById('deckMsg').textContent = '请输入 Moonlight 弹出的 4 位数字 PIN'; return; }
      if (ws && ws.readyState === 1) {
        document.getElementById('deckMsg').textContent = '正在向 Mac Sunshine 自动提交 PIN ' + pin + '...';
        ws.send('PIN:' + pin);
      }
    }
    function toggleMute() {
      muted = !muted;
      const b = document.getElementById('muteBtn');
      b.textContent = muted ? '🔇 麦已静音' : '🎙️ 麦回传开启中';
      b.style.background = muted ? '#475569' : '#10b981';
    }
    function disconnectAll(msg) {
      try { if (ws && ws.readyState === 1) ws.send('CMD:CLIENT_DISCONNECT'); } catch (_) {}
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
    (function setupBlackout() {
      const ov = document.getElementById('blackout');
      let lastTap = 0, timer = null;
      ov.addEventListener('touchstart', (e) => { e.preventDefault(); timer = setTimeout(() => { ov.style.display = 'none'; }, 1400); }, { passive: false });
      ov.addEventListener('touchend', (e) => {
        e.preventDefault();
        if (timer) { clearTimeout(timer); timer = null; }
        const now = Date.now();
        if (now - lastTap < 360) { sendCmd('WAKE_OPTION'); lastTap = 0; } else { lastTap = now; }
      }, { passive: false });
    })();
    </script>
    </body>
    </html>
    """
}

// MARK: - Background Service Supervisor & Real Peer Telemetry

struct MeshTelemetry {
    var daemonRunning: Bool
    var bootstrapConnectedCount: BoolOrCount
    var phonePeerConnected: Bool
    typealias BoolOrCount = Int
}

final class DaemonSupervisor {
    private var micBridgeProcess: Process?
    private var sunshineProcess: Process?
    private let credsProvisionLock = NSLock()

    var bundleMacOSDir: URL {
        return Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
    }

    var bundleBinDir: URL {
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
    }

    var micBridgePath: String {
        return bundleMacOSDir.appendingPathComponent("pockethud-mic-bridge").path
    }

    var easyTierCorePath: String {
        let bundled = bundleBinDir.appendingPathComponent("easytier-core").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        if FileManager.default.isExecutableFile(atPath: "/Applications/ARMux.app/Contents/Resources/bin/easytier-core") {
            return "/Applications/ARMux.app/Contents/Resources/bin/easytier-core"
        }
        return "/Applications/PocketHUD.app/Contents/Resources/bin/easytier-core"
    }

    var easyTierCliPath: String {
        let bundled = bundleBinDir.appendingPathComponent("easytier-cli").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        if FileManager.default.isExecutableFile(atPath: "/Applications/ARMux.app/Contents/Resources/bin/easytier-cli") {
            return "/Applications/ARMux.app/Contents/Resources/bin/easytier-cli"
        }
        return "/Applications/PocketHUD.app/Contents/Resources/bin/easytier-cli"
    }

    func findSunshineBinary() -> String? {
        let candidates = [
            "/Applications/Sunshine.app/Contents/MacOS/sunshine",
            "/opt/homebrew/bin/sunshine",
            "/usr/local/bin/sunshine",
            bundleBinDir.appendingPathComponent("sunshine").path
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func ensureSunshineAudioConfig() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let sunshineDir = home.appendingPathComponent(".config/sunshine", isDirectory: true)
        let confFile = sunshineDir.appendingPathComponent("sunshine.conf")
        try? FileManager.default.createDirectory(at: sunshineDir, withIntermediateDirectories: true)

        var existing = (try? String(contentsOf: confFile, encoding: .utf8)) ?? ""
        if !existing.contains("audio_sink") {
            if !existing.isEmpty && !existing.hasSuffix("\n") {
                existing += "\n"
            }
            existing += "audio_sink = BlackHole 16ch\n"
            try? existing.write(to: confFile, atomically: true, encoding: .utf8)
        }
    }

    func ensureSunshineCredentials(store: ConfigStore, broker: SunshineAutoPairBroker, allowRestartOnAuthMismatch: Bool = true) {
        credsProvisionLock.lock()
        defer { credsProvisionLock.unlock() }

        guard let bin = findSunshineBinary() else { return }
        let creds = store.loadOrCreateSunshineCreds()

        if isSunshineRunning() {
            let status = broker.probeSunshinePinApiStatus()
            if status == 200 {
                return
            }
            if allowRestartOnAuthMismatch && (status == 401 || status == 403) {
                _ = runCapture(executable: "/usr/bin/pkill", args: ["-x", "sunshine"])
                _ = runCapture(executable: "/usr/bin/pkill", args: ["-x", "Sunshine"])
                _ = runCapture(executable: "/usr/bin/pkill", args: ["-f", "Sunshine.app/Contents/MacOS/sunshine"])
                for _ in 0..<15 {
                    if !isSunshineRunning() { break }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                _ = runCapture(executable: bin, args: ["--creds", creds.username, creds.password])
                startSunshineProcess(bin: bin)
            }
            return
        }

        _ = runCapture(executable: bin, args: ["--creds", creds.username, creds.password])
        startSunshineProcess(bin: bin)
    }

    private func startSunshineProcess(bin: String) {
        ensureSunshineAudioConfig()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        sunshineProcess = proc
    }

    func startAll(config: PocketHudAppConfig, store: ConfigStore, broker: SunshineAutoPairBroker, previousSharedToml: String) {
        let tomlURL = store.syncEasyTierConfig(config)
        let desiredToml = config.buildEasyTierToml()
        startMicBridge(port: config.micUdpPort)
        // Do NOT hijack Mac speakers on idle startup; restore physical audio if stuck on BlackHole:
        _ = runAudioTool(flag: "--restore-audio")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.ensureSunshineCredentials(store: store, broker: broker, allowRestartOnAuthMismatch: true)
        }

        let watcherPlist = "/Library/LaunchDaemons/com.pockethud.easytier.watcher.plist"
        let hasRootWatcher = FileManager.default.fileExists(atPath: watcherPlist)

        if !isEasyTierRunning() {
            if hasRootWatcher {
                triggerEasyTierReloadSignal()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                if !self.isEasyTierRunning() {
                    DispatchQueue.main.async {
                        self.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
                    }
                }
            }
        } else if previousSharedToml != desiredToml {
            if hasRootWatcher {
                triggerEasyTierReloadSignal()
            } else {
                authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
            }
        }
    }

    func triggerEasyTierReloadSignal() {
        let stamp = "\(Date().timeIntervalSince1970)\n"
        try? stamp.write(toFile: "/Users/Shared/PocketHUD/easytier.reload", atomically: true, encoding: .utf8)
    }

    func startMicBridge(port: Int) {
        if let proc = micBridgeProcess, proc.isRunning {
            return
        }
        if isProcessRunning(named: "pockethud-mic-bridge") {
            return
        }
        guard FileManager.default.isExecutableFile(atPath: micBridgePath) else {
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: micBridgePath)
        proc.arguments = ["--port", "\(port)", "--device", "BlackHole 2ch"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        micBridgeProcess = proc
    }

    func authorizeAndRestartEasyTier(tomlPath: String) {
        let coreBin = easyTierCorePath
        guard FileManager.default.isExecutableFile(atPath: coreBin) else {
            return
        }
        let plistPath = "/Library/LaunchDaemons/com.pockethud.easytier.plist"
        let cmd = """
        mkdir -p /Users/Shared/PocketHUD && chmod 1777 /Users/Shared/PocketHUD && \
        cp '\(tomlPath)' /Users/Shared/PocketHUD/easytier.toml && \
        cat > '\(plistPath)' <<'EOF'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.pockethud.easytier</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(coreBin)</string>
                <string>-c</string>
                <string>/Users/Shared/PocketHUD/easytier.toml</string>
            </array>
            <key>KeepAlive</key>
            <dict>
                <key>PathState</key>
                <dict>
                    <key>/Users/Shared/PocketHUD/easytier.toml</key>
                    <true/>
                </dict>
            </dict>
            <key>RunAtLoad</key>
            <true/>
            <key>StandardOutPath</key>
            <string>/tmp/pockethud-easytier.log</string>
            <key>StandardErrorPath</key>
            <string>/tmp/pockethud-easytier.log</string>
        </dict>
        </plist>
        EOF
        chown root:wheel '\(plistPath)' && chmod 644 '\(plistPath)' && \
        launchctl bootout system '\(plistPath)' >/dev/null 2>&1 || true; \
        pkill -x easytier-core >/dev/null 2>&1 || true; \
        launchctl bootstrap system '\(plistPath)' && \
        launchctl kickstart -kp system/com.pockethud.easytier
        """
        runAdminShellScript(cmd)
    }

    func enableAntiSleep() {
        runAdminShellScript("pmset -c sleep 0 disksleep 0 displaysleep 0 autorestart 1 womp 1")
    }

    func runAdminShellScript(_ shCmd: String) {
        let escaped = shCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        try? proc.run()
    }

    @discardableResult
    func runAudioTool(flag: String) -> String {
        guard FileManager.default.isExecutableFile(atPath: micBridgePath) else {
            return ""
        }
        return runCapture(executable: micBridgePath, args: [flag])
    }

    func isEasyTierRunning() -> Bool {
        return isProcessRunning(named: "easytier-core")
    }

    func queryMeshTelemetry() -> MeshTelemetry {
        guard isEasyTierRunning() else {
            return MeshTelemetry(daemonRunning: false, bootstrapConnectedCount: 0, phonePeerConnected: false)
        }
        let cli = easyTierCliPath
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            return MeshTelemetry(daemonRunning: true, bootstrapConnectedCount: 0, phonePeerConnected: false)
        }
        let out = runCapture(executable: cli, args: ["-o", "json", "peer"])
        guard let data = out.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return MeshTelemetry(daemonRunning: true, bootstrapConnectedCount: 0, phonePeerConnected: false)
        }
        var peersCount = 0
        var phoneConnected = false
        for item in arr {
            let ipv4 = (item["ipv4"] as? String) ?? ""
            let host = ((item["hostname"] as? String) ?? "").lowercased()
            let cost = ((item["cost"] as? String) ?? "").lowercased()
            if cost == "local" || ipv4.hasPrefix("10.144.144.1") {
                continue
            }
            peersCount += 1
            if ipv4.hasPrefix("10.144.144.2")
                || ipv4.hasPrefix("10.144.144.3")
                || host.contains("pockethud-android")
                || host.contains("pockethud-iphone") {
                phoneConnected = true
            }
        }
        return MeshTelemetry(
            daemonRunning: true,
            bootstrapConnectedCount: peersCount,
            phonePeerConnected: phoneConnected
        )
    }

    func isSunshineRunning() -> Bool {
        if let p = sunshineProcess, p.isRunning { return true }
        return isProcessRunning(named: "sunshine") || isProcessRunning(named: "Sunshine")
    }

    func isAntiSleepActive() -> Bool {
        let out = runCapture(executable: "/usr/bin/pmset", args: ["-g", "custom"])
        guard let acRange = out.range(of: "AC Power:") else { return false }
        let sub = String(out[acRange.lowerBound...])
        return sub.range(of: #"(?m)^\s*sleep\s+0\b"#, options: .regularExpression) != nil
    }

    func detectNetworkAddresses() -> (lanIpv4: String, allLanIpv4s: [String], publicIpv6: String?) {
        let out = runCapture(executable: "/sbin/ifconfig", args: [])
        var lanIps: [String] = []
        var pubV6: String? = nil

        for line in out.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("inet ") {
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 {
                    let ip = String(parts[1])
                    if ip != "127.0.0.1"
                        && !ip.hasPrefix("10.144.144.")
                        && !ip.hasPrefix("169.254.")
                        && !lanIps.contains(ip) {
                        lanIps.append(ip)
                    }
                }
            } else if trimmed.hasPrefix("inet6 ") && pubV6 == nil {
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 {
                    let rawV6 = String(parts[1]).split(separator: "%").first.map(String.init) ?? ""
                    let lower = rawV6.lowercased()
                    if (lower.hasPrefix("2") || lower.hasPrefix("3"))
                        && !lower.contains("deprecated")
                        && !trimmed.contains("deprecated") {
                        pubV6 = rawV6
                    }
                }
            }
        }
        let primary = lanIps.first ?? "127.0.0.1"
        return (primary, lanIps, pubV6)
    }

    func stopManagedChildren() {
        if let p = micBridgeProcess, p.isRunning {
            p.terminate()
        }
        micBridgeProcess = nil
    }

    private func isProcessRunning(named name: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", name]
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

// MARK: - Ultra-Minimalist macOS Control Window & Settings Menu (iPhone 17 + Android Dual Support)

final class PersonalMacSessionLockController {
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
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigStore()
    private let supervisor = DaemonSupervisor()
    private lazy var backlight = MacPersonalBacklightController(persistenceFile: store.savedBrightnessFile)
    private let lockController = PersonalMacSessionLockController()
    private let caffeinate = PersonalCaffeinateSupervisor()
    private var autoPairBroker: SunshineAutoPairBroker!
    private var iphoneGateway: IphonePersonalGateway!
    private var config: PocketHudAppConfig!
    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var autoBlackoutItem: NSMenuItem!
    private var autoLockItem: NSMenuItem!
    private var keepAwakeItem: NSMenuItem!
    private var audioIsolatedItem: NSMenuItem!
    private var antiSleepItem: NSMenuItem!
    private var wasPhoneConnected = false
    private var wasScreenLocked = PersonalMacSessionLockController.isScreenLocked()

    private var window: NSWindow!
    private var shortCodeLabel: NSTextField!
    private var copyIphoneButton: NSButton!
    private var copyLinkButton: NSButton!
    private var statusPillLabel: NSTextField!
    private var settingsButton: NSButton!
    private var refreshTimer: Timer?

    private func handleRemoteCommand(_ cmd: String) {
        switch cmd {
        case "TOGGLE_MAC_BLACKOUT":
            _ = backlight.toggleManual()
        case "LOCK_MAC_NOW":
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.wasPhoneConnected = false
                _ = self.supervisor.runAudioTool(flag: "--restore-audio")
                self.backlight.restoreOriginal()
                self.lockController.lockScreenAndSleepDisplay()
                self.refreshStatusAsync()
            }
        case "CLIENT_DISCONNECT":
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.wasPhoneConnected {
                    self.wasPhoneConnected = false
                    _ = self.supervisor.runAudioTool(flag: "--restore-audio")
                    self.backlight.restoreOriginal()
                    if self.config.isAutoLockOnDisconnectEnabled {
                        self.lockController.lockScreenAndSleepDisplay()
                    }
                }
                self.refreshStatusAsync()
            }
        default:
            MacKeyInjector.trigger(cmd)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let previousSharedToml = (try? String(contentsOfFile: "/Users/Shared/PocketHUD/easytier.toml", encoding: .utf8)) ?? ""
        config = store.loadOrCreate()
        caffeinate.sync(enabled: config.isKeepAwakeEnabled)

        autoPairBroker = SunshineAutoPairBroker(
            credsProvider: { [weak self] in
                guard let self = self else { return ("pockethud", "") }
                return self.store.loadOrCreateSunshineCreds()
            },
            ensureCredsReady: { [weak self] in
                guard let self = self else { return }
                self.supervisor.ensureSunshineCredentials(store: self.store, broker: self.autoPairBroker, allowRestartOnAuthMismatch: false)
            },
            keyHandler: { [weak self] cmd in
                self?.handleRemoteCommand(cmd)
            }
        )
        autoPairBroker.updateRoom(roomId: config.roomId, roomSecret: config.roomSecret)
        _ = autoPairBroker.start(port: UInt16(config.effectiveAutoPairPort))

        iphoneGateway = IphonePersonalGateway(
            broker: autoPairBroker,
            keyHandler: { [weak self] cmd in
                self?.handleRemoteCommand(cmd)
            }
        )
        iphoneGateway.updateConfig(config)
        let addrs = supervisor.detectNetworkAddresses()
        _ = iphoneGateway.start(port: UInt16(config.effectiveIphoneHttpsPort), tlsDir: store.tlsDir, sanIps: addrs.allLanIpv4s)

        setupMenus()
        setupMinimalWindow()
        supervisor.startAll(config: config, store: store, broker: autoPairBroker, previousSharedToml: previousSharedToml)
        refreshStatusAsync()
        showControlWindow()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatusAsync()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        iphoneGateway?.stop()
        autoPairBroker?.stop()
        _ = supervisor.runAudioTool(flag: "--restore-audio")
        supervisor.stopManagedChildren()
        caffeinate.stop()
        backlight.restoreOriginal()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControlWindow()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if window != nil && !window.isVisible {
            showControlWindow()
        }
    }

    private func setupMenus() {
        settingsMenu = NSMenu(title: "PocketHUD 设置")

        let openPanelItem = NSMenuItem(title: "打开连接码窗口", action: #selector(showControlWindow), keyEquivalent: "p")
        openPanelItem.target = self
        settingsMenu.addItem(openPanelItem)

        let copyIosWebItem = NSMenuItem(title: "复制 iPhone Safari 伴侣直连链接", action: #selector(copyIphoneCompanionLink), keyEquivalent: "i")
        copyIosWebItem.target = self
        settingsMenu.addItem(copyIosWebItem)

        let copyIosTomlItem = NSMenuItem(title: "复制 iPhone EasyTier 跨网配置 (TOML)", action: #selector(copyIosEasyTierToml), keyEquivalent: "t")
        copyIosTomlItem.target = self
        settingsMenu.addItem(copyIosTomlItem)

        let copyItem = NSMenuItem(title: "复制原生 App 智能连接链接", action: #selector(copySmartLink), keyEquivalent: "c")
        copyItem.target = self
        settingsMenu.addItem(copyItem)

        let iosGuideItem = NSMenuItem(title: "查看「iPhone 17 个人版高刷投头显 + 双声卡」步骤", action: #selector(showIphonePersonalGuide), keyEquivalent: "")
        iosGuideItem.target = self
        settingsMenu.addItem(iosGuideItem)

        settingsMenu.addItem(NSMenuItem.separator())

        autoBlackoutItem = NSMenuItem(title: "手机连上及解锁时自动把电脑调至 0 亮度", action: #selector(toggleAutoBlackout), keyEquivalent: "")
        autoBlackoutItem.target = self
        settingsMenu.addItem(autoBlackoutItem)

        autoLockItem = NSMenuItem(title: "手机断开时自动将电脑重新锁屏", action: #selector(toggleAutoRelock), keyEquivalent: "")
        autoLockItem.target = self
        settingsMenu.addItem(autoLockItem)

        let manualDimItem = NSMenuItem(title: "立即切换电脑屏幕黑屏 / 恢复亮度", action: #selector(toggleManualBlackoutNow), keyEquivalent: "b")
        manualDimItem.target = self
        settingsMenu.addItem(manualDimItem)

        keepAwakeItem = NSMenuItem(title: "免密防屏保常亮守护 (caffeinate -d -i)", action: #selector(toggleKeepAwake), keyEquivalent: "")
        keepAwakeItem.target = self
        settingsMenu.addItem(keepAwakeItem)

        settingsMenu.addItem(NSMenuItem.separator())

        audioIsolatedItem = NSMenuItem(title: "防回声双声卡模式（进 2ch / 出 16ch）", action: #selector(applyIsolatedAudio), keyEquivalent: "")
        audioIsolatedItem.target = self
        settingsMenu.addItem(audioIsolatedItem)

        let restoreAudioItem = NSMenuItem(title: "恢复电脑内置外放与麦克风", action: #selector(restorePhysicalAudio), keyEquivalent: "")
        restoreAudioItem.target = self
        settingsMenu.addItem(restoreAudioItem)

        antiSleepItem = NSMenuItem(title: "插电合盖永不休眠", action: #selector(enableAntiSleepAction), keyEquivalent: "")
        antiSleepItem.target = self
        settingsMenu.addItem(antiSleepItem)

        settingsMenu.addItem(NSMenuItem.separator())

        let customPeerItem = NSMenuItem(title: "自定义异地引导节点...", action: #selector(configureCustomRelayPeer), keyEquivalent: "")
        customPeerItem.target = self
        settingsMenu.addItem(customPeerItem)

        let regenItem = NSMenuItem(title: "重新生成连接码", action: #selector(regenerateRoomCode), keyEquivalent: "")
        regenItem.target = self
        settingsMenu.addItem(regenItem)

        let restartItem = NSMenuItem(title: "一键自检并重连全部后台服务", action: #selector(restartAllServices), keyEquivalent: "r")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        let webItem = NSMenuItem(title: "打开 Sunshine 高级管理页 (localhost:47990)", action: #selector(openSunshineWeb), keyEquivalent: "")
        webItem.target = self
        settingsMenu.addItem(webItem)

        let updateItem = NSMenuItem(title: "🔄 检查 GitHub 新版本 (当前 v1.6.2)...", action: #selector(openGithubReleases), keyEquivalent: "u")
        updateItem.target = self
        settingsMenu.addItem(updateItem)

        settingsMenu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 ARMux", action: #selector(quitApp), keyEquivalent: "q")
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
        let rect = NSRect(x: 0, y: 0, width: 468, height: 278)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ARMux v1.6.2（个人跨网高刷版 · ARD 破锁屏 · 自动黑屏）"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.14, alpha: 1.0)
        window.center()

        let root = NSView(frame: rect)
        window.contentView = root

        let titleLbl = makeLabel("🕶️ ARMux v1.6.2 · 个人跨网高刷版", size: 16, bold: true, color: .white)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLbl)

        settingsButton = NSButton(title: "⚙️ 设置", target: self, action: #selector(popSettingsMenu(_:)))
        settingsButton.bezelStyle = .rounded
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(settingsButton)

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.24, alpha: 1.0)
        card.borderColor = NSColor.systemCyan.withAlphaComponent(0.45)
        card.borderWidth = 1.2
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        let hintLbl = makeLabel("iPhone 可点左侧复制伴侣链接配合 Moonlight 投头显 · 原生 App 输入连接码", size: 11.5, color: NSColor(calibratedWhite: 0.75, alpha: 1.0))
        hintLbl.alignment = .center
        hintLbl.translatesAutoresizingMaskIntoConstraints = false

        shortCodeLabel = makeLabel(config.shortDisplayCode, size: 26, bold: true, mono: true, color: .systemCyan)
        shortCodeLabel.alignment = .center
        shortCodeLabel.isSelectable = true
        shortCodeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyIphoneButton = NSButton(title: "🍎 复制 iPhone 伴侣链接", target: self, action: #selector(copyIphoneCompanionLink))
        copyIphoneButton.bezelStyle = .rounded
        copyIphoneButton.keyEquivalent = "\r"
        copyIphoneButton.controlSize = .large
        copyIphoneButton.translatesAutoresizingMaskIntoConstraints = false

        copyLinkButton = NSButton(title: "📋 复制 App 连接链接", target: self, action: #selector(copySmartLink))
        copyLinkButton.bezelStyle = .rounded
        copyLinkButton.controlSize = .large
        copyLinkButton.translatesAutoresizingMaskIntoConstraints = false

        let btnStack = NSStackView(views: [copyIphoneButton, copyLinkButton])
        btnStack.orientation = .horizontal
        btnStack.spacing = 10
        btnStack.translatesAutoresizingMaskIntoConstraints = false

        if let cv = card.contentView {
            cv.addSubview(hintLbl)
            cv.addSubview(shortCodeLabel)
            cv.addSubview(btnStack)
            NSLayoutConstraint.activate([
                hintLbl.topAnchor.constraint(equalTo: cv.topAnchor, constant: 16),
                hintLbl.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                shortCodeLabel.topAnchor.constraint(equalTo: hintLbl.bottomAnchor, constant: 12),
                shortCodeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                btnStack.topAnchor.constraint(equalTo: shortCodeLabel.bottomAnchor, constant: 14),
                btnStack.centerXAnchor.constraint(equalTo: cv.centerXAnchor)
            ])
        }

        statusPillLabel = makeLabel("正在初始化直连通道...", size: 12.5, color: .secondaryLabelColor)
        statusPillLabel.alignment = .center
        statusPillLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusPillLabel)

        NSLayoutConstraint.activate([
            titleLbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            titleLbl.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),

            settingsButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            settingsButton.centerYAnchor.constraint(equalTo: titleLbl.centerYAnchor),

            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            card.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 14),
            card.heightAnchor.constraint(equalToConstant: 156),

            statusPillLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            statusPillLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusPillLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18)
        ])
    }

    private func refreshStatusAsync() {
        let cfgSnapshot = self.config!
        let webClientActive = iphoneGateway?.hasActiveWebClient ?? false
        let recentClientHeartbeat: Bool = {
            guard let seen = autoPairBroker.lastClientSeenAt else { return false }
            return Date().timeIntervalSince(seen) < 45.0
        }()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let mesh = self.supervisor.queryMeshTelemetry()
            let sunUp = self.supervisor.isSunshineRunning()
            let sleepOk = self.supervisor.isAntiSleepActive()
            let audioJson = self.supervisor.runAudioTool(flag: "--status-json")
            let audioIsolated = audioJson.contains("\"isolated\":true")
            let addrs = self.supervisor.detectNetworkAddresses()

            DispatchQueue.main.async {
                self.shortCodeLabel.stringValue = cfgSnapshot.shortDisplayCode
                self.autoBlackoutItem.state = cfgSnapshot.isAutoMacBlackoutEnabled ? .on : .off
                self.autoLockItem.state = cfgSnapshot.isAutoLockOnDisconnectEnabled ? .on : .off
                self.keepAwakeItem.state = cfgSnapshot.isKeepAwakeEnabled ? .on : .off
                self.audioIsolatedItem.state = audioIsolated ? .on : .off
                self.antiSleepItem.state = sleepOk ? .on : .off

                let lockedNow = PersonalMacSessionLockController.isScreenLocked()
                let sessionActive = webClientActive || recentClientHeartbeat
                if sessionActive && cfgSnapshot.isAutoMacBlackoutEnabled && self.wasScreenLocked && !lockedNow {
                    self.backlight.dimToZero()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        if let s = self, s.wasPhoneConnected, s.config.isAutoMacBlackoutEnabled { s.backlight.dimToZero() }
                    }
                }
                self.wasScreenLocked = lockedNow

                if sessionActive && !self.wasPhoneConnected {
                    self.wasPhoneConnected = true
                    _ = self.supervisor.runAudioTool(flag: "--configure-audio")
                    if cfgSnapshot.isAutoMacBlackoutEnabled {
                        self.backlight.dimToZero()
                    }
                } else if !sessionActive && self.wasPhoneConnected {
                    self.wasPhoneConnected = false
                    _ = self.supervisor.runAudioTool(flag: "--restore-audio")
                    self.backlight.restoreOriginal()
                    if cfgSnapshot.isAutoLockOnDisconnectEnabled {
                        self.lockController.lockScreenAndSleepDisplay()
                    }
                }

                if sessionActive && sunUp {
                    self.statusPillLabel.stringValue = "🟢 手机已连接 · 电脑已自动黑屏省电，头显高刷桌面与语音在线"
                    self.statusPillLabel.textColor = .systemGreen
                    self.statusItem.button?.title = "🕶️🟢 ARMux"
                } else if mesh.phonePeerConnected && sunUp {
                    self.statusPillLabel.stringValue = "🔵 跨网通道已连通手机 · 手机进入桌面后电脑将自动黑屏"
                    self.statusPillLabel.textColor = .systemCyan
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if !sunUp {
                    self.statusPillLabel.stringValue = "🟡 正在启动桌面串流服务...（也可点右上角 ⚙️ 一键自检）"
                    self.statusPillLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if mesh.daemonRunning && mesh.bootstrapConnectedCount > 0 {
                    self.statusPillLabel.stringValue = "🔵 跨网直连已就绪 · 锁屏支持远程 ARD 解锁 (\(NSUserName()))"
                    self.statusPillLabel.textColor = .systemCyan
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else if mesh.daemonRunning {
                    self.statusPillLabel.stringValue = "🟡 局域网已就绪 (\(addrs.lanIpv4)) · 正在连接跨网节点..."
                    self.statusPillLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🕶️ ARMux"
                } else {
                    self.statusPillLabel.stringValue = "🟠 跨网服务待授权 · 请点右上角 ⚙️ 选择「一键自检并重连」"
                    self.statusPillLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ ARMux"
                }
            }
        }
    }

    @objc private func popSettingsMenu(_ sender: NSButton) {
        let point = NSPoint(x: 0, y: sender.bounds.height + 4)
        settingsMenu.popUp(positioning: nil, at: point, in: sender)
    }

    @objc private func showControlWindow() {
        refreshStatusAsync()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @objc private func copyIphoneCompanionLink() {
        let addrs = supervisor.detectNetworkAddresses()
        let host = (addrs.lanIpv4 != "127.0.0.1") ? addrs.lanIpv4 : "10.144.144.1"
        let link = config.buildIphoneWebLink(preferredHost: host)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyIphoneButton.title = "✅ 已复制（iPhone Safari 粘贴打开）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyIphoneButton.title = "🍎 复制 iPhone 伴侣链接"
        }
    }

    @objc private func copyIosEasyTierToml() {
        let toml = config.buildIosEasyTierToml()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(toml, forType: .string)
        statusPillLabel.stringValue = "✅ 已复制 iPhone EasyTier 跨网配置 TOML（粘贴到 iOS EasyTier 即可连 10.144.144.1）"
        statusPillLabel.textColor = .systemGreen
    }

    @objc private func copySmartLink() {
        let addrs = supervisor.detectNetworkAddresses()
        let lanJoined = addrs.allLanIpv4s.isEmpty ? addrs.lanIpv4 : addrs.allLanIpv4s.joined(separator: ",")
        let link = config.buildSmartLink(lanIp: lanJoined, ipv6: addrs.publicIpv6)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyLinkButton.title = "✅ 已复制连接链接"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyLinkButton.title = "📋 复制 App 连接链接"
        }
    }

    @objc private func showIphonePersonalGuide() {
        let addrs = supervisor.detectNetworkAddresses()
        let alert = NSAlert()
        alert.messageText = "iPhone 17 个人版（高刷桌面投头显 + 跨网 + AirPods 双声卡）"
        alert.informativeText = """
        1. 装 App Store 官方免费端：
           在 iPhone App Store 安装「Moonlight Game Streaming」（异地跨网再加装官方「EasyTier」，点右上角 ⚙️ 复制 iPhone EasyTier TOML 一键导入，连上后电脑固定 IP 为 10.144.144.1；同 Wi-Fi 下直连 \(addrs.lanIpv4)）。

        2. 免碰电脑过 PIN + AirPods 麦克风回传（二选一）：
           · 免签网页版：点主窗口「🍎 复制 iPhone 伴侣链接」在 Safari 打开（跨网把地址改成 https://10.144.144.1:48444/#\(config.shortDisplayCode)），可一键秒过 Moonlight 4 位 PIN，并把 AirPods 语音传回电脑 BlackHole 2ch。
           · 原生 iOS 伴侣（推荐）：用 AltStore / SideStore 安装 PocketHUD-1.4.0-ios-arm64.ipa，连上即自动把电脑与手机调暗，断开或拔下头显自动恢复双端原本亮度！
        """
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    @objc private func configureCustomRelayPeer() {
        let alert = NSAlert()
        alert.messageText = "自定义异地引导节点（可选）"
        alert.informativeText = "留空即可自动使用内置多路公共节点；如有自建 EasyTier 节点可填入（多个用分号 ; 分隔）："
        alert.addButton(withTitle: "保存并重连")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        input.placeholderString = "留空使用默认节点，或填 tcp://x.x.x.x:11010"
        input.stringValue = config.relayPeer
        alert.accessoryView = input

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            config.relayPeer = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = config.migrateIfNeeded()
            store.save(config)
            iphoneGateway.updateConfig(config)
            let tomlURL = store.syncEasyTierConfig(config)
            if FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/com.pockethud.easytier.watcher.plist") {
                supervisor.triggerEasyTierReloadSignal()
            } else {
                supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
            }
            refreshStatusAsync()
        }
    }

    @objc private func regenerateRoomCode() {
        let savedCustomRelay = config.relayPeer
        config = PocketHudAppConfig.createNew()
        config.relayPeer = savedCustomRelay
        store.save(config)
        autoPairBroker.updateRoom(roomId: config.roomId, roomSecret: config.roomSecret)
        iphoneGateway.updateConfig(config)
        let tomlURL = store.syncEasyTierConfig(config)
        if FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/com.pockethud.easytier.watcher.plist") {
            supervisor.triggerEasyTierReloadSignal()
        } else {
            supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
        }
        refreshStatusAsync()
    }

    @objc private func toggleAutoBlackout() {
        config.autoMacBlackout = !config.isAutoMacBlackoutEnabled
        store.save(config)
        if !config.isAutoMacBlackoutEnabled {
            backlight.restoreOriginal()
        } else if wasPhoneConnected {
            backlight.dimToZero()
        }
        refreshStatusAsync()
    }

    @objc private func toggleAutoRelock() {
        config.autoLockOnDisconnect = !config.isAutoLockOnDisconnectEnabled
        store.save(config)
        refreshStatusAsync()
    }

    @objc private func toggleManualBlackoutNow() {
        _ = backlight.toggleManual()
    }

    @objc private func toggleKeepAwake() {
        config.keepAwakeCaffeinate = !config.isKeepAwakeEnabled
        store.save(config)
        caffeinate.sync(enabled: config.isKeepAwakeEnabled)
        refreshStatusAsync()
    }

    @objc private func applyIsolatedAudio() {
        _ = supervisor.runAudioTool(flag: "--configure-audio")
        refreshStatusAsync()
    }

    @objc private func restorePhysicalAudio() {
        _ = supervisor.runAudioTool(flag: "--restore-audio")
        refreshStatusAsync()
    }

    @objc private func enableAntiSleepAction() {
        supervisor.enableAntiSleep()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshStatusAsync()
        }
    }

    @objc private func restartAllServices() {
        let tomlURL = store.syncEasyTierConfig(config)
        supervisor.startMicBridge(port: config.micUdpPort)
        let addrs = supervisor.detectNetworkAddresses()
        iphoneGateway.updateConfig(config)
        _ = iphoneGateway.start(port: UInt16(config.effectiveIphoneHttpsPort), tlsDir: store.tlsDir, sanIps: addrs.allLanIpv4s)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            self.supervisor.ensureSunshineCredentials(store: self.store, broker: self.autoPairBroker)
        }
        supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshStatusAsync()
        }
    }

    @objc private func openSunshineWeb() {
        if let url = URL(string: "https://localhost:47990") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openGithubReleases() {
        if let url = URL(string: "https://github.com/xinna2001/armux/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Comprehensive Headless E2E Self-Test (Config + AutoPair + Remote Key + Live TLS/WSS iPhone Gateway -> UDP :48010)

final class MockSunshineApiServer {
    private var serverFd: Int32 = -1
    private var running = false
    private(set) var port: Int = 0
    private(set) var approvedPins: [(id: String, pin: String, name: String)] = []
    private let lock = NSLock()
    let expectedAuthHeader: String

    init(username: String, password: String) {
        let b64 = Data("\(username):\(password)".utf8).base64EncodedString()
        self.expectedAuthHeader = "Basic \(b64)"
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok, listen(fd, 8) == 0 else {
            close(fd)
            return false
        }
        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        port = Int(UInt16(bigEndian: assigned.sin_port))
        serverFd = fd
        running = true
        DispatchQueue.global().async { [weak self] in
            self?.loop(fd: fd)
        }
        return true
    }

    func stop() {
        running = false
        if serverFd >= 0 {
            close(serverFd)
            serverFd = -1
        }
    }

    private func loop(fd: Int32) {
        while running {
            let cfd = accept(fd, nil, nil)
            if cfd < 0 { break }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while raw.count < 16384 {
                let n = recv(cfd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(buf, count: n)
                if let hEnd = raw.range(of: Data("\r\n\r\n".utf8)) {
                    let hStr = String(data: raw.subdata(in: 0..<hEnd.lowerBound), encoding: .utf8) ?? ""
                    var cLen = 0
                    for line in hStr.components(separatedBy: "\r\n") {
                        let low = line.lowercased()
                        if low.hasPrefix("content-length:") {
                            cLen = Int(low.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    if raw.count - hEnd.upperBound >= cLen {
                        break
                    }
                }
            }

            if let hEnd = raw.range(of: Data("\r\n\r\n".utf8)),
               let hStr = String(data: raw.subdata(in: 0..<hEnd.lowerBound), encoding: .utf8) {
                let bodyData = raw.subdata(in: hEnd.upperBound..<raw.count)
                let hLower = hStr.lowercased()
                let authed = hLower.contains("authorization: \(expectedAuthHeader.lowercased())")
                let sameOrigin = hLower.contains("origin: https://localhost:47990")
                if !authed || !sameOrigin {
                    let resp = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                    _ = resp.withCString { send(cfd, $0, strlen($0), 0) }
                } else if hStr.hasPrefix("GET /api/pin") {
                    let body = "{\"pairings\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"iPhone\",\"address\":\"10.144.144.3\"}]}"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    _ = resp.withCString { send(cfd, $0, strlen($0), 0) }
                } else if hStr.hasPrefix("POST /api/pin") {
                    if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: String],
                       let pid = obj["pairing_id"], let pin = obj["pin"], let name = obj["name"] {
                        lock.lock()
                        approvedPins.append((pid, pin, name))
                        lock.unlock()
                        let body = "{\"status\":true}"
                        let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                        _ = resp.withCString { send(cfd, $0, strlen($0), 0) }
                    } else {
                        let resp = "HTTP/1.1 400 Bad Request\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                        _ = resp.withCString { send(cfd, $0, strlen($0), 0) }
                    }
                }
            }
            close(cfd)
        }
    }
}

func runHeadlessSelfTest() -> Int32 {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("pockethud_test_\(ProcessInfo.processInfo.globallyUniqueString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // 1. Verify legacy v1.0.0 dead relayPeer ("tcp://public.easytier.top:11010") auto-migrates cleanly
    let cfgDir = tmp.appendingPathComponent("cfg", isDirectory: true)
    try? FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
    let legacyJson = """
    {
      "micUdpPort": 48010,
      "relayPeer": "tcp://public.easytier.top:11010",
      "roomId": "u62lq9",
      "roomSecret": "2gz9q4u7",
      "virtualIpv4": "10.144.144.1/24"
    }
    """
    try? legacyJson.write(to: cfgDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)

    let store = ConfigStore(
        baseDir: cfgDir,
        sharedOverride: tmp.appendingPathComponent("shared", isDirectory: true)
    )
    var cfg = store.loadOrCreate()
    guard cfg.shortDisplayCode == "U62LQ9-2GZ9Q4U7",
          cfg.relayPeer.isEmpty,
          cfg.effectiveIphoneHttpsPort == 48444 else {
        fputs("[FAIL] Legacy config migration failed: code=\(cfg.shortDisplayCode) relay=\(cfg.relayPeer)\n", stderr)
        return 1
    }

    let smartLink = cfg.buildSmartLink(lanIp: "172.20.10.2", ipv6: "2409:8a00::1")
    guard smartLink.hasPrefix("pockethud://U62LQ9-2GZ9Q4U7?lan=172.20.10.2&v6=") else {
        fputs("[FAIL] Smart link generation mismatch: \(smartLink)\n", stderr)
        return 1
    }

    let iosToml = cfg.buildIosEasyTierToml()
    guard iosToml.contains("hostname = \"pockethud-iphone\""),
          iosToml.contains("ipv4 = \"10.144.144.3/24\""),
          iosToml.contains("mtu = 1200") else {
        fputs("[FAIL] iOS EasyTier TOML generation check failed\n", stderr)
        return 1
    }

    let tomlPath = tmp.appendingPathComponent("shared/easytier.toml")
    guard let toml = try? String(contentsOf: tomlPath, encoding: .utf8),
          !toml.contains("public.easytier.top"),
          toml.contains("tcp://183.230.36.171:11010"),
          toml.contains("wss://eo.w0m.top"),
          toml.contains("mtu = 1200"),
          toml.contains("tcp://[::]:11012"),
          toml.contains("enable_kcp_proxy = true"),
          toml.contains("network_secret = \"2GZ9Q4U7\"") else {
        fputs("[FAIL] Multi-node EasyTier TOML generation check failed\n", stderr)
        return 1
    }

    // 2. Verify live HTTP Auto-Pair + /phud/key Broker <-> Sunshine /api/pin E2E
    let creds = store.loadOrCreateSunshineCreds()
    let mockSunshine = MockSunshineApiServer(username: creds.username, password: creds.password)
    guard mockSunshine.start() else {
        fputs("[FAIL] Could not start MockSunshineApiServer\n", stderr)
        return 1
    }
    defer { mockSunshine.stop() }

    var triggeredKeys: [String] = []
    let keyLock = NSLock()
    let recordKey: (String) -> Void = { k in
        keyLock.lock()
        triggeredKeys.append(k)
        keyLock.unlock()
    }

    let broker = SunshineAutoPairBroker(
        sunshineBaseUrl: "http://127.0.0.1:\(mockSunshine.port)",
        credsProvider: { creds },
        keyHandler: recordKey
    )
    broker.updateRoom(roomId: cfg.roomId, roomSecret: cfg.roomSecret)
    guard broker.start(port: 0), broker.boundPort > 0 else {
        fputs("[FAIL] Could not start SunshineAutoPairBroker\n", stderr)
        return 1
    }
    defer { broker.stop() }

    let authToken = PocketHudAppConfig.computeAuthToken(secret: cfg.roomSecret)

    // Reject wrong secret
    var badReq = URLRequest(url: URL(string: "http://127.0.0.1:\(broker.boundPort)/phud/autopair")!)
    badReq.httpMethod = "POST"
    badReq.setValue("deadbeef", forHTTPHeaderField: "X-PocketHUD-Auth")
    badReq.httpBody = Data("{\"pin\":\"7391\",\"name\":\"Phone\"}".utf8)
    let sem1 = DispatchSemaphore(value: 0)
    var badStatus = 0
    URLSession.shared.dataTask(with: badReq) { _, resp, _ in
        badStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
        sem1.signal()
    }.resume()
    _ = sem1.wait(timeout: .now() + 3.0)
    guard badStatus == 403 else {
        fputs("[FAIL] Broker failed to reject invalid secret (status=\(badStatus))\n", stderr)
        return 1
    }

    // Accept valid secret & auto-approve PIN in Sunshine
    var goodReq = URLRequest(url: URL(string: "http://127.0.0.1:\(broker.boundPort)/phud/autopair")!)
    goodReq.httpMethod = "POST"
    goodReq.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
    goodReq.httpBody = Data("{\"pin\":\"7391\",\"name\":\"PocketHUDPhone\"}".utf8)
    let sem2 = DispatchSemaphore(value: 0)
    var goodStatus = 0
    URLSession.shared.dataTask(with: goodReq) { _, resp, _ in
        goodStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
        sem2.signal()
    }.resume()
    _ = sem2.wait(timeout: .now() + 3.0)
    guard goodStatus == 200 else {
        fputs("[FAIL] Broker rejected valid auto-pair request (status=\(goodStatus))\n", stderr)
        return 1
    }

    for _ in 0..<25 {
        if !mockSunshine.approvedPins.isEmpty { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    guard let approved = mockSunshine.approvedPins.first,
          approved.id == "0123456789abcdef0123456789abcdef",
          approved.pin == "7391",
          approved.name == "PocketHUDPhone",
          broker.lastClientSeenAt != nil else {
        fputs("[FAIL] Sunshine /api/pin was not auto-approved as expected: \(mockSunshine.approvedPins)\n", stderr)
        return 1
    }

    // Verify /phud/key HTTP shortcut endpoint for Native iOS App
    var keyReq = URLRequest(url: URL(string: "http://127.0.0.1:\(broker.boundPort)/phud/key")!)
    keyReq.httpMethod = "POST"
    keyReq.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
    keyReq.httpBody = Data("{\"cmd\":\"DOUBLE_ESC\"}".utf8)
    let keySem = DispatchSemaphore(value: 0)
    var keyStatus = 0
    URLSession.shared.dataTask(with: keyReq) { _, resp, _ in
        keyStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
        keySem.signal()
    }.resume()
    _ = keySem.wait(timeout: .now() + 3.0)
    guard keyStatus == 200, triggeredKeys.contains("DOUBLE_ESC") else {
        fputs("[FAIL] /phud/key failed: status=\(keyStatus) keys=\(triggeredKeys)\n", stderr)
        return 1
    }

    // Verify /phud/key TOGGLE_MAC_BLACKOUT & CLIENT_DISCONNECT session clearing
    var dimReq = URLRequest(url: URL(string: "http://127.0.0.1:\(broker.boundPort)/phud/key")!)
    dimReq.httpMethod = "POST"
    dimReq.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
    dimReq.httpBody = Data("{\"cmd\":\"TOGGLE_MAC_BLACKOUT\"}".utf8)
    let dimSem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: dimReq) { _, _, _ in dimSem.signal() }.resume()
    _ = dimSem.wait(timeout: .now() + 3.0)

    var discReq = URLRequest(url: URL(string: "http://127.0.0.1:\(broker.boundPort)/phud/key")!)
    discReq.httpMethod = "POST"
    discReq.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
    discReq.httpBody = Data("{\"cmd\":\"CLIENT_DISCONNECT\"}".utf8)
    let discSem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: discReq) { _, _, _ in discSem.signal() }.resume()
    _ = discSem.wait(timeout: .now() + 3.0)
    guard triggeredKeys.contains("TOGGLE_MAC_BLACKOUT"),
          triggeredKeys.contains("CLIENT_DISCONNECT"),
          broker.lastClientSeenAt == nil else {
        fputs("[FAIL] /phud/key v1.4.0 blackout/disconnect check failed: keys=\(triggeredKeys)\n", stderr)
        return 1
    }

    // Verify UDP same-LAN room discovery responder on broker.boundPort
    let ufd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard ufd >= 0 else { return 1 }
    defer { close(ufd) }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(ufd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var dst = sockaddr_in()
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = UInt16(broker.boundPort).bigEndian
    dst.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let probeBytes = Array("PHUD_DISCOVER:\(cfg.roomId)".utf8)
    _ = probeBytes.withUnsafeBytes { rawPtr in
        withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(ufd, rawPtr.baseAddress, probeBytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    var rbuf = [UInt8](repeating: 0, count: 128)
    let rn = recv(ufd, &rbuf, rbuf.count, 0)
    let rstr = rn > 0 ? (String(bytes: rbuf[0..<rn], encoding: .utf8) ?? "") : ""
    guard rstr.hasPrefix("PHUD_HERE:\(cfg.roomId):") else {
        fputs("[FAIL] UDP LAN discovery responder failed: '\(rstr)'\n", stderr)
        return 1
    }

    // 3. Verify Live Personal iPhone HTTPS/WSS Gateway (:48444) -> UDP Mic (:48010) + CMD:WAKE_OPTION E2E
    let micRxFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard micRxFd >= 0 else { return 1 }
    defer { close(micRxFd) }
    setsockopt(micRxFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var micAddr = sockaddr_in()
    micAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    micAddr.sin_family = sa_family_t(AF_INET)
    micAddr.sin_port = 0
    micAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let micBound = withUnsafePointer(to: &micAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(micRxFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard micBound else { return 1 }
    var micLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &micAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(micRxFd, $0, &micLen)
        }
    }
    cfg.micUdpPort = Int(UInt16(bigEndian: micAddr.sin_port))

    let iosGateway = IphonePersonalGateway(broker: broker, keyHandler: recordKey)
    iosGateway.updateConfig(cfg)
    guard iosGateway.start(port: 0, tlsDir: store.tlsDir, sanIps: ["127.0.0.1"]), iosGateway.boundPort > 0 else {
        fputs("[FAIL] IphonePersonalGateway failed to start TLS listener\n", stderr)
        return 1
    }
    defer { iosGateway.stop() }

    let tlsSession = URLSession(configuration: .ephemeral, delegate: LocalhostTrustDelegate(), delegateQueue: nil)
    let htmlSem = DispatchSemaphore(value: 0)
    var htmlBody = ""
    tlsSession.dataTask(with: URL(string: "https://127.0.0.1:\(iosGateway.boundPort)/")!) { data, _, _ in
        if let d = data { htmlBody = String(data: d, encoding: .utf8) ?? "" }
        htmlSem.signal()
    }.resume()
    _ = htmlSem.wait(timeout: .now() + 4.0)
    guard htmlBody.contains("纯黑 OLED 揣兜防误触锁") && htmlBody.contains("一键秒过 PIN") else {
        fputs("[FAIL] IphonePersonalGateway HTML check failed\n", stderr)
        return 1
    }

    let wsTask = tlsSession.webSocketTask(with: URL(string: "wss://127.0.0.1:\(iosGateway.boundPort)/ws?token=\(authToken)")!)
    wsTask.resume()

    let wsSem = DispatchSemaphore(value: 0)
    var gotAck = false
    wsTask.send(.string("CMD:WAKE_OPTION")) { err in
        if err != nil { wsSem.signal(); return }
        wsTask.receive { res in
            if case let .success(.string(s)) = res, s == "ACK:WAKE_OPTION" {
                gotAck = true
            }
            wsSem.signal()
        }
    }
    _ = wsSem.wait(timeout: .now() + 4.0)

    // Send 1 binary 652-byte PHUD 16kHz frame over WSS and verify UDP arrival on micRxFd
    var phud = Data([0x50, 0x48, 0x55, 0x44, 0x00, 0x00, 0x00, 0x01, 0x3E, 0x80, 0x00, 0x01])
    phud.append(Data(repeating: 0x12, count: 640))
    let binSem = DispatchSemaphore(value: 0)
    wsTask.send(.data(phud)) { _ in binSem.signal() }
    _ = binSem.wait(timeout: .now() + 3.0)

    var udpRxBuf = [UInt8](repeating: 0, count: 1024)
    let udpN = recv(micRxFd, &udpRxBuf, udpRxBuf.count, 0)
    wsTask.cancel(with: .normalClosure, reason: nil)

    guard gotAck, triggeredKeys.contains("WAKE_OPTION"), udpN == 652, udpRxBuf[0] == 0x50, udpRxBuf[3] == 0x44 else {
        fputs("[FAIL] IphonePersonalGateway WSS->UDP/Key E2E failed: gotAck=\(gotAck) udpN=\(udpN)\n", stderr)
        return 1
    }

    print("[OK] PocketHUD v1.4.0 headless E2E self-test passed (code=\(cfg.shortDisplayCode), autoPair=\(broker.boundPort), iosHttps=\(iosGateway.boundPort)).")
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runHeadlessSelfTest())
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
