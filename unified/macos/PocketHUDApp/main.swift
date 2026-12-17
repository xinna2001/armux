import Cocoa
import Foundation

struct PocketHudAppConfig: Codable {
    var roomId: String
    var roomSecret: String
    var relayPeer: String
    var virtualIpv4: String
    var micUdpPort: Int

    var fullRoomCode: String {
        return "PHUD-\(roomId)-\(roomSecret)"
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
            relayPeer: "tcp://public.easytier.top:11010",
            virtualIpv4: "10.144.144.1/24",
            micUdpPort: 48010
        )
    }

    func buildEasyTierToml() -> String {
        let netName = "pockethud_\(roomId.lowercased())"
        let safePeer = relayPeer.replacingOccurrences(of: "\"", with: "")
        return """
        instance_name = "pockethud_mac"
        hostname = "pockethud-mac"
        ipv4 = "\(virtualIpv4)"
        dhcp = false
        listeners = ["tcp://0.0.0.0:11010", "udp://0.0.0.0:11010"]

        [network_identity]
        network_name = "\(netName)"
        network_secret = "\(roomSecret)"

        [[peer]]
        uri = "\(safePeer)"

        [flags]
        enable_encryption = true
        enable_ipv6 = true
        latency_first = false
        """ + "\n"
    }
}

final class ConfigStore {
    let configDir: URL
    let configFile: URL
    let sharedDir: URL

    init(baseDir: URL? = nil, sharedOverride: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = baseDir ?? home.appendingPathComponent(".pockethud", isDirectory: true)
        self.configFile = self.configDir.appendingPathComponent("config.json")
        self.sharedDir = sharedOverride ?? URL(fileURLWithPath: "/Users/Shared/PocketHUD", isDirectory: true)
    }

    func loadOrCreate() -> PocketHudAppConfig {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: configFile),
           let decoded = try? JSONDecoder().decode(PocketHudAppConfig.self, from: data),
           !decoded.roomId.isEmpty,
           !decoded.roomSecret.isEmpty {
            syncEasyTierConfig(decoded)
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
}

final class DaemonSupervisor {
    private var micBridgeProcess: Process?
    private var sunshineProcess: Process?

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

    func startAll(config: PocketHudAppConfig, store: ConfigStore) {
        let tomlURL = store.syncEasyTierConfig(config)
        startMicBridge(port: config.micUdpPort)
        _ = runAudioTool(flag: "--configure-audio")
        startSunshineIfNeeded()
        if !isEasyTierRunning() {
            // If LaunchDaemon is installed, touching /Users/Shared/PocketHUD/easytier.toml wakes it up automatically;
            // wait briefly before prompting if still offline.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self else { return }
                if !self.isEasyTierRunning() {
                    DispatchQueue.main.async {
                        self.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
                    }
                }
            }
        }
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

    func startSunshineIfNeeded() {
        ensureSunshineAudioConfig()
        if isSunshineRunning() {
            return
        }
        guard let bin = findSunshineBinary() else {
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        sunshineProcess = proc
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

    func isMicBridgeRunning() -> Bool {
        if let p = micBridgeProcess, p.isRunning { return true }
        return isProcessRunning(named: "pockethud-mic-bridge")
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

    func detectLanIP() -> String {
        let out = runCapture(executable: "/sbin/ifconfig", args: [])
        for line in out.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("inet ") {
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 {
                    let ip = String(parts[1])
                    if ip != "127.0.0.1" && !ip.hasPrefix("10.144.144.") && !ip.hasPrefix("169.254.") {
                        return ip
                    }
                }
            }
        }
        return "127.0.0.1"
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigStore()
    private let supervisor = DaemonSupervisor()
    private var config: PocketHudAppConfig!
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private var roomCodeLabel: NSTextField!
    private var networkInfoLabel: NSTextField!
    private var meshStatusLabel: NSTextField!
    private var micStatusLabel: NSTextField!
    private var sunshineStatusLabel: NSTextField!
    private var sleepStatusLabel: NSTextField!
    private var refreshTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = store.loadOrCreate()
        setupStatusMenu()
        setupControlWindow()
        supervisor.startAll(config: config, store: store)
        refreshStatusUI()
        showControlWindow()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatusUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        supervisor.stopManagedChildren()
    }

    private func setupStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🕶️ PocketHUD"

        let menu = NSMenu()
        menu.addItem(withTitle: "打开 PocketHUD 配对控制面板", action: #selector(showControlWindow), keyEquivalent: "p")
        menu.addItem(withTitle: "📋 复制房间码", action: #selector(copyRoomCode), keyEquivalent: "c")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "🔄 一键重连全部服务 (EasyTier + 麦克风桥 + Sunshine)", action: #selector(restartAllServices), keyEquivalent: "r")
        menu.addItem(withTitle: "🔊 切换防回声双声卡模式 (进 2ch / 出 16ch)", action: #selector(applyIsolatedAudio), keyEquivalent: "")
        menu.addItem(withTitle: "🔈 恢复电脑内置扬声器与麦克风", action: #selector(restorePhysicalAudio), keyEquivalent: "")
        menu.addItem(withTitle: "🔑 打开 Sunshine 首次 PIN 配对页 (localhost:47990)", action: #selector(openSunshineWeb), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "退出 PocketHUD", action: #selector(quitApp), keyEquivalent: "q")
        statusItem.menu = menu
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

    private func setupControlWindow() {
        let rect = NSRect(x: 0, y: 0, width: 540, height: 470)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PocketHUD v1.0.0 — 配对与状态控制中心"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()

        let root = NSView(frame: rect)
        window.contentView = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20)
        ])

        let header = makeLabel("🕶️ PocketHUD · 1 对 1 免配置远控桌面与实时语音中枢", size: 16, bold: true)
        let sub = makeLabel("在安卓手机 / Beam Pro 打开 PocketHUD 点击「🔗 配对 Mac」，输入下方房间码即可跨网直连：", size: 12, color: .secondaryLabelColor)
        sub.maximumNumberOfLines = 2
        stack.addArrangedSubview(header)
        stack.addArrangedSubview(sub)

        let codeBox = NSBox()
        codeBox.boxType = .custom
        codeBox.cornerRadius = 10
        codeBox.fillColor = NSColor(calibratedRed: 0.08, green: 0.13, blue: 0.22, alpha: 1.0)
        codeBox.borderColor = NSColor.systemCyan.withAlphaComponent(0.6)
        codeBox.borderWidth = 1.5
        codeBox.translatesAutoresizingMaskIntoConstraints = false
        codeBox.widthAnchor.constraint(equalToConstant: 492).isActive = true
        codeBox.heightAnchor.constraint(equalToConstant: 88).isActive = true

        roomCodeLabel = makeLabel(config.fullRoomCode, size: 24, bold: true, mono: true, color: .systemCyan)
        roomCodeLabel.alignment = .center
        roomCodeLabel.isSelectable = true
        roomCodeLabel.translatesAutoresizingMaskIntoConstraints = false

        networkInfoLabel = makeLabel("", size: 11.5, mono: true, color: .lightGray)
        networkInfoLabel.alignment = .center
        networkInfoLabel.translatesAutoresizingMaskIntoConstraints = false

        if let cv = codeBox.contentView {
            cv.addSubview(roomCodeLabel)
            cv.addSubview(networkInfoLabel)
            NSLayoutConstraint.activate([
                roomCodeLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                roomCodeLabel.topAnchor.constraint(equalTo: cv.topAnchor, constant: 16),
                networkInfoLabel.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
                networkInfoLabel.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -12)
            ])
        }
        stack.addArrangedSubview(codeBox)

        let codeBtnRow = NSStackView()
        codeBtnRow.orientation = .horizontal
        codeBtnRow.spacing = 10
        let copyBtn = NSButton(title: "📋 一键复制房间码", target: self, action: #selector(copyRoomCode))
        copyBtn.bezelStyle = .rounded
        let regenBtn = NSButton(title: "🔄 重新生成房间码", target: self, action: #selector(regenerateRoomCode))
        regenBtn.bezelStyle = .rounded
        let pinBtn = NSButton(title: "🔑 Sunshine 首次 PIN 配对页", target: self, action: #selector(openSunshineWeb))
        pinBtn.bezelStyle = .rounded
        codeBtnRow.addArrangedSubview(copyBtn)
        codeBtnRow.addArrangedSubview(regenBtn)
        codeBtnRow.addArrangedSubview(pinBtn)
        stack.addArrangedSubview(codeBtnRow)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 492).isActive = true
        stack.addArrangedSubview(sep)

        meshStatusLabel = makeLabel("• 异地组网隧道 (EasyTier): 检测中...", size: 13)
        micStatusLabel = makeLabel("• 实时麦克风桥接 (UDP 48010 ➔ BlackHole 2ch): 检测中...", size: 13)
        sunshineStatusLabel = makeLabel("• 整屏高刷串流 (Sunshine ➔ BlackHole 16ch): 检测中...", size: 13)
        sleepStatusLabel = makeLabel("• 插电合盖防休眠 (pmset sleep=0): 检测中...", size: 13)

        stack.addArrangedSubview(meshStatusLabel)
        stack.addArrangedSubview(micStatusLabel)
        stack.addArrangedSubview(sunshineStatusLabel)
        stack.addArrangedSubview(sleepStatusLabel)

        let actionRow1 = NSStackView()
        actionRow1.orientation = .horizontal
        actionRow1.spacing = 10
        let authMeshBtn = NSButton(title: "🔐 授权/重连异地隧道", target: self, action: #selector(forceRestartEasyTier))
        authMeshBtn.bezelStyle = .rounded
        let audioIsoBtn = NSButton(title: "🔊 一键设防回声双声卡", target: self, action: #selector(applyIsolatedAudio))
        audioIsoBtn.bezelStyle = .rounded
        let audioRestoreBtn = NSButton(title: "🔈 恢复电脑外放喇叭", target: self, action: #selector(restorePhysicalAudio))
        audioRestoreBtn.bezelStyle = .rounded
        actionRow1.addArrangedSubview(authMeshBtn)
        actionRow1.addArrangedSubview(audioIsoBtn)
        actionRow1.addArrangedSubview(audioRestoreBtn)
        stack.addArrangedSubview(actionRow1)

        let actionRow2 = NSStackView()
        actionRow2.orientation = .horizontal
        actionRow2.spacing = 10
        let antiSleepBtn = NSButton(title: "⚡ 开启插电永不休眠", target: self, action: #selector(enableAntiSleepAction))
        antiSleepBtn.bezelStyle = .rounded
        let restartAllBtn = NSButton(title: "🚀 一键全检并拉起全部后台", target: self, action: #selector(restartAllServices))
        restartAllBtn.bezelStyle = .rounded
        actionRow2.addArrangedSubview(antiSleepBtn)
        actionRow2.addArrangedSubview(restartAllBtn)
        stack.addArrangedSubview(actionRow2)
    }

    private func refreshStatusUI() {
        let meshUp = supervisor.isEasyTierRunning()
        let micUp = supervisor.isMicBridgeRunning()
        let sunUp = supervisor.isSunshineRunning()
        let sleepOk = supervisor.isAntiSleepActive()
        let audioJson = supervisor.runAudioTool(flag: "--status-json")
        let audioIsolated = audioJson.contains("\"isolated\":true")
        let lanIp = supervisor.detectLanIP()

        roomCodeLabel.stringValue = config.fullRoomCode
        networkInfoLabel.stringValue = "异地虚拟 IP: 10.144.144.1  ｜  局域网 IP: \(lanIp)  ｜  麦克风端口: UDP \(config.micUdpPort)"

        meshStatusLabel.stringValue = meshUp
            ? "🟢 跨网加密直连 (EasyTier v2.6.4): 运行中 (Mac = 10.144.144.1)"
            : "🟡 跨网加密直连 (EasyTier): 未运行（点击下方「🔐 授权/重连异地隧道」一键启动）"
        micStatusLabel.stringValue = micUp
            ? (audioIsolated
                ? "🟢 实时麦克风与双声卡分家: 已就绪 (输入=BlackHole 2ch ｜ 输出=BlackHole 16ch 零回声)"
                : "🟢 麦克风桥接运行中 (UDP 48010 ➔ BlackHole 2ch) ｜ 💡 出街前可点「🔊 一键设防回声双声卡」")
            : "🔴 实时麦克风桥接: 未运行（请确认已安装 BlackHole 2ch）"
        sunshineStatusLabel.stringValue = sunUp
            ? "🟢 1080p 桌面与声音串流 (Sunshine): 运行中"
            : "🟡 桌面串流 (Sunshine): 未运行（点「🚀 一键全检并拉起」自动启动）"
        sleepStatusLabel.stringValue = sleepOk
            ? "🟢 电源防休眠: 插电状态永不休眠已生效 (sleep=0)"
            : "🟡 电源防休眠: 未开启（建议点击「⚡ 开启插电永不休眠」）"

        statusItem.button?.title = (meshUp && micUp && sunUp) ? "🕶️🟢 PocketHUD" : "🕶️ PocketHUD"
    }

    @objc private func showControlWindow() {
        refreshStatusUI()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func copyRoomCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(config.fullRoomCode, forType: .string)
        window.title = "✅ 已复制房间码: \(config.fullRoomCode)"
    }

    @objc private func regenerateRoomCode() {
        config = PocketHudAppConfig.createNew()
        store.save(config)
        let tomlURL = store.syncEasyTierConfig(config)
        supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
        refreshStatusUI()
    }

    @objc private func forceRestartEasyTier() {
        let tomlURL = store.syncEasyTierConfig(config)
        supervisor.authorizeAndRestartEasyTier(tomlPath: tomlURL.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshStatusUI()
        }
    }

    @objc private func applyIsolatedAudio() {
        _ = supervisor.runAudioTool(flag: "--configure-audio")
        refreshStatusUI()
    }

    @objc private func restorePhysicalAudio() {
        _ = supervisor.runAudioTool(flag: "--restore-audio")
        refreshStatusUI()
    }

    @objc private func enableAntiSleepAction() {
        supervisor.enableAntiSleep()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshStatusUI()
        }
    }

    @objc private func restartAllServices() {
        supervisor.startAll(config: config, store: store)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshStatusUI()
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

func runHeadlessSelfTest() -> Int32 {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("pockethud_test_\(ProcessInfo.processInfo.globallyUniqueString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let store = ConfigStore(
        baseDir: tmp.appendingPathComponent("cfg", isDirectory: true),
        sharedOverride: tmp.appendingPathComponent("shared", isDirectory: true)
    )
    let cfg = store.loadOrCreate()
    guard cfg.fullRoomCode.hasPrefix("PHUD-"),
          cfg.roomId.count == 6,
          cfg.roomSecret.count == 8 else {
        fputs("[FAIL] Invalid generated room code: \(cfg.fullRoomCode)\n", stderr)
        return 1
    }
    let reloaded = store.loadOrCreate()
    guard reloaded.fullRoomCode == cfg.fullRoomCode else {
        fputs("[FAIL] Config persistence mismatch\n", stderr)
        return 1
    }
    let tomlPath = tmp.appendingPathComponent("shared/easytier.toml")
    guard let toml = try? String(contentsOf: tomlPath, encoding: .utf8),
          toml.contains("ipv4 = \"10.144.144.1/24\""),
          toml.contains("network_secret = \"\(cfg.roomSecret)\"") else {
        fputs("[FAIL] EasyTier TOML generation check failed\n", stderr)
        return 1
    }
    print("[OK] PocketHUD.app headless self-test passed (room=\(cfg.fullRoomCode)).")
    print(tomlPath.path)
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runHeadlessSelfTest())
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
