import Cocoa
import CryptoKit
import Darwin
import Foundation

// MARK: - Configuration & Multi-Node Live Bootstrap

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

    var effectiveAutoPairPort: Int {
        return autoPairPort ?? 48011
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
            autoPairPort: 48011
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
}

final class ConfigStore {
    let configDir: URL
    let configFile: URL
    let credsFile: URL
    let sharedDir: URL

    init(baseDir: URL? = nil, sharedOverride: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = baseDir ?? home.appendingPathComponent(".pockethud", isDirectory: true)
        self.configFile = self.configDir.appendingPathComponent("config.json")
        self.credsFile = self.configDir.appendingPathComponent("sunshine_creds.json")
        self.sharedDir = sharedOverride ?? URL(fileURLWithPath: "/Users/Shared/PocketHUD", isDirectory: true)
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

// MARK: - Localhost Self-Signed TLS Trust & Zero-PIN Sunshine Auto-Pair Broker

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
        ensureCredsReady: (() -> Void)? = nil
    ) {
        self.sunshineBaseUrl = sunshineBaseUrl
        self.credsProvider = credsProvider
        self.ensureCredsReady = ensureCredsReady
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

            // Spawn asynchronous Sunshine PIN approval because Sunshine's POST /api/pin blocks
            // until the Moonlight client finishes Phases 2-4 of the cryptographic handshake.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.approvePendingSunshinePin(pin: pin, clientName: clientName)
            }

            sendHttpResponse(fd: fd, status: 200, json: ["ok": true, "accepted": true])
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
        // Only start Sunshine if not running; NEVER kill an active Sunshine process mid-pairing!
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

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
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

// MARK: - Background Service Supervisor & Real Peer Telemetry

struct MeshTelemetry {
    var daemonRunning: Bool
    var bootstrapConnectedCount: Int
    var phonePeerConnected: Bool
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
        return "/Applications/PocketHUD.app/Contents/Resources/bin/easytier-core"
    }

    var easyTierCliPath: String {
        let bundled = bundleBinDir.appendingPathComponent("easytier-cli").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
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
                // Stop Sunshine completely BEFORE running --creds so shutdown does not clobber credentials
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
        _ = runAudioTool(flag: "--configure-audio")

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
            if ipv4.hasPrefix("10.144.144.2") || host.contains("pockethud-android") {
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
                    // Select global unicast IPv6 (2000::/3 -> starts with 2 or 3), skip link-local fe80:: and ULA fc/fd::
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

// MARK: - Ultra-Minimalist macOS Control Window & Settings Menu

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigStore()
    private let supervisor = DaemonSupervisor()
    private var autoPairBroker: SunshineAutoPairBroker!
    private var config: PocketHudAppConfig!
    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var audioIsolatedItem: NSMenuItem!
    private var antiSleepItem: NSMenuItem!

    private var window: NSWindow!
    private var shortCodeLabel: NSTextField!
    private var copyLinkButton: NSButton!
    private var statusPillLabel: NSTextField!
    private var settingsButton: NSButton!
    private var refreshTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let previousSharedToml = (try? String(contentsOfFile: "/Users/Shared/PocketHUD/easytier.toml", encoding: .utf8)) ?? ""
        config = store.loadOrCreate()
        autoPairBroker = SunshineAutoPairBroker(
            credsProvider: { [weak self] in
                guard let self = self else { return ("pockethud", "") }
                return self.store.loadOrCreateSunshineCreds()
            },
            ensureCredsReady: { [weak self] in
                guard let self = self else { return }
                self.supervisor.ensureSunshineCredentials(store: self.store, broker: self.autoPairBroker, allowRestartOnAuthMismatch: false)
            }
        )
        autoPairBroker.updateRoom(roomId: config.roomId, roomSecret: config.roomSecret)
        _ = autoPairBroker.start(port: UInt16(config.effectiveAutoPairPort))

        setupMenus()
        setupMinimalWindow()
        supervisor.startAll(config: config, store: store, broker: autoPairBroker, previousSharedToml: previousSharedToml)
        refreshStatusAsync()
        showControlWindow()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.refreshStatusAsync()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        autoPairBroker?.stop()
        supervisor.stopManagedChildren()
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

        let copyItem = NSMenuItem(title: "复制手机连接链接", action: #selector(copySmartLink), keyEquivalent: "c")
        copyItem.target = self
        settingsMenu.addItem(copyItem)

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

        settingsMenu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 PocketHUD", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        settingsMenu.addItem(quitItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🕶️ PocketHUD"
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
        let rect = NSRect(x: 0, y: 0, width: 440, height: 268)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PocketHUD"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.14, alpha: 1.0)
        window.center()

        let root = NSView(frame: rect)
        window.contentView = root

        // Top Bar: clean title on left, subtle gear button on right
        let titleLbl = makeLabel("PocketHUD", size: 16, bold: true, color: .white)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLbl)

        settingsButton = NSButton(title: "⚙️ 设置", target: self, action: #selector(popSettingsMenu(_:)))
        settingsButton.bezelStyle = .rounded
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(settingsButton)

        // Central Hero Card: ONLY the connection code + 1-click Copy Link button
        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.24, alpha: 1.0)
        card.borderColor = NSColor.systemCyan.withAlphaComponent(0.45)
        card.borderWidth = 1.2
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        let hintLbl = makeLabel("手机打开 PocketHUD 输入下方连接码（或粘贴链接）直达桌面", size: 12, color: NSColor(calibratedWhite: 0.72, alpha: 1.0))
        hintLbl.alignment = .center
        hintLbl.translatesAutoresizingMaskIntoConstraints = false

        shortCodeLabel = makeLabel(config.shortDisplayCode, size: 26, bold: true, mono: true, color: .systemCyan)
        shortCodeLabel.alignment = .center
        shortCodeLabel.isSelectable = true
        shortCodeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyLinkButton = NSButton(title: "📋 一键复制连接链接", target: self, action: #selector(copySmartLink))
        copyLinkButton.bezelStyle = .rounded
        copyLinkButton.keyEquivalent = "\r"
        copyLinkButton.controlSize = .large
        copyLinkButton.translatesAutoresizingMaskIntoConstraints = false

        if let cv = card.contentView {
            cv.addSubview(hintLbl)
            cv.addSubview(shortCodeLabel)
            cv.addSubview(copyLinkButton)
            NSLayoutConstraint.activate([
                hintLbl.topAnchor.constraint(equalTo: cv.topAnchor, constant: 16),
                hintLbl.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                shortCodeLabel.topAnchor.constraint(equalTo: hintLbl.bottomAnchor, constant: 12),
                shortCodeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                copyLinkButton.topAnchor.constraint(equalTo: shortCodeLabel.bottomAnchor, constant: 14),
                copyLinkButton.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                copyLinkButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 210)
            ])
        }

        // Single truthful status line at bottom
        statusPillLabel = makeLabel("正在初始化直连通道...", size: 12.5, color: .secondaryLabelColor)
        statusPillLabel.alignment = .center
        statusPillLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusPillLabel)

        NSLayoutConstraint.activate([
            titleLbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            titleLbl.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),

            settingsButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            settingsButton.centerYAnchor.constraint(equalTo: titleLbl.centerYAnchor),

            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            card.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 14),
            card.heightAnchor.constraint(equalToConstant: 152),

            statusPillLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            statusPillLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            statusPillLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20)
        ])
    }

    private func refreshStatusAsync() {
        let cfgSnapshot = self.config!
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
                self.audioIsolatedItem.state = audioIsolated ? .on : .off
                self.antiSleepItem.state = sleepOk ? .on : .off

                let phoneOnline = mesh.phonePeerConnected || recentClientHeartbeat
                if phoneOnline && sunUp {
                    self.statusPillLabel.stringValue = "🟢 手机已连接 · 桌面投屏与双向语音在线"
                    self.statusPillLabel.textColor = .systemGreen
                    self.statusItem.button?.title = "🕶️🟢 PocketHUD"
                } else if !sunUp {
                    self.statusPillLabel.stringValue = "🟡 正在启动桌面串流服务...（也可点右上角 ⚙️ 一键自检）"
                    self.statusPillLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🕶️ PocketHUD"
                } else if mesh.daemonRunning && mesh.bootstrapConnectedCount > 0 {
                    self.statusPillLabel.stringValue = "🔵 跨网直连已就绪 · 等待手机输入上方连接码"
                    self.statusPillLabel.textColor = .systemCyan
                    self.statusItem.button?.title = "🕶️ PocketHUD"
                } else if mesh.daemonRunning {
                    self.statusPillLabel.stringValue = "🟡 局域网已就绪 (\(addrs.lanIpv4)) · 正在连接跨网节点..."
                    self.statusPillLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🕶️ PocketHUD"
                } else {
                    self.statusPillLabel.stringValue = "🟠 跨网服务待授权 · 请点右上角 ⚙️ 选择「一键自检并重连」"
                    self.statusPillLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🕶️ PocketHUD"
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

    @objc private func copySmartLink() {
        let addrs = supervisor.detectNetworkAddresses()
        let lanJoined = addrs.allLanIpv4s.isEmpty ? addrs.lanIpv4 : addrs.allLanIpv4s.joined(separator: ",")
        let link = config.buildSmartLink(lanIp: lanJoined, ipv6: addrs.publicIpv6)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyLinkButton.title = "✅ 已复制连接链接（发给手机粘贴即可）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyLinkButton.title = "📋 一键复制连接链接"
        }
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
        let tomlURL = store.syncEasyTierConfig(config)
        if FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/com.pockethud.easytier.watcher.plist") {
            supervisor.triggerEasyTierReloadSignal()
        } else {
            supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
        }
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

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Comprehensive Headless E2E Self-Test (Config Migration + Smart Link + Live Auto-Pair HTTP Broker)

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
                    let body = "{\"pairings\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"Android\",\"address\":\"10.144.144.2\"}]}"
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
    let cfg = store.loadOrCreate()
    guard cfg.shortDisplayCode == "U62LQ9-2GZ9Q4U7",
          cfg.relayPeer.isEmpty else {
        fputs("[FAIL] Legacy config migration failed: code=\(cfg.shortDisplayCode) relay=\(cfg.relayPeer)\n", stderr)
        return 1
    }

    let smartLink = cfg.buildSmartLink(lanIp: "172.20.10.2", ipv6: "2409:8a00::1")
    guard smartLink.hasPrefix("pockethud://U62LQ9-2GZ9Q4U7?lan=172.20.10.2&v6=") else {
        fputs("[FAIL] Smart link generation mismatch: \(smartLink)\n", stderr)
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

    // 2. Verify live HTTP Auto-Pair Broker <-> Sunshine /api/pin CSRF + Basic Auth E2E handshake
    let creds = store.loadOrCreateSunshineCreds()
    let mockSunshine = MockSunshineApiServer(username: creds.username, password: creds.password)
    guard mockSunshine.start() else {
        fputs("[FAIL] Could not start MockSunshineApiServer\n", stderr)
        return 1
    }
    defer { mockSunshine.stop() }

    let broker = SunshineAutoPairBroker(
        sunshineBaseUrl: "http://127.0.0.1:\(mockSunshine.port)",
        credsProvider: { creds }
    )
    broker.updateRoom(roomId: cfg.roomId, roomSecret: cfg.roomSecret)
    guard broker.start(port: 0), broker.boundPort > 0 else {
        fputs("[FAIL] Could not start SunshineAutoPairBroker\n", stderr)
        return 1
    }
    defer { broker.stop() }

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
    goodReq.setValue(PocketHudAppConfig.computeAuthToken(secret: cfg.roomSecret), forHTTPHeaderField: "X-PocketHUD-Auth")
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

    // Verify UDP same-LAN room discovery responder on broker.boundPort
    let ufd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard ufd >= 0 else {
        fputs("[FAIL] Could not create UDP test socket\n", stderr)
        return 1
    }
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

    print("[OK] PocketHUD v1.1.2 headless E2E self-test passed (code=\(cfg.shortDisplayCode), autoPairPort=\(broker.boundPort)).")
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
