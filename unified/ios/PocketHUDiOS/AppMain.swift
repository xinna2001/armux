import AVFoundation
import CryptoKit
import Darwin
import Foundation
import SwiftUI
import UIKit

// MARK: - Personal Edition iOS Companion v1.4.0 (Works Alongside App Store Moonlight + EasyTier)

enum PersonalRoomParser {
    static let defaultPeers: [String] = [
        "tcp://183.230.36.171:11010",
        "tcp://easytier.weiai.org.cn:11010",
        "wss://eo.w0m.top",
        "https://et.chinokou.cn",
        "tcp://225284.xyz:11010",
        "https://etnode.zkitefly.eu.org/node1",
        "wss://easytier-web-example.zkf.workers.dev"
    ]

    struct ParsedRoom {
        var roomId: String
        var secret: String
        var candidateHosts: [String]
    }

    static func parse(_ raw: String) -> ParsedRoom? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var codePart = trimmed
        var extraHosts: [String] = []

        if trimmed.lowercased().hasPrefix("pockethud://"), let comps = URLComponents(string: trimmed) {
            codePart = (comps.host ?? "").uppercased()
            if let lan = comps.queryItems?.first(where: { $0.name == "lan" })?.value {
                for ip in lan.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !ip.isEmpty {
                    extraHosts.append(ip)
                }
            }
        }

        var clean = codePart.uppercased().replacingOccurrences(of: " ", with: "")
        if clean.hasPrefix("PHUD-") {
            clean = String(clean.dropFirst(5))
        }
        let parts = clean.split(separator: "-")
        guard parts.count == 2, parts[0].count >= 4, parts[1].count >= 4 else { return nil }

        var hosts = extraHosts
        if !hosts.contains("10.144.144.1") {
            hosts.append("10.144.144.1")
        }
        return ParsedRoom(roomId: String(parts[0]), secret: String(parts[1]), candidateHosts: hosts)
    }

    static func authHex(secret: String) -> String {
        let digest = SHA256.hash(data: Data(("PHUD-V1:" + secret.uppercased()).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func buildIosEasyTierToml(roomId: String, secret: String) -> String {
        let netName = "pockethud_\(roomId.lowercased())"
        let peers = defaultPeers.map { "\n[[peer]]\nuri = \"\($0)\"\n" }.joined()
        return """
        instance_name = "pockethud_iphone"
        hostname = "pockethud-iphone"
        ipv4 = "10.144.144.3/24"
        dhcp = false
        listeners = ["tcp://0.0.0.0:0", "udp://0.0.0.0:0"]

        [network_identity]
        network_name = "\(netName)"
        network_secret = "\(secret.uppercased())"
        \(peers)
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

final class IOSPersonalCompanionEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var muted = false
    @Published var activeHost = ""
    @Published var statusText = ""
    @Published var currentRoom: PersonalRoomParser.ParsedRoom?

    private let audioEngine = AVAudioEngine()
    private var udpFd: Int32 = -1
    private var upSeq: UInt32 = 0
    private var targetIp: String = ""
    private var authToken: String = ""
    private var keepaliveTimer: Timer?
    private var savedBrightness: CGFloat?
    private var screenDisconnectObserver: NSObjectProtocol?

    init() {
        screenDisconnectObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.connected else { return }
            self.disconnect(msg: "检测到头显已拔出，已自动断开并恢复电脑与手机亮度", notifyMac: true)
        }
    }

    deinit {
        if let obs = screenDisconnectObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func connect(rawCode: String) {
        guard let room = PersonalRoomParser.parse(rawCode) else {
            statusText = "请输入电脑端 PocketHUD 显示的连接码（如 U62LQ9-2GZ9Q4U7）"
            return
        }
        UserDefaults.standard.set(rawCode, forKey: "saved_personal_code")
        self.currentRoom = room
        self.authToken = PersonalRoomParser.authHex(secret: room.secret)
        self.connecting = true
        self.statusText = "正在探测同局域网与 EasyTier 跨网通道..."

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self = self else { return }
            if !granted {
                DispatchQueue.main.async {
                    self.connecting = false
                    self.statusText = "请开启麦克风权限，以便后台回传 AirPods 语音至电脑"
                }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let discoveredLan = Self.discoverSameLanHost(roomId: room.roomId)
                var candidates: [String] = []
                if let d = discoveredLan { candidates.append(d) }
                for h in room.candidateHosts where !candidates.contains(h) {
                    candidates.append(h)
                }

                var matchedHost: String?
                for h in candidates {
                    if Self.probeBrokerPing(host: h, authToken: self.authToken) {
                        matchedHost = h
                        break
                    }
                }

                DispatchQueue.main.async {
                    guard let host = matchedHost else {
                        self.connecting = false
                        self.statusText = "未连上电脑：异地请先复制下方 EasyTier 配置到 EasyTier App 启动，再点连接"
                        return
                    }
                    self.startBackgroundMicStreamer(host: host)
                }
            }
        }
    }

    private static func discoverSameLanHost(roomId: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 650_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var bcast = sockaddr_in()
        bcast.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bcast.sin_family = sa_family_t(AF_INET)
        bcast.sin_port = UInt16(48011).bigEndian
        bcast.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

        let msg = Array("PHUD_DISCOVER:\(roomId.uppercased())".utf8)
        _ = msg.withUnsafeBytes { ptr in
            withUnsafePointer(to: &bcast) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, ptr.baseAddress, msg.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var rbuf = [UInt8](repeating: 0, count: 128)
        var peer = sockaddr_in()
        var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                recvfrom(fd, &rbuf, rbuf.count, 0, sa, &plen)
            }
        }
        guard n > 0,
              let reply = String(bytes: rbuf[0..<n], encoding: .utf8),
              reply.hasPrefix("PHUD_HERE:\(roomId.uppercased()):") else {
            return nil
        }
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var addrCopy = peer.sin_addr
        guard inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: ipBuf)
    }

    private static func probeBrokerPing(host: String, authToken: String) -> Bool {
        guard let url = URL(string: "http://\(host):48011/phud/ping") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 1.8)
        req.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if (resp as? HTTPURLResponse)?.statusCode == 200,
               let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["authenticated"] as? Bool) == true {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.0)
        return ok
    }

    private func dimPhoneScreenBrightness() {
        let cur = UIScreen.main.brightness
        if savedBrightness == nil {
            savedBrightness = cur > 0.03 ? cur : 0.55
        }
        UIScreen.main.brightness = 0.01
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func restorePhoneScreenBrightness() {
        if let orig = savedBrightness {
            UIScreen.main.brightness = orig
            savedBrightness = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func startBackgroundMicStreamer(host: String) {
        disconnect(notifyMac: false)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            connecting = false
            statusText = "无法创建 UDP 语音通道"
            return
        }
        self.udpFd = fd
        self.targetIp = host

        do {
            let session = AVAudioSession.sharedInstance()
            // .mixWithOthers allows Moonlight iOS to play Mac BlackHole 16ch desktop audio simultaneously!
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker, .mixWithOthers])
            try session.setActive(true)

            let input = audioEngine.inputNode
            let fmt = input.inputFormat(forBus: 0)
            let inSr = fmt.sampleRate > 0 ? fmt.sampleRate : 48000.0
            let ratio = inSr / 16000.0
            var carry: [Int16] = []
            carry.reserveCapacity(640)
            var pos = 0.0

            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
                guard let self = self, self.connected, !self.muted,
                      let ch0 = buffer.floatChannelData?[0] else { return }
                let n = Int(buffer.frameLength)
                while Int(pos) < n {
                    let s = max(-1.0, min(1.0, Double(ch0[Int(pos)])))
                    carry.append(Int16(s * 32767.0))
                    pos += ratio
                    if carry.count == 320 {
                        self.sendUdpMicFrame(samples: carry)
                        carry.removeAll(keepingCapacity: true)
                    }
                }
                pos -= Double(n)
            }

            audioEngine.prepare()
            try audioEngine.start()
            connecting = false
            connected = true
            activeHost = host
            dimPhoneScreenBrightness()
            keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 18.0, repeats: true) { [weak self] _ in
                guard let self = self, self.connected, !self.activeHost.isEmpty else { return }
                let h = self.activeHost
                let tok = self.authToken
                DispatchQueue.global(qos: .utility).async {
                    _ = Self.probeBrokerPing(host: h, authToken: tok)
                }
            }
            statusText = "🟢 已连通 \(host) · 双端已自动调暗，切去 Moonlight 即可看高刷桌面"
        } catch {
            disconnect(msg: "音频引擎启动失败: \(error.localizedDescription)", notifyMac: false)
        }
    }

    private func sendUdpMicFrame(samples: [Int16]) {
        guard udpFd >= 0 else { return }
        var pkt = Data(capacity: 652)
        pkt.append(contentsOf: [0x50, 0x48, 0x55, 0x44])
        let seq = upSeq
        upSeq &+= 1
        pkt.append(contentsOf: [UInt8((seq >> 24) & 0xFF), UInt8((seq >> 16) & 0xFF), UInt8((seq >> 8) & 0xFF), UInt8(seq & 0xFF)])
        pkt.append(contentsOf: [0x3E, 0x80, 0x00, 0x01])
        for s in samples {
            let u = UInt16(bitPattern: s)
            pkt.append(UInt8(u & 0xFF))
            pkt.append(UInt8((u >> 8) & 0xFF))
        }

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(48010).bigEndian
        _ = targetIp.withCString { inet_pton(AF_INET, $0, &dst.sin_addr) }

        pkt.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(udpFd, base, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func approveMoonlightPin(_ pin: String) {
        let clean = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.range(of: #"^\d{4}$"#, options: .regularExpression) != nil,
              !activeHost.isEmpty,
              let url = URL(string: "http://\(activeHost):48011/phud/autopair") else {
            statusText = "请输入 Moonlight 弹出的 4 位数字 PIN 码"
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 4.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["pin": clean, "name": "iPhone17-PocketHUD"])
        statusText = "正在为 Moonlight 自动批准 PIN \(clean)..."
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            DispatchQueue.main.async {
                if (resp as? HTTPURLResponse)?.statusCode == 200 {
                    self?.statusText = "✅ PIN \(clean) 已自动通过！切回 Moonlight 即可直达高刷桌面"
                } else {
                    self?.statusText = "⚠️ 提交失败，请检查网络连接"
                }
            }
        }.resume()
    }

    func sendShortcut(_ cmd: String) {
        if cmd == "WAKE_OPTION" || cmd == "OPT_SPACE" {
            muted = false
        }
        guard !activeHost.isEmpty, let url = URL(string: "http://\(activeHost):48011/phud/key") else { return }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        var req = URLRequest(url: url, timeoutInterval: 2.5)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authToken, forHTTPHeaderField: "X-PocketHUD-Auth")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["cmd": cmd])
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    func unlockLockedMacViaArd(username: String, password: String) {
        let host = activeHost.isEmpty ? "10.144.144.1" : activeHost
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            statusText = "请填写 Mac 用户名与锁屏密码以执行远程破锁屏"
            return
        }
        UserDefaults.standard.set(cleanUser, forKey: "saved_personal_mac_user")
        UserDefaults.standard.set(password, forKey: "saved_personal_mac_pass")
        statusText = "正在通过 Apple ARD 远程解锁 \(host) 锁屏..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = host.withCString { hPtr in
                cleanUser.withCString { uPtr in
                    password.withCString { pPtr in
                        phud_rfb_unlock_only(hPtr, 5900, uPtr, pPtr, &errBuf, errBuf.count)
                    }
                }
            }
            let errMsg = String(cString: errBuf)
            DispatchQueue.main.async {
                if rc == 0 {
                    self?.statusText = "✅ Mac 锁屏已远程解锁！切去 Moonlight 即可享 60/120 帧丝滑桌面"
                } else {
                    self?.statusText = "⚠️ 远程解锁未成功: \(errMsg)"
                }
            }
        }
    }

    func disconnect(msg: String = "", notifyMac: Bool = true, lockMac: Bool = false) {
        let wasConnected = connected
        let prevHost = activeHost
        let prevToken = authToken

        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning { audioEngine.stop() }
        if udpFd >= 0 {
            close(udpFd)
            udpFd = -1
        }
        connecting = false
        connected = false
        restorePhoneScreenBrightness()
        if !msg.isEmpty { statusText = msg }

        if notifyMac && wasConnected && !prevHost.isEmpty,
           let url = URL(string: "http://\(prevHost):48011/phud/key") {
            var req = URLRequest(url: url, timeoutInterval: 2.0)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(prevToken, forHTTPHeaderField: "X-PocketHUD-Auth")
            let finalCmd = lockMac ? "LOCK_MAC_NOW" : "CLIENT_DISCONNECT"
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["cmd": finalCmd])
            URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
        }
    }
}

final class IOSPersonalGitHubUpdater: ObservableObject {
    static let currentVersion = "1.6.2"
    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var ipaDownloadUrl = ""
    @Published var releaseUrl = "https://github.com/xinna2001/armux/releases"

    private static func compareSemver(_ a: String, _ b: String) -> Int {
        let pa = a.replacingOccurrences(of: "v", with: "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let pb = b.replacingOccurrences(of: "v", with: "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    func check() {
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=10") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-Personal-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
            for item in arr {
                if (item["draft"] as? Bool) == true { continue }
                let tag = (item["tag_name"] as? String) ?? ""
                guard tag.hasPrefix("v"), let first = tag.dropFirst().first, first.isNumber else { continue }
                let ver = String(tag.dropFirst())
                let htmlUrl = (item["html_url"] as? String) ?? "https://github.com/xinna2001/armux/releases"
                var foundIpa = ""
                if let assets = item["assets"] as? [[String: Any]] {
                    for asset in assets {
                        let aname = (asset["name"] as? String) ?? ""
                        if aname.hasSuffix("-ios-arm64.ipa") {
                            foundIpa = (asset["browser_download_url"] as? String) ?? ""
                            break
                        }
                    }
                }
                let newer = Self.compareSemver(ver, Self.currentVersion) > 0
                DispatchQueue.main.async {
                    self?.hasUpdate = newer
                    self?.latestVersion = ver
                    self?.ipaDownloadUrl = foundIpa
                    self?.releaseUrl = htmlUrl
                }
                break
            }
        }.resume()
    }

    func openOneTapUpdate() {
        if !ipaDownloadUrl.isEmpty {
            var comps = URLComponents()
            comps.queryItems = [URLQueryItem(name: "url", value: ipaDownloadUrl)]
            if let encodedQuery = comps.percentEncodedQuery {
                if let sideProbe = URL(string: "sidestore://"),
                   UIApplication.shared.canOpenURL(sideProbe),
                   let sideInstall = URL(string: "sidestore://install?\(encodedQuery)") {
                    UIApplication.shared.open(sideInstall)
                    return
                }
                if let altProbe = URL(string: "altstore://"),
                   UIApplication.shared.canOpenURL(altProbe),
                   let altInstall = URL(string: "altstore://install?\(encodedQuery)") {
                    UIApplication.shared.open(altInstall)
                    return
                }
            }
            if let directIpa = URL(string: ipaDownloadUrl) {
                UIApplication.shared.open(directIpa)
                return
            }
        }
        if let u = URL(string: releaseUrl) {
            UIApplication.shared.open(u)
        }
    }
}

struct PocketHUDPersonalRootView: View {
    @StateObject private var engine = IOSPersonalCompanionEngine()
    @StateObject private var updater = IOSPersonalGitHubUpdater()
    @State private var codeInput: String = UserDefaults.standard.string(forKey: "saved_personal_code") ?? ""
    @State private var pinInput: String = ""
    @State private var blackout = false
    @State private var showArdSheet = false
    @State private var ardUser: String = UserDefaults.standard.string(forKey: "saved_personal_mac_user") ?? ""
    @State private var ardPass: String = UserDefaults.standard.string(forKey: "saved_personal_mac_pass") ?? ""

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.06, blue: 0.12).ignoresSafeArea()

            if !engine.connected {
                VStack(spacing: 14) {
                    if updater.hasUpdate {
                        Button(action: {
                            updater.openOneTapUpdate()
                        }) {
                            Text("⬆️ 发现新版本 v\(updater.latestVersion) · 点击用 SideStore 一键更新")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.cyan.opacity(0.85))
                                .cornerRadius(10)
                        }
                    }
                    Text("🕶️ ARMux 个人版 v1.6.2")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)
                    Text("120帧高刷桌面伴侣 · ARD 远程破锁屏 · 自动压黑与锁屏")
                        .font(.system(size: 12.5))
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)

                    TextField("粘贴连接链接或输入 14 位连接码", text: $codeInput)
                        .font(.system(size: 16, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .padding(13)
                        .background(Color.black.opacity(0.45))
                        .cornerRadius(12)
                        .foregroundColor(.white)

                    Button(action: { engine.connect(rawCode: codeInput) }) {
                        Text(engine.connecting ? "正在连接电脑..." : "🔗 一键连接 Mac 并开启后台 AirPods 麦")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.cyan.opacity(0.85))
                            .cornerRadius(14)
                    }

                    Button(action: {
                        if let r = PersonalRoomParser.parse(codeInput) {
                            UIPasteboard.general.string = PersonalRoomParser.buildIosEasyTierToml(roomId: r.roomId, secret: r.secret)
                            engine.statusText = "✅ 已复制 EasyTier 配置 TOML！打开 iOS EasyTier 导入启动即可异地直连 10.144.144.1"
                        } else {
                            engine.statusText = "请先在上方填入连接码，再复制 EasyTier 跨网配置"
                        }
                    }) {
                        Text("📋 复制异地跨网配置（供 App Store EasyTier 导入）")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.cyan)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.white.opacity(0.07))
                            .cornerRadius(12)
                    }

                    if !engine.statusText.isEmpty {
                        Text(engine.statusText)
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(22)
                .background(Color(red: 0.06, green: 0.11, blue: 0.21))
                .cornerRadius(22)
                .padding(.horizontal, 18)
            } else {
                VStack(spacing: 12) {
                    Text("🟢 已连 \(engine.activeHost) · 双端已调暗 + 后台麦保活中")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.green)

                    HStack(spacing: 8) {
                        TextField("Moonlight 4位PIN", text: $pinInput)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.center)
                            .padding(11)
                            .background(Color.black.opacity(0.45))
                            .cornerRadius(11)
                            .foregroundColor(.white)
                        Button(action: { engine.approveMoonlightPin(pinInput) }) {
                            Text("秒过 PIN")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Color.green.opacity(0.85))
                                .cornerRadius(11)
                        }
                    }

                    Button(action: {
                        if let u = URL(string: "moonlight://") { UIApplication.shared.open(u) }
                    }) {
                        Text("🚀 切到 Moonlight 看高刷桌面（电脑地址 \(engine.activeHost)）")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(.cyan)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(13)
                    }

                    Button(action: { engine.sendShortcut("WAKE_OPTION") }) {
                        Text("⌥ 唤醒语音助手 (Right Option)")
                            .font(.system(size: 17.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                            .background(Color.blue)
                            .cornerRadius(15)
                    }

                    HStack(spacing: 10) {
                        Button(action: { engine.sendShortcut("OPT_SPACE") }) {
                            Text("⌥+Space 对话")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.gray.opacity(0.35))
                                .cornerRadius(13)
                        }
                        Button(action: { engine.sendShortcut("DOUBLE_ESC") }) {
                            Text("⏹ 双击 Esc 打断")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.red.opacity(0.75))
                                .cornerRadius(13)
                        }
                    }

                    HStack(spacing: 10) {
                        Button(action: { showArdSheet = true }) {
                            Text("🔓 远程破锁屏")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.cyan)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.1))
                                .cornerRadius(13)
                        }
                        Button(action: { blackout = true }) {
                            Text("🌑 纯黑揣兜锁")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white.opacity(0.9))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.black)
                                .cornerRadius(13)
                        }
                    }

                    HStack(spacing: 8) {
                        Button(action: { engine.muted.toggle() }) {
                            Text(engine.muted ? "🔇 麦静音" : "🎙️ 开麦中")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(engine.muted ? Color.gray : Color.green.opacity(0.8))
                                .cornerRadius(13)
                        }
                        Button(action: { engine.disconnect(msg: "已断开并自动把电脑锁屏", notifyMac: true, lockMac: true) }) {
                            Text("🔒 断开锁屏")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 13)
                                .background(Color.gray.opacity(0.45))
                                .cornerRadius(13)
                        }
                        Button(action: { engine.disconnect(msg: "已断开（双端恢复原亮度）", notifyMac: true, lockMac: false) }) {
                            Text("断开")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 13)
                                .background(Color.gray.opacity(0.3))
                                .cornerRadius(13)
                        }
                    }

                    if !engine.statusText.isEmpty {
                        Text(engine.statusText)
                            .font(.system(size: 12))
                            .foregroundColor(.cyan)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(20)
                .background(Color(red: 0.06, green: 0.11, blue: 0.21))
                .cornerRadius(22)
                .padding(.horizontal, 18)
            }

            if blackout {
                ZStack {
                    Color.black.ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { }

                    Circle()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6]))
                        .foregroundColor(Color.white.opacity(0.18))
                        .frame(width: 188, height: 188)
                        .contentShape(Circle())
                        .overlay(
                            Text("纯黑 OLED 揣兜防误触锁\n双击 = ⌥ 唤醒 AI\n点右下角解锁或长按解锁")
                                .font(.system(size: 12))
                                .foregroundColor(Color.white.opacity(0.28))
                                .multilineTextAlignment(.center)
                        )
                        .onTapGesture(count: 2) {
                            engine.sendShortcut("WAKE_OPTION")
                        }
                        .onLongPressGesture(minimumDuration: 1.4) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            blackout = false
                        }

                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                blackout = false
                            }) {
                                VStack(spacing: 2) {
                                    Text("🔓").font(.system(size: 14))
                                    Text("解锁").font(.system(size: 10.5, weight: .semibold))
                                }
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.76))
                                .frame(width: 68, height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(Color(red: 0.08, green: 0.11, blue: 0.14).opacity(0.56))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(Color(red: 0.20, green: 0.83, blue: 0.60).opacity(0.34), lineWidth: 1.2)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 15)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showArdSheet) {
            VStack(spacing: 14) {
                Text("🔓 Apple ARD 远程破锁屏")
                    .font(.headline)
                Text("当家里 Mac 处于锁屏界面无法被 Moonlight 抓屏时，一键远程输密捅开锁屏：")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                TextField("Mac 登录用户名", text: $ardUser)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .textFieldStyle(.roundedBorder)
                SecureField("Mac 锁屏密码", text: $ardPass)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 12) {
                    Button("立即远程解锁") {
                        engine.unlockLockedMacViaArd(username: ardUser, password: ardPass)
                        showArdSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    Button("取消") { showArdSheet = false }
                        .buttonStyle(.bordered)
                }
            }
            .padding(22)
        }
        .onAppear {
            updater.check()
        }
        .onChange(of: engine.connected) { isConn in
            if !isConn { blackout = false }
        }
        .onOpenURL { url in
            codeInput = url.absoluteString
            engine.connect(rawCode: codeInput)
        }
    }
}

@main
struct PocketHUDPersonalIOSApp: App {
    var body: some Scene {
        WindowGroup {
            PocketHUDPersonalRootView()
        }
    }
}
