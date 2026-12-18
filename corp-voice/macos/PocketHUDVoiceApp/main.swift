import Cocoa
import CryptoKit
import Foundation

// MARK: - Base32 Intranet IPv4 Codec & Corporate Pure-Voice Config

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
}

struct PocketHudVoiceConfig: Codable {
    var secret: String
    var tcpPort: Int

    static func randomSecret(length: Int = 6) -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in IntranetCodeCodec.alphabet.randomElement(using: &rng)! })
    }

    static func createNew() -> PocketHudVoiceConfig {
        return PocketHudVoiceConfig(secret: randomSecret(length: 6), tcpPort: 48020)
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
}

final class VoiceConfigStore {
    let dir: URL
    let file: URL

    init(baseDir: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.dir = baseDir ?? home.appendingPathComponent(".pockethud-voice", isDirectory: true)
        self.file = self.dir.appendingPathComponent("config.json")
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

final class VoiceBridgeSupervisor {
    private var bridgeProcess: Process?
    let statusFile = "/tmp/pockethud-voice-session.json"

    var bridgeBinaryPath: String {
        return Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/pockethud-voice-bridge")
            .path
    }

    func startBridge(config: PocketHudVoiceConfig) {
        stopBridge()
        _ = runCapture(executable: "/usr/bin/pkill", args: ["-x", "pockethud-voice-bridge"])
        try? FileManager.default.removeItem(atPath: statusFile)

        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return }
        _ = runAudioFlag("--configure-audio")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bridgeBinaryPath)
        proc.arguments = [
            "--port", "\(config.tcpPort)",
            "--auth-token", PocketHudVoiceConfig.computeAuthToken(secret: config.secret),
            "--disc-tag", PocketHudVoiceConfig.computeDiscoveryTag(secret: config.secret),
            "--status-file", statusFile
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        bridgeProcess = proc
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

    func isPhoneConnected() -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statusFile)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["connected"] as? Bool) == true else {
            return false
        }
        return true
    }

    @discardableResult
    func runAudioFlag(_ flag: String) -> String {
        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return "" }
        return runCapture(executable: bridgeBinaryPath, args: [flag])
    }

    func detectIntranetIpv4s() -> (primary: String, all: [String]) {
        let out = runCapture(executable: "/sbin/ifconfig", args: [])
        var currentIf = ""
        var enCorpIps: [String] = []
        var utunSealIps: [String] = []
        var otherLanIps: [String] = []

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
            if ip == "127.0.0.1" || ip.hasPrefix("169.254.") || ip.hasPrefix("10.144.144.") {
                continue
            }
            let isCorpTen = ip.hasPrefix("10.") || ip.hasPrefix("100.")
            if currentIf.hasPrefix("en") && isCorpTen {
                if !enCorpIps.contains(ip) { enCorpIps.append(ip) }
            } else if currentIf.hasPrefix("utun") && isCorpTen {
                if !utunSealIps.contains(ip) { utunSealIps.append(ip) }
            } else {
                if !otherLanIps.contains(ip) { otherLanIps.append(ip) }
            }
        }

        let combined = enCorpIps + utunSealIps + otherLanIps
        let primary = combined.first ?? "127.0.0.1"
        return (primary, combined)
    }

    func enableAntiSleep() {
        let appleScript = "do shell script \"pmset -c sleep 0 disksleep 0 displaysleep 0 autorestart 1 womp 1\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        try? proc.run()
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

// MARK: - Minimalist Corporate Pure-Voice Window

final class VoiceAppDelegate: NSObject, NSApplicationDelegate {
    private let store = VoiceConfigStore()
    private let supervisor = VoiceBridgeSupervisor()
    private var config: PocketHudVoiceConfig!

    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var audioIsolatedItem: NSMenuItem!

    private var window: NSWindow!
    private var codeLabel: NSTextField!
    private var copyButton: NSButton!
    private var statusLabel: NSTextField!
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = store.loadOrCreate()
        setupMenus()
        setupMinimalWindow()
        supervisor.startBridge(config: config)
        refreshStatus()
        showWindow()

        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        supervisor.stopBridge()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func setupMenus() {
        settingsMenu = NSMenu(title: "PocketHUD-Voice 设置")

        let showItem = NSMenuItem(title: "打开语音连接码窗口", action: #selector(showWindow), keyEquivalent: "p")
        showItem.target = self
        settingsMenu.addItem(showItem)

        let copyItem = NSMenuItem(title: "复制手机语音连接码", action: #selector(copySmartLink), keyEquivalent: "c")
        copyItem.target = self
        settingsMenu.addItem(copyItem)

        settingsMenu.addItem(.separator())

        audioIsolatedItem = NSMenuItem(title: "开启零回声静音模式（输入 2ch / 输出 16ch）", action: #selector(applyAudioIsolation), keyEquivalent: "")
        audioIsolatedItem.target = self
        settingsMenu.addItem(audioIsolatedItem)

        let restoreItem = NSMenuItem(title: "恢复电脑内置扬声器与麦克风", action: #selector(restorePhysicalAudio), keyEquivalent: "")
        restoreItem.target = self
        settingsMenu.addItem(restoreItem)

        let sleepItem = NSMenuItem(title: "插电合盖永不休眠", action: #selector(enableAntiSleep), keyEquivalent: "")
        sleepItem.target = self
        settingsMenu.addItem(sleepItem)

        settingsMenu.addItem(.separator())

        let guideItem = NSMenuItem(title: "查看「飞书头显看屏 + 飞连双工语音」2 步说明", action: #selector(showHmdGuide), keyEquivalent: "")
        guideItem.target = self
        settingsMenu.addItem(guideItem)

        let regenItem = NSMenuItem(title: "重新生成语音密钥", action: #selector(regenerateSecret), keyEquivalent: "")
        regenItem.target = self
        settingsMenu.addItem(regenItem)

        let restartItem = NSMenuItem(title: "重启本地语音服务", action: #selector(restartService), keyEquivalent: "r")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        settingsMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出并恢复电脑内置声音", action: #selector(quitAndRestore), keyEquivalent: "q")
        quitItem.target = self
        settingsMenu.addItem(quitItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🎙️ HUD语音"
        statusItem.menu = settingsMenu
    }

    private func makeLabel(_ text: String, size: CGFloat, bold: Bool = false, mono: Bool = false, color: NSColor = .labelColor) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = mono
            ? NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .medium)
            : (bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size))
        lbl.textColor = color
        lbl.lineBreakMode = .byTruncatingTail
        return lbl
    }

    private func setupMinimalWindow() {
        let rect = NSRect(x: 0, y: 0, width: 452, height: 274)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PocketHUD-Voice（飞连内网纯语音版）"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.14, alpha: 1.0)
        window.center()

        let root = NSView(frame: rect)
        window.contentView = root

        let titleLbl = makeLabel("PocketHUD-Voice · 合规双工语音", size: 15.5, bold: true, color: .white)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLbl)

        let gearBtn = NSButton(title: "⚙️ 设置", target: self, action: #selector(popMenu(_:)))
        gearBtn.bezelStyle = .rounded
        gearBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(gearBtn)

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.08, green: 0.15, blue: 0.23, alpha: 1.0)
        card.borderColor = NSColor.systemGreen.withAlphaComponent(0.45)
        card.borderWidth = 1.2
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        let hintLbl = makeLabel("头显用飞书会议看屏 · 手机开飞连输入下方连接码接通蓝牙耳机双工语音", size: 11.5, color: NSColor(calibratedWhite: 0.75, alpha: 1.0))
        hintLbl.alignment = .center
        hintLbl.translatesAutoresizingMaskIntoConstraints = false

        let ips = supervisor.detectIntranetIpv4s()
        codeLabel = makeLabel(config.displayCode(primaryIp: ips.primary), size: 26, bold: true, mono: true, color: .systemGreen)
        codeLabel.alignment = .center
        codeLabel.isSelectable = true
        codeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyButton = NSButton(title: "📋 一键复制语音连接码", target: self, action: #selector(copySmartLink))
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        copyButton.controlSize = .large
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        if let cv = card.contentView {
            cv.addSubview(hintLbl)
            cv.addSubview(codeLabel)
            cv.addSubview(copyButton)
            NSLayoutConstraint.activate([
                hintLbl.topAnchor.constraint(equalTo: cv.topAnchor, constant: 16),
                hintLbl.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                codeLabel.topAnchor.constraint(equalTo: hintLbl.bottomAnchor, constant: 12),
                codeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                copyButton.topAnchor.constraint(equalTo: codeLabel.bottomAnchor, constant: 14),
                copyButton.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                copyButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 210)
            ])
        }

        statusLabel = makeLabel("正在初始化飞连内网双工声卡桥...", size: 12.5, color: .secondaryLabelColor)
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
            card.heightAnchor.constraint(equalToConstant: 154),
            statusLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18)
        ])
    }

    private func refreshStatus() {
        let cfgSnap = self.config!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let ips = self.supervisor.detectIntranetIpv4s()
            let running = self.supervisor.isBridgeRunning()
            let connected = self.supervisor.isPhoneConnected()
            let audioJson = self.supervisor.runAudioFlag("--status-json")
            let isolated = audioJson.contains("\"isolated\":true")

            DispatchQueue.main.async {
                self.codeLabel.stringValue = cfgSnap.displayCode(primaryIp: ips.primary)
                self.audioIsolatedItem.state = isolated ? .on : .off

                if connected {
                    self.statusLabel.stringValue = "🟢 手机蓝牙耳机已接通 · 双向全双工在线（电脑外放已静音）"
                    self.statusLabel.textColor = .systemGreen
                    self.statusItem.button?.title = "🎙️🟢 HUD语音"
                } else if running && ips.primary != "127.0.0.1" {
                    self.statusLabel.stringValue = "🔵 飞连内网已就绪 (\(ips.primary)) · 不录屏不连外网，等待手机连接"
                    self.statusLabel.textColor = .systemCyan
                    self.statusItem.button?.title = "🎙️ HUD语音"
                } else if running {
                    self.statusLabel.stringValue = "🟡 语音服务已启动 · 请先连接公司 Wi-Fi 或打开飞连 (Seal)"
                    self.statusLabel.textColor = .systemYellow
                    self.statusItem.button?.title = "🎙️ HUD语音"
                } else {
                    self.statusLabel.stringValue = "🟠 语音桥未运行 · 请点右上角 ⚙️ 选择「重启本地语音服务」"
                    self.statusLabel.textColor = .systemOrange
                    self.statusItem.button?.title = "🎙️ HUD语音"
                }
            }
        }
    }

    @objc private func popMenu(_ sender: NSButton) {
        settingsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func showWindow() {
        refreshStatus()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @objc private func copySmartLink() {
        let ips = supervisor.detectIntranetIpv4s()
        let link = config.buildSmartLink(primaryIp: ips.primary, allIps: ips.all)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        copyButton.title = "✅ 已复制（发到手机粘贴点连接即可）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copyButton.title = "📋 一键复制语音连接码"
        }
    }

    @objc private func applyAudioIsolation() {
        supervisor.runAudioFlag("--configure-audio")
        refreshStatus()
    }

    @objc private func restorePhysicalAudio() {
        supervisor.runAudioFlag("--restore-audio")
        refreshStatus()
    }

    @objc private func enableAntiSleep() {
        supervisor.enableAntiSleep()
    }

    @objc private func showHmdGuide() {
        let alert = NSAlert()
        alert.messageText = "头显看飞书屏幕 + 手机耳机双工对话（2 步即用）"
        alert.informativeText = """
        1. 看屏幕（100% 飞书官方合规通道）：
           电脑飞书发起单人视频会议 -> 点「共享整个桌面」（选择不连接会议音频，切勿勾选共享电脑音频） -> 头显飞书登录同一个员工号进会全屏看桌面。

        2. 双工语音（飞连内网直通耳机）：
           手机打开飞连 App（Seal）并连上蓝牙耳机 -> 打开手机端「PocketHUD 语音」输入主界面连接码点连接 -> 直接锁屏揣进兜里开口跟 ChatGPT 全双工对话！
        """
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    @objc private func regenerateSecret() {
        config.secret = PocketHudVoiceConfig.randomSecret(length: 6)
        store.save(config)
        supervisor.startBridge(config: config)
        refreshStatus()
    }

    @objc private func restartService() {
        supervisor.startBridge(config: config)
        refreshStatus()
    }

    @objc private func quitAndRestore() {
        supervisor.runAudioFlag("--restore-audio")
        NSApp.terminate(nil)
    }
}

// MARK: - Headless Self-Test

func runSelfTest() -> Int32 {
    let testIps = ["10.37.115.130", "10.252.84.19", "100.64.12.8", "192.168.31.55"]
    for ip in testIps {
        guard let encoded = IntranetCodeCodec.encodeIpv4(ip),
              encoded.count == 7,
              let decoded = IntranetCodeCodec.decodeIpv4(encoded),
              decoded == ip else {
            fputs("[FAIL] IntranetCodeCodec roundtrip failed for \(ip)\n", stderr)
            return 1
        }
    }
    // Tampered code must fail checksum
    if let valid = IntranetCodeCodec.encodeIpv4("10.37.115.130") {
        var chars = Array(valid)
        chars[6] = chars[6] == "A" ? "B" : "A"
        if IntranetCodeCodec.decodeIpv4(String(chars)) == "10.37.115.130" {
            fputs("[FAIL] Tampered checksum was not rejected\n", stderr)
            return 1
        }
    }

    let cfg = PocketHudVoiceConfig(secret: "8W3Q7Z", tcpPort: 48020)
    let auth = PocketHudVoiceConfig.computeAuthToken(secret: cfg.secret)
    guard auth.count == 64 else {
        fputs("[FAIL] Invalid SHA-256 auth hex length\n", stderr)
        return 1
    }
    let link = cfg.buildSmartLink(primaryIp: "10.37.115.130", allIps: ["10.37.115.130", "10.252.1.9"])
    guard link.hasPrefix("phudvoice://") && link.contains("-8W3Q7Z?ips=10.37.115.130,10.252.1.9") else {
        fputs("[FAIL] Smart link mismatch: \(link)\n", stderr)
        return 1
    }
    print("[OK] PocketHUD-Voice v1.1.2 Swift self-test passed (sampleCode=\(cfg.displayCode(primaryIp: "10.37.115.130"))).")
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
