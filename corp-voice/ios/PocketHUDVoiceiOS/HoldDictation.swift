import Foundation
import AVFoundation
import Combine
import Speech

// Read on the existing input tap. Do not alter the user's mute switch, install
// another tap or start a competing audio session. A generation change discards
// leftover resampling samples from the previous mode.
final class DictationMic {
    enum Route { case normal, holding, fn, phone }
    private let lock = NSLock()
    private var route: Route = .normal
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var generation = 0
    private var sampleRate: Double = 0
    private var channels: AVAudioChannelCount = 0
    private var incompatible = false
    func set(_ route: Route, request: SFSpeechAudioBufferRecognitionRequest? = nil) {
        lock.lock()
        generation &+= 1
        self.route = route
        self.request = request
        sampleRate = 0
        incompatible = false
        lock.unlock()
    }
    func consume(_ buffer: AVAudioPCMBuffer, muted: Bool) -> (send: Bool, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let request, !incompatible {
            if sampleRate == 0 {
                sampleRate = buffer.format.sampleRate
                channels = buffer.format.channelCount
            }
            incompatible = sampleRate != buffer.format.sampleRate || channels != buffer.format.channelCount
            if !incompatible { request.append(buffer) }
        }
        return (route == .fn || (route == .normal && !muted), generation)
    }
    var formatChanged: Bool {
        lock.lock(); defer { lock.unlock() }
        return incompatible
    }
}

final class HoldDictation: ObservableObject {
    enum Mode { case idle, pending, fn, phone, finishing, inserting }
    static let shared = HoldDictation()
    let mic = DictationMic()
    @Published private(set) var mode: Mode = .idle
    @Published private(set) var draft = ""
    @Published private(set) var recovery = ""
    private let unavailable = "电脑、手机听写不可用"
    private func reportUnavailable() {
        reset()
        hub.showGlassesToast(unavailable)
        if hub.externalGlassesConnected && !hub.desktopKeyboardVisible && valid {
            hub.toggleDesktopKeyboard()
        }
    }
    private var hub: SharedVoiceDesktopHub { .shared }
    private var id = ""
    private var epoch: UInt64 = 0
    private var started = Date()
    private var timer: Timer?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var speech: SFSpeechAudioBufferRecognitionRequest?
    private var finalText: String?
    private var retryDraft = false
    private var blockedReason: String?

    var label: String {
        switch mode {
        case .idle: return "按住说话"
        case .pending: return "检测中…"
        case .fn: return "松手结束"
        case .phone: return "松开输入"
        case .finishing: return "识别中…"
        case .inserting: return "输入中…"
        }
    }
    private var valid: Bool {
        hub.isEpochActive(epoch) && hub.voice.connected && !hub.phonePocketLocked &&
        !hub.isDesktopInputBlockedByLock &&
        (hub.video.hasFirstFrame || hub.vnc.hasFirstFrame || hub.video.hadSessionFrameOnce)
    }
    private func send(_ command: String) { hub.voice.sendCommand(command, haptic:false) }
    func begin(recover: Bool = false) {
        guard mode == .idle else { return }
        epoch = hub.currentLogicalSessionEpoch()
        guard valid else { hub.showGlassesToast("请连接并解锁 Mac，点选输入框"); return }
        guard recover || recovery.isEmpty else { hub.showGlassesToast("请先处理上次的听写草稿"); return }
        guard recover || !hub.voice.micPermissionDenied else { reportUnavailable(); return }
        id = String(UUID().uuidString.prefix(8)).lowercased()
        retryDraft = recover
        draft = recover ? recovery : ""
        hub.cancelAllTrackpadInteractions(endActiveDrag:true)
        started = Date()
        mode = .pending
        mic.set(.holding)
        send((recover ? "DICT_DRAFT:" : "DICT_BEGIN:") + id)
        let timer = Timer(timeInterval:0.85,repeats:true) { [weak self] _ in
            guard let self else { return }
            guard self.valid else { self.cancel(); return }
            if self.mic.formatChanged {
                self.reset(message:"麦克风已切换，请重新按住说话"); return
            }
            if Date().timeIntervalSince(self.started) > 56 {
                if self.mode == .phone { self.release() }
                else if self.mode == .fn { self.reset(message:"听写已结束") }
            }
            if self.mode != .idle && self.mode != .inserting { self.send("DICT_KEEP:" + self.id) }
        }
        self.timer = timer
        RunLoop.main.add(timer,forMode:.common)
        timeout(.pending, seconds:1.6, message:"电脑听写未响应，请检查 Mac 端版本和连接")
    }

    func handle(_ meta: String) {
        let parts = meta.split(separator:":")
        guard mode != .idle, parts.count == 3, parts[1] == id else { return }
        if parts[0] == "DICT_REASON" {
            blockedReason = String(parts[2])
            return
        }
        guard parts[0] == "DICT" else { return }
        guard valid else { cancel(); return }
        switch parts[2] {
        case "FN" where mode == .pending && !retryDraft:
            mic.set(.fn)
            mode = .fn
            hub.showGlassesToast("已触发豆包 Fn，松开结束")
        case "PHONE" where mode == .pending:
            if retryDraft { insert(draft) } else { listenLocally() }
        case "INSERTED" where mode == .inserting:
            recovery = ""
            reset(message:"已输入")
        case "BLOCKED":
            if !draft.isEmpty { recovery = draft }
            let reason: String
            switch blockedReason {
            case "ACCESS": reason = "请在 Mac 隐私与安全性 → 辅助功能中允许 ARMux"
            case "FOCUS": reason = "请先点一下 Mac 输入框，看到光标后再按住说话"
            case "CHANGED": reason = "输入焦点已切换，听写已停止"
            case "SECURE": reason = "密码框不支持听写，请用键盘输入"
            case "LOCKED": reason = "请先解锁 Mac"
            case "WRITE": reason = "当前输入框不支持插入听写文字"
            default: reason = "未能开始听写，请重新点选 Mac 输入框"
            }
            reset(message:reason + (recovery.isEmpty ? "" : " · 草稿已保留"))
        case "STOPPED": reset(message:"听写已停止，请重新按住")
        default: break
        }
    }
    private func listenLocally() {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            reset(message:"请先允许手机语音识别")
            SFSpeechRecognizer.requestAuthorization { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.mode == .idle, self.valid else { return }
                    if result == .authorized { self.hub.showGlassesToast("请重新按住说话") } else { self.reportUnavailable() }
                }
            }
            return
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = [Locale(identifier:"zh-CN"), .current]
                .compactMap({ SFSpeechRecognizer(locale:$0) }).first(where:{ $0.isAvailable && $0.supportsOnDeviceRecognition })
        else { reportUnavailable(); return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.recognizer = recognizer
        speech = request
        let expected = id
        mode = .phone
        task = recognizer.recognitionTask(with:request) { [weak self] result,error in
            DispatchQueue.main.async {
                guard let self, self.id == expected, self.mode == .phone || self.mode == .finishing else { return }
                guard self.valid else { self.cancel(); return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.draft = text
                    if result.isFinal {
                        self.finalText = text
                        self.mic.set(.holding)
                        if self.mode == .finishing { self.insert(text) }
                        return
                    }
                }
                if error != nil { self.reportUnavailable() }
            }
        }
        mic.set(.phone,request:request)
        hub.showGlassesToast("手机本机听写，松开输入")
    }
    func release() {
        switch mode {
        case .phone:
            mic.set(.holding)
            mode = .finishing
            speech?.endAudio()
            if let finalText { insert(finalText); return }
            timeout(.finishing,seconds:4,message:"未识别到完整语音，请重试")
        case .fn, .pending: reset()
        default: break
        }
    }
    static func packets(_ text: String, id: String) -> [String] {
        let prefix = "DICT_TEXT:" + id + ":"
        let bytes = text.utf8.count
        guard bytes > 0, bytes <= 32768 else { return [] }
        if bytes + prefix.utf8.count <= 1024 { return [prefix + text] }
        var out = ["DICT_SIZE:" + id + ":" + String(bytes)]
        var chunk = prefix
        for scalar in text.unicodeScalars {
            if chunk.utf8.count + scalar.utf8.count > 1024 {
                out.append(chunk)
                chunk = prefix
            }
            chunk.unicodeScalars.append(scalar)
        }
        out.append(chunk)
        return out
    }
    private func insert(_ text: String) {
        guard valid else { cancel(); return }
        let clean = text.components(separatedBy:CharacterSet(charactersIn:"\u{0}"..."\u{1f}").union(CharacterSet(charactersIn:"\u{7f}"))).joined(separator:" ")
            .trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty else { reset(message:"未听清，请重试"); return }
        let commands = Self.packets(clean,id:id)
        guard !commands.isEmpty else {
            recovery = clean
            reset(message:"内容过长，已保留草稿"); return
        }
        mode = .inserting
        for command in commands { send(command) }
        timeout(.inserting,seconds:2.0,message:"未收到写入回执，请检查光标处，勿重复输入")
    }
    private func timeout(_ expected: Mode, seconds: TimeInterval, message: String) {
        let press = id
        DispatchQueue.main.asyncAfter(deadline:.now()+seconds) { [weak self] in
            guard let self, self.id == press, self.mode == expected else { return }
            if expected == .inserting { self.recovery = self.draft }
            self.reset(message:message)
        }
    }
    func discard() { recovery = "" }
    func cancel(clearDraft: Bool = true) {
        if clearDraft { recovery = "" }
        reset()
    }
    private func reset(message: String? = nil) {
        guard mode != .idle else { return }
        mic.set(.holding)
        if hub.isEpochActive(epoch) { send("DICT_END:" + id) }
        id = ""
        blockedReason = nil
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
        speech = nil
        recognizer = nil
        finalText = nil
        draft = ""
        mode = .idle
        mic.set(.normal)
        if let message { hub.showGlassesToast(message) }
    }
}
