import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - PocketHUD-Voice iOS v1.5.0 All-in-One (Built-in Apple ARD VNC + Dual-Screen AR Glasses Blackout Trackpad + Full-Duplex Voice)

enum IOSVoiceCodeParser {
    static let alphabet: [Character] = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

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
        guard chk == (((a ^ b ^ c ^ d) ^ 0x5A) & 0x07) else { return nil }
        return "\(a).\(b).\(c).\(d)"
    }

    static func parse(_ raw: String) -> (hosts: [String], port: UInt16, secret: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("phudvoice://"), let comps = URLComponents(string: trimmed) {
            let code = (comps.host ?? "").uppercased()
            let parts = code.split(separator: "-")
            if parts.count == 2, parts[0].count == 7 {
                var hosts: [String] = []
                if let ip = decodeIpv4(String(parts[0])) { hosts.append(ip) }
                if let ipsStr = comps.queryItems?.first(where: { $0.name == "ips" })?.value {
                    for h in ipsStr.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !h.isEmpty && !hosts.contains(h) {
                        hosts.append(h)
                    }
                }
                let p = UInt16(comps.queryItems?.first(where: { $0.name == "port" })?.value ?? "48020") ?? 48020
                if !hosts.isEmpty { return (hosts, p, String(parts[1])) }
            }
        }

        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        let parts = compact.split(separator: "-")
        if parts.count == 2 {
            let left = String(parts[0])
            let right = String(parts[1]).uppercased()
            if left.count == 7, let ip = decodeIpv4(left.uppercased()) {
                return ([ip], 48020, right)
            }
            let octets = left.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 && right.count >= 4 {
                return ([left], 48020, right)
            }
        }
        return nil
    }

    static func authHex(secret: String) -> String {
        let digest = SHA256.hash(data: Data(("PHUD-VOICE-V1:" + secret.uppercased()).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Built-in C11 Apple ARD Type-30 VNC Engine Wrapper

final class IOSBuiltinVncEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var desktopImage: CGImage?
    @Published var fbSize = CGSize(width: 1280, height: 800)
    @Published var cursorPos = CGPoint(x: 640, y: 400)
    @Published var errorMessage = ""

    private var rfbPtr: OpaquePointer?
    private let ptrLock = NSLock()
    private var running = false

    func start(host: String, username: String, password: String) {
        stop()
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "bytedance" : username.trimmingCharacters(in: .whitespacesAndNewlines)

        connecting = true
        connected = false
        errorMessage = ""

        guard let cli = phud_rfb_create() else {
            connecting = false
            errorMessage = "初始化桌面引擎失败"
            return
        }
        ptrLock.lock()
        rfbPtr = cli
        running = true
        ptrLock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = cleanHost.withCString { hPtr in
                cleanUser.withCString { uPtr in
                    password.withCString { pPtr in
                        phud_rfb_connect(cli, hPtr, 5900, uPtr, pPtr, &errBuf, errBuf.count)
                    }
                }
            }
            if rc != 0 {
                let msg = String(cString: errBuf)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.connecting = false
                    self.connected = false
                    self.errorMessage = msg.isEmpty ? "桌面连接失败" : msg
                    self.stop()
                }
                return
            }

            var w: Int32 = 1280
            var h: Int32 = 800
            _ = phud_rfb_get_dimensions(cli, &w, &h)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.fbSize = CGSize(width: CGFloat(w), height: CGFloat(h))
                self.cursorPos = CGPoint(x: CGFloat(w) * 0.5, y: CGFloat(h) * 0.5)
                self.connecting = false
                self.connected = true
            }

            var pixelBuf = [UInt8]()
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

            while true {
                guard let self = self else { break }
                self.ptrLock.lock()
                let isRun = self.running && self.rfbPtr == cli
                self.ptrLock.unlock()
                if !isRun { break }

                let stepRc = phud_rfb_step(cli)
                if stepRc < 0 { break }
                if stepRc == 1 {
                    var cw: Int32 = 0
                    var ch: Int32 = 0
                    let need = phud_rfb_copy_bgra(cli, nil, 0, &cw, &ch)
                    if need > 0 && cw > 0 && ch > 0 {
                        if pixelBuf.count < need {
                            pixelBuf = [UInt8](repeating: 0, count: need)
                        }
                        _ = pixelBuf.withUnsafeMutableBufferPointer { bPtr in
                            phud_rfb_copy_bgra(cli, bPtr.baseAddress, bPtr.count, &cw, &ch)
                        }
                        let data = Data(bytes: pixelBuf, count: need) as CFData
                        if let provider = CGDataProvider(data: data),
                           let cgImg = CGImage(
                               width: Int(cw),
                               height: Int(ch),
                               bitsPerComponent: 8,
                               bitsPerPixel: 32,
                               bytesPerRow: Int(cw) * 4,
                               space: colorSpace,
                               bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                               provider: provider,
                               decode: nil,
                               shouldInterpolate: true,
                               intent: .defaultIntent
                           ) {
                            let sz = CGSize(width: CGFloat(cw), height: CGFloat(ch))
                            DispatchQueue.main.async {
                                self.fbSize = sz
                                self.desktopImage = cgImg
                            }
                        }
                    }
                }
            }

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.running {
                    self.connected = false
                    self.connecting = false
                }
            }
        }
    }

    func stop() {
        ptrLock.lock()
        running = false
        let old = rfbPtr
        rfbPtr = nil
        ptrLock.unlock()

        if let p = old {
            phud_rfb_close(p)
            DispatchQueue.global(qos: .utility).async {
                phud_rfb_destroy(p)
            }
        }
        connected = false
        connecting = false
        desktopImage = nil
    }

    func moveRelative(dx: CGFloat, dy: CGFloat) {
        guard connected else { return }
        let nx = max(0, min(fbSize.width - 1, cursorPos.x + dx))
        let ny = max(0, min(fbSize.height - 1, cursorPos.y + dy))
        cursorPos = CGPoint(x: nx, y: ny)
        let ux = UInt16(nx)
        let uy = UInt16(ny)
        ptrLock.lock()
        let p = rfbPtr
        ptrLock.unlock()
        if let cli = p {
            DispatchQueue.global(qos: .userInteractive).async {
                _ = phud_rfb_send_pointer(cli, 0, ux, uy)
            }
        }
    }

    func click(buttonMask: UInt8 = 1, at normPoint: CGPoint? = nil) {
        guard connected else { return }
        if let np = normPoint {
            let nx = max(0, min(fbSize.width - 1, np.x * fbSize.width))
            let ny = max(0, min(fbSize.height - 1, np.y * fbSize.height))
            cursorPos = CGPoint(x: nx, y: ny)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let ux = UInt16(cursorPos.x)
        let uy = UInt16(cursorPos.y)
        ptrLock.lock()
        let p = rfbPtr
        ptrLock.unlock()
        if let cli = p {
            DispatchQueue.global(qos: .userInteractive).async {
                _ = phud_rfb_send_pointer(cli, buttonMask, ux, uy)
                usleep(22_000)
                _ = phud_rfb_send_pointer(cli, 0, ux, uy)
            }
        }
    }

    func scroll(up: Bool) {
        click(buttonMask: up ? 8 : 16)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        ptrLock.lock()
        let p = rfbPtr
        ptrLock.unlock()
        if let cli = p {
            DispatchQueue.global(qos: .userInitiated).async {
                text.withCString { cStr in
                    _ = phud_rfb_send_ascii_text(cli, cStr)
                }
            }
        }
    }

    func sendKeysym(_ keysym: UInt32) {
        ptrLock.lock()
        let p = rfbPtr
        ptrLock.unlock()
        if let cli = p {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = phud_rfb_send_key(cli, 1, keysym)
                usleep(20_000)
                _ = phud_rfb_send_key(cli, 0, keysym)
            }
        }
    }
}

// MARK: - Shared Session Coordinator + iOS 16+ Dual-Screen ExternalDisplay AR Glasses Engine

final class SharedVoiceDesktopHub: ObservableObject {
    static let shared = SharedVoiceDesktopHub()

    let voice = IOSDuplexAudioEngine()
    let vnc = IOSBuiltinVncEngine()
    @Published var externalGlassesConnected: Bool = (UIScreen.screens.count > 1)

    private init() {}

    func handleGlassesUnplugged() {
        externalGlassesConnected = false
        if voice.connected || vnc.connected {
            vnc.stop()
            voice.userDisconnect(reason: "检测到头显拔出，已自动断开并把电脑重新锁屏")
        }
    }
}

struct ExternalGlassesDesktopView: View {
    @ObservedObject var vnc: IOSBuiltinVncEngine

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                if let cgImg = vnc.desktopImage {
                    let fw = max(1, vnc.fbSize.width)
                    let fh = max(1, vnc.fbSize.height)
                    let scale = min(geo.size.width / fw, geo.size.height / fh)
                    let dw = fw * scale
                    let dh = fh * scale
                    let ox = (geo.size.width - dw) * 0.5
                    let oy = (geo.size.height - dh) * 0.5

                    Image(decorative: cgImg, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: dw, height: dh)
                        .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                    Circle()
                        .fill(Color.green)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .frame(width: 14, height: 14)
                        .position(
                            x: ox + (vnc.cursorPos.x / fw) * dw,
                            y: oy + (vnc.cursorPos.y / fh) * dh
                        )
                } else {
                    Text("🕶️ ARMux 空间桌面连接中...")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.green)
                }
            }
        }
    }
}

final class ExternalGlassesSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let winScene = scene as? UIWindowScene else { return }
        let win = UIWindow(windowScene: winScene)
        win.rootViewController = UIHostingController(rootView: ExternalGlassesDesktopView(vnc: SharedVoiceDesktopHub.shared.vnc))
        win.isHidden = false
        self.window = win
        DispatchQueue.main.async {
            SharedVoiceDesktopHub.shared.externalGlassesConnected = true
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
        DispatchQueue.main.async {
            SharedVoiceDesktopHub.shared.handleGlassesUnplugged()
        }
    }
}

final class ExternalDisplayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let cfg = UISceneConfiguration(name: "ExternalGlassesHUD", sessionRole: connectingSceneSession.role)
            cfg.delegateClass = ExternalGlassesSceneDelegate.self
            return cfg
        }
        return UISceneConfiguration(name: "DefaultPhoneConfiguration", sessionRole: connectingSceneSession.role)
    }
}

// MARK: - GitHub Release Version Checker (v1.6.0)

final class IOSGitHubUpdater: ObservableObject {
    static let currentVersion = "1.6.0"
    @Published var hasUpdate = false
    @Published var latestVersion = ""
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

    func check(safeEdition: Bool = true) {
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=10") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
            for item in arr {
                if (item["draft"] as? Bool) == true { continue }
                let tag = (item["tag_name"] as? String) ?? ""
                var ver = ""
                if safeEdition && tag.hasPrefix("voice-v") {
                    ver = String(tag.dropFirst("voice-v".count))
                } else if !safeEdition && tag.hasPrefix("v"), let first = tag.dropFirst().first, first.isNumber {
                    ver = String(tag.dropFirst())
                }
                if ver.isEmpty { continue }
                let htmlUrl = (item["html_url"] as? String) ?? "https://github.com/xinna2001/armux/releases"
                let newer = Self.compareSemver(ver, Self.currentVersion) > 0
                DispatchQueue.main.async {
                    self?.hasUpdate = newer
                    self?.latestVersion = ver
                    self?.releaseUrl = htmlUrl
                }
                break
            }
        }.resume()
    }
}

// MARK: - Full-Duplex Intranet Voice Engine (:48020)

final class IOSDuplexAudioEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var muted = false
    @Published var statusMessage = ""
    @Published var activeHost = ""
    @Published var feishuStatusMessage = ""
    @Published var lastMeetingUrl = ""
    @Published var macVncUser = UserDefaults.standard.string(forKey: "saved_mac_user") ?? "bytedance"

    private var connection: NWConnection?
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var playerAttached = false
    private var upSeq: UInt32 = 0
    private var pingTimer: Timer?
    private var savedBrightness: CGFloat?
    private let downFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    func connectAllInOne(rawInput: String, macUser: String, macPassword: String) {
        guard let parsed = IOSVoiceCodeParser.parse(rawInput), !parsed.hosts.isEmpty else {
            statusMessage = "请输入电脑端显示的 14 位连接码或 IP-密钥"
            return
        }
        let cleanUser = macUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "bytedance" : macUser.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(rawInput, forKey: "saved_voice_code")
        UserDefaults.standard.set(cleanUser, forKey: "saved_mac_user")
        UserDefaults.standard.set(macPassword, forKey: "saved_mac_pass")
        macVncUser = cleanUser
        feishuStatusMessage = ""
        lastMeetingUrl = ""

        if !macPassword.isEmpty {
            SharedVoiceDesktopHub.shared.vnc.start(host: parsed.hosts[0], username: cleanUser, password: macPassword)
        }

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !granted {
                    self.statusMessage = "请允许麦克风权限以开启蓝牙耳机全双工语音"
                    return
                }
                self.tryConnectCandidates(hosts: parsed.hosts, index: 0, port: parsed.port, secret: parsed.secret, macUser: cleanUser, macPass: macPassword)
            }
        }
    }

    private func tryConnectCandidates(hosts: [String], index: Int, port: UInt16, secret: String, macUser: String, macPass: String) {
        guard index < hosts.count else {
            disconnect(message: "未连上电脑语音：请确认手机已开启飞连 VPN")
            return
        }
        let host = hosts[index]
        disconnect()
        connecting = true
        statusMessage = "正在通过飞连连接 \(host)..."

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.performHandshake(conn: conn, host: host, authHex: IOSVoiceCodeParser.authHex(secret: secret), macUser: macUser, macPass: macPass)
                case .failed:
                    if index + 1 < hosts.count {
                        self.tryConnectCandidates(hosts: hosts, index: index + 1, port: port, secret: secret, macUser: macUser, macPass: macPass)
                    } else {
                        self.disconnect(message: "连接失败：请确认已开飞连 VPN 且连接码一致")
                    }
                default:
                    break
                }
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .userInteractive))
    }

    private func performHandshake(conn: NWConnection, host: String, authHex: String, macUser: String, macPass: String) {
        let cmd = Data("AUTH \(authHex)\n".utf8)
        conn.send(content: cmd, completion: .contentProcessed { [weak self] err in
            if err != nil {
                DispatchQueue.main.async { self?.disconnect(message: "握手发送失败") }
                return
            }
            conn.receive(minimumIncompleteLength: 7, maximumLength: 64) { data, _, _, rxErr in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    let resp = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    if rxErr == nil && resp.hasPrefix("OK PHV1") {
                        self.connecting = false
                        self.connected = true
                        self.activeHost = host
                        self.statusMessage = ""
                        let vnc = SharedVoiceDesktopHub.shared.vnc
                        if !macPass.isEmpty && !vnc.connected && !vnc.connecting {
                            vnc.start(host: host, username: macUser, password: macPass)
                        }
                        if SharedVoiceDesktopHub.shared.externalGlassesConnected {
                            self.dimPhoneScreenBrightness()
                        } else {
                            UIApplication.shared.isIdleTimerDisabled = true
                        }
                        self.startAudioSessionAndLoops(conn: conn)
                    } else {
                        self.disconnect(message: "密钥校验未通过，请核对连接码")
                    }
                }
            }
        })
    }

    func dimPhoneScreenBrightness() {
        let cur = UIScreen.main.brightness
        if savedBrightness == nil {
            savedBrightness = cur > 0.03 ? cur : 0.55
        }
        UIScreen.main.brightness = 0.01
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func restorePhoneScreenBrightness() {
        if let orig = savedBrightness {
            UIScreen.main.brightness = orig
            savedBrightness = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func startAudioSessionAndLoops(conn: NWConnection) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker, .mixWithOthers])
            try session.setActive(true)

            if !playerAttached {
                audioEngine.attach(playerNode)
                audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: downFormat)
                playerAttached = true
            }

            let inputNode = audioEngine.inputNode
            let hwFormat = inputNode.inputFormat(forBus: 0)
            let inSr = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48000.0
            let ratio = inSr / 16000.0
            var carry: [Int16] = []
            carry.reserveCapacity(640)
            var pos = 0.0

            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                guard let self = self, self.connected, !self.muted,
                      let ch0 = buffer.floatChannelData?[0] else { return }
                let n = Int(buffer.frameLength)
                while Int(pos) < n {
                    let s = max(-1.0, min(1.0, Double(ch0[Int(pos)])))
                    carry.append(Int16(s * 32767.0))
                    pos += ratio
                    if carry.count == 320 {
                        self.sendAudioUpFrame(conn: conn, samples: carry)
                        carry.removeAll(keepingCapacity: true)
                    }
                }
                pos -= Double(n)
            }

            audioEngine.prepare()
            try audioEngine.start()
            playerNode.play()

            receiveNextFrameHeader(conn: conn)
            pingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                guard let self = self, self.connected else { return }
                let ping = Data([0x50, 0x48, 0x56, 0x31, 0x04, 0x00, 0x00, 0x00])
                conn.send(content: ping, completion: .contentProcessed { _ in })
            }
        } catch {
            disconnect(message: "启动音频引擎失败: \(error.localizedDescription)")
        }
    }

    private func sendAudioUpFrame(conn: NWConnection, samples: [Int16]) {
        let phudLen = 12 + samples.count * 2
        var pkt = Data(capacity: 8 + phudLen)
        pkt.append(contentsOf: [0x50, 0x48, 0x56, 0x31, 0x01, 0x00, UInt8((phudLen >> 8) & 0xFF), UInt8(phudLen & 0xFF)])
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
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func receiveNextFrameHeader(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 8, maximumLength: 8) { [weak self] hdrData, _, isComplete, err in
            guard let self = self else { return }
            guard err == nil, let h = hdrData, h.count == 8,
                  h[0] == 0x50, h[1] == 0x48, h[2] == 0x56, h[3] == 0x31 else {
                if !isComplete { DispatchQueue.main.async { self.disconnect(message: "语音连接已断开") } }
                return
            }
            let ftype = h[4]
            let flen = (Int(h[6]) << 8) | Int(h[7])
            if flen == 0 {
                self.receiveNextFrameHeader(conn: conn)
                return
            }
            conn.receive(minimumIncompleteLength: flen, maximumLength: flen) { payload, _, _, pErr in
                guard pErr == nil, let p = payload, p.count == flen else {
                    DispatchQueue.main.async { self.disconnect(message: "语音流中断") }
                    return
                }
                if ftype == 0x02 && p.count > 12 {
                    self.enqueueDownlinkPcm(p)
                } else if ftype == 0x06, let meta = String(data: p, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    DispatchQueue.main.async { self.handleMetaMessage(meta) }
                }
                self.receiveNextFrameHeader(conn: conn)
            }
        }
    }

    private func handleMetaMessage(_ meta: String) {
        if meta == "SUPERSEDED" {
            SharedVoiceDesktopHub.shared.vnc.stop()
            disconnect(message: "已在另一台手机接管语音，本机已自动释放")
        } else if meta.hasPrefix("VNC_USER:") {
            let u = String(meta.dropFirst("VNC_USER:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty { macVncUser = u }
        } else if meta.hasPrefix("MEETING_URL:") {
            let murl = String(meta.dropFirst("MEETING_URL:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !murl.isEmpty, let u = URL(string: murl) {
                lastMeetingUrl = murl
                feishuStatusMessage = "✅ Mac 飞书会议已开启共享桌面，正在自动跳入飞书..."
                UIApplication.shared.open(u)
            }
        } else if meta.hasPrefix("FEISHU_STATE:") {
            let rest = String(meta.dropFirst("FEISHU_STATE:".count))
            if let colon = rest.firstIndex(of: ":") {
                feishuStatusMessage = String(rest[rest.index(after: colon)...])
            } else {
                feishuStatusMessage = rest
            }
        }
    }

    private func enqueueDownlinkPcm(_ phud: Data) {
        let bytes = [UInt8](phud)
        let sampleCount = (bytes.count - 12) / 2
        guard sampleCount > 0,
              let pcmBuf = AVAudioPCMBuffer(pcmFormat: downFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = pcmBuf.floatChannelData?[0] else { return }
        pcmBuf.frameLength = AVAudioFrameCount(sampleCount)
        for i in 0..<sampleCount {
            let lo = UInt16(bytes[12 + i * 2])
            let hi = UInt16(bytes[12 + i * 2 + 1]) << 8
            let s = Int16(bitPattern: lo | hi)
            dst[i] = Float(s) / 32768.0
        }
        playerNode.scheduleBuffer(pcmBuf, completionHandler: nil)
    }

    func sendCommand(_ name: String, haptic: Bool = true) {
        guard connected, let conn = connection else { return }
        if haptic { UIImpactFeedbackGenerator(style: .heavy).impactOccurred() }
        let body = Array(name.utf8)
        guard body.count <= 1024 else { return }
        var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)])
        frame.append(contentsOf: body)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    func userDisconnect(reason: String = "已断开（电脑已自动重新锁屏，双端恢复原亮度）") {
        SharedVoiceDesktopHub.shared.vnc.stop()
        if connected, let conn = connection {
            let body = Array("END_SESSION".utf8)
            var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(body.count)])
            frame.append(contentsOf: body)
            conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                DispatchQueue.main.async { self?.disconnect(message: reason) }
            })
        } else {
            disconnect(message: reason)
        }
    }

    func disconnect(message: String = "") {
        pingTimer?.invalidate()
        pingTimer = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning { audioEngine.stop() }
        connection?.cancel()
        connection = nil
        connecting = false
        connected = false
        restorePhoneScreenBrightness()
        statusMessage = message
    }
}

// MARK: - Phone Main UI (Setup Card + Interactive Desktop OR Pure Black OLED Dual-Screen Trackpad)

struct PocketHUDVoiceRootView: View {
    @ObservedObject private var hub = SharedVoiceDesktopHub.shared
    @ObservedObject private var voice = SharedVoiceDesktopHub.shared.voice
    @ObservedObject private var vnc = SharedVoiceDesktopHub.shared.vnc
    @StateObject private var updater = IOSGitHubUpdater()

    @State private var codeText: String = UserDefaults.standard.string(forKey: "saved_voice_code") ?? ""
    @State private var macUserText: String = UserDefaults.standard.string(forKey: "saved_mac_user") ?? "bytedance"
    @State private var macPassText: String = UserDefaults.standard.string(forKey: "saved_mac_pass") ?? ""
    @State private var showUserEditor = false
    @State private var manualBlackoutPad = false
    @State private var pocketLocked = false
    @State private var showKeyboardSheet = false
    @State private var keyboardInput = ""
    @State private var lastDragPos: CGPoint?

    private var isWorkspaceActive: Bool {
        voice.connected || vnc.connected
    }

    private var useBlackoutTrackpad: Bool {
        hub.externalGlassesConnected || manualBlackoutPad
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !isWorkspaceActive {
                VStack(spacing: 13) {
                    if updater.hasUpdate {
                        Button(action: {
                            if let u = URL(string: updater.releaseUrl) { UIApplication.shared.open(u) }
                        }) {
                            Text("⬆️ 发现新版本 v\(updater.latestVersion) · 点击下载更新")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.cyan.opacity(0.85))
                                .cornerRadius(10)
                        }
                    }

                    HStack {
                        Text("🕶️ ARMux 安全版 v1.6.0")
                            .font(.system(size: 20.5, weight: .bold))
                            .foregroundColor(.white)
                        Spacer()
                        Button(action: { showUserEditor.toggle() }) {
                            Text("⚙️")
                                .font(.system(size: 19))
                        }
                    }

                    Text("同网段内置 VNC 桌面 · 跨飞连自动支持一键飞书投屏回退\n插 USB-C 头显自动开启「眼镜亮桌面 · 手机纯黑触控板」")
                        .font(.system(size: 12))
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)

                    TextField("输入电脑 14 位连接码或 IP-密钥", text: $codeText)
                        .font(.system(size: 16.5, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .cornerRadius(12)
                        .foregroundColor(.white)

                    if showUserEditor {
                        TextField("Mac 用户名（默认 bytedance）", text: $macUserText)
                            .font(.system(size: 15, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .padding(12)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(12)
                            .foregroundColor(.cyan)

                        Button(action: { updater.check(safeEdition: true) }) {
                            Text("🔄 检查 GitHub 新版本 (当前 v1.6.0)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.cyan)
                        }
                    }

                    SecureField("Mac 锁屏密码（同网段解锁 VNC 用，跨飞连可留空）", text: $macPassText)
                        .font(.system(size: 14.5, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .cornerRadius(12)
                        .foregroundColor(.white)

                    Button(action: {
                        if voice.connecting || vnc.connecting {
                            voice.userDisconnect(reason: "已取消连接")
                        } else {
                            voice.connectAllInOne(rawInput: codeText, macUser: macUserText, macPassword: macPassText)
                        }
                    }) {
                        Text((voice.connecting || vnc.connecting) ? "取消连接" : "🚀 一键连接（桌面 + 飞书回退 + 全双工语音）")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.green.opacity(0.86))
                            .cornerRadius(14)
                    }

                    let msg = !vnc.errorMessage.isEmpty ? vnc.errorMessage : voice.statusMessage
                    if !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(22)
                .background(Color(red: 0.05, green: 0.13, blue: 0.16))
                .cornerRadius(22)
                .padding(.horizontal, 18)
            } else {
                // Active Full-Screen Built-in Desktop OR Dual-Screen Pure Black OLED Trackpad
                GeometryReader { geo in
                    ZStack {
                        Color.black.ignoresSafeArea()

                        if useBlackoutTrackpad {
                            VStack(spacing: 8) {
                                Text(hub.externalGlassesConnected ? "🕶️ 眼镜独立显示桌面中 · 手机纯黑触控板" : "🌑 手机纯黑触控板模式")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(Color.white.opacity(0.28))
                                Text("单指滑动移鼠标 · 轻点左键 · 长按右键")
                                    .font(.system(size: 12))
                                    .foregroundColor(Color.white.opacity(0.2))
                            }
                        } else if let cgImg = vnc.desktopImage {
                            let fw = max(1, vnc.fbSize.width)
                            let fh = max(1, vnc.fbSize.height)
                            let scale = min(geo.size.width / fw, geo.size.height / fh)
                            let dw = fw * scale
                            let dh = fh * scale
                            let ox = (geo.size.width - dw) * 0.5
                            let oy = (geo.size.height - dh) * 0.5

                            Image(decorative: cgImg, scale: 1.0)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: dw, height: dh)
                                .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                            Circle()
                                .fill(Color.green)
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.8))
                                .frame(width: 11, height: 11)
                                .position(
                                    x: ox + (vnc.cursorPos.x / fw) * dw,
                                    y: oy + (vnc.cursorPos.y / fh) * dh
                                )
                        } else if voice.connected && !vnc.connecting {
                            VStack(spacing: 12) {
                                Text("🟢 全双工 AI 语音与远程触控已接通")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor(.green)
                                Text(voice.feishuStatusMessage.isEmpty
                                     ? "检测到当前跨飞连网段限制了 5900 VNC 端口\n可一键拉起工位 Mac 飞书会议看桌面，本页黑色区域继续当 Mac 触控板"
                                     : voice.feishuStatusMessage)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.gray)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 18)
                                Button(action: {
                                    if !voice.lastMeetingUrl.isEmpty, let u = URL(string: voice.lastMeetingUrl) {
                                        UIApplication.shared.open(u)
                                    } else {
                                        voice.sendCommand("START_FEISHU_SHARE")
                                    }
                                }) {
                                    Text(voice.lastMeetingUrl.isEmpty ? "📹 一键拉起 Mac 飞书会议投屏" : "🎥 重新跳回飞书会议看桌面")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 22)
                                        .padding(.vertical, 13)
                                        .background(Color.green.opacity(0.86))
                                        .cornerRadius(13)
                                }
                            }
                            .padding(20)
                            .background(Color(red: 0.05, green: 0.13, blue: 0.16))
                            .cornerRadius(18)
                            .padding(.horizontal, 24)
                        } else {
                            Text("正在解锁并加载 Mac 桌面画面...")
                                .font(.system(size: 14))
                                .foregroundColor(.gray)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                if let prev = lastDragPos {
                                    let dx = (val.location.x - prev.x) * 1.85
                                    let dy = (val.location.y - prev.y) * 1.85
                                    if vnc.connected {
                                        vnc.moveRelative(dx: dx, dy: dy)
                                    } else if voice.connected {
                                        let ix = Int(dx.rounded())
                                        let iy = Int(dy.rounded())
                                        if ix != 0 || iy != 0 {
                                            voice.sendCommand("MOUSE_REL:\(ix),\(iy)", haptic: false)
                                        }
                                    }
                                }
                                lastDragPos = val.location
                            }
                            .onEnded { val in
                                lastDragPos = nil
                                let dist = hypot(val.translation.width, val.translation.height)
                                if dist < 8 {
                                    if vnc.connected {
                                        if !useBlackoutTrackpad {
                                            let fw = max(1, vnc.fbSize.width)
                                            let fh = max(1, vnc.fbSize.height)
                                            let scale = min(geo.size.width / fw, geo.size.height / fh)
                                            let dw = fw * scale
                                            let dh = fh * scale
                                            let ox = (geo.size.width - dw) * 0.5
                                            let oy = (geo.size.height - dh) * 0.5
                                            if val.location.x >= ox && val.location.x <= ox + dw && val.location.y >= oy && val.location.y <= oy + dh {
                                                vnc.click(buttonMask: 1, at: CGPoint(x: (val.location.x - ox) / dw, y: (val.location.y - oy) / dh))
                                                return
                                            }
                                        }
                                        vnc.click(buttonMask: 1)
                                    } else if voice.connected {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        voice.sendCommand("MOUSE_CLICK:1", haptic: false)
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.55).onEnded { _ in
                            if vnc.connected {
                                vnc.click(buttonMask: 4)
                            } else if voice.connected {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                voice.sendCommand("MOUSE_CLICK:2", haptic: false)
                            }
                        }
                    )
                }

                // Floating Compact HUD Controls
                VStack {
                    Text(hub.externalGlassesConnected ? "🕶️ 双屏头显在线 (\(voice.activeHost))" : "🟢 全双工在线 (\(voice.activeHost))")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.green.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(99)
                        .padding(.top, 6)

                    Spacer()

                    HStack(spacing: 5) {
                        hudButton("⌥ AI", Color.cyan.opacity(0.85)) { voice.sendCommand("WAKE_OPTION") }
                        hudButton("⏹ Esc", Color.red.opacity(0.75)) { voice.sendCommand("DOUBLE_ESC") }
                        hudButton("📹 飞书", Color.green.opacity(0.78)) { voice.sendCommand("START_FEISHU_SHARE") }
                        hudButton("⌨️ 键盘", Color.gray.opacity(0.45)) { showKeyboardSheet = true }
                        hudButton(useBlackoutTrackpad ? "🖥️ 画面" : "🕶️ 黑屏", Color.blue.opacity(0.65)) {
                            manualBlackoutPad.toggle()
                            if manualBlackoutPad || hub.externalGlassesConnected {
                                voice.dimPhoneScreenBrightness()
                            } else {
                                voice.restorePhoneScreenBrightness()
                            }
                        }
                        hudButton(voice.muted ? "🔇 静音" : "🎙️ 开麦", voice.muted ? Color.gray : Color.green.opacity(0.8)) {
                            voice.muted.toggle()
                        }
                        hudButton("🔒 断开", Color.gray.opacity(0.4)) {
                            manualBlackoutPad = false
                            pocketLocked = false
                            voice.userDisconnect()
                        }
                    }
                    .padding(8)
                    .background(Color(red: 0.04, green: 0.10, blue: 0.13).opacity(0.9))
                    .cornerRadius(16)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }

            if pocketLocked {
                Color.black.ignoresSafeArea()
                    .overlay(
                        Circle()
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6]))
                            .foregroundColor(Color.white.opacity(0.18))
                            .frame(width: 200, height: 200)
                            .overlay(
                                Text("纯黑省电揣兜中\n双击 = ⌥ 唤醒 AI\n长按 1.5 秒 = 解锁")
                                    .font(.system(size: 12))
                                    .foregroundColor(Color.white.opacity(0.28))
                                    .multilineTextAlignment(.center)
                            )
                    )
                    .onTapGesture(count: 2) { voice.sendCommand("WAKE_OPTION") }
                    .onLongPressGesture(minimumDuration: 1.4) {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        pocketLocked = false
                        if !useBlackoutTrackpad { voice.restorePhoneScreenBrightness() }
                    }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showKeyboardSheet) {
            VStack(spacing: 14) {
                Text("⌨️ 发送文字或按键到 Mac")
                    .font(.headline)
                TextField("输入文字或终端指令...", text: $keyboardInput)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                HStack(spacing: 10) {
                    Button("发送并回车 ⏎") {
                        if vnc.connected {
                            vnc.sendText(keyboardInput + "\n")
                        } else if voice.connected {
                            if !keyboardInput.isEmpty { voice.sendCommand("KEY_TEXT:" + keyboardInput, haptic: false) }
                            voice.sendCommand("KEY_SPECIAL:ENTER", haptic: false)
                        }
                        keyboardInput = ""
                        showKeyboardSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    Button("退格 ⌫") {
                        if vnc.connected { vnc.sendKeysym(0xFF08) }
                        else { voice.sendCommand("KEY_SPECIAL:BACKSPACE", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("回车 ⏎") {
                        if vnc.connected { vnc.sendKeysym(0xFF0D) }
                        else { voice.sendCommand("KEY_SPECIAL:ENTER", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("关闭") { showKeyboardSheet = false }.buttonStyle(.bordered)
                }
            }
            .padding()
        }
        .onAppear {
            updater.check(safeEdition: true)
        }
        .onChange(of: hub.externalGlassesConnected) { ext in
            if ext && isWorkspaceActive {
                voice.dimPhoneScreenBrightness()
            } else if !ext && !manualBlackoutPad && !pocketLocked {
                voice.restorePhoneScreenBrightness()
            }
        }
        .onOpenURL { url in
            codeText = url.absoluteString
            if !macPassText.isEmpty {
                voice.connectAllInOne(rawInput: codeText, macUser: macUserText, macPassword: macPassText)
            }
        }
    }

    private func hudButton(_ label: String, _ bg: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(bg)
                .cornerRadius(10)
        }
    }
}

@main
struct PocketHUDVoiceiOSApp: App {
    @UIApplicationDelegateAdaptor(ExternalDisplayAppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            PocketHUDVoiceRootView()
        }
    }
}
