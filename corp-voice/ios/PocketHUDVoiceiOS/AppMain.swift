import AVFoundation
import CryptoKit
import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - iOS Native Base32 Intranet Code Parser & PHV1 v1.3.0 Full-Duplex + Auto-Brightness Engine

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

        let compact = trimmed.replacingOccurrences(of: " ", with: "").uppercased()
        let parts = compact.split(separator: "-")
        if parts.count == 2, parts[0].count == 7, let ip = decodeIpv4(String(parts[0])) {
            return ([ip], 48020, String(parts[1]))
        }
        return nil
    }

    static func authHex(secret: String) -> String {
        let digest = SHA256.hash(data: Data(("PHUD-VOICE-V1:" + secret.uppercased()).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

final class IOSDuplexAudioEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var muted = false
    @Published var statusMessage = ""
    @Published var activeHost = ""
    @Published var meetingJoinUrl = ""

    private var connection: NWConnection?
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var playerAttached = false
    private var upSeq: UInt32 = 0
    private var pingTimer: Timer?
    private var savedBrightness: CGFloat?
    private var didAutoOpenMeeting = false
    private var screenDisconnectObserver: NSObjectProtocol?
    private let downFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    init() {
        screenDisconnectObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.connected else { return }
            self.userDisconnect(reason: "检测到头显已拔出，已自动断开并恢复双端亮度")
        }
    }

    deinit {
        if let obs = screenDisconnectObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func connect(rawInput: String) {
        guard let parsed = IOSVoiceCodeParser.parse(rawInput), !parsed.hosts.isEmpty else {
            statusMessage = "请输入电脑端 PocketHUD-Voice 显示的 14 位连接码"
            return
        }
        UserDefaults.standard.set(rawInput, forKey: "saved_voice_code")
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !granted {
                    self.statusMessage = "需要允许麦克风权限才能使用蓝牙耳机双工通话"
                    return
                }
                self.tryConnectCandidates(hosts: parsed.hosts, index: 0, port: parsed.port, secret: parsed.secret)
            }
        }
    }

    private func tryConnectCandidates(hosts: [String], index: Int, port: UInt16, secret: String) {
        guard index < hosts.count else {
            disconnect(message: "未连上电脑：请确认手机已开启飞连 VPN 且电脑已打开 PocketHUD-Voice")
            return
        }
        let host = hosts[index]
        disconnect()
        connecting = true
        didAutoOpenMeeting = false
        meetingJoinUrl = ""
        statusMessage = "正在通过飞连内网连接 \(host):\(port)..."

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
                    self.performHandshake(conn: conn, host: host, authHex: IOSVoiceCodeParser.authHex(secret: secret))
                case .failed:
                    if index + 1 < hosts.count {
                        self.tryConnectCandidates(hosts: hosts, index: index + 1, port: port, secret: secret)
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

    private func performHandshake(conn: NWConnection, host: String, authHex: String) {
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
                        self.dimPhoneScreenBrightness()
                        self.startAudioSessionAndLoops(conn: conn)
                    } else {
                        self.disconnect(message: "密钥校验未通过，请核对连接码")
                    }
                }
            }
        })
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
                    DispatchQueue.main.async {
                        self.handleMetaMessage(meta)
                    }
                }
                self.receiveNextFrameHeader(conn: conn)
            }
        }
    }

    private func handleMetaMessage(_ meta: String) {
        if meta == "SUPERSEDED" {
            disconnect(message: "已在另一台手机接管语音，本机已自动释放")
        } else if meta.hasPrefix("MEETING_URL:") {
            let urlStr = String(meta.dropFirst("MEETING_URL:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlStr.isEmpty else { return }
            meetingJoinUrl = urlStr
            if !didAutoOpenMeeting {
                didAutoOpenMeeting = true
                openFeishuMeeting(urlStr)
            }
        }
    }

    func openFeishuMeeting(_ rawUrl: String) {
        let digits = rawUrl.filter { $0.isNumber }
        if digits.count == 9 {
            for scheme in ["lark", "feishu"] {
                if let deep = URL(string: "\(scheme)://applink.feishu.cn/client/videochat/open?action=join&id=\(digits)"),
                   UIApplication.shared.canOpenURL(deep) {
                    UIApplication.shared.open(deep)
                    return
                }
            }
        }
        if let web = URL(string: rawUrl) {
            UIApplication.shared.open(web)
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

    func sendCommand(_ name: String) {
        guard connected, let conn = connection else { return }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        let body = Array(name.utf8)
        var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(body.count)])
        frame.append(contentsOf: body)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    func userDisconnect(reason: String = "已断开（电脑与手机已自动恢复原亮度）") {
        if connected, let conn = connection {
            let body = Array("END_SESSION".utf8)
            var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(body.count)])
            frame.append(contentsOf: body)
            conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                DispatchQueue.main.async {
                    self?.disconnect(message: reason)
                }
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

struct PocketHUDVoiceRootView: View {
    @StateObject private var engine = IOSDuplexAudioEngine()
    @State private var codeText: String = UserDefaults.standard.string(forKey: "saved_voice_code") ?? ""
    @State private var blackoutLocked = false

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.07, blue: 0.09).ignoresSafeArea()

            if !engine.connected {
                VStack(spacing: 16) {
                    Text("PocketHUD 语音 v1.3.0")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundColor(.white)
                    Text("连上自动拉起电脑飞书投屏 + 双端自动降亮度\n断开自动挂断会议并恢复原本亮度")
                        .font(.system(size: 12.5))
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                    TextField("输入电脑 14 位语音连接码", text: $codeText)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .padding(14)
                        .background(Color.black.opacity(0.45))
                        .cornerRadius(12)
                        .foregroundColor(.white)
                    Button(action: {
                        if engine.connecting { engine.disconnect() }
                        else { engine.connect(rawInput: codeText) }
                    }) {
                        Text(engine.connecting ? "取消连接" : "🎙️ 立即连接双工语音并拉起投屏")
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(Color.green.opacity(0.85))
                            .cornerRadius(14)
                    }
                    if !engine.statusMessage.isEmpty {
                        Text(engine.statusMessage)
                            .font(.system(size: 13))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(24)
                .background(Color(red: 0.05, green: 0.13, blue: 0.16))
                .cornerRadius(22)
                .padding(.horizontal, 20)
            } else {
                VStack(spacing: 12) {
                    Text("🟢 全双工在线 · 双端屏幕已自动调暗")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(.green)

                    if !engine.meetingJoinUrl.isEmpty {
                        Button(action: { engine.openFeishuMeeting(engine.meetingJoinUrl) }) {
                            Text("📺 一键跳入飞书投屏会议")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.blue.opacity(0.9))
                                .cornerRadius(14)
                        }
                    }

                    Button(action: { engine.sendCommand("WAKE_OPTION") }) {
                        Text("⌥ 唤醒 / 切换语音 (Right Option)")
                            .font(.system(size: 17.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                            .background(Color.cyan.opacity(0.85))
                            .cornerRadius(16)
                    }

                    HStack(spacing: 10) {
                        Button(action: { engine.sendCommand("OPT_SPACE") }) {
                            Text("⌥+Space 对话")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.gray.opacity(0.35))
                                .cornerRadius(14)
                        }
                        Button(action: { engine.sendCommand("DOUBLE_ESC") }) {
                            Text("⏹ 双击 Esc 打断")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.red.opacity(0.75))
                                .cornerRadius(14)
                        }
                    }

                    HStack(spacing: 10) {
                        Button(action: { engine.sendCommand("TOGGLE_MAC_BLACKOUT") }) {
                            Text("🌑 切换电脑黑屏")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.1))
                                .cornerRadius(13)
                        }
                        Button(action: { engine.sendCommand("LAUNCH_FEISHU_SHARE") }) {
                            Text("📺 重开飞书投屏")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.1))
                                .cornerRadius(13)
                        }
                    }

                    Button(action: { blackoutLocked = true }) {
                        Text("🌑 纯黑 OLED 揣兜防误触锁（长按 1.5s 解锁）")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.black)
                            .cornerRadius(14)
                    }

                    HStack(spacing: 10) {
                        Button(action: { engine.muted.toggle() }) {
                            Text(engine.muted ? "🔇 已静音（点此开麦）" : "🎙️ 麦克风开启中")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(engine.muted ? Color.gray : Color.green.opacity(0.8))
                                .cornerRadius(14)
                        }
                        Button(action: { engine.userDisconnect() }) {
                            Text("断开")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 13)
                                .background(Color.gray.opacity(0.4))
                                .cornerRadius(14)
                        }
                    }
                }
                .padding(20)
                .background(Color(red: 0.05, green: 0.13, blue: 0.16))
                .cornerRadius(22)
                .padding(.horizontal, 18)
            }

            if blackoutLocked {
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
                    .onTapGesture(count: 2) {
                        engine.sendCommand("WAKE_OPTION")
                    }
                    .onLongPressGesture(minimumDuration: 1.4) {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        blackoutLocked = false
                    }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: engine.connected) { isConn in
            if !isConn { blackoutLocked = false }
        }
        .onOpenURL { url in
            codeText = url.absoluteString
            engine.connect(rawInput: codeText)
        }
    }
}

@main
struct PocketHUDVoiceiOSApp: App {
    var body: some Scene {
        WindowGroup {
            PocketHUDVoiceRootView()
        }
    }
}
