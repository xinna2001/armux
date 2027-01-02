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
@preconcurrency import ScreenCaptureKit
import Security
import VideoToolbox
import zlib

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

    static func isValidVoicePort(_ port: Int) -> Bool {
        return (1024...65534).contains(port)
    }

    static func clampVoicePort(_ port: Int) -> Int {
        if port <= 0 { return 48020 }
        return min(65534, max(1024, port))
    }

    static func derivedVideoPort(forVoicePort voicePort: Int) -> UInt16 {
        let clamped = clampVoicePort(voicePort)
        return UInt16(clamping: min(65535, clamped + 1))
    }

    static func isValidDerivedVideoPort(_ port: Int) -> Bool {
        return (1025...65535).contains(port)
    }

    func buildSmartLink(primaryIp: String, allIps: [String]) -> String {
        let code = displayCode(primaryIp: primaryIp)
        let filtered = allIps.filter { !$0.isEmpty && $0 != "127.0.0.1" }
        if filtered.isEmpty {
            return "phudvoice://\(code)"
        }
        let joined = filtered.joined(separator: ",")
        let safePort = Self.clampVoicePort(tcpPort)
        let portQuery = safePort != 48020 ? "&port=\(safePort)" : ""
        return "phudvoice://\(code)?ips=\(joined)\(portQuery)"
    }
}

// MARK: - Private 0700 Runtime IPC Directory (< 103-byte sun_path, Symlink & UID Hardened)
// Migrates legacy world-writable /tmp/pockethud-sck-audio.sock, voice-session.json, voice-meta.txt,
// and saved-audio-uids.txt into ~/.pockethud-voice/run (or /private/tmp/phud-<uid> when username is long).

enum RuntimeIpcDirectory {
    private static let seqLock = NSLock()
    private static var tmpSeq: UInt64 = 0

    static func ensureOwned0700Directory(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let myUid = Darwin.getuid()
        _ = path.withCString { Darwin.mkdir($0, 0o700) }

        var lst = Darwin.stat()
        guard path.withCString({ Darwin.lstat($0, &lst) }) == 0 else { return false }
        let modeType = lst.st_mode & S_IFMT
        guard modeType == S_IFDIR, modeType != S_IFLNK, lst.st_uid == myUid else { return false }

        let dfd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_DIRECTORY) }
        guard dfd >= 0 else { return false }
        defer { Darwin.close(dfd) }

        var fst = Darwin.stat()
        guard Darwin.fstat(dfd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFDIR,
              fst.st_uid == myUid else {
            return false
        }
        if (fst.st_mode & 0o777) != 0o700 {
            guard Darwin.fchmod(dfd, 0o700) == 0 else { return false }
        }
        return true
    }

    static func resolveAccountHomeDirectory() -> String {
        let myUid = Darwin.getuid()
        let rawMax = Int(Darwin.sysconf(Darwin._SC_GETPW_R_SIZE_MAX))
        let bufCap = max(4096, rawMax > 0 ? rawMax : 4096)
        var buf = [CChar](repeating: 0, count: bufCap)
        var pwd = Darwin.passwd()
        var resolved = ""
        buf.withUnsafeMutableBufferPointer { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var pwRes: UnsafeMutablePointer<Darwin.passwd>? = nil
            if Darwin.getpwuid_r(myUid, &pwd, base, rawBuf.count, &pwRes) == 0,
               let res = pwRes,
               let dirPtr = res.pointee.pw_dir {
                let cand = String(cString: dirPtr)
                if cand.hasPrefix("/") && cand.count > 1 {
                    resolved = cand
                }
            }
        }
        if resolved.isEmpty {
            let fmHome = FileManager.default.homeDirectoryForCurrentUser.path
            if fmHome.hasPrefix("/") {
                resolved = fmHome
            }
        }
        while resolved.count > 1 && resolved.hasSuffix("/") {
            resolved.removeLast()
        }
        return resolved
    }

    static func resolvePath(homeOverride: String? = nil, createIfMissing: Bool = true) -> String {
        if let envOverride = ProcessInfo.processInfo.environment["ARMUX_IPC_RUN_DIR_OVERRIDE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envOverride.isEmpty,
           homeOverride == nil {
            var cleanEnv = envOverride
            while cleanEnv.count > 1 && cleanEnv.hasSuffix("/") {
                cleanEnv.removeLast()
            }
            if createIfMissing {
                _ = ensureOwned0700Directory(cleanEnv)
            }
            return cleanEnv
        }

        let sockSuffixBytes = "/sck-audio.sock".utf8.count
        let myUid = Darwin.getuid()

        var homeDir = homeOverride ?? ""
        if homeDir.isEmpty {
            homeDir = resolveAccountHomeDirectory()
        }
        while homeDir.count > 1 && homeDir.hasSuffix("/") {
            homeDir.removeLast()
        }
        if !homeDir.isEmpty {
            let baseDir = "\(homeDir)/.pockethud-voice"
            let prefRun = "\(baseDir)/run"
            if (prefRun.utf8.count + sockSuffixBytes) <= 100 {
                if !createIfMissing {
                    return prefRun
                }
                if ensureOwned0700Directory(baseDir),
                   ensureOwned0700Directory(prefRun) {
                    return prefRun
                }
            }
        }

        let fallback = "/private/tmp/phud-\(myUid)"
        if createIfMissing {
            _ = ensureOwned0700Directory(fallback)
        }
        return fallback
    }

    static func inspectOwnedDirectoryReadOnly(_ path: String) -> (exists: Bool, valid: Bool, error: String?) {
        guard !path.isEmpty else { return (false, false, nil) }
        let myUid = Darwin.getuid()
        var lst = Darwin.stat()
        if path.withCString({ Darwin.lstat($0, &lst) }) != 0 {
            let err = Darwin.errno
            if err == ENOENT || err == ENOTDIR {
                return (false, false, nil)
            }
            return (true, false, "dir_lstat_errno_\(err)")
        }
        let modeType = lst.st_mode & S_IFMT
        if modeType == S_IFLNK || modeType != S_IFDIR {
            return (true, false, "dir_not_regular_dir")
        }
        if lst.st_uid != myUid {
            return (true, false, "dir_uid_mismatch")
        }
        if (lst.st_mode & 0o022) != 0 {
            return (true, false, "dir_group_or_world_writable")
        }
        let dfd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_DIRECTORY) }
        guard dfd >= 0 else {
            return (true, false, "dir_open_errno_\(Darwin.errno)")
        }
        defer { Darwin.close(dfd) }
        var fst = Darwin.stat()
        guard Darwin.fstat(dfd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFDIR,
              fst.st_uid == myUid,
              (fst.st_mode & 0o022) == 0 else {
            return (true, false, "dir_fstat_invalid")
        }
        return (true, true, nil)
    }

    static func readOwnedJsonObjectReadOnly(path: String) -> (exists: Bool, dict: [String: Any]?, error: String?) {
        guard !path.isEmpty else { return (false, nil, nil) }
        let myUid = Darwin.getuid()
        var lst = Darwin.stat()
        if path.withCString({ Darwin.lstat($0, &lst) }) != 0 {
            let err = Darwin.errno
            if err == ENOENT || err == ENOTDIR {
                return (false, nil, nil)
            }
            return (true, nil, "file_lstat_errno_\(err)")
        }
        let modeType = lst.st_mode & S_IFMT
        if modeType == S_IFLNK || modeType != S_IFREG {
            return (true, nil, "file_not_regular")
        }
        if lst.st_uid != myUid {
            return (true, nil, "file_uid_mismatch")
        }
        guard let data = readOwnedRegularFile(path: path), !data.isEmpty else {
            return (true, nil, "file_unreadable_or_empty")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (true, nil, "file_invalid_json")
        }
        return (true, obj, nil)
    }

    @discardableResult
    static func writeOwnedAtomic0600(path: String, data: Data) -> Bool {
        guard !path.isEmpty else { return false }
        seqLock.lock()
        tmpSeq &+= 1
        let seq = tmpSeq
        seqLock.unlock()

        let tmpPath = "\(path).tmp.\(ProcessInfo.processInfo.processIdentifier).\(seq)"
        let fd = tmpPath.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { return false }
        _ = Darwin.fchmod(fd, 0o600)

        let wroteOk = data.withUnsafeBytes { raw -> Bool in
            guard !data.isEmpty else { return true }
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        let closeRc = Darwin.close(fd)
        guard wroteOk, closeRc == 0 else {
            _ = tmpPath.withCString { Darwin.unlink($0) }
            return false
        }
        let renRc = tmpPath.withCString { srcPtr in
            path.withCString { dstPtr in
                Darwin.rename(srcPtr, dstPtr)
            }
        }
        if renRc != 0 {
            _ = tmpPath.withCString { Darwin.unlink($0) }
            return false
        }
        return true
    }

    static func readOwnedRegularFile(path: String, maxBytes: Int = 65536) -> Data? {
        guard !path.isEmpty, maxBytes > 0 else { return nil }
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              st.st_size >= 0,
              st.st_size <= maxBytes else {
            return nil
        }
        let target = Int(st.st_size)
        if target == 0 { return Data() }
        var out = Data(count: target)
        var total = 0
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < target {
                let n = Darwin.read(fd, base.advanced(by: total), target - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { break }
                total += n
            }
            return true
        }
        guard ok else { return nil }
        if total < target {
            out.removeSubrange(total..<target)
        }
        return out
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
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(dir.path)
        if let data = RuntimeIpcDirectory.readOwnedRegularFile(path: file.path),
           var cfg = try? JSONDecoder().decode(PocketHudVoiceConfig.self, from: data),
           cfg.secret.count >= 4 {
            cfg.secret = cfg.secret.uppercased()
            cfg.tcpPort = PocketHudVoiceConfig.clampVoicePort(cfg.tcpPort)
            return cfg
        }
        let fresh = PocketHudVoiceConfig.createNew()
        save(fresh)
        return fresh
    }

    func save(_ cfg: PocketHudVoiceConfig) {
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(dir.path)
        var normalized = cfg
        normalized.tcpPort = PocketHudVoiceConfig.clampVoicePort(cfg.tcpPort)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(normalized) {
            _ = RuntimeIpcDirectory.writeOwnedAtomic0600(path: file.path, data: data)
        }
    }
}

// MARK: - Apple Silicon Hardware Backlight Controller (Built-In Display Only, Clamshell/Sleep Safe)

final class MacBacklightController {
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let lock = NSLock()
    private var dlHandle: UnsafeMutableRawPointer?
    private var getFn: GetBrightnessFn?
    private var setFn: SetBrightnessFn?
    private let persistenceFile: URL
    private(set) var isDimmedByApp: Bool = false
    private(set) var pendingWakeRestore: Bool = false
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

    /// Strictly restricts DisplayServices calls to Apple built-in panels (`CGDisplayIsBuiltin != 0`), never external displays.
    private static func builtinDisplayId() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        for i in 0..<Int(count) {
            let id = ids[i]
            if CGDisplayIsBuiltin(id) != 0 {
                return id
            }
        }
        return nil
    }

    private static func activeBuiltinDisplayId() -> CGDirectDisplayID? {
        guard let id = builtinDisplayId(),
              CGDisplayIsOnline(id) != 0,
              CGDisplayIsActive(id) != 0 else {
            return nil
        }
        return id
    }

    private func readCurrentBrightnessLocked() -> Float? {
        guard let g = getFn, let id = Self.activeBuiltinDisplayId() else { return nil }
        var val: Float = 0.0
        let rc = g(id, &val)
        return rc == 0 ? val : nil
    }

    @discardableResult
    private func writeHardwareBrightnessLocked(_ value: Float, requireActive: Bool) -> Bool {
        guard let s = setFn else { return false }
        guard let target = requireActive ? Self.activeBuiltinDisplayId() : Self.builtinDisplayId() else {
            return false
        }
        let clamped = max(0.0, min(1.0, value))
        return s(target, clamped) == 0
    }

    private func readPersistedBrightnessLocked() -> Float? {
        guard let data = RuntimeIpcDirectory.readOwnedRegularFile(path: persistenceFile.path, maxBytes: 256),
              let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let prev = Float(raw),
              prev > 0.02, prev <= 1.0 else {
            return nil
        }
        return prev
    }

    private func persistBrightnessLocked(_ value: Float) {
        let clamped = max(0.05, min(1.0, value))
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(persistenceFile.deletingLastPathComponent().path)
        let str = String(format: "%.4f\n", clamped)
        _ = RuntimeIpcDirectory.writeOwnedAtomic0600(path: persistenceFile.path, data: Data(str.utf8))
    }

    private func recoverIfCrashedWhileDimmed() {
        lock.lock()
        defer { lock.unlock() }
        guard let prev = readPersistedBrightnessLocked() else { return }
        savedBrightness = prev
        if let cur = readCurrentBrightnessLocked(), cur > 0.02 {
            _ = persistenceFile.path.withCString { Darwin.unlink($0) }
            pendingWakeRestore = false
            return
        }
        if Self.activeBuiltinDisplayId() != nil && writeHardwareBrightnessLocked(prev, requireActive: true) {
            _ = persistenceFile.path.withCString { Darwin.unlink($0) }
            pendingWakeRestore = false
        } else {
            // Built-in panel is offline/clamshell/asleep: preserve saved_brightness.txt until lid-open/wake!
            pendingWakeRestore = true
        }
    }

    private func snapshotPreDimBrightnessLocked() {
        let existingPersisted = readPersistedBrightnessLocked()
        if let cur = readCurrentBrightnessLocked(), cur > 0.02 {
            savedBrightness = cur
            persistBrightnessLocked(cur)
        } else if let prev = existingPersisted {
            // Display is asleep (cur <= 0.02) or in clamshell: NEVER overwrite valid persisted saved_brightness.txt with 0.65!
            savedBrightness = prev
        } else {
            if savedBrightness <= 0.02 {
                savedBrightness = 0.65
            }
            persistBrightnessLocked(savedBrightness)
        }
    }

    func dimToZero() {
        lock.lock()
        defer { lock.unlock() }
        if !isDimmedByApp {
            snapshotPreDimBrightnessLocked()
        }
        pendingWakeRestore = false
        if writeHardwareBrightnessLocked(0.0, requireActive: false) {
            isDimmedByApp = true
        } else if Self.builtinDisplayId() == nil {
            isDimmedByApp = true
        }
    }

    /// Continuously enforces 0.0 brightness throughout an active remote session WITHOUT overwriting savedBrightness!
    func enforceZeroDuringActiveSession() {
        lock.lock()
        defer { lock.unlock() }
        if !isDimmedByApp {
            snapshotPreDimBrightnessLocked()
            isDimmedByApp = true
        }
        pendingWakeRestore = false
        _ = writeHardwareBrightnessLocked(0.0, requireActive: false)
    }

    func restoreOriginal() {
        lock.lock()
        defer { lock.unlock() }
        let persisted = readPersistedBrightnessLocked()
        var target = persisted ?? savedBrightness
        if target <= 0.02 { target = 0.65 }

        let cur = readCurrentBrightnessLocked()
        let needsRestore = isDimmedByApp || pendingWakeRestore || persisted != nil || ((cur ?? 1.0) <= 0.02)
        guard needsRestore else {
            isDimmedByApp = false
            pendingWakeRestore = false
            return
        }

        // Only remove saved_brightness.txt when a built-in display is online & active AND hardware restore succeeds!
        if Self.activeBuiltinDisplayId() != nil && writeHardwareBrightnessLocked(target, requireActive: true) {
            isDimmedByApp = false
            pendingWakeRestore = false
            _ = persistenceFile.path.withCString { Darwin.unlink($0) }
        } else {
            if persisted == nil {
                persistBrightnessLocked(target)
            }
            isDimmedByApp = false
            pendingWakeRestore = true
        }
    }

    func completePendingWakeRestoreIfNeeded() {
        lock.lock()
        let hasPending = pendingWakeRestore || readPersistedBrightnessLocked() != nil
        lock.unlock()
        if hasPending {
            restoreOriginal()
        }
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

/// Binds `:48020` voice `session_id` and `:48021` `VideoClientConn.identity` into a verified logical session owner
/// strictly via an explicit per-client `16..64` ASCII hex/alphanumeric session token (`CLIENT_SESS:<tok>` == `0x19 <tok>`).
/// Unbound channels NEVER cross-terminate or cross-lock via IP or time-window guessing!
struct CrossChannelSessionOwnershipTracker {
    private(set) var bridgePid: Int32 = 0
    private(set) var maxSeenVoiceSessionId: UInt64 = 0
    private var voiceFirstSeenUptime: [UInt64: TimeInterval] = [:]
    private var voicePeerIp: [UInt64: String] = [:]
    private var voiceSessionToken: [UInt64: String] = [:]
    private var voiceBoundVideoId: [UInt64: UUID] = [:]
    private var videoBoundVoiceSessionId: [UUID: UInt64] = [:]
    private var videoPeerIp: [UUID: String] = [:]
    private var videoAttachedUptime: [UUID: TimeInterval] = [:]
    private var videoSessionToken: [UUID: String] = [:]
    private var lastObservedActiveVideoId: UUID? = nil
    private var voiceOrderSeq: [UInt64: UInt64] = [:]
    private var videoOrderSeq: [UUID: UInt64] = [:]
    private var eventCounter: UInt64 = 0

    static func normalizeValidToken(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("CLIENT_SESS:") {
            s = String(s.dropFirst("CLIENT_SESS:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let bytes = Array(s.utf8)
        guard (16...64).contains(bytes.count) else { return nil }
        for b in bytes {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isUpper = (b >= 0x41 && b <= 0x5A)
            let isLower = (b >= 0x61 && b <= 0x7A)
            if !isDigit && !isUpper && !isLower {
                return nil
            }
        }
        return s
    }

    mutating func observeBridgePid(_ pid: Int32) {
        guard pid > 0, pid != bridgePid else { return }
        bridgePid = pid
        maxSeenVoiceSessionId = 0
        voiceFirstSeenUptime.removeAll()
        voicePeerIp.removeAll()
        voiceSessionToken.removeAll()
        voiceBoundVideoId.removeAll()
        videoBoundVoiceSessionId.removeAll()
        voiceOrderSeq.removeAll()
    }

    private mutating func tryBindByToken(voiceSessionId: UInt64, videoId: UUID) {
        guard voiceSessionId > 0,
              voiceSessionId == maxSeenVoiceSessionId,
              lastObservedActiveVideoId == videoId,
              let vTok = voiceSessionToken[voiceSessionId],
              let dTok = videoSessionToken[videoId],
              !vTok.isEmpty,
              vTok == dTok else {
            return
        }
        guard (voiceBoundVideoId[voiceSessionId] == nil || voiceBoundVideoId[voiceSessionId] == videoId),
              (videoBoundVoiceSessionId[videoId] == nil || videoBoundVoiceSessionId[videoId] == voiceSessionId) else {
            return
        }
        voiceBoundVideoId[voiceSessionId] = videoId
        videoBoundVoiceSessionId[videoId] = voiceSessionId
    }

    mutating func observeActiveVideo(
        id: UUID,
        peerIp: String,
        attachedUptime: TimeInterval,
        currentVoiceSessionId: UInt64,
        currentVoiceConnected: Bool,
        currentVoicePeerIp: String,
        sessionToken: String = "",
        currentVoiceSessionToken: String = ""
    ) {
        videoPeerIp[id] = peerIp
        videoAttachedUptime[id] = attachedUptime
        if videoOrderSeq[id] == nil {
            eventCounter &+= 1
            videoOrderSeq[id] = eventCounter
        }
        lastObservedActiveVideoId = id
        if let cleanVidTok = Self.normalizeValidToken(sessionToken) {
            videoSessionToken[id] = cleanVidTok
        }

        if currentVoiceConnected && currentVoiceSessionId > 0 {
            if currentVoiceSessionId > maxSeenVoiceSessionId {
                maxSeenVoiceSessionId = currentVoiceSessionId
            }
            if voiceFirstSeenUptime[currentVoiceSessionId] == nil {
                voiceFirstSeenUptime[currentVoiceSessionId] = attachedUptime
            }
            if voiceOrderSeq[currentVoiceSessionId] == nil {
                eventCounter &+= 1
                voiceOrderSeq[currentVoiceSessionId] = eventCounter
            }
            if !currentVoicePeerIp.isEmpty {
                voicePeerIp[currentVoiceSessionId] = currentVoicePeerIp
            }
            if let cleanVoiceTok = Self.normalizeValidToken(currentVoiceSessionToken) {
                voiceSessionToken[currentVoiceSessionId] = cleanVoiceTok
            }
            tryBindByToken(voiceSessionId: currentVoiceSessionId, videoId: id)
        }
    }

    mutating func observeVoiceSession(
        sessionId: UInt64,
        connected: Bool,
        peerIp: String,
        nowUptime: TimeInterval,
        activeVideo: (id: UUID, peerIp: String, attachedUptime: TimeInterval)?,
        sessionToken: String = "",
        activeVideoSessionToken: String = ""
    ) {
        guard sessionId > 0 else { return }
        if sessionId > maxSeenVoiceSessionId {
            maxSeenVoiceSessionId = sessionId
        }
        if voiceFirstSeenUptime[sessionId] == nil {
            voiceFirstSeenUptime[sessionId] = nowUptime
        }
        if voiceOrderSeq[sessionId] == nil {
            eventCounter &+= 1
            voiceOrderSeq[sessionId] = eventCounter
        }
        if !peerIp.isEmpty {
            voicePeerIp[sessionId] = peerIp
        }
        if let cleanVoiceTok = Self.normalizeValidToken(sessionToken) {
            voiceSessionToken[sessionId] = cleanVoiceTok
        }
        if let vid = activeVideo {
            videoPeerIp[vid.id] = vid.peerIp
            videoAttachedUptime[vid.id] = vid.attachedUptime
            if videoOrderSeq[vid.id] == nil {
                eventCounter &+= 1
                videoOrderSeq[vid.id] = eventCounter
            }
            lastObservedActiveVideoId = vid.id
            if let cleanVidTok = Self.normalizeValidToken(activeVideoSessionToken) {
                videoSessionToken[vid.id] = cleanVidTok
            }
            if connected {
                tryBindByToken(voiceSessionId: sessionId, videoId: vid.id)
            }
        }
    }

    func evaluateVoiceTerminationOwnership(
        voiceSessionId: UInt64,
        eventPeerIp: String = "",
        currentVoiceConnected: Bool,
        currentVoiceSessionId: UInt64,
        activeVideo: (id: UUID, peerIp: String, attachedUptime: TimeInterval)?
    ) -> (allowEndVoice: Bool, allowDisconnectBoundVideo: Bool, boundVideoId: UUID?, allowLockMac: Bool) {
        _ = eventPeerIp
        if voiceSessionId > 0 {
            if maxSeenVoiceSessionId > voiceSessionId {
                return (false, false, nil, false)
            }
            if currentVoiceConnected && currentVoiceSessionId > 0 && currentVoiceSessionId != voiceSessionId {
                return (false, false, nil, false)
            }
        }
        if let vid = activeVideo {
            if voiceSessionId > 0,
               voiceBoundVideoId[voiceSessionId] == vid.id,
               videoBoundVoiceSessionId[vid.id] == voiceSessionId {
                return (true, true, vid.id, true)
            }
            // Active video is NOT token-bound to this voice session -> clean up voice ONLY; keep video & Mac unlocked!
            return (true, false, nil, false)
        }
        if voiceSessionId > 0, let lastVid = lastObservedActiveVideoId {
            if voiceBoundVideoId[voiceSessionId] != lastVid &&
               (videoOrderSeq[lastVid] ?? 0) > (voiceOrderSeq[voiceSessionId] ?? 0) {
                return (true, false, nil, false)
            }
        }
        return (true, false, nil, true)
    }

    func canVoiceSessionTerminateOrLock(
        voiceSessionId: UInt64,
        eventPeerIp: String,
        currentVoiceConnected: Bool,
        currentVoiceSessionId: UInt64,
        activeVideo: (id: UUID, peerIp: String, attachedUptime: TimeInterval)?
    ) -> Bool {
        return evaluateVoiceTerminationOwnership(
            voiceSessionId: voiceSessionId,
            eventPeerIp: eventPeerIp,
            currentVoiceConnected: currentVoiceConnected,
            currentVoiceSessionId: currentVoiceSessionId,
            activeVideo: activeVideo
        ).allowLockMac
    }

    func canVideoOriginTerminateOrLock(
        videoOrigin: UUID,
        currentVoiceConnected: Bool,
        currentVoiceSessionId: UInt64,
        activeVideoId: UUID?
    ) -> (allowDisconnectVideo: Bool, allowEndVoiceAndLock: Bool, boundVoiceSessionId: UInt64?) {
        if let curVid = activeVideoId {
            guard curVid == videoOrigin else {
                return (false, false, nil)
            }
        } else {
            guard lastObservedActiveVideoId == videoOrigin else {
                return (false, false, nil)
            }
        }
        if let lastVid = lastObservedActiveVideoId, lastVid != videoOrigin {
            return (false, false, nil)
        }

        if currentVoiceConnected {
            guard currentVoiceSessionId > 0,
                  let boundSid = videoBoundVoiceSessionId[videoOrigin],
                  boundSid == currentVoiceSessionId,
                  voiceBoundVideoId[currentVoiceSessionId] == videoOrigin,
                  maxSeenVoiceSessionId <= boundSid else {
                return (true, false, nil)
            }
            return (true, true, boundSid)
        }

        if maxSeenVoiceSessionId > 0 {
            if let boundSid = videoBoundVoiceSessionId[videoOrigin] {
                if maxSeenVoiceSessionId > boundSid {
                    return (true, false, nil)
                }
                return (true, true, boundSid)
            }
            if (voiceOrderSeq[maxSeenVoiceSessionId] ?? 0) > (videoOrderSeq[videoOrigin] ?? 0) {
                return (true, false, nil)
            }
        }
        return (true, true, nil)
    }
}

final class LocalPrivacyShield: NSObject {
    private var windows: [NSWindow] = []
    private var screenFrames: [NSRect] = []
    private(set) var isShowing: Bool = false
    private(set) var isInteractiveRetryMode: Bool = false
    var visible: Bool { isShowing }
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var recentEscapeUptimes: [TimeInterval] = []
    var onRetryLockRequested: (() -> Void)?
    var onLocalManualDismissRequested: (() -> Void)?

    func setEnabled(_ enabled: Bool) {
        if enabled {
            show(interactiveLockRetry: false)
        } else {
            hide()
        }
    }

    func show(interactiveLockRetry: Bool = false) {
        let frames = NSScreen.screens.map(\.frame)
        let needRebuild = !isShowing || frames != screenFrames || interactiveLockRetry != isInteractiveRetryMode
        isShowing = true
        isInteractiveRetryMode = interactiveLockRetry

        if needRebuild {
            windows.forEach { $0.orderOut(nil) }
            windows = NSScreen.screens.enumerated().map { idx, screen in
                let window = NSWindow(
                    contentRect: screen.frame,
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.backgroundColor = .black
                window.isOpaque = true
                window.hasShadow = false
                window.ignoresMouseEvents = !(interactiveLockRetry && idx == 0)
                window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                window.sharingType = .none
                window.isReleasedWhenClosed = false

                if interactiveLockRetry && idx == 0 {
                    let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
                    let card = NSBox(frame: NSRect(
                        x: max(20, (screen.frame.width - 436) * 0.5),
                        y: max(20, (screen.frame.height - 190) * 0.5),
                        width: 436,
                        height: 190
                    ))
                    card.boxType = .custom
                    card.cornerRadius = 14
                    card.fillColor = NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.17, alpha: 1.0)
                    card.borderColor = NSColor(calibratedRed: 0.35, green: 0.72, blue: 0.96, alpha: 0.35)
                    card.borderWidth = 1.0

                    let titleLbl = NSTextField(labelWithString: "防窥保护生效中：正在等待系统确认锁屏…")
                    titleLbl.font = NSFont.boldSystemFont(ofSize: 14)
                    titleLbl.textColor = .white
                    titleLbl.alignment = .center
                    titleLbl.frame = NSRect(x: 20, y: 144, width: 396, height: 22)

                    let subLbl = NSTextField(labelWithString: "未确认锁屏前保持黑屏遮罩；也可连按 5 次 Esc 立即重试锁屏")
                    subLbl.font = NSFont.systemFont(ofSize: 12)
                    subLbl.textColor = NSColor(calibratedWhite: 0.75, alpha: 1.0)
                    subLbl.alignment = .center
                    subLbl.frame = NSRect(x: 16, y: 116, width: 404, height: 18)

                    let retryBtn = NSButton(title: "点击重试锁屏以退出防窥遮罩", target: self, action: #selector(handleEmergencyRetryButton))
                    retryBtn.bezelStyle = .rounded
                    retryBtn.controlSize = .large
                    retryBtn.frame = NSRect(x: 88, y: 64, width: 260, height: 34)

                    let manualBtn = NSButton(title: "本机确认暂不锁屏并退出遮罩", target: self, action: #selector(handleLocalManualDismissButton))
                    manualBtn.bezelStyle = .rounded
                    manualBtn.controlSize = .regular
                    manualBtn.frame = NSRect(x: 108, y: 20, width: 220, height: 28)

                    if let cv = card.contentView {
                        cv.addSubview(titleLbl)
                        cv.addSubview(subLbl)
                        cv.addSubview(retryBtn)
                        cv.addSubview(manualBtn)
                    }
                    root.addSubview(card)
                    window.contentView = root
                }
                return window
            }
            screenFrames = frames
        }

        if interactiveLockRetry {
            installEscapeMonitorsIfNeeded()
        } else {
            removeEscapeMonitors()
        }

        windows.forEach { $0.orderFrontRegardless() }
    }

    func hide() {
        isShowing = false
        isInteractiveRetryMode = false
        removeEscapeMonitors()
        windows.forEach { $0.orderOut(nil) }
    }

    @objc private func handleEmergencyRetryButton() {
        onRetryLockRequested?()
    }

    @objc private func handleLocalManualDismissButton() {
        onLocalManualDismissRequested?()
    }

    private func recordEscapeKeyAndMaybeRetry(_ event: NSEvent) {
        guard isShowing, isInteractiveRetryMode, event.keyCode == 53, !event.isARepeat else { return }
        let now = ProcessInfo.processInfo.systemUptime
        recentEscapeUptimes.append(now)
        recentEscapeUptimes.removeAll { (now - $0) > 3.0 }
        if recentEscapeUptimes.count >= 5 {
            recentEscapeUptimes.removeAll()
            onRetryLockRequested?()
        }
    }

    private func installEscapeMonitorsIfNeeded() {
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
                self?.recordEscapeKeyAndMaybeRetry(ev)
                return ev
            }
        }
        if globalKeyMonitor == nil {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
                self?.recordEscapeKeyAndMaybeRetry(ev)
            }
        }
    }

    private func removeEscapeMonitors() {
        if let lm = localKeyMonitor {
            NSEvent.removeMonitor(lm)
            localKeyMonitor = nil
        }
        if let gm = globalKeyMonitor {
            NSEvent.removeMonitor(gm)
            globalKeyMonitor = nil
        }
        recentEscapeUptimes.removeAll()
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
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil
    }
}

// MARK: - macOS Session Lock & System VNC (:5900) Inspector

final class MacSessionLockController {
    private typealias LockScreenFn = @convention(c) () -> Void
    private var lockFn: LockScreenFn?
    private static let vncCacheLock = NSLock()
    private static var lastVncQueryUptime: TimeInterval = -100.0
    private static var cachedVncState: (listening: Bool, remoteEstablished: Bool) = (false, false)

    init() {
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            self.lockFn = unsafeBitCast(sym, to: LockScreenFn.self)
        }
    }

    static var testOverrideLockedState: Bool? = nil

    static func isScreenLocked() -> Bool {
        if let ov = testOverrideLockedState { return ov }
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

    static func parseNetstatVncOutput(_ out: String) -> (listening: Bool, remoteEstablished: Bool) {
        var listening = false
        var established = false
        for line in out.components(separatedBy: .newlines) {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            // netstat -an -p tcp columns: Proto(0) Recv-Q(1) Send-Q(2) Local_Address(3) Foreign_Address(4) (state)(5)
            guard cols.count >= 6 else { continue }
            let localAddr = String(cols[3]).lowercased()
            let foreignAddr = String(cols[4]).lowercased()
            let tcpState = String(cols[5]).uppercased()
            guard localAddr == "*.5900" || localAddr.hasSuffix(".5900") else { continue }

            if tcpState == "LISTEN" {
                listening = true
            } else if tcpState == "ESTABLISHED" {
                let isLoopbackLocal = localAddr == "127.0.0.1.5900" ||
                    localAddr.hasPrefix("127.") ||
                    localAddr == "::1.5900" ||
                    localAddr.hasPrefix("::1.") ||
                    localAddr.hasPrefix("fe80::1.")
                let isLoopbackPeer = foreignAddr.hasPrefix("127.") ||
                    foreignAddr == "::1.5900" ||
                    foreignAddr.hasPrefix("::1.") ||
                    foreignAddr.hasPrefix("fe80::1.")
                if !isLoopbackLocal && !isLoopbackPeer {
                    established = true
                }
            }
        }
        return (listening, established)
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
            return parseNetstatVncOutput(out)
        } catch {
            return (false, false)
        }
    }

    static func queryVncPortStateThrottled(minInterval: TimeInterval = 1.5) -> (listening: Bool, remoteEstablished: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        vncCacheLock.lock()
        if (now - lastVncQueryUptime) < minInterval {
            let cached = cachedVncState
            vncCacheLock.unlock()
            return cached
        }
        vncCacheLock.unlock()

        let fresh = queryVncPortState()
        vncCacheLock.lock()
        lastVncQueryUptime = ProcessInfo.processInfo.systemUptime
        cachedVncState = fresh
        vncCacheLock.unlock()
        return fresh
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

// MARK: - Voice Bridge Process Supervisor

struct BridgeCommandEvent {
    var seq: UInt64
    var cmd: String
    var sessionId: UInt64
    var peerIp: String = ""
    var clientSessionToken: String = ""
    var disconnectReason: String = ""
}

struct BridgeSessionSnapshot {
    var connected: Bool = false
    var sessionId: UInt64 = 0
    var peerIp: String = ""
    var clientSessionToken: String = ""
    var bridgePid: Int32 = 0
    var cmd: String = ""
    var disconnectReason: String = ""
    var cmdSeq: UInt64 = 0
    var events: [BridgeCommandEvent] = []
}

final class VoiceBridgeSupervisor {
    private let lifecycleLock = NSLock()
    private let procLock = NSLock()
    private var bridgeProcess: Process?
    private var isShuttingDown: Bool = false
    private var lastWrittenMetaLine: String = ""
    private var lastWrittenSkydiveLine: String = ""

    let runDir: String
    let statusFile: String
    let appStatusFile: String
    let metaFile: String
    let skydiveStateFile: String
    let sckAudioSockPath: String

    init() {
        let resolved = RuntimeIpcDirectory.resolvePath()
        self.runDir = resolved
        self.statusFile = "\(resolved)/voice-session.json"
        self.appStatusFile = "\(resolved)/app-status.json"
        self.metaFile = "\(resolved)/voice-meta.txt"
        self.skydiveStateFile = "\(resolved)/skydive-state.txt"
        self.sckAudioSockPath = "\(resolved)/sck-audio.sock"
    }

    var bridgeBinaryPath: String {
        return Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/pockethud-voice-bridge")
            .path
    }

    func startBridge(config: PocketHudVoiceConfig, preserveIsolation: Bool = false) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        procLock.lock()
        let shuttingDown = isShuttingDown
        procLock.unlock()
        guard !shuttingDown else { return }

        _ = RuntimeIpcDirectory.ensureOwned0700Directory(runDir)
        stopBridgeAndWaitLocked(maxWaitMs: 900)

        procLock.lock()
        if isShuttingDown {
            procLock.unlock()
            return
        }
        lastWrittenMetaLine = ""
        lastWrittenSkydiveLine = ""
        procLock.unlock()

        _ = statusFile.withCString { Darwin.unlink($0) }
        let detected = detectIntranetIpv4s(preferLanOverSeal: true)
        writeVncUserMeta(allIps: detected.all)
        writeSkydiveStateMeta(active: false)

        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return }
        // Do NOT hijack Mac physical speakers on idle startup, and NEVER restore physical speakers mid-session!
        if preserveIsolation {
            _ = runAudioFlag("--configure-audio")
        } else {
            _ = runAudioFlag("--restore-audio")
        }

        let safePort = PocketHudVoiceConfig.clampVoicePort(config.tcpPort)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bridgeBinaryPath)
        proc.arguments = [
            "--run-dir", runDir,
            "--port", "\(safePort)",
            "--auth-token", PocketHudVoiceConfig.computeAuthToken(secret: config.secret),
            "--disc-tag", PocketHudVoiceConfig.computeDiscoveryTag(secret: config.secret),
            "--status-file", statusFile,
            "--meta-file", metaFile
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        procLock.lock()
        if isShuttingDown {
            procLock.unlock()
            if proc.isRunning { proc.terminate() }
        } else {
            bridgeProcess = proc
            procLock.unlock()
        }
    }

    func writeVncUserMeta(allIps: [String] = []) {
        let user = NSUserName()
        let cleanIps = allIps.filter { !$0.isEmpty && $0 != "127.0.0.1" }
        let line = cleanIps.isEmpty
            ? "VNC_USER:\(user)\n"
            : "VNC_USER:\(user)|IPS:\(cleanIps.joined(separator: ","))\n"

        procLock.lock()
        let unchanged = (line == lastWrittenMetaLine) && FileManager.default.fileExists(atPath: metaFile)
        procLock.unlock()
        guard !unchanged else { return }

        _ = RuntimeIpcDirectory.ensureOwned0700Directory(runDir)
        if RuntimeIpcDirectory.writeOwnedAtomic0600(path: metaFile, data: Data(line.utf8)) {
            procLock.lock()
            lastWrittenMetaLine = line
            procLock.unlock()
        }
    }

    func writeSkydiveStateMeta(active: Bool) {
        let line = active ? "SKYDIVE_ACTIVE:1\n" : "SKYDIVE_ACTIVE:0\n"
        procLock.lock()
        let unchanged = (line == lastWrittenSkydiveLine) && FileManager.default.fileExists(atPath: skydiveStateFile)
        procLock.unlock()
        guard !unchanged else { return }

        _ = RuntimeIpcDirectory.ensureOwned0700Directory(runDir)
        if RuntimeIpcDirectory.writeOwnedAtomic0600(path: skydiveStateFile, data: Data(line.utf8)) {
            procLock.lock()
            lastWrittenSkydiveLine = line
            procLock.unlock()
        }
    }

    func stopBridge() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopBridgeAndWaitLocked(maxWaitMs: 650)
    }

    func shutdownPermanently() {
        procLock.lock()
        let already = isShuttingDown
        isShuttingDown = true
        procLock.unlock()
        if !already {
            stopBridge()
        }
    }

    private func findOwnedBridgePids() -> [Int32] {
        let myUid = Darwin.getuid()
        let exactBin = URL(fileURLWithPath: bridgeBinaryPath).standardizedFileURL.path
        let out = runCapture(executable: "/bin/ps", args: ["-axo", "pid=,uid=,args="])
        var pids: [Int32] = []
        for rawLine in out.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let cols = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard cols.count >= 3,
                  let pid = Int32(cols[0]),
                  pid > 1,
                  let uid = UInt32(cols[1]),
                  uid == myUid else {
                continue
            }
            let cmdArgs = String(cols[2])
            if cmdArgs.contains("--restore-audio") || cmdArgs.contains("--configure-audio") || cmdArgs.contains("--status-json") || cmdArgs.contains("--self-test") {
                continue
            }
            if cmdArgs == exactBin || cmdArgs.hasPrefix(exactBin + " ") {
                pids.append(pid)
            }
        }
        return pids
    }

    private func hasAnyBridgeProcess() -> Bool {
        procLock.lock()
        let runningTracked = bridgeProcess?.isRunning == true
        procLock.unlock()
        if runningTracked { return true }
        return !findOwnedBridgePids().isEmpty
    }

    private func stopBridgeAndWaitLocked(maxWaitMs: Int) {
        procLock.lock()
        let curProc = bridgeProcess
        procLock.unlock()
        if let p = curProc, p.isRunning {
            p.terminate()
        }
        for pid in findOwnedBridgePids() {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let steps = max(2, maxWaitMs / 45)
        var exited = false
        for i in 0..<steps {
            if !hasAnyBridgeProcess() {
                exited = true
                break
            }
            if i == (steps * 2) / 3 {
                if let p = curProc, p.isRunning {
                    _ = Darwin.kill(p.processIdentifier, SIGKILL)
                }
                for pid in findOwnedBridgePids() {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            usleep(45_000)
        }
        if !exited {
            if let p = curProc, p.isRunning {
                _ = Darwin.kill(p.processIdentifier, SIGKILL)
            }
            for pid in findOwnedBridgePids() {
                _ = Darwin.kill(pid, SIGKILL)
            }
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
        guard let data = RuntimeIpcDirectory.readOwnedRegularFile(path: statusFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return BridgeSessionSnapshot()
        }
        let conn = (obj["connected"] as? Bool) ?? false
        let sid = (obj["session_id"] as? NSNumber)?.uint64Value ?? 0
        let sip = (obj["peer_ip"] as? String) ?? ""
        let rawTopTok = (obj["client_session_token"] as? String) ?? ""
        let topTok = CrossChannelSessionOwnershipTracker.normalizeValidToken(rawTopTok) ?? ""
        let bpid = (obj["bridge_pid"] as? NSNumber)?.int32Value ?? 0
        let cmd = (obj["cmd"] as? String) ?? ""
        let rawTopReason = (obj["disconnect_reason"] as? String) ?? ""
        let topReason = PhdvWireCodec.sanitizeDisconnectReason(Array(rawTopReason.utf8))
        let cseq = (obj["cmdSeq"] as? NSNumber)?.uint64Value
            ?? (obj["cmd_seq"] as? NSNumber)?.uint64Value
            ?? 0

        var parsedEvents: [BridgeCommandEvent] = []
        if let rawEvents = obj["events"] as? [[String: Any]] {
            parsedEvents.reserveCapacity(rawEvents.count)
            for item in rawEvents {
                guard let eseq = (item["seq"] as? NSNumber)?.uint64Value,
                      let ecmd = item["cmd"] as? String,
                      !ecmd.isEmpty else {
                    continue
                }
                let esid = (item["session_id"] as? NSNumber)?.uint64Value ?? sid
                let epip = (item["peer_ip"] as? String) ?? sip
                let rawEvTok = (item["client_session_token"] as? String) ?? ""
                let evTok = CrossChannelSessionOwnershipTracker.normalizeValidToken(rawEvTok) ?? ""
                let rawEvReason = (item["disconnect_reason"] as? String) ?? ""
                let evReason = PhdvWireCodec.sanitizeDisconnectReason(Array(rawEvReason.utf8))
                parsedEvents.append(BridgeCommandEvent(
                    seq: eseq,
                    cmd: ecmd,
                    sessionId: esid,
                    peerIp: epip,
                    clientSessionToken: evTok,
                    disconnectReason: evReason
                ))
            }
            parsedEvents.sort { $0.seq < $1.seq }
        } else if cseq > 0 && !cmd.isEmpty {
            parsedEvents.append(BridgeCommandEvent(
                seq: cseq,
                cmd: cmd,
                sessionId: sid,
                peerIp: sip,
                clientSessionToken: topTok,
                disconnectReason: topReason
            ))
        }

        return BridgeSessionSnapshot(
            connected: conn,
            sessionId: sid,
            peerIp: sip,
            clientSessionToken: topTok,
            bridgePid: bpid,
            cmd: cmd,
            disconnectReason: topReason,
            cmdSeq: cseq,
            events: parsedEvents
        )
    }

    @discardableResult
    func runAudioFlag(_ flag: String) -> String {
        guard FileManager.default.isExecutableFile(atPath: bridgeBinaryPath) else { return "" }
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(runDir)
        return runCapture(executable: bridgeBinaryPath, args: ["--run-dir", runDir, flag])
    }

    /// Enumerates active IPv4 interfaces directly via `Darwin.getifaddrs()` (0 subprocess forks!).
    func detectIntranetIpv4s(preferLanOverSeal: Bool = false) -> (primary: String, all: [String], lanIp: String?, sealIp: String?) {
        var enLanIps: [String] = []
        var utunSealIps: [String] = []
        var otherIps: [String] = []

        var ifap: UnsafeMutablePointer<ifaddrs>?
        if Darwin.getifaddrs(&ifap) == 0, let first = ifap {
            defer { Darwin.freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let node = cur {
                let ifa = node.pointee
                let flags = Int32(ifa.ifa_flags)
                if (flags & IFF_UP) != 0,
                   (flags & IFF_LOOPBACK) == 0,
                   let sa = ifa.ifa_addr,
                   sa.pointee.sa_family == sa_family_t(AF_INET),
                   let namePtr = ifa.ifa_name {
                    let ifName = String(cString: namePtr)
                    let sin = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
                    var sinAddr = sin.sin_addr
                    var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: ipBuf)
                        if ip != "127.0.0.1" &&
                           !ip.hasPrefix("169.254.") &&
                           !ip.hasPrefix("10.144.144.") &&
                           IntranetCodeCodec.isIntranetIpv4(ip) {
                            if ifName.hasPrefix("en") {
                                if !enLanIps.contains(ip) { enLanIps.append(ip) }
                            } else if ifName.hasPrefix("utun") {
                                if !utunSealIps.contains(ip) { utunSealIps.append(ip) }
                            } else {
                                if !otherIps.contains(ip) { otherIps.append(ip) }
                            }
                        }
                    }
                }
                cur = ifa.ifa_next
            }
        }

        let ordered = preferLanOverSeal
            ? (enLanIps + utunSealIps + otherIps)
            : (utunSealIps + enLanIps + otherIps)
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
    static let typeSuperseded: UInt8 = 0x16 // Server -> Client preemption notification ("SUPERSEDED")
    static let typeIdleHeartbeat: UInt8 = 0x17 // Server -> Client ~1.0s keepalive when video pipeline is healthy & idle
    static let typeLockState: UInt8 = 0x18 // Server -> Client explicit lock confirmation state ("LOCK_STATE:PENDING|LOCKED|UNLOCKED|DISABLED")
    static let typeClientSession: UInt8 = 0x19 // Client -> Server logical cross-channel session token (16..64 ASCII hex/alnum)
    static let typeLockSync: UInt8 = 0x1A // Server -> Client 17-byte monotonic lock sync [stateByte(1), lockSeq_u64_be(8), minEncodeEpoch_u64_be(8)]
    static let typeAiSessionState: UInt8 = 0x1B // Server -> Client 1-byte Skydive voice session state (0 = idle, 1 = active)

    static func sanitizeSessionToken(_ payload: [UInt8]) -> String? {
        guard let str = String(bytes: payload, encoding: .utf8) else { return nil }
        return CrossChannelSessionOwnershipTracker.normalizeValidToken(str)
    }

    static func sanitizeDisconnectReason(_ payload: [UInt8]) -> String {
        guard !payload.isEmpty, let raw = String(bytes: payload, encoding: .utf8) else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(min(32, trimmed.count))
        for scalar in trimmed.unicodeScalars {
            if out.count >= 32 { break }
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A) || (v >= 0x30 && v <= 0x39) || v == 0x5F || v == 0x2D
            if ok {
                out.unicodeScalars.append(scalar)
            } else {
                break
            }
        }
        return out
    }

    static func buildLockSyncPayload(stateByte: UInt8, lockSeq: UInt64, encodeEpoch: UInt64) -> Data {
        var out = Data(capacity: 17)
        out.append(stateByte)
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((lockSeq >> UInt64(shift)) & 0xFF))
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((encodeEpoch >> UInt64(shift)) & 0xFF))
        }
        return out
    }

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

    static func computeOtaManifestHmacHex(
        authHex: String,
        version: String,
        build: Int,
        size: Int,
        sha256Hex: String
    ) -> String {
        let cleanKey = authHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let symKey = SymmetricKey(data: Data(cleanKey.utf8))
        let msg = "ARMuxOTA|\(version)|\(build)|\(size)|\(sha256Hex.lowercased())"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: symKey)
        return mac.map { String(format: "%02x", $0) }.joined()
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
        pps: Data,
        encodeEpoch: UInt64? = nil
    ) -> Data {
        let spsLen = UInt16(clamping: sps.count)
        let ppsLen = UInt16(clamping: pps.count)
        let extra = (encodeEpoch != nil) ? 8 : 0
        var out = Data(capacity: 12 + sps.count + pps.count + extra)
        for v in [encW, encH, logicalW, logicalH, spsLen] {
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        out.append(sps)
        out.append(UInt8((ppsLen >> 8) & 0xFF))
        out.append(UInt8(ppsLen & 0xFF))
        out.append(pps)
        if let ep = encodeEpoch {
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((ep >> UInt64(shift)) & 0xFF))
            }
        }
        return out
    }
}

struct OtaIpaSnapshot {
    let sourcePath: String
    let mtime: Date
    let size: Int
    let version: String
    let buildNumber: Int
    let ipaUrlPath: String
    let sha256Hex: String
    let data: Data
}

enum OtaIpaValidator {
    static let maxIpaBytes = 150 * 1024 * 1024
    static let minIpaBytes = 100 * 1024

    private static func readU16LE(_ data: Data, _ offset: Int) -> UInt16 {
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize <= 512 * 1024 else { return nil }
        if compressed.isEmpty { return nil }
        var out = Data(count: expectedSize)
        let ok = compressed.withUnsafeBytes { inRaw -> Bool in
            guard let inBase = inRaw.baseAddress else { return false }
            return out.withUnsafeMutableBytes { outRaw -> Bool in
                guard let outBase = outRaw.baseAddress else { return false }
                var strm = z_stream()
                strm.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase.assumingMemoryBound(to: Bytef.self))
                strm.avail_in = uInt(compressed.count)
                strm.next_out = outBase.assumingMemoryBound(to: Bytef.self)
                strm.avail_out = uInt(expectedSize)
                let initRc = inflateInit2_(&strm, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                guard initRc == Z_OK else { return false }
                defer { _ = inflateEnd(&strm) }
                let infRc = inflate(&strm, Z_FINISH)
                return infRc == Z_STREAM_END && Int(strm.total_out) == expectedSize
            }
        }
        return ok ? out : nil
    }

    static func validateIpaArchive(
        _ data: Data,
        expectedBundleId: String = "com.pockethud.voice.ios",
        expectedMarketingVersion: String = "1.8.2",
        expectedBuildNumber: Int = 10802900
    ) -> (version: String, buildNumber: Int)? {
        guard data.count >= 22, data.count <= maxIpaBytes else { return nil }
        let searchMin = max(0, data.count - 65557)
        var eocdOffset = -1
        var pos = data.count - 22
        while pos >= searchMin {
            if data[pos] == 0x50 && data[pos + 1] == 0x4B && data[pos + 2] == 0x05 && data[pos + 3] == 0x06 {
                let commentLen = Int(readU16LE(data, pos + 20))
                if pos + 22 + commentLen == data.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard eocdOffset >= 0 else { return nil }

        let totalEntries = Int(readU16LE(data, eocdOffset + 10))
        let cdSize = Int(readU32LE(data, eocdOffset + 12))
        let cdOffset = Int(readU32LE(data, eocdOffset + 16))
        guard totalEntries > 0, totalEntries <= 8192,
              cdSize > 0, cdSize <= 4 * 1024 * 1024,
              cdOffset >= 0, cdOffset + cdSize <= eocdOffset else {
            return nil
        }

        var matchedEntry: (method: UInt16, crc: UInt32, compSize: Int, uncompSize: Int, localOffset: Int)? = nil
        var appInfoPlistCount = 0
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize

        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdEnd,
                  data[cursor] == 0x50, data[cursor + 1] == 0x4B,
                  data[cursor + 2] == 0x01, data[cursor + 3] == 0x02 else {
                return nil
            }
            let gpFlags = readU16LE(data, cursor + 8)
            let compMethod = readU16LE(data, cursor + 10)
            let crc32Val = readU32LE(data, cursor + 16)
            let compSize = Int(readU32LE(data, cursor + 20))
            let uncompSize = Int(readU32LE(data, cursor + 24))
            let nameLen = Int(readU16LE(data, cursor + 28))
            let extraLen = Int(readU16LE(data, cursor + 30))
            let commentLen = Int(readU16LE(data, cursor + 32))
            let localHdrOffset = Int(readU32LE(data, cursor + 42))

            let nextCursor = cursor + 46 + nameLen + extraLen + commentLen
            guard nextCursor <= cdEnd else { return nil }

            if (gpFlags & 0x0001) != 0 { return nil } // Reject encrypted ZIP entries
            if let entryName = String(data: data.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen)), encoding: .utf8) {
                if entryName.contains("..") { return nil }
                let parts = entryName.split(separator: "/", omittingEmptySubsequences: false)
                if parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist" {
                    appInfoPlistCount += 1
                    if entryName == "Payload/PocketHUDVoiceiOS.app/Info.plist" {
                        matchedEntry = (compMethod, crc32Val, compSize, uncompSize, localHdrOffset)
                    }
                }
            }
            cursor = nextCursor
        }

        guard appInfoPlistCount == 1, let infoEntry = matchedEntry else { return nil }
        guard infoEntry.uncompSize > 0, infoEntry.uncompSize <= 256 * 1024,
              infoEntry.compSize > 0, infoEntry.compSize <= 256 * 1024,
              infoEntry.localOffset >= 0, infoEntry.localOffset + 30 <= cdOffset else {
            return nil
        }

        let lh = infoEntry.localOffset
        guard data[lh] == 0x50, data[lh + 1] == 0x4B, data[lh + 2] == 0x03, data[lh + 3] == 0x04 else {
            return nil
        }
        let localNameLen = Int(readU16LE(data, lh + 26))
        let localExtraLen = Int(readU16LE(data, lh + 28))
        let payloadStart = lh + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + infoEntry.compSize
        guard payloadStart >= 0, payloadEnd <= cdOffset else { return nil }

        let compSlice = data.subdata(in: payloadStart..<payloadEnd)
        let plistBytes: Data
        if infoEntry.method == 0 {
            guard infoEntry.compSize == infoEntry.uncompSize else { return nil }
            plistBytes = compSlice
        } else if infoEntry.method == 8 {
            guard let inflated = inflateRawDeflate(compSlice, expectedSize: infoEntry.uncompSize) else {
                return nil
            }
            plistBytes = inflated
        } else {
            return nil
        }

        let computedCrc: UInt32 = plistBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            let c = zlib.crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(plistBytes.count))
            return UInt32(truncatingIfNeeded: c)
        }
        guard computedCrc == infoEntry.crc else { return nil }

        guard let plistObj = try? PropertyListSerialization.propertyList(from: plistBytes, options: [], format: nil),
              let dict = plistObj as? [String: Any],
              let bundleId = (dict["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let shortVer = (dict["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let buildStr = (dict["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let buildInt = Int(buildStr),
              bundleId == expectedBundleId,
              shortVer == expectedMarketingVersion,
              buildInt == expectedBuildNumber else {
            return nil
        }
        let displayVer = (dict["ARMuxDisplayVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalVer = (displayVer != nil && !displayVer!.isEmpty) ? displayVer! : shortVer
        return (finalVer, buildInt)
    }
}

private final class VideoClientConn {
    let identity = UUID()
    let peerIp: String
    let attachedUptime: TimeInterval
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32
    private var closed = false
    private var remainingUserSendBytes: Int = 0
    private var _logicalSessionToken: String = ""

    init(fd: Int32, peerIp: String = "", attachedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.fd = fd
        self.peerIp = peerIp
        self.attachedUptime = attachedUptime
    }

    var logicalSessionToken: String {
        lock.lock()
        defer { lock.unlock() }
        return _logicalSessionToken
    }

    func setLogicalSessionToken(_ token: String) {
        lock.lock()
        _logicalSessionToken = token
        lock.unlock()
    }

    deinit {
        lock.lock()
        let cur = fd
        fd = -1
        closed = true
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

    /// Thread-safe read of kernel socket send buffer occupancy (`SO_NWRITE`) under `lock` (never races with `close(fd)`!).
    func querySocketSendBacklogBytes() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, fd >= 0 else { return nil }
        var nwrite: Int32 = 0
        var optLen = socklen_t(MemoryLayout<Int32>.size)
        let rc = Darwin.getsockopt(fd, SOL_SOCKET, SO_NWRITE, &nwrite, &optLen)
        guard rc == 0, optLen == socklen_t(MemoryLayout<Int32>.size), nwrite >= 0 else {
            return nil
        }
        return Int(nwrite)
    }

    /// Exact user-space bytes of the currently writing frame NOT yet handed to kernel `Darwin.send()` (0 double-counting!).
    func queryRemainingUserSendBytes() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return closed ? 0 : remainingUserSendBytes
    }

    /// Best-effort non-blocking control frame write (`0x16 SUPERSEDED` / `0x18 LOCK_STATE`): ONLY writes if `writeLock` is uncontended
    /// (never corrupts a half-written PHDV frame and never blocks newer Client B's takeover or controlled shutdown!).
    func trySendControlFrameIfIdle(_ data: Data) {
        guard !data.isEmpty, writeLock.try() else { return }
        defer { writeLock.unlock() }
        lock.lock()
        let cur = closed ? -1 : fd
        lock.unlock()
        guard cur >= 0 else { return }
        _ = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.send(cur, base, data.count, Int32(MSG_DONTWAIT))
        }
    }

    func trySendSupersededIfIdle(_ data: Data) {
        trySendControlFrameIfIdle(data)
    }

    func shutdownSocket() {
        lock.lock()
        let cur = fd
        closed = true
        remainingUserSendBytes = 0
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
        writeLock.lock()
        defer { writeLock.unlock() }

        lock.lock()
        let cur = closed ? -1 : fd
        if cur >= 0 {
            remainingUserSendBytes = data.count
        }
        lock.unlock()
        guard cur >= 0 else { return false }

        defer {
            lock.lock()
            remainingUserSendBytes = 0
            lock.unlock()
        }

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
                lock.lock()
                remainingUserSendBytes = closed ? 0 : max(0, data.count - offset)
                lock.unlock()
            }
            return true
        }
    }
}

private let phdvCompressionCallback: VTCompressionOutputCallback = { outputCallbackRefCon, sourceFrameRefCon, status, _, sampleBuffer in
    guard let refCon = outputCallbackRefCon else { return }
    let server = Unmanaged<IntranetH264DesktopServer>.fromOpaque(refCon).takeUnretainedValue()
    let frameEpoch = UInt64(UInt(bitPattern: sourceFrameRefCon))
    server.handleCompressionOutput(status: status, sampleBuffer: sampleBuffer, frameEpoch: frameEpoch)
}

final class IntranetH264DesktopServer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct AbrTierSpec {
        let tier: Int
        let quality: Float
        let averageBitRate: Int32
        let dataRateLimitBytes: Int32
    }

    struct AbrTransitionRecord {
        let requestedTier: Int
        let effectiveTier: Int
        let rollbackApplied: Bool
        let statusAvg: OSStatus
        let statusLimits: OSStatus
        let statusQuality: OSStatus
        let statusPrepare: OSStatus
    }

    static let abrTiers: [AbrTierSpec] = [
        AbrTierSpec(tier: 0, quality: 0.86, averageBitRate: 26_000_000, dataRateLimitBytes: 5_500_000),
        AbrTierSpec(tier: 1, quality: 0.74, averageBitRate: 14_000_000, dataRateLimitBytes: 2_500_000),
        AbrTierSpec(tier: 2, quality: 0.52, averageBitRate: 8_500_000, dataRateLimitBytes: 1_550_000),
        AbrTierSpec(tier: 3, quality: 0.38, averageBitRate: 4_800_000, dataRateLimitBytes: 900_000)
    ]
    static let maxConsecutiveVtRebuilds = 3

    var onExplicitEndSession: ((UUID, String) -> Void)?
    var onClientBecameActive: ((UUID) -> Void)?
    var onClientSessionTokenUpdated: ((UUID, String) -> Void)?
    var onWakeAiRequested: (() -> Void)?
    var onStopAiRequested: (() -> Void)?

    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var acceptWakePipe: (readFd: Int32, writeFd: Int32) = (-1, -1)
    private var serverRunning = false
    private var expectedAuthHex: String = ""
    private var runtimeSckSockPath: String = ""
    private var activeClient: VideoClientConn?
    private var currentOrJustActiveSessionOrigin: UUID?
    private var handledEndSessionOrigins: [UUID] = []
    private var currentClientEpoch: UInt64 = 0
    private var currentEncodeEpoch: UInt64 = 0
    private var lockStateSeq: UInt64 = 0
    private var currentClientIsRouted: Bool = false
    private var currentAiSessionActive: Bool = false
    private var preAuthHandshakesInFlight: Int = 0
    private var otaTransfersInFlight: Int = 0
    private var didPromptScreenCaptureOnce = false

    private static let otaCacheLock = NSLock()
    private static var cachedOtaSnapshot: OtaIpaSnapshot?

    private let captureQueue = DispatchQueue(label: "com.pockethud.voice.video.capture", qos: .userInteractive)
    private let scAudioQueue = DispatchQueue(label: "com.pockethud.voice.video.scaudio", qos: .userInteractive)
    private let videoSendQueue = DispatchQueue(label: "com.pockethud.voice.video.send", qos: .userInteractive)
    private let hidQueue = DispatchQueue(label: "com.pockethud.voice.video.hid", qos: .userInteractive)

    // Capture, 4-Tier ABR & 140ms Refinement state (exclusively owned by captureQueue)
    private var scStream: SCStream?
    private var currentStreamConfig: SCStreamConfiguration?
    private var currentCaptureDisplay: SCDisplay?
    private var currentExcludedApps: [SCRunningApplication] = []
    private var isStartingCapture = false
    private var startingCaptureSinceUptime: TimeInterval = 0
    private var captureStartAttemptGen: UInt64 = 0
    private var scAudioCaptureFallbackOff = false
    private var activeStreamIsRouted: Bool = false
    private var vtSession: VTCompressionSession?
    private var vtSupportsQualityProperty: Bool = true
    private var isRebuildingVtSession: Bool = false
    private var consecutiveVtRebuildCount: Int = 0
    private var nextAllowedVtRebuildUptime: TimeInterval = 0
    private var pendingAsyncVtRebuildTier: Int? = nil
    private(set) var lastAbrTransition: AbrTransitionRecord? = nil
    private var effectiveAbrTier: Int = 0
    private var lastAbrChangeUptime: TimeInterval = 0
    private var uncongestedSinceUptime: TimeInterval? = nil
    private var tier3SevereCongestionSinceUptime: TimeInterval? = nil
    private var tier0SustainedSinceUptime: TimeInterval? = nil
    private var upshiftBaselineDrops: UInt64 = 0
    private var lastWidthScaleChangeUptime: TimeInterval = 0
    private var didDownshiftWidthForCongestion: Bool = false
    private var stickyRoutedCongestionUntilUptime: TimeInterval = 0
    private var stickyRoutedPeerUntilUptime: [String: TimeInterval] = [:]
    private var lastRoutedPeerAttachUptime: [String: TimeInterval] = [:]
    private var lastRoutedPeerUnexpectedDropUptime: [String: TimeInterval] = [:]
    private var lastRoutedActivePeerIp: String = ""
    private var lastRoutedClientAttachUptime: TimeInterval = 0
    private var encodeErrorStreak: Int = 0
    private var currentDisplayId: CGDirectDisplayID = CGMainDisplayID()
    private var nativeRawDisplayWidth: Int = 3456
    private var nativeRawDisplayHeight: Int = 2234
    private var encWidth: Int = 1920
    private var encHeight: Int = 1080
    private var logicalWidth: Int = 1440
    private var logicalHeight: Int = 900
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastEncodedBufferWidth: Int = 0
    private var pixelContentGen: UInt64 = 0
    private var lastCaptureArrivalUptime: TimeInterval = 0
    private var lastOutboundPacketUptime: TimeInterval = 0
    private var lastHandoverIdrAttemptUptime: TimeInterval = 0
    private var pendingStaticRefinementGen: UInt64 = 0
    private var refinedPixelContentGen: UInt64 = 0
    private var lastEncodedPts: CMTime = .invalid
    private var pacingSkipToggle: Bool = false
    private var captureSkippedFrames: UInt64 = 0
    private var hasUnencodedTrailingFrame: Bool = false
    private var lastIdrReqTime: CFAbsoluteTime = 0
    private var pollTimer: DispatchSourceTimer?
    private var pollTickCounter: UInt64 = 0
    private var lastSentCursorX: UInt16 = 0xFFFF
    private var lastSentCursorY: UInt16 = 0xFFFF
    private var sentPermNeededForCurrentClient = false
    private var lastSentPermBits: UInt8 = 0xFF
    private var lastSentAiStateByte: UInt8 = 0xFF

    // ScreenCaptureKit 24kHz mono audio -> private 0700 Unix datagram IPC state (owned by scAudioQueue)
    private var sckAudioFd: Int32 = -1
    private var sckAudioBoundPath: String = ""
    private var sckAudioAddr = sockaddr_un()
    private var sckAudioAddrLen: socklen_t = 0
    private var sckAudioAccum: [Float] = []
    private var sckResamplePos: Double = 0.0

    // Click, drag & trackpad scroll-phase state (owned by hidQueue, bound to originating VideoClientConn.identity)
    private var lastLeftClickTime: CFAbsoluteTime = 0
    private var lastLeftClickPt: CGPoint = .zero
    private var leftClickCount: Int = 1
    private var isLeftDragging: Bool = false
    private var hidDraggingOrigin: UUID? = nil
    private var lastPointerPt: CGPoint = CGPoint(x: 640, y: 400)
    private var hasRemotePointerPt: Bool = false
    private var isHidPixelScrolling: Bool = false
    private var lastHidScrollUptime: TimeInterval = 0
    private var lastHidScrollAnchorPt: CGPoint = .zero
    private var hidScrollEndWorkItem: DispatchWorkItem? = nil

    // Bounded send slot & byte/age pressure accounting (lock order: stateLock -> sendSlotLock)
    // `sendSlotEncodeEpoch` tracks `currentEncodeEpoch` (NOT `currentClientEpoch`), while `sendSlotTargetClient` isolates client identity!
    private let sendSlotLock = NSLock()
    private weak var sendSlotTargetClient: VideoClientConn?
    private var sendSlotEncodeEpoch: UInt64 = 0
    private var sendSlotClientEpoch: UInt64 {
        get { sendSlotEncodeEpoch }
        set { sendSlotEncodeEpoch = newValue }
    }
    private var awaitingFirstKeyframe: Bool = true
    private var forceNextKeyframe: Bool = true
    private var keyframeEncodeInFlightEpoch: UInt64 = 0
    private var pendingQueueHasKeyframe: Bool = false
    private var inFlightWriteIsKeyframe: Bool = false
    private(set) var idrRequestsReceivedCount: UInt64 = 0
    private(set) var idrFramesEncodedCount: UInt64 = 0
    private(set) var idrFramesSentCount: UInt64 = 0
    private var phoneTouchActive: Bool = false
    private var isDrainingSendQueue: Bool = false
    private var isWritingVideoNow: Bool = false
    private weak var inFlightWriteClient: VideoClientConn?
    private var inFlightWriteBytes: Int = 0
    private var inFlightWriteStartUptime: TimeInterval = 0
    private var droppedReferenceFrame: Bool = false
    private var queueDroppedFrames: UInt64 = 0
    private var pendingControlPackets: [Data] = []
    private var pendingVideoFrames: [Data] = []
    private var pendingVideoFrameIsKeyframe: [Bool] = []
    private var pendingVideoFrameEnqueuedUptime: [TimeInterval] = []
    private var pendingVideoBytes: Int = 0
    private var pendingCursorPacket: Data?

    var hasActiveClient: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeClient?.isAlive == true
    }

    var activeClientIdentity: UUID? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let cli = activeClient, cli.isAlive else { return nil }
        return cli.identity
    }

    func activeClientSnapshot() -> (id: UUID, peerIp: String, attachedUptime: TimeInterval)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let cli = activeClient, cli.isAlive else { return nil }
        return (cli.identity, cli.peerIp, cli.attachedUptime)
    }

    func activeClientSessionToken(forOrigin origin: UUID? = nil) -> String {
        stateLock.lock()
        let cur = activeClient
        stateLock.unlock()
        guard let cli = cur, cli.isAlive else { return "" }
        if let expected = origin, cli.identity != expected { return "" }
        return cli.logicalSessionToken
    }

    @discardableResult
    func disconnectClientIfMatching(id: UUID) -> Bool {
        return disconnectActiveClientImmediately(onlyIfOrigin: id)
    }

    func sendClosingLockStateIfActive(_ stateText: String, onlyIfOrigin: UUID? = nil) {
        stateLock.lock()
        let cur = activeClient
        stateLock.unlock()
        guard let cli = cur, cli.isAlive else { return }
        if let expected = onlyIfOrigin, cli.identity != expected { return }
        let frame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeLockState, payload: Data(stateText.utf8))
        cli.trySendControlFrameIfIdle(frame)
    }

    func updateAiSessionActive(_ active: Bool) {
        stateLock.lock()
        currentAiSessionActive = active
        stateLock.unlock()
        captureQueue.async { [weak self] in
            guard let self = self, self.hasActiveClient else { return }
            let aiByte: UInt8 = active ? 1 : 0
            if aiByte != self.lastSentAiStateByte {
                self.lastSentAiStateByte = aiByte
                self.enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeAiSessionState, payload: Data([aiByte])))
            }
        }
    }

    func start(config: PocketHudVoiceConfig, runDir: String? = nil) {
        stop()
        let port = PocketHudVoiceConfig.derivedVideoPort(forVoicePort: config.tcpPort)
        let authHex = PocketHudVoiceConfig.computeAuthToken(secret: config.secret)
        let resolvedRunDir = runDir ?? RuntimeIpcDirectory.resolvePath()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let fl = Darwin.fcntl(fd, F_GETFL, 0)
        if fl >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        }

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

        var pipeFds: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFds) == 0 {
            for pfd in pipeFds where pfd >= 0 {
                let pfl = Darwin.fcntl(pfd, F_GETFL, 0)
                if pfl >= 0 { _ = Darwin.fcntl(pfd, F_SETFL, pfl | O_NONBLOCK) }
            }
        }

        stateLock.lock()
        listenFd = fd
        acceptWakePipe = (pipeFds[0], pipeFds[1])
        serverRunning = true
        expectedAuthHex = authHex
        runtimeSckSockPath = "\(resolvedRunDir)/sck-audio.sock"
        stateLock.unlock()

        let wakeReadFd = pipeFds[0]
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.acceptLoop(listenFd: fd, wakeReadFd: wakeReadFd)
        }
    }

    @discardableResult
    func disconnectActiveClientImmediately(onlyIfOrigin: UUID? = nil) -> Bool {
        stateLock.lock()
        if let expectedOrigin = onlyIfOrigin,
           let cur = activeClient,
           cur.identity != expectedOrigin {
            stateLock.unlock()
            return false
        }
        let prevClient = activeClient
        activeClient = nil
        currentClientEpoch &+= 1
        currentEncodeEpoch &+= 1
        let clientEpochSnap = currentClientEpoch
        let encodeEpochSnap = currentEncodeEpoch
        sendSlotLock.lock()
        resetSendSlotLocked(for: nil, encodeEpoch: encodeEpochSnap)
        sendSlotLock.unlock()
        stateLock.unlock()

        prevClient?.shutdownSocket()
        releaseHeldInputOnHidQueue(forOrigin: prevClient?.identity, forceBeforeNewOrigin: nil)
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillIdle = (self.activeClient == nil && self.currentClientEpoch == clientEpochSnap)
            self.stateLock.unlock()
            guard stillIdle else { return }
            self.stopPollTimerOnCaptureQueue()
            self.teardownCaptureOnCaptureQueue()
        }
        return true
    }

    func stop() {
        stateLock.lock()
        serverRunning = false
        listenFd = -1
        let wakeWriteFd = acceptWakePipe.writeFd
        acceptWakePipe = (-1, -1)
        let prevClient = activeClient
        activeClient = nil
        currentClientEpoch &+= 1
        currentEncodeEpoch &+= 1
        let encodeEpochSnap = currentEncodeEpoch
        sendSlotLock.lock()
        resetSendSlotLocked(for: nil, encodeEpoch: encodeEpochSnap)
        sendSlotLock.unlock()
        stateLock.unlock()

        if wakeWriteFd >= 0 {
            var wakeByte: UInt8 = 0x78
            _ = Darwin.write(wakeWriteFd, &wakeByte, 1)
            Darwin.close(wakeWriteFd)
        }
        prevClient?.shutdownSocket()
        releaseHeldInputOnHidQueue(forOrigin: prevClient?.identity, forceBeforeNewOrigin: nil)

        captureQueue.async { [weak self] in
            self?.stopPollTimerOnCaptureQueue()
            self?.teardownCaptureOnCaptureQueue()
        }
        scAudioQueue.async { [weak self] in
            self?.closeSckAudioSocketOnQueue()
        }
    }

    private func acceptLoop(listenFd lfd: Int32, wakeReadFd: Int32) {
        defer {
            Darwin.close(lfd)
            if wakeReadFd >= 0 {
                Darwin.close(wakeReadFd)
            }
        }

        while true {
            stateLock.lock()
            let stillRunning = serverRunning && (self.listenFd == lfd)
            stateLock.unlock()
            if !stillRunning { break }

            var pfds: [Darwin.pollfd] = [
                Darwin.pollfd(fd: lfd, events: Int16(POLLIN), revents: 0)
            ]
            if wakeReadFd >= 0 {
                pfds.append(Darwin.pollfd(fd: wakeReadFd, events: Int16(POLLIN), revents: 0))
            }
            let pr = pfds.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.poll(base, nfds_t(buf.count), 200)
            }
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if pfds.count > 1 && (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                var drain = [UInt8](repeating: 0, count: 32)
                while Darwin.read(wakeReadFd, &drain, drain.count) > 0 {}
                break
            }
            guard pr > 0, (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }

            while true {
                stateLock.lock()
                let activeListen = serverRunning && (self.listenFd == lfd)
                stateLock.unlock()
                if !activeListen { break }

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
                let cfl = Darwin.fcntl(cfd, F_GETFL, 0)
                if cfl >= 0 && (cfl & O_NONBLOCK) != 0 {
                    _ = Darwin.fcntl(cfd, F_SETFL, cfl & ~O_NONBLOCK)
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
                    self?.handleAcceptedSocket(cfd, peerIp: peerIp)
                }
            }
        }
    }

    private static func readAuthLine(fd: Int32, maxLen: Int = 512) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(96)
        var ch: UInt8 = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 4.2
        var rawSeen = 0
        let maxRaw = maxLen * 2
        while bytes.count < maxLen && rawSeen < maxRaw {
            let rem = deadline - ProcessInfo.processInfo.systemUptime
            if rem <= 0 {
                return nil
            }
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(min(250.0, max(1.0, rem * 1000.0)))
            let pr = Darwin.poll(&pfd, 1, waitMs)
            if pr < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pr == 0 { continue }
            let n = Darwin.recv(fd, &ch, 1, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return nil
            }
            rawSeen += 1
            if ch == 0x0A { break } // '\n'
            if ch != 0x0D { bytes.append(ch) }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    static func isSameIpv4Subnet(
        localHostOrder: UInt32,
        peerHostOrder: UInt32,
        maskHostOrder: UInt32,
        ifName: String,
        ifFlags: Int32
    ) -> Bool {
        guard (ifFlags & IFF_UP) != 0 else { return false }
        if (ifFlags & IFF_POINTOPOINT) != 0 { return false }
        let lowerIf = ifName.lowercased()
        if lowerIf.hasPrefix("utun") || lowerIf.hasPrefix("ppp") || lowerIf.hasPrefix("ipsec") ||
           lowerIf.hasPrefix("tun") || lowerIf.hasPrefix("tap") {
            return false
        }
        // Reject CGNAT 100.64.0.0/10 on either endpoint
        if (localHostOrder & 0xFFC0_0000) == 0x6440_0000 || (peerHostOrder & 0xFFC0_0000) == 0x6440_0000 {
            return false
        }
        // Reject /0 or /32 masks as non-LAN broadcast subnets
        if maskHostOrder == 0 || maskHostOrder == 0xFFFF_FFFF {
            return false
        }
        return (localHostOrder & maskHostOrder) == (peerHostOrder & maskHostOrder)
    }

    /// `/20`-aware subnet classifier: uses `getsockname(fd)` to match the exact `UP` `AF_INET` interface and its `ifa_netmask`.
    /// Returns `true` (`routed`) conservatively for cross-subnet, CGNAT `100.64/10`, `utun*`/`ppp*`/`ipsec*`, or missing/invalid netmask.
    static func classifyIsRoutedOrVpn(fd: Int32, peerIp: String) -> Bool {
        var cleanPeer = (peerIp.split(separator: "%").first.map(String.init) ?? peerIp)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            .lowercased()
        if cleanPeer.hasPrefix("::ffff:") {
            cleanPeer = String(cleanPeer.dropFirst("::ffff:".count))
        }
        var peerInAddr = Darwin.in_addr()
        guard cleanPeer.withCString({ Darwin.inet_pton(AF_INET, $0, &peerInAddr) }) == 1 else {
            return true
        }
        let peerHostOrder = UInt32(bigEndian: peerInAddr.s_addr)
        if (peerHostOrder & 0xFFC0_0000) == 0x6440_0000 {
            return true
        }

        var storage = Darwin.sockaddr_storage()
        var slen = socklen_t(MemoryLayout<Darwin.sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &slen)
            }
        }
        guard rc == 0 else { return true }

        let localNetOrder: UInt32
        if storage.ss_family == sa_family_t(AF_INET) {
            let sin = withUnsafePointer(to: &storage) {
                UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr_in.self).pointee
            }
            localNetOrder = sin.sin_addr.s_addr
        } else if storage.ss_family == sa_family_t(AF_INET6) {
            let sin6 = withUnsafePointer(to: &storage) {
                UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr_in6.self).pointee
            }
            let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
            // Only accept IPv4-mapped IPv6 ::ffff:a.b.c.d
            guard bytes.count == 16,
                  bytes[0..<10].allSatisfy({ $0 == 0 }),
                  bytes[10] == 0xFF, bytes[11] == 0xFF else {
                return true
            }
            let hostVal = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            localNetOrder = hostVal.bigEndian
        } else {
            return true
        }

        let localHostOrder = UInt32(bigEndian: localNetOrder)
        if (localHostOrder >> 24) == 127 && (peerHostOrder >> 24) == 127 {
            return false
        }
        if (localHostOrder & 0xFFC0_0000) == 0x6440_0000 {
            return true
        }

        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifap) == 0, let first = ifap else {
            return true
        }
        defer { Darwin.freeifaddrs(first) }

        var matchedSameSubnetLan = false
        var matchedTunnel = false
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let node = cur {
            let ifa = node.pointee
            let flags = Int32(ifa.ifa_flags)
            if (flags & IFF_UP) != 0,
               let sa = ifa.ifa_addr,
               sa.pointee.sa_family == sa_family_t(AF_INET),
               let namePtr = ifa.ifa_name {
                let sin = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
                if sin.sin_addr.s_addr == localNetOrder {
                    let ifName = String(cString: namePtr)
                    let lowName = ifName.lowercased()
                    if (flags & IFF_POINTOPOINT) != 0 ||
                       lowName.hasPrefix("utun") || lowName.hasPrefix("ppp") || lowName.hasPrefix("ipsec") ||
                       lowName.hasPrefix("tun") || lowName.hasPrefix("tap") {
                        matchedTunnel = true
                    } else if let maskSa = ifa.ifa_netmask, maskSa.pointee.sa_family == sa_family_t(AF_INET) {
                        let maskSin = UnsafeRawPointer(maskSa).assumingMemoryBound(to: sockaddr_in.self).pointee
                        let maskHostOrder = UInt32(bigEndian: maskSin.sin_addr.s_addr)
                        if isSameIpv4Subnet(
                            localHostOrder: localHostOrder,
                            peerHostOrder: peerHostOrder,
                            maskHostOrder: maskHostOrder,
                            ifName: ifName,
                            ifFlags: flags
                        ) {
                            matchedSameSubnetLan = true
                        }
                    }
                }
            }
            cur = ifa.ifa_next
        }
        if matchedTunnel || !matchedSameSubnetLan {
            return true
        }
        return false
    }

    @discardableResult
    private static func sendAllFdWithDeadline(_ fd: Int32, _ data: Data, deadlineUptime: TimeInterval) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let rem = deadlineUptime - ProcessInfo.processInfo.systemUptime
                if rem <= 0 {
                    return false
                }
                let sliceSec = min(5.0, max(0.25, rem))
                let wholeSec = Int(sliceSec)
                let usec = Int32((sliceSec - Double(wholeSec)) * 1_000_000.0)
                var tv = timeval(tv_sec: wholeSec, tv_usec: usec)
                _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                let chunk = min(65_536, data.count - offset)
                let n = Darwin.send(fd, base.advanced(by: offset), chunk, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    private static func expectedOtaBuildAndMarketingVersion() -> (marketingVersion: String, buildNumber: Int) {
        var marketing = "1.8.6"
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let clean = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { marketing = clean }
        }
        var buildNum = 10806900
        if let bStr = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           let parsed = Int(bStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            buildNum = parsed
        }
        return (marketing, buildNum)
    }

    private static func loadValidatedOtaIpaSnapshot() -> OtaIpaSnapshot? {
        let candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ARMux-Safe-ios-latest.ipa"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pockethud-voice/ARMux-Safe-ios-latest.ipa")
        ]
        let expected = expectedOtaBuildAndMarketingVersion()

        for url in candidates {
            let path = url.path
            var lst = Darwin.stat()
            guard path.withCString({ Darwin.lstat($0, &lst) }) == 0,
                  (lst.st_mode & S_IFMT) == S_IFREG,
                  (lst.st_mode & S_IFMT) != S_IFLNK else {
                continue
            }
            let fsize = Int(lst.st_size)
            guard fsize >= OtaIpaValidator.minIpaBytes, fsize <= OtaIpaValidator.maxIpaBytes else {
                continue
            }
            let mtime = Date(
                timeIntervalSince1970: Double(lst.st_mtimespec.tv_sec) + Double(lst.st_mtimespec.tv_nsec) / 1_000_000_000.0
            )

            otaCacheLock.lock()
            if let cached = cachedOtaSnapshot,
               cached.sourcePath == path,
               cached.size == fsize,
               abs(cached.mtime.timeIntervalSince(mtime)) < 0.001,
               cached.buildNumber == expected.buildNumber {
                otaCacheLock.unlock()
                return cached
            }
            otaCacheLock.unlock()

            guard let ipaData = try? Data(contentsOf: url),
                  ipaData.count == fsize,
                  let validated = OtaIpaValidator.validateIpaArchive(
                      ipaData,
                      expectedBundleId: "com.pockethud.voice.ios",
                      expectedMarketingVersion: expected.marketingVersion,
                      expectedBuildNumber: expected.buildNumber
                  ) else {
                continue
            }

            let shaHex = SHA256.hash(data: ipaData).map { String(format: "%02x", $0) }.joined()
            let snap = OtaIpaSnapshot(
                sourcePath: path,
                mtime: mtime,
                size: ipaData.count,
                version: validated.version,
                buildNumber: validated.buildNumber,
                ipaUrlPath: "/ota/ARMux-Safe-\(validated.version)-ios-arm64.ipa",
                sha256Hex: shaHex,
                data: ipaData
            )
            otaCacheLock.lock()
            cachedOtaSnapshot = snap
            otaCacheLock.unlock()
            return snap
        }
        return nil
    }

    private func handleOtaHttpRequest(fd cfd: Int32, firstLine: String, authHex: String) {
        stateLock.lock()
        if otaTransfersInFlight >= 4 {
            stateLock.unlock()
            Darwin.close(cfd)
            return
        }
        otaTransfersInFlight += 1
        stateLock.unlock()
        defer {
            stateLock.lock()
            if otaTransfersInFlight > 0 { otaTransfersInFlight -= 1 }
            stateLock.unlock()
            Darwin.close(cfd)
        }

        let transferDeadline = ProcessInfo.processInfo.systemUptime + 60.0

        // Read HTTP headers up to \r\n\r\n (1.5s timeout, max 8 KB) and capture optional Range header
        var hdrTv = timeval(tv_sec: 1, tv_usec: 500_000)
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &hdrTv, socklen_t(MemoryLayout<timeval>.size))
        let drainDeadline = min(transferDeadline, ProcessInfo.processInfo.systemUptime + 1.5)
        var headerBytes: [UInt8] = []
        headerBytes.reserveCapacity(512)
        var tail: [UInt8] = [0x0D, 0x0A]
        var ch: UInt8 = 0
        while headerBytes.count < 8192 && ProcessInfo.processInfo.systemUptime < drainDeadline {
            let n = Darwin.recv(cfd, &ch, 1, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            headerBytes.append(ch)
            tail.append(ch)
            if tail.count > 4 {
                tail.removeFirst(tail.count - 4)
            }
            if tail == [0x0D, 0x0A, 0x0D, 0x0A] || (tail.count >= 2 && tail[tail.count - 2] == 0x0A && tail[tail.count - 1] == 0x0A) {
                break
            }
        }

        let reqTokens = firstLine.split(separator: " ")
        guard reqTokens.count >= 2 else { return }
        let method = String(reqTokens[0])
        guard method == "GET" || method == "HEAD" else {
            let badMethod = Data("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            _ = Self.sendAllFdWithDeadline(cfd, badMethod, deadlineUptime: transferDeadline)
            return
        }
        let isHead = (method == "HEAD")
        let rawTarget = String(reqTokens[1])
        let reqPath = String(rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")

        if let snap = Self.loadValidatedOtaIpaSnapshot() {
            let sideStoreAliasPath = "/ota/com.pockethud.voice.ios.ipa"
            if reqPath == "/ota/latest.json" {
                let hmacHex = PhdvWireCodec.computeOtaManifestHmacHex(
                    authHex: authHex,
                    version: snap.version,
                    build: snap.buildNumber,
                    size: snap.size,
                    sha256Hex: snap.sha256Hex
                )
                let jsonStr = "{\"version\":\"\(snap.version)\",\"build\":\(snap.buildNumber),\"size\":\(snap.size),\"sha256\":\"\(snap.sha256Hex)\",\"ipa_path\":\"\(snap.ipaUrlPath)\",\"sidestore_ipa_path\":\"\(sideStoreAliasPath)\",\"hmac\":\"\(hmacHex)\"}"
                let jsonData = Data(jsonStr.utf8)
                let hdr = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(jsonData.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
                if Self.sendAllFdWithDeadline(cfd, hdr, deadlineUptime: transferDeadline), !isHead {
                    _ = Self.sendAllFdWithDeadline(cfd, jsonData, deadlineUptime: transferDeadline)
                }
                return
            } else if reqPath == snap.ipaUrlPath || reqPath == sideStoreAliasPath {
                // Parse optional single Range: bytes=start-end for fast throughput speed-probing
                var parsedRange: (start: Int, end: Int)? = nil
                if let hdrStr = String(bytes: headerBytes, encoding: .utf8) {
                    for hline in hdrStr.components(separatedBy: .newlines) {
                        let trimmed = hline.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.lowercased().hasPrefix("range:") {
                            let val = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
                            if val.lowercased().hasPrefix("bytes="), !val.contains(",") {
                                let spec = val.dropFirst(6)
                                let rparts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                                if rparts.count == 2, let s = Int(rparts[0]), s >= 0, s < snap.size {
                                    let e = rparts[1].isEmpty ? (snap.size - 1) : min(snap.size - 1, Int(rparts[1]) ?? -1)
                                    if e >= s {
                                        parsedRange = (s, e)
                                    }
                                }
                            }
                            break
                        }
                    }
                }

                if let r = parsedRange {
                    let sliceLen = (r.end - r.start) + 1
                    let hdr = Data("HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(r.start)-\(r.end)/\(snap.size)\r\nContent-Length: \(sliceLen)\r\nConnection: close\r\n\r\n".utf8)
                    if Self.sendAllFdWithDeadline(cfd, hdr, deadlineUptime: transferDeadline), !isHead {
                        let sub = snap.data.subdata(in: r.start..<(r.end + 1))
                        _ = Self.sendAllFdWithDeadline(cfd, sub, deadlineUptime: transferDeadline)
                    }
                } else {
                    let hdr = Data("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(snap.data.count)\r\nConnection: close\r\n\r\n".utf8)
                    if Self.sendAllFdWithDeadline(cfd, hdr, deadlineUptime: transferDeadline), !isHead {
                        _ = Self.sendAllFdWithDeadline(cfd, snap.data, deadlineUptime: transferDeadline)
                    }
                }
                return
            }
        }

        // Strict path rejection: mismatched `.ipa` URL paths or invalid/missing snapshot always return 404 Not Found
        let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        _ = Self.sendAllFdWithDeadline(cfd, notFound, deadlineUptime: transferDeadline)
    }

    private func decrementPreAuthCounter() {
        stateLock.lock()
        if preAuthHandshakesInFlight > 0 {
            preAuthHandshakesInFlight -= 1
        }
        stateLock.unlock()
    }

    private func handleAcceptedSocket(_ cfd: Int32, peerIp: String = "") {
        var releasedPreAuth = false
        defer {
            if !releasedPreAuth {
                decrementPreAuthCounter()
            }
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var hsTv = timeval(tv_sec: 4, tv_usec: 200_000)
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

        guard let firstLine = Self.readAuthLine(fd: cfd) else {
            Darwin.close(cfd)
            return
        }
        if firstLine.hasPrefix("GET /ota/") || firstLine.hasPrefix("HEAD /ota/") {
            releasedPreAuth = true
            decrementPreAuthCounter()
            handleOtaHttpRequest(fd: cfd, firstLine: firstLine, authHex: authHex)
            return
        }
        let line = firstLine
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

        let isRoutedPeer = Self.classifyIsRoutedOrVpn(fd: cfd, peerIp: peerIp)

        // Configure bounded kernel send buffer (384 KiB routed / 1280 KiB same-subnet LAN) + TCP_NOTSENT_LOWAT = 128 KiB, and read back
        var requestedSndBuf: Int32 = isRoutedPeer ? 393_216 : 1_310_720
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &requestedSndBuf, socklen_t(MemoryLayout<Int32>.size))
        var actualSndBuf: Int32 = 0
        var sndBufOptLen = socklen_t(MemoryLayout<Int32>.size)
        _ = Darwin.getsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &actualSndBuf, &sndBufOptLen)

        var requestedLowat: Int32 = 131_072
        _ = Darwin.setsockopt(cfd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &requestedLowat, socklen_t(MemoryLayout<Int32>.size))
        var actualLowat: Int32 = 0
        var lowatOptLen = socklen_t(MemoryLayout<Int32>.size)
        _ = Darwin.getsockopt(cfd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &actualLowat, &lowatOptLen)

        // Streaming timeouts: infinite recv (woken by client packet / EOF / preemption), 5s send guard
        var rxTv = timeval(tv_sec: 0, tv_usec: 0)
        var txTv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rxTv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &txTv, socklen_t(MemoryLayout<timeval>.size))

        let client = VideoClientConn(fd: cfd, peerIp: peerIp, attachedUptime: ProcessInfo.processInfo.systemUptime)

        // Atomically switch activeClient, session generation, and sendSlotTargetClient + sendSlotEncodeEpoch!
        stateLock.lock()
        guard serverRunning else {
            stateLock.unlock()
            client.shutdownSocket()
            return
        }
        let prev = activeClient
        activeClient = client
        currentOrJustActiveSessionOrigin = client.identity
        currentClientEpoch &+= 1
        currentEncodeEpoch &+= 1
        let clientEpoch = currentClientEpoch
        let encodeEpoch = currentEncodeEpoch
        currentClientIsRouted = isRoutedPeer
        sendSlotLock.lock()
        resetSendSlotLocked(for: client, encodeEpoch: encodeEpoch)
        sendSlotLock.unlock()
        stateLock.unlock()

        // Notify preempted video client A ("SUPERSEDED") non-blockingly if not mid-frame, then shut down socket & release held drag BEFORE new input!
        if let prevConn = prev, prevConn !== client {
            let supFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeSuperseded, payload: Data("SUPERSEDED".utf8))
            prevConn.trySendSupersededIfIdle(supFrame)
            prevConn.shutdownSocket()
        }
        releaseHeldInputOnHidQueue(forOrigin: prev?.identity, forceBeforeNewOrigin: client.identity)

        let newOrigin = client.identity
        DispatchQueue.main.async { [weak self] in
            self?.onClientBecameActive?(newOrigin)
        }

        captureQueue.async { [weak self] in
            self?.onClientBecameActiveOnCaptureQueue(client: client, clientEpoch: clientEpoch)
        }

        // Upstream control packet loop (REQ_IDR / TOUCH_ACTIVE / POINTER_OP / END_SESSION / KEY_CMD)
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
        let explicitEndHandled = handledEndSessionOrigins.contains(client.identity)
        let epochAtExit = currentClientEpoch
        if wasCurrent {
            activeClient = nil
            currentEncodeEpoch &+= 1
            let encEpochAtExit = currentEncodeEpoch
            sendSlotLock.lock()
            if sendSlotTargetClient === client {
                resetSendSlotLocked(for: nil, encodeEpoch: encEpochAtExit)
            }
            sendSlotLock.unlock()
        }
        stateLock.unlock()

        releaseHeldInputOnHidQueue(forOrigin: client.identity, forceBeforeNewOrigin: nil)
        if wasCurrent {
            let exitedPeerKey = client.peerIp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let exitedWasRouted = isRoutedPeer
            captureQueue.async { [weak self] in
                guard let self = self else { return }
                let dropUp = ProcessInfo.processInfo.systemUptime
                if exitedWasRouted && !exitedPeerKey.isEmpty {
                    if explicitEndHandled {
                        self.stickyRoutedPeerUntilUptime.removeValue(forKey: exitedPeerKey)
                        self.lastRoutedPeerAttachUptime.removeValue(forKey: exitedPeerKey)
                        self.lastRoutedPeerUnexpectedDropUptime.removeValue(forKey: exitedPeerKey)
                    } else if self.didDownshiftWidthForCongestion || self.effectiveAbrTier >= 2 {
                        self.lastRoutedPeerUnexpectedDropUptime[exitedPeerKey] = dropUp
                        let until = max(self.stickyRoutedPeerUntilUptime[exitedPeerKey] ?? 0, dropUp + 60.0)
                        self.stickyRoutedPeerUntilUptime[exitedPeerKey] = until
                        self.stickyRoutedCongestionUntilUptime = max(self.stickyRoutedCongestionUntilUptime, until)
                    }
                }
                self.stateLock.lock()
                let stillSameIdleEpoch = (self.activeClient == nil && self.currentClientEpoch == epochAtExit)
                self.stateLock.unlock()
                guard stillSameIdleEpoch else { return }
                self.stopPollTimerOnCaptureQueue()
                self.teardownCaptureOnCaptureQueue()
            }
        }
    }

    /// Caller MUST hold `sendSlotLock` (and `stateLock` if called during session transition).
    /// Synchronizes `sendSlotEncodeEpoch` with `currentEncodeEpoch` and preserves `isDrainingSendQueue`
    /// so an in-flight `drainSendQueue` worker continues draining a newly switched client!
    private func resetSendSlotLocked(for client: VideoClientConn?, encodeEpoch: UInt64) {
        sendSlotTargetClient = client
        sendSlotEncodeEpoch = encodeEpoch
        awaitingFirstKeyframe = true
        forceNextKeyframe = true
        keyframeEncodeInFlightEpoch = 0
        pendingQueueHasKeyframe = false
        phoneTouchActive = false
        droppedReferenceFrame = false
        pendingControlPackets.removeAll()
        pendingVideoFrames.removeAll()
        pendingVideoFrameIsKeyframe.removeAll()
        pendingVideoFrameEnqueuedUptime.removeAll()
        pendingVideoBytes = 0
        pendingCursorPacket = nil
    }

    private func resetSendSlotLocked(for client: VideoClientConn?, clientEpoch: UInt64) {
        resetSendSlotLocked(for: client, encodeEpoch: clientEpoch)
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

    /// Idempotent `0x13` (`typeEndSession`) gate: accepts the legitimate client even if its TCP socket hit EOF
    /// right after sending `0x13`, while rejecting any stale prior client that was already superseded by a newer client!
    private func consumeExplicitEndSessionIfValid(_ origin: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if handledEndSessionOrigins.contains(origin) {
            return false
        }
        if let cur = activeClient {
            guard cur.identity == origin else { return false }
        } else {
            guard currentOrJustActiveSessionOrigin == origin else { return false }
        }
        handledEndSessionOrigins.append(origin)
        if handledEndSessionOrigins.count > 8 {
            handledEndSessionOrigins.removeFirst(handledEndSessionOrigins.count - 8)
        }
        return true
    }

    /// Coalesces `0x10` IDR requests within the current `encodeEpoch`: if an IDR for `currentEncodeEpoch` is already
    /// encoding, queued in `pendingVideoFrames`, or actively writing on `videoSendQueue`, never encode a duplicate IDR!
    @discardableResult
    func handleKeyframeRequestOnCaptureQueue(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard hasActiveClient, !MacSessionLockController.isScreenLocked() else { return false }
        stateLock.lock()
        let curActive = activeClient
        let curEncEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        idrRequestsReceivedCount &+= 1
        let sameTarget = (curActive != nil && sendSlotTargetClient === curActive && sendSlotEncodeEpoch == curEncEpoch)
        let idrAlreadyActiveForEpoch = sameTarget && (
            keyframeEncodeInFlightEpoch == curEncEpoch ||
            pendingQueueHasKeyframe ||
            (isWritingVideoNow && inFlightWriteIsKeyframe && inFlightWriteClient === curActive) ||
            (forceNextKeyframe && (vtSession == nil || lastPixelBuffer == nil))
        )
        sendSlotLock.unlock()
        stateLock.unlock()
        if idrAlreadyActiveForEpoch {
            return false
        }
        guard now - lastIdrReqTime >= 0.16 else { return false }
        lastIdrReqTime = now
        if vtSession != nil && lastPixelBuffer != nil {
            reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
        } else {
            setForceNextKeyframe(true)
        }
        return true
    }

    private func handleUpstreamPacket(type: UInt8, payload: [UInt8], origin: UUID) {
        switch type {
        case PhdvWireCodec.typeReqIdr:
            captureQueue.async { [weak self] in
                guard let self = self,
                      self.isCurrentClient(origin),
                      !MacSessionLockController.isScreenLocked() else { return }
                _ = self.handleKeyframeRequestOnCaptureQueue()
            }
        case PhdvWireCodec.typeEndSession:
            stateLock.lock()
            let endPeerKey = (activeClient?.identity == origin ? activeClient?.peerIp : nil)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            stateLock.unlock()
            guard consumeExplicitEndSessionIfValid(origin) else { return }
            if !endPeerKey.isEmpty {
                captureQueue.async { [weak self] in
                    self?.stickyRoutedPeerUntilUptime.removeValue(forKey: endPeerKey)
                    self?.lastRoutedPeerAttachUptime.removeValue(forKey: endPeerKey)
                    self?.lastRoutedPeerUnexpectedDropUptime.removeValue(forKey: endPeerKey)
                }
            }
            let cleanReason = PhdvWireCodec.sanitizeDisconnectReason(payload)
            let effReason = cleanReason.isEmpty ? "VIDEO_END_SESSION" : cleanReason
            DispatchQueue.main.async { [weak self] in
                self?.onExplicitEndSession?(origin, effReason)
            }
        case PhdvWireCodec.typeWakeAi:
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      self.isCurrentClient(origin),
                      !MacSessionLockController.isScreenLocked() else { return }
                self.onWakeAiRequested?()
            }
        case PhdvWireCodec.typeStopAi:
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      self.isCurrentClient(origin),
                      !MacSessionLockController.isScreenLocked() else { return }
                self.onStopAiRequested?()
            }
        case PhdvWireCodec.typeTouchActive:
            guard let first = payload.first, isCurrentClient(origin) else { return }
            let touching = (first != 0)
            sendSlotLock.lock()
            if sendSlotTargetClient?.identity == origin {
                phoneTouchActive = touching
                if touching {
                    pendingCursorPacket = nil
                }
            }
            sendSlotLock.unlock()
            if !touching {
                captureQueue.async { [weak self] in
                    guard let self = self, self.isCurrentClient(origin) else { return }
                    // Force fresh cursor coordinate sync immediately when finger lifts — NEVER call scStream.updateConfiguration!
                    self.lastSentCursorX = 0xFFFF
                    self.lastSentCursorY = 0xFFFF
                }
            }
        case PhdvWireCodec.typePointerOp:
            guard payload.count >= 6 else { return }
            let op = payload[0]
            let arg = payload[1]
            let nx = (UInt16(payload[2]) << 8) | UInt16(payload[3])
            let ny = (UInt16(payload[4]) << 8) | UInt16(payload[5])
            hidQueue.async { [weak self] in
                self?.handlePointerOpOnHidQueue(op: op, arg: arg, normX: nx, normY: ny, origin: origin)
            }
        case PhdvWireCodec.typeKeyCmd:
            guard !payload.isEmpty, let cmdStr = String(bytes: payload, encoding: .utf8) else { return }
            hidQueue.async { [weak self] in
                self?.handleKeyCmdOnHidQueue(cmdStr, origin: origin)
            }
        case PhdvWireCodec.typeClientSession:
            guard let cleanToken = PhdvWireCodec.sanitizeSessionToken(payload) else { return }
            stateLock.lock()
            let cur = activeClient
            stateLock.unlock()
            guard let cli = cur, cli.isAlive, cli.identity == origin else { return }
            cli.setLogicalSessionToken(cleanToken)
            DispatchQueue.main.async { [weak self] in
                self?.onClientSessionTokenUpdated?(origin, cleanToken)
            }
        default:
            break
        }
    }

    private func finishHidPixelScrollOnHidQueue() {
        hidScrollEndWorkItem?.cancel()
        hidScrollEndWorkItem = nil
        guard isHidPixelScrolling else { return }
        isHidPixelScrolling = false
        guard !MacSessionLockController.isScreenLocked(),
              let scEnd = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) else {
            return
        }
        // End the previous scroll gesture at its own pane anchor before starting a new phase on another pane!
        scEnd.location = lastHidScrollAnchorPt
        scEnd.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        scEnd.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.ended.rawValue))
        scEnd.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        scEnd.post(tap: .cghidEventTap)
    }

    private func releaseHeldInputOnHidQueue(forOrigin origin: UUID?, forceBeforeNewOrigin newOrigin: UUID?) {
        hidQueue.async { [weak self] in
            guard let self = self else { return }
            self.finishHidPixelScrollOnHidQueue()
            if let newOrig = newOrigin {
                // Preemption barrier on hidQueue: release any held mouse drag belonging to prior client BEFORE new client input!
                if self.isLeftDragging && self.hidDraggingOrigin != newOrig {
                    self.isLeftDragging = false
                    self.hidDraggingOrigin = nil
                    if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: self.lastPointerPt, mouseButton: .left) {
                        up.post(tap: .cghidEventTap)
                    }
                }
                self.hasRemotePointerPt = false
                self.leftClickCount = 1
                self.lastLeftClickTime = 0
                return
            }
            guard self.isLeftDragging else { return }
            if origin == nil || self.hidDraggingOrigin == origin || !self.hasActiveClient {
                self.isLeftDragging = false
                self.hidDraggingOrigin = nil
                if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: self.lastPointerPt, mouseButton: .left) {
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func handleKeyCmdOnHidQueue(_ cmd: String, origin: UUID) {
        guard isCurrentClient(origin), !MacSessionLockController.isScreenLocked(), AXIsProcessTrusted() else { return }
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
            case "CTRL_SPACE": kc = 49; flags = .maskControl
            case "CTRL_C": kc = 8; flags = .maskControl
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
        } else if cmd.hasPrefix("KEY_VK:") {
            let parts = cmd.dropFirst("KEY_VK:".count).split(separator: ":")
            if let rawVk = parts.first, let vk = UInt16(rawVk), vk <= 127 {
                let isShifted = (parts.count >= 2 && parts[1] == "1")
                let d = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(vk), keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(vk), keyDown: false)
                let fl: CGEventFlags = isShifted ? .maskShift : []
                d?.flags = fl
                d?.post(tap: .cghidEventTap)
                usleep(12_000)
                u?.flags = []
                u?.post(tap: .cghidEventTap)
            }
        } else if cmd.hasPrefix("KEY_TEXT:") {
            let txt = String(cmd.dropFirst("KEY_TEXT:".count))
            guard !txt.isEmpty else { return }
            let utf16 = Array(txt.utf16)
            var idx = 0
            while idx < utf16.count {
                guard isCurrentClient(origin), !MacSessionLockController.isScreenLocked() else { return }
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

    private func handlePointerOpOnHidQueue(op: UInt8, arg: UInt8, normX: UInt16, normY: UInt16, origin: UUID) {
        guard isCurrentClient(origin) else { return }
        if MacSessionLockController.isScreenLocked() {
            finishHidPixelScrollOnHidQueue()
            if isLeftDragging {
                isLeftDragging = false
                hidDraggingOrigin = nil
                if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: lastPointerPt, mouseButton: .left) {
                    up.post(tap: .cghidEventTap)
                }
            }
            return
        }
        stateLock.lock()
        let dispId = currentDisplayId
        stateLock.unlock()

        if op == 5 {
            let dyPx = Int32(Int16(bitPattern: normX))
            let dxPx = Int32(Int16(bitPattern: normY))
            if dyPx != 0 || dxPx != 0 {
                if !hasRemotePointerPt, let liveLoc = CGEvent(source: nil)?.location {
                    lastPointerPt = liveLoc
                    hasRemotePointerPt = true
                }
                let nowUp = ProcessInfo.processInfo.systemUptime
                let movedAnchor = hypot(lastPointerPt.x - lastHidScrollAnchorPt.x, lastPointerPt.y - lastHidScrollAnchorPt.y) > 6.0
                let beginNewPhase = !isHidPixelScrolling || (nowUp - lastHidScrollUptime) > 0.14 || movedAnchor
                if beginNewPhase {
                    if isHidPixelScrolling {
                        finishHidPixelScrollOnHidQueue()
                    }
                    if !isLeftDragging {
                        CGWarpMouseCursorPosition(lastPointerPt)
                        CGAssociateMouseAndMouseCursorPosition(1)
                        if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: lastPointerPt, mouseButton: .left) {
                            mv.post(tap: .cghidEventTap)
                        }
                    }
                    isHidPixelScrolling = true
                    lastHidScrollAnchorPt = lastPointerPt
                }
                lastHidScrollUptime = nowUp
                if let sc = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dyPx, wheel2: dxPx, wheel3: 0) {
                    sc.location = lastPointerPt
                    sc.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    sc.setIntegerValueField(
                        .scrollWheelEventScrollPhase,
                        value: Int64((beginNewPhase ? CGScrollPhase.began : CGScrollPhase.changed).rawValue)
                    )
                    sc.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
                    sc.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dyPx))
                    sc.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dxPx))
                    let lineY: Int64 = dyPx == 0 ? 0 : (dyPx > 0 ? max(1, Int64(dyPx) / 8) : min(-1, Int64(dyPx) / 8))
                    let lineX: Int64 = dxPx == 0 ? 0 : (dxPx > 0 ? max(1, Int64(dxPx) / 8) : min(-1, Int64(dxPx) / 8))
                    sc.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: lineY)
                    sc.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lineX)
                    sc.post(tap: .cghidEventTap)
                }
                hidScrollEndWorkItem?.cancel()
                let endWork = DispatchWorkItem { [weak self] in
                    self?.finishHidPixelScrollOnHidQueue()
                }
                hidScrollEndWorkItem = endWork
                hidQueue.asyncAfter(deadline: .now() + 0.13, execute: endWork)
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
        hasRemotePointerPt = true

        switch op {
        case 0: // Move (or Drag if left button is held by this client)
            let draggingByClient = (isLeftDragging && hidDraggingOrigin == origin)
            if !draggingByClient {
                CGWarpMouseCursorPosition(pt)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            let mType: CGEventType = draggingByClient ? .leftMouseDragged : .mouseMoved
            if let ev = CGEvent(mouseEventSource: nil, mouseType: mType, mouseCursorPosition: pt, mouseButton: .left) {
                ev.post(tap: .cghidEventTap)
            }
        case 1: // Click (arg: 1 = left, 2 = right)
            finishHidPixelScrollOnHidQueue()
            if isLeftDragging {
                isLeftDragging = false
                hidDraggingOrigin = nil
                if let upPrev = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    upPrev.post(tap: .cghidEventTap)
                }
            }
            let isRight = (arg == 2)
            let btn: CGMouseButton = isRight ? .right : .left
            let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
            let now = CFAbsoluteTimeGetCurrent()
            if !isRight && (now - lastLeftClickTime) < 0.44 && hypot(pt.x - lastLeftClickPt.x, pt.y - lastLeftClickPt.y) < 24.0 {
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
            finishHidPixelScrollOnHidQueue()
            if !isLeftDragging {
                if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    mv.post(tap: .cghidEventTap)
                }
                if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    down.post(tap: .cghidEventTap)
                }
                isLeftDragging = true
                hidDraggingOrigin = origin
            }
        case 4: // End left-button drag
            if isLeftDragging {
                isLeftDragging = false
                hidDraggingOrigin = nil
                if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.post(tap: .cghidEventTap)
                }
            }
        default:
            break
        }
    }

    private func onClientBecameActiveOnCaptureQueue(client: VideoClientConn, clientEpoch: UInt64) {
        stateLock.lock()
        let isCurrent = (activeClient === client && currentClientEpoch == clientEpoch)
        let wantRouted = currentClientIsRouted
        stateLock.unlock()
        guard isCurrent else { return }

        let wasDownshifted = didDownshiftWidthForCongestion
        let nowUp = ProcessInfo.processInfo.systemUptime
        let peerKey = client.peerIp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prevAttachUp = peerKey.isEmpty ? 0 : (lastRoutedPeerAttachUptime[peerKey] ?? 0)
        let prevDropUp = peerKey.isEmpty ? 0 : (lastRoutedPeerUnexpectedDropUptime[peerKey] ?? 0)
        let peerStickyUntil = peerKey.isEmpty ? 0 : (stickyRoutedPeerUntilUptime[peerKey] ?? 0)
        let rapidSameRoutedReconnect = wantRouted &&
            !peerKey.isEmpty &&
            ((prevAttachUp > 0 && (nowUp - prevAttachUp) < 12.0) || (prevDropUp > 0 && (nowUp - prevDropUp) < 15.0))
        let stickyWeakRouted = wantRouted && ((nowUp < peerStickyUntil) || rapidSameRoutedReconnect)
        if wantRouted && !peerKey.isEmpty {
            lastRoutedActivePeerIp = peerKey
            lastRoutedClientAttachUptime = nowUp
            lastRoutedPeerAttachUptime[peerKey] = nowUp
            if stickyWeakRouted {
                let until = max(peerStickyUntil, nowUp + 60.0)
                stickyRoutedPeerUntilUptime[peerKey] = until
                stickyRoutedCongestionUntilUptime = max(stickyRoutedCongestionUntilUptime, until)
            }
            if stickyRoutedPeerUntilUptime.count > 16 {
                stickyRoutedPeerUntilUptime = stickyRoutedPeerUntilUptime.filter { $0.value > nowUp }
            }
        }
        didDownshiftWidthForCongestion = stickyWeakRouted
        sentPermNeededForCurrentClient = false
        lastSentPermBits = 0xFF
        lastSentAiStateByte = 0xFF
        lastSentCursorX = 0xFFFF
        lastSentCursorY = 0xFFFF
        pacingSkipToggle = false
        hasUnencodedTrailingFrame = false
        pendingStaticRefinementGen = 0
        refinedPixelContentGen = pixelContentGen
        scAudioCaptureFallbackOff = false
        uncongestedSinceUptime = nil
        tier3SevereCongestionSinceUptime = nil
        tier0SustainedSinceUptime = nil
        lastWidthScaleChangeUptime = stickyWeakRouted ? nowUp : 0
        encodeErrorStreak = 0
        consecutiveVtRebuildCount = 0
        nextAllowedVtRebuildUptime = 0
        pendingAsyncVtRebuildTier = nil
        lastIdrReqTime = 0
        lastHandoverIdrAttemptUptime = nowUp
        lastOutboundPacketUptime = nowUp

        let initialTier = stickyWeakRouted ? 3 : (wantRouted ? 1 : 0)
        if MacSessionLockController.isScreenLocked(), scStream != nil {
            teardownCaptureOnCaptureQueue()
        }
        didDownshiftWidthForCongestion = stickyWeakRouted
        pushPermStateIfChangedOnCaptureQueue()
        startPollTimerOnCaptureQueue()

        if scStream != nil && !MacSessionLockController.isScreenLocked() {
            if activeStreamIsRouted != wantRouted || wasDownshifted != stickyWeakRouted {
                teardownCaptureOnCaptureQueue()
                didDownshiftWidthForCongestion = stickyWeakRouted
                attemptStartCaptureOrNotifyPermOnCaptureQueue()
            } else {
                _ = applyAbrTierToVtSessionOnCaptureQueue(initialTier)
                setForceNextKeyframe(true)
                reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
            }
        } else if !MacSessionLockController.isScreenLocked() {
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

    /// Queries total send pressure (`SO_NWRITE` + user-space `pendingVideoBytes` + `inFlightWriteBytes`, zero double-counting)
    /// and oldest uncompleted frame age on `captureQueue`.
    private func sampleCongestionStateOnCaptureQueue(nowUptime: TimeInterval) -> (
        soNwrite: Int?,
        totalBacklogBytes: Int,
        queuedFrames: Int,
        isWritingNow: Bool,
        oldestFrameAge: TimeInterval,
        controlEmpty: Bool
    ) {
        stateLock.lock()
        let cli = activeClient
        stateLock.unlock()
        let soNw = cli?.querySocketSendBacklogBytes()
        let remUserSend = cli?.queryRemainingUserSendBytes() ?? 0

        sendSlotLock.lock()
        let qFrames = pendingVideoFrames.count
        let qBytes = pendingVideoBytes
        let writing = isWritingVideoNow
        let ctrlEmpty = pendingControlPackets.isEmpty
        var oldestAge: TimeInterval = 0.0
        if writing && inFlightWriteStartUptime > 0 {
            oldestAge = max(0.0, nowUptime - inFlightWriteStartUptime)
        } else if let firstEnq = pendingVideoFrameEnqueuedUptime.first {
            oldestAge = max(0.0, nowUptime - firstEnq)
        }
        // If SO_NWRITE succeeded, remUserSend holds ONLY the portion not yet handed to Darwin.send() (0 double-counting).
        // If SO_NWRITE is unavailable (nil), fall back conservatively to full inFlightWriteBytes + 196 KiB safety margin.
        let totalBytes: Int
        if let kernelBytes = soNw {
            totalBytes = kernelBytes + qBytes + remUserSend
        } else {
            totalBytes = 196 * 1024 + qBytes + (writing ? inFlightWriteBytes : 0)
        }
        sendSlotLock.unlock()

        return (soNw, totalBytes, qFrames, writing, oldestAge, ctrlEmpty)
    }

    /// Applies 4-Tier ABR properties on `captureQueue` only when tier changes, checking `OSStatus` of all 3 properties
    /// (`AverageBitRate`, `DataRateLimits`, and `Quality`) and recording `(requestedTier, effectiveTier, rollbackApplied)`.
    @discardableResult
    private func applyAbrTierToVtSessionOnCaptureQueue(_ targetTier: Int) -> Bool {
        let clampedTier = max(0, min(Self.abrTiers.count - 1, targetTier))
        let prevTier = max(0, min(Self.abrTiers.count - 1, effectiveAbrTier))
        guard clampedTier != prevTier else {
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: prevTier,
                rollbackApplied: false,
                statusAvg: noErr,
                statusLimits: noErr,
                statusQuality: noErr,
                statusPrepare: noErr
            )
            return true
        }
        guard let vt = vtSession else {
            effectiveAbrTier = clampedTier
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: clampedTier,
                rollbackApplied: false,
                statusAvg: noErr,
                statusLimits: noErr,
                statusQuality: noErr,
                statusPrepare: noErr
            )
            return true
        }
        let spec = Self.abrTiers[clampedTier]
        let prevSpec = Self.abrTiers[prevTier]

        let stAvg = VTSessionSetProperty(
            vt,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: NSNumber(value: spec.averageBitRate)
        )
        let limits: [NSNumber] = [
            NSNumber(value: spec.dataRateLimitBytes),
            NSNumber(value: Double(1.0))
        ]
        let stLim = VTSessionSetProperty(
            vt,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: limits as CFArray
        )
        let stQual = VTSessionSetProperty(
            vt,
            key: kVTCompressionPropertyKey_Quality,
            value: NSNumber(value: spec.quality)
        )

        if stAvg == kVTInvalidSessionErr || stLim == kVTInvalidSessionErr || stQual == kVTInvalidSessionErr {
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: prevTier,
                rollbackApplied: true,
                statusAvg: stAvg,
                statusLimits: stLim,
                statusQuality: stQual,
                statusPrepare: noErr
            )
            fputs("[ARMux-ABR] invalid VT session on tier switch: requestedTier=\(clampedTier) effectiveTier=\(prevTier) rollbackApplied=true\n", stderr)
            scheduleBoundedVtRebuildOnCaptureQueue(targetTier: clampedTier)
            return false
        }

        let qualOk = (stQual == noErr) || (!vtSupportsQualityProperty && stQual == kVTPropertyNotSupportedErr)
        if stAvg == noErr && stLim == noErr && qualOk {
            effectiveAbrTier = clampedTier
            lastAbrChangeUptime = ProcessInfo.processInfo.systemUptime
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: clampedTier,
                rollbackApplied: false,
                statusAvg: stAvg,
                statusLimits: stLim,
                statusQuality: stQual,
                statusPrepare: noErr
            )
            fputs("[ARMux-ABR] tier updated: requestedTier=\(clampedTier) effectiveTier=\(clampedTier) rollbackApplied=false\n", stderr)
            return true
        } else {
            let rbAvg = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: prevSpec.averageBitRate))
            let prevLimits: [NSNumber] = [NSNumber(value: prevSpec.dataRateLimitBytes), NSNumber(value: Double(1.0))]
            let rbLim = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: prevLimits as CFArray)
            let rbQual = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: prevSpec.quality))
            let rbQualOk = (rbQual == noErr) || (!vtSupportsQualityProperty && rbQual == kVTPropertyNotSupportedErr)
            let rbOk = (rbAvg == noErr && rbLim == noErr && rbQualOk)
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: prevTier,
                rollbackApplied: true,
                statusAvg: stAvg,
                statusLimits: stLim,
                statusQuality: stQual,
                statusPrepare: noErr
            )
            fputs("[ARMux-ABR] tier switch failed: requestedTier=\(clampedTier) effectiveTier=\(prevTier) rollbackApplied=true rollbackOk=\(rbOk) (avg=\(stAvg), lim=\(stLim), qual=\(stQual))\n", stderr)
            if !rbOk {
                scheduleBoundedVtRebuildOnCaptureQueue(targetTier: prevTier)
            }
            return false
        }
    }

    private func evaluateAbrStateMachineOnCaptureQueue(nowUptime: TimeInterval) -> (
        soNwrite: Int?,
        totalBacklogBytes: Int,
        queuedFrames: Int,
        isWritingNow: Bool,
        oldestFrameAge: TimeInterval,
        controlEmpty: Bool
    ) {
        let sample = sampleCongestionStateOnCaptureQueue(nowUptime: nowUptime)
        let dwellElapsed = nowUptime - lastAbrChangeUptime

        // 1. Fast step-down on congestion
        var desiredTier = effectiveAbrTier
        if sample.oldestFrameAge >= 0.24 || sample.totalBacklogBytes >= 768 * 1024 || sample.queuedFrames >= 5 {
            desiredTier = 3
        } else if sample.oldestFrameAge >= 0.13 || sample.totalBacklogBytes >= 384 * 1024 || sample.queuedFrames >= 3 {
            desiredTier = max(desiredTier, 2)
        } else if dwellElapsed >= 0.20 &&
                  (sample.oldestFrameAge >= 0.065 || sample.totalBacklogBytes >= 196 * 1024 || sample.queuedFrames >= 2) {
            desiredTier = min(3, effectiveAbrTier + 1)
        }

        if desiredTier > effectiveAbrTier {
            uncongestedSinceUptime = nil
            tier0SustainedSinceUptime = nil
            if activeStreamIsRouted && desiredTier >= 2 {
                let until = nowUptime + 60.0
                stickyRoutedCongestionUntilUptime = max(stickyRoutedCongestionUntilUptime, until)
                if !lastRoutedActivePeerIp.isEmpty {
                    stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] = max(stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] ?? 0, until)
                }
            }
            _ = applyAbrTierToVtSessionOnCaptureQueue(desiredTier)
        } else if activeStreamIsRouted && (didDownshiftWidthForCongestion || effectiveAbrTier >= 3) && !lastRoutedActivePeerIp.isEmpty {
            let until = nowUptime + 60.0
            stickyRoutedCongestionUntilUptime = max(stickyRoutedCongestionUntilUptime, until)
            stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] = max(stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] ?? 0, until)
        }
        if !(desiredTier > effectiveAbrTier) {
            // 2. Slow step-up: requires valid SO_NWRITE, >= 1.0s uncongested dwell, and hysteresis
            let isUncongested = (sample.soNwrite != nil) &&
                sample.totalBacklogBytes <= 48 * 1024 &&
                sample.queuedFrames == 0 &&
                !sample.isWritingNow &&
                sample.oldestFrameAge < 0.025
            let brokeHysteresis = (sample.soNwrite == nil) ||
                sample.totalBacklogBytes > 80 * 1024 ||
                sample.queuedFrames > 0 ||
                sample.oldestFrameAge >= 0.035

            if brokeHysteresis {
                uncongestedSinceUptime = nil
                tier0SustainedSinceUptime = nil
            } else if isUncongested {
                if let since = uncongestedSinceUptime {
                    if effectiveAbrTier > 0 && (nowUptime - since) >= 1.05 && dwellElapsed >= 1.20 {
                        if applyAbrTierToVtSessionOnCaptureQueue(effectiveAbrTier - 1) {
                            uncongestedSinceUptime = nowUptime
                        }
                    }
                } else {
                    uncongestedSinceUptime = nowUptime
                }
            }
        }

        // 3. Below Tier 3 (< 4.8 Mbps sustained > 3.5s severe congestion on >= 2560px): downshift encode width to 1920
        if effectiveAbrTier == 3 {
            tier0SustainedSinceUptime = nil
            let severeAtTier3 = sample.totalBacklogBytes >= 256 * 1024 ||
                sample.oldestFrameAge >= 0.14 ||
                sample.queuedFrames >= 3
            if severeAtTier3 {
                if let severeSince = tier3SevereCongestionSinceUptime {
                    stateLock.lock()
                    let curW = encWidth
                    stateLock.unlock()
                    if !didDownshiftWidthForCongestion && curW >= 2560 && (nowUptime - severeSince) > 3.5 && (nowUptime - lastWidthScaleChangeUptime) >= 6.0 {
                        downshiftCaptureWidthTo1920OnCaptureQueue()
                    }
                } else {
                    tier3SevereCongestionSinceUptime = nowUptime
                }
            } else if sample.totalBacklogBytes < 96 * 1024 && sample.queuedFrames == 0 {
                tier3SevereCongestionSinceUptime = nil
            }
        } else {
            tier3SevereCongestionSinceUptime = nil
        }

        // 4. Upshift capture width back to native (3024 LAN / 2560 VPN) after >= 4.5s congestion-free Tier 0 with 0 frame drops & 8.0s cooldown
        if didDownshiftWidthForCongestion && effectiveAbrTier == 0 {
            sendSlotLock.lock()
            let curQDrops = queueDroppedFrames
            sendSlotLock.unlock()
            let totalDrops = curQDrops &+ captureSkippedFrames
            let tier0Pristine = (sample.soNwrite != nil) &&
                sample.soNwrite! <= 32 * 1024 &&
                sample.totalBacklogBytes <= 32 * 1024 &&
                sample.queuedFrames == 0 &&
                !sample.isWritingNow &&
                sample.oldestFrameAge < 0.020
            if tier0Pristine {
                if let t0Since = tier0SustainedSinceUptime {
                    if totalDrops != upshiftBaselineDrops {
                        tier0SustainedSinceUptime = nowUptime
                        upshiftBaselineDrops = totalDrops
                    } else if (nowUptime - t0Since) >= 4.5 && (nowUptime - lastWidthScaleChangeUptime) >= 8.0 {
                        upshiftCaptureWidthToNativeOnCaptureQueue()
                    }
                } else {
                    tier0SustainedSinceUptime = nowUptime
                    upshiftBaselineDrops = totalDrops
                }
            } else if (sample.soNwrite == nil) || sample.totalBacklogBytes > 64 * 1024 || sample.queuedFrames > 0 {
                tier0SustainedSinceUptime = nil
            }
        } else {
            tier0SustainedSinceUptime = nil
        }

        return sample
    }

    private static func computeTargetEncodeDimensions(rawW: Int, rawH: Int, maxCapW: Int) -> (width: Int, height: Int) {
        var targetW = rawW
        var targetH = rawH
        if rawW >= 3840 && (rawW / 2) <= maxCapW && (rawW / 2) >= 1920 {
            targetW = rawW / 2
            targetH = rawH / 2
        } else if targetW > maxCapW {
            targetH = Int((Double(rawH) * Double(maxCapW) / Double(rawW)).rounded())
            targetW = maxCapW
        }
        targetW = max(64, targetW & ~1)
        targetH = max(64, targetH & ~1)
        return (targetW, targetH)
    }

    private func downshiftCaptureWidthTo1920OnCaptureQueue() {
        stateLock.lock()
        guard let curActive = activeClient, curActive.isAlive else {
            stateLock.unlock()
            return
        }
        let oldW = encWidth
        let oldH = encHeight
        guard oldW >= 2560 else {
            stateLock.unlock()
            return
        }
        let newW = 1920
        let newH = max(64, Int((Double(oldH) * 1920.0 / Double(oldW)).rounded()) & ~1)
        encWidth = newW
        encHeight = newH
        currentEncodeEpoch &+= 1
        let nextEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        if sendSlotTargetClient === curActive {
            sendSlotEncodeEpoch = nextEpoch
            awaitingFirstKeyframe = true
            forceNextKeyframe = true
            keyframeEncodeInFlightEpoch = 0
            pendingQueueHasKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoBytes = 0
            droppedReferenceFrame = false
        }
        sendSlotLock.unlock()
        stateLock.unlock()

        didDownshiftWidthForCongestion = true
        let downshiftNowUp = ProcessInfo.processInfo.systemUptime
        lastWidthScaleChangeUptime = downshiftNowUp
        if activeStreamIsRouted {
            let until = downshiftNowUp + 60.0
            stickyRoutedCongestionUntilUptime = max(stickyRoutedCongestionUntilUptime, until)
            if !lastRoutedActivePeerIp.isEmpty {
                stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] = max(stickyRoutedPeerUntilUptime[lastRoutedActivePeerIp] ?? 0, until)
            }
        }
        pushPermStateIfChangedOnCaptureQueue()
        tier3SevereCongestionSinceUptime = nil
        tier0SustainedSinceUptime = nil
        pendingStaticRefinementGen = 0
        hasUnencodedTrailingFrame = false

        guard setupCompressionSessionOnCaptureQueue(width: newW, height: newH, initialTier: 3) else {
            let nowUp = ProcessInfo.processInfo.systemUptime
            pendingAsyncVtRebuildTier = 3
            if consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds {
                let attemptIdx = consecutiveVtRebuildCount
                consecutiveVtRebuildCount += 1
                let backoff: TimeInterval = (attemptIdx == 0) ? 0.25 : ((attemptIdx == 1) ? 0.75 : 2.0)
                let delay: TimeInterval = (attemptIdx + 1 >= Self.maxConsecutiveVtRebuilds) ? 5.0 : backoff
                nextAllowedVtRebuildUptime = nowUp + delay
                if consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds {
                    captureQueue.asyncAfter(deadline: .now() + backoff) { [weak self] in
                        guard let self = self,
                              self.hasActiveClient,
                              self.scStream != nil,
                              self.vtSession == nil,
                              !self.isStartingCapture,
                              let tier = self.pendingAsyncVtRebuildTier else { return }
                        self.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: tier)
                    }
                }
            } else if nextAllowedVtRebuildUptime < nowUp + 5.0 {
                nextAllowedVtRebuildUptime = nowUp + 5.0
            }
            return
        }
        if let stream = scStream, let oldCfg = currentStreamConfig {
            let newCfg = SCStreamConfiguration()
            newCfg.width = newW
            newCfg.height = newH
            newCfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            newCfg.queueDepth = 5
            newCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            newCfg.colorSpaceName = CGColorSpace.sRGB
            newCfg.showsCursor = false
            newCfg.capturesAudio = oldCfg.capturesAudio
            if oldCfg.capturesAudio {
                newCfg.sampleRate = 48000
                newCfg.channelCount = 2
                newCfg.excludesCurrentProcessAudio = true
            }
            currentStreamConfig = newCfg
            stream.updateConfiguration(newCfg) { [weak self] err in
                guard err != nil, let self = self else { return }
                self.captureQueue.async {
                    guard self.scStream === stream else { return }
                    self.teardownCaptureOnCaptureQueue()
                    self.attemptStartCaptureOrNotifyPermOnCaptureQueue()
                }
            }
        }
        reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
    }

    private func upshiftCaptureWidthToNativeOnCaptureQueue() {
        let maxCapW = activeStreamIsRouted ? 2560 : 3456
        let nativeDims = Self.computeTargetEncodeDimensions(
            rawW: max(1920, nativeRawDisplayWidth),
            rawH: max(1080, nativeRawDisplayHeight),
            maxCapW: maxCapW
        )

        stateLock.lock()
        guard let curActive = activeClient, curActive.isAlive else {
            stateLock.unlock()
            return
        }
        guard nativeDims.width > encWidth else {
            stateLock.unlock()
            didDownshiftWidthForCongestion = false
            tier0SustainedSinceUptime = nil
            return
        }
        let prevW = encWidth
        let prevH = encHeight
        encWidth = nativeDims.width
        encHeight = nativeDims.height
        currentEncodeEpoch &+= 1
        let nextEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        if sendSlotTargetClient === curActive {
            sendSlotEncodeEpoch = nextEpoch
            awaitingFirstKeyframe = true
            forceNextKeyframe = true
            keyframeEncodeInFlightEpoch = 0
            pendingQueueHasKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoBytes = 0
            droppedReferenceFrame = false
        }
        sendSlotLock.unlock()
        stateLock.unlock()

        didDownshiftWidthForCongestion = false
        stickyRoutedCongestionUntilUptime = 0
        if !lastRoutedActivePeerIp.isEmpty {
            stickyRoutedPeerUntilUptime.removeValue(forKey: lastRoutedActivePeerIp)
            lastRoutedPeerUnexpectedDropUptime.removeValue(forKey: lastRoutedActivePeerIp)
        }
        pushPermStateIfChangedOnCaptureQueue()
        tier0SustainedSinceUptime = nil
        lastWidthScaleChangeUptime = ProcessInfo.processInfo.systemUptime
        pendingStaticRefinementGen = 0
        hasUnencodedTrailingFrame = false

        guard setupCompressionSessionOnCaptureQueue(width: nativeDims.width, height: nativeDims.height, initialTier: 0) else {
            stateLock.lock()
            encWidth = prevW
            encHeight = prevH
            stateLock.unlock()
            didDownshiftWidthForCongestion = true
            if !setupCompressionSessionOnCaptureQueue(width: prevW, height: prevH, initialTier: 0) {
                let nowUp = ProcessInfo.processInfo.systemUptime
                pendingAsyncVtRebuildTier = 0
                if consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds {
                    let attemptIdx = consecutiveVtRebuildCount
                    consecutiveVtRebuildCount += 1
                    let backoff: TimeInterval = (attemptIdx == 0) ? 0.25 : ((attemptIdx == 1) ? 0.75 : 2.0)
                    nextAllowedVtRebuildUptime = (attemptIdx + 1 >= Self.maxConsecutiveVtRebuilds) ? (nowUp + 5.0) : (nowUp + backoff)
                    if consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds {
                        captureQueue.asyncAfter(deadline: .now() + backoff) { [weak self] in
                            guard let self = self,
                                  self.hasActiveClient,
                                  self.scStream != nil,
                                  self.vtSession == nil,
                                  !self.isStartingCapture,
                                  let tier = self.pendingAsyncVtRebuildTier else { return }
                            self.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: tier)
                        }
                    }
                }
            }
            return
        }
        fputs("[ARMux-ABR] upshifted encode resolution back to native \(nativeDims.width)x\(nativeDims.height) at Tier 0\n", stderr)

        if let stream = scStream, let oldCfg = currentStreamConfig {
            let newCfg = SCStreamConfiguration()
            newCfg.width = nativeDims.width
            newCfg.height = nativeDims.height
            newCfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            newCfg.queueDepth = 5
            newCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            newCfg.colorSpaceName = CGColorSpace.sRGB
            newCfg.showsCursor = false
            newCfg.capturesAudio = oldCfg.capturesAudio
            if oldCfg.capturesAudio {
                newCfg.sampleRate = 48000
                newCfg.channelCount = 2
                newCfg.excludesCurrentProcessAudio = true
            }
            currentStreamConfig = newCfg
            stream.updateConfiguration(newCfg) { [weak self] err in
                guard err != nil, let self = self else { return }
                self.captureQueue.async {
                    guard self.scStream === stream else { return }
                    self.teardownCaptureOnCaptureQueue()
                    self.attemptStartCaptureOrNotifyPermOnCaptureQueue()
                }
            }
        }
        reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
    }

    /// Bounded VT rebuild scheduler (max 3 consecutive attempts with 0.25s / 0.75s / 2.0s backoff + 5.0s cooldown; zero synchronous recursion!).
    private func scheduleBoundedVtRebuildOnCaptureQueue(
        targetTier: Int,
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let clampedTier = max(0, min(3, targetTier))
        pendingAsyncVtRebuildTier = clampedTier
        guard !isRebuildingVtSession else { return }
        if consecutiveVtRebuildCount >= Self.maxConsecutiveVtRebuilds {
            if vtSession != nil {
                fputs("[ARMux-ABR] reached max consecutive VT rebuilds (\(Self.maxConsecutiveVtRebuilds)); entering 5.0s cooldown\n", stderr)
                destroyCompressionSessionOnCaptureQueue()
            }
            if nextAllowedVtRebuildUptime < nowUptime + 5.0 {
                nextAllowedVtRebuildUptime = nowUptime + 5.0
            }
            return
        }
        if nowUptime < nextAllowedVtRebuildUptime {
            let waitDelay = max(0.05, nextAllowedVtRebuildUptime - nowUptime)
            captureQueue.asyncAfter(deadline: .now() + waitDelay) { [weak self] in
                guard let self = self,
                      self.hasActiveClient,
                      self.scStream != nil,
                      self.vtSession == nil,
                      !self.isStartingCapture,
                      let tier = self.pendingAsyncVtRebuildTier else { return }
                self.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: tier)
            }
            return
        }
        let attemptIdx = consecutiveVtRebuildCount
        consecutiveVtRebuildCount += 1
        let backoff: TimeInterval = (attemptIdx == 0) ? 0.25 : ((attemptIdx == 1) ? 0.75 : 2.0)
        nextAllowedVtRebuildUptime = (attemptIdx + 1 >= Self.maxConsecutiveVtRebuilds)
            ? (nowUptime + 5.0)
            : (nowUptime + backoff)
        rebuildCompressionSessionOnCaptureQueue(targetTier: clampedTier, nowUptime: nowUptime)
    }

    private func rebuildCompressionSessionOnCaptureQueue(
        targetTier: Int,
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard !isRebuildingVtSession else { return }
        isRebuildingVtSession = true
        defer { isRebuildingVtSession = false }

        stateLock.lock()
        guard let curActive = activeClient, curActive.isAlive else {
            stateLock.unlock()
            pendingAsyncVtRebuildTier = nil
            return
        }
        let w = encWidth
        let h = encHeight
        currentEncodeEpoch &+= 1
        let nextEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        if sendSlotTargetClient === curActive {
            sendSlotEncodeEpoch = nextEpoch
            awaitingFirstKeyframe = true
            forceNextKeyframe = true
            keyframeEncodeInFlightEpoch = 0
            pendingQueueHasKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoBytes = 0
            droppedReferenceFrame = false
        }
        sendSlotLock.unlock()
        stateLock.unlock()

        guard setupCompressionSessionOnCaptureQueue(width: w, height: h, initialTier: targetTier) else {
            pendingAsyncVtRebuildTier = targetTier
            if consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds {
                let retryDelay = max(0.05, nextAllowedVtRebuildUptime - nowUptime)
                captureQueue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
                    guard let self = self,
                          self.hasActiveClient,
                          self.scStream != nil,
                          self.vtSession == nil,
                          !self.isStartingCapture,
                          let tier = self.pendingAsyncVtRebuildTier else { return }
                    self.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: tier)
                }
            }
            return
        }
        pendingAsyncVtRebuildTier = nil
        captureQueue.async { [weak self] in
            guard let self = self, self.hasActiveClient else { return }
            self.reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
        }
    }

    private func onPollTickOnCaptureQueue() {
        guard hasActiveClient else {
            stopPollTimerOnCaptureQueue()
            teardownCaptureOnCaptureQueue()
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime

        // Watchdog: unstick wedged SCShareableContent query after 5.0s
        if isStartingCapture && (nowUptime - startingCaptureSinceUptime) >= 5.0 {
            isStartingCapture = false
            captureStartAttemptGen &+= 1
        }

        // Recover after bounded VT rebuild cooldown or deferred backoff retry
        if scStream != nil && vtSession == nil && !isRebuildingVtSession && !isStartingCapture {
            if consecutiveVtRebuildCount >= Self.maxConsecutiveVtRebuilds {
                if nowUptime >= nextAllowedVtRebuildUptime {
                    teardownCaptureOnCaptureQueue()
                    attemptStartCaptureOrNotifyPermOnCaptureQueue()
                    return
                }
            } else if nowUptime >= nextAllowedVtRebuildUptime {
                let retryTier = pendingAsyncVtRebuildTier ?? 1
                scheduleBoundedVtRebuildOnCaptureQueue(targetTier: retryTier, nowUptime: nowUptime)
            }
        }

        let sample = evaluateAbrStateMachineOnCaptureQueue(nowUptime: nowUptime)

        // Guarantee immediate SPS/PPS + IDR delivery on static-desktop handover when capture is reused
        stateLock.lock()
        let curPollEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        let waitingInitialKf = awaitingFirstKeyframe
        let sendIdleForKf = pendingVideoFrames.isEmpty &&
            !pendingQueueHasKeyframe &&
            !isWritingVideoNow &&
            keyframeEncodeInFlightEpoch != curPollEpoch
        sendSlotLock.unlock()
        stateLock.unlock()
        if waitingInitialKf && sendIdleForKf && scStream != nil && vtSession != nil && lastPixelBuffer != nil &&
           (nowUptime - lastHandoverIdrAttemptUptime) >= 0.20 {
            lastHandoverIdrAttemptUptime = nowUptime
            reencodeLastPixelBufferAsKeyframeOnCaptureQueue()
        }

        // Merged trailing-frame + single-shot 140ms static refinement bound to `pixelContentGen`
        if scStream != nil, let pb = lastPixelBuffer {
            if hasUnencodedTrailingFrame {
                if sample.queuedFrames == 0 && !sample.isWritingNow && (sample.soNwrite ?? 0) <= 65_536 {
                    hasUnencodedTrailingFrame = false
                    pacingSkipToggle = false
                    lastCaptureArrivalUptime = nowUptime
                    encodePixelBufferOnCaptureQueue(pb, forceIdrOverride: false)
                }
            } else if pendingStaticRefinementGen != 0 && pendingStaticRefinementGen == pixelContentGen {
                let quietElapsed = nowUptime - lastCaptureArrivalUptime
                if effectiveAbrTier == 0 || refinedPixelContentGen == pixelContentGen || quietElapsed >= 1.25 {
                    pendingStaticRefinementGen = 0
                } else if quietElapsed >= 0.140 &&
                          sample.queuedFrames == 0 &&
                          sample.controlEmpty &&
                          !sample.isWritingNow &&
                          sample.soNwrite == 0 {
                    // Single-shot static refinement: fires at most ONCE per pixelContentGen when queue + SO_NWRITE == 0!
                    refinedPixelContentGen = pixelContentGen
                    pendingStaticRefinementGen = 0
                    encodePixelBufferOnCaptureQueue(pb, forceIdrOverride: false)
                }
            }
        }

        pollTickCounter &+= 1
        if MacSessionLockController.isScreenLocked() && (scStream != nil || isStartingCapture || (lastSentPermBits != 0xFF && (lastSentPermBits & 0x04) == 0)) {
            pushPermStateIfChangedOnCaptureQueue()
        } else if pollTickCounter % 8 == 0 {
            pushPermStateIfChangedOnCaptureQueue()
        }
        if pollTickCounter % 30 == 0 {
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
                        didDownshiftWidthForCongestion = false
                        teardownCaptureOnCaptureQueue()
                        attemptStartCaptureOrNotifyPermOnCaptureQueue()
                    }
                }
            }
        }
        if scStream == nil && !isStartingCapture && (pollTickCounter % 15 == 0) && !MacSessionLockController.isScreenLocked() {
            attemptStartCaptureOrNotifyPermOnCaptureQueue()
        }

        // Poll Mac cursor at ~30Hz for OpenAI Skydive real-time tracking when user is not touching phone pad (only while unlocked!)
        if !isPhoneTouchActiveNow() && !MacSessionLockController.isScreenLocked() {
            let b = CGDisplayBounds(currentDisplayId)
            if b.width > 1.0, b.height > 1.0, let loc = CGEvent(source: nil)?.location {
                let nx = max(0.0, min(1.0, Double((loc.x - b.minX) / b.width)))
                let ny = max(0.0, min(1.0, Double((loc.y - b.minY) / b.height)))
                let ux = UInt16((nx * 65535.0).rounded())
                let uy = UInt16((ny * 65535.0).rounded())
                if ux != lastSentCursorX || uy != lastSentCursorY {
                    lastSentCursorX = ux
                    lastSentCursorY = uy
                    hidQueue.async { [weak self] in
                        guard let self = self, !self.isPhoneTouchActiveNow(), !self.isLeftDragging else { return }
                        self.lastPointerPt = loc
                        self.hasRemotePointerPt = true
                    }
                    let payload = Data([
                        UInt8((ux >> 8) & 0xFF), UInt8(ux & 0xFF),
                        UInt8((uy >> 8) & 0xFF), UInt8(uy & 0xFF)
                    ])
                    enqueueCursorSync(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeCursorSync, payload: payload))
                }
            }
        }

        // Periodic ~1.0s lightweight `0x17` IDLE_HEARTBEAT when capture+encoder are healthy on a static desktop
        // (omitted if capture/encoder stalled before first keyframe so clients still detect frozen pipelines!).
        let macLockedNow = MacSessionLockController.isScreenLocked()
        let scGrantedNow = CGPreflightScreenCaptureAccess()
        let pipelineHealthyForIdle = (scStream != nil && vtSession != nil && !waitingInitialKf && consecutiveVtRebuildCount < Self.maxConsecutiveVtRebuilds)
            || macLockedNow
            || !scGrantedNow
        if pipelineHealthyForIdle && (nowUptime - lastOutboundPacketUptime) >= 1.0 {
            let hbFlags: UInt8 = (scStream != nil ? 0x01 : 0x00)
                | (!waitingInitialKf ? 0x02 : 0x00)
                | (macLockedNow ? 0x04 : 0x00)
                | (didDownshiftWidthForCongestion ? 0x08 : 0x00)
            enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeIdleHeartbeat, flags: hbFlags))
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

    private func purgeQueuedVideoForScreenLock() -> (seq: UInt64, encodeEpoch: UInt64) {
        stateLock.lock()
        currentEncodeEpoch &+= 1
        lockStateSeq &+= 1
        let nextEncEpoch = currentEncodeEpoch
        let nextLockSeq = lockStateSeq
        let curActive = activeClient
        sendSlotLock.lock()
        if sendSlotTargetClient === curActive {
            sendSlotEncodeEpoch = nextEncEpoch
            awaitingFirstKeyframe = true
            forceNextKeyframe = true
            keyframeEncodeInFlightEpoch = 0
            pendingQueueHasKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoBytes = 0
            pendingCursorPacket = nil
            droppedReferenceFrame = false
        }
        sendSlotLock.unlock()
        stateLock.unlock()
        return (nextLockSeq, nextEncEpoch)
    }

    private func nextUnlockedSyncMetadataOnCaptureQueue() -> (seq: UInt64, minEncodeEpoch: UInt64) {
        stateLock.lock()
        lockStateSeq &+= 1
        let nextLockSeq = lockStateSeq
        let minEpoch = (scStream != nil) ? currentEncodeEpoch : (currentEncodeEpoch &+ 1)
        stateLock.unlock()
        return (nextLockSeq, minEpoch)
    }

    private func pushPermStateIfChangedOnCaptureQueue() {
        guard hasActiveClient else { return }
        let scMissing = !CGPreflightScreenCaptureAccess()
        let axMissing = !AXIsProcessTrusted()
        let macLocked = MacSessionLockController.isScreenLocked()
        let bits: UInt8 = (scMissing ? 0x01 : 0x00) | (axMissing ? 0x02 : 0x00) | (macLocked ? 0x04 : 0x00) | (didDownshiftWidthForCongestion ? 0x08 : 0x00)
        if bits != lastSentPermBits {
            let wasInitial = (lastSentPermBits == 0xFF)
            let prevLocked = !wasInitial && ((lastSentPermBits & 0x04) != 0)
            lastSentPermBits = bits

            if macLocked && (wasInitial || !prevLocked) {
                // Strict lock order: 1) release held HID drag -> 2) stop capture & clear cached pixel buffer -> 3) purge outbound video queue & bump encodeEpoch -> 4) emit 0x05 + 0x18 + 0x1A!
                releaseHeldInputOnHidQueue(forOrigin: nil, forceBeforeNewOrigin: nil)
                if scStream != nil || isStartingCapture {
                    teardownCaptureOnCaptureQueue()
                }
                let syncMeta = purgeQueuedVideoForScreenLock()
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermState, flags: bits))
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeLockState, payload: Data("LOCK_STATE:LOCKED".utf8)))
                enqueueControlPacket(PhdvWireCodec.buildFrame(
                    type: PhdvWireCodec.typeLockSync,
                    payload: PhdvWireCodec.buildLockSyncPayload(stateByte: 1, lockSeq: syncMeta.seq, encodeEpoch: syncMeta.encodeEpoch)
                ))
            } else if !macLocked && (wasInitial || prevLocked) {
                let syncMeta = nextUnlockedSyncMetadataOnCaptureQueue()
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermState, flags: bits))
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeLockState, payload: Data("LOCK_STATE:UNLOCKED".utf8)))
                enqueueControlPacket(PhdvWireCodec.buildFrame(
                    type: PhdvWireCodec.typeLockSync,
                    payload: PhdvWireCodec.buildLockSyncPayload(stateByte: 0, lockSeq: syncMeta.seq, encodeEpoch: syncMeta.minEncodeEpoch)
                ))
            } else {
                enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typePermState, flags: bits))
            }
        }
        stateLock.lock()
        let aiByte: UInt8 = (!macLocked && currentAiSessionActive) ? 1 : 0
        stateLock.unlock()
        if aiByte != lastSentAiStateByte {
            lastSentAiStateByte = aiByte
            enqueueControlPacket(PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeAiSessionState, payload: Data([aiByte])))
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

        if MacSessionLockController.isScreenLocked() {
            return
        }

        isStartingCapture = true
        startingCaptureSinceUptime = ProcessInfo.processInfo.systemUptime
        captureStartAttemptGen &+= 1
        let myAttemptGen = captureStartAttemptGen

        Task { [weak self] in
            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let self = self else { return }
                self.captureQueue.async {
                    guard self.captureStartAttemptGen == myAttemptGen else { return }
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
                    guard self.captureStartAttemptGen == myAttemptGen else { return }
                    self.isStartingCapture = false
                    guard self.hasActiveClient else { return }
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
        let isRouted = currentClientIsRouted
        stateLock.unlock()
        activeStreamIsRouted = isRouted
        currentCaptureDisplay = disp
        currentExcludedApps = ownApps

        let bounds = CGDisplayBounds(disp.displayID)
        let logW = max(2, Int(bounds.width.rounded()) > 0 ? Int(bounds.width.rounded()) : disp.width)
        let logH = max(2, Int(bounds.height.rounded()) > 0 ? Int(bounds.height.rounded()) : disp.height)

        let mode = CGDisplayCopyDisplayMode(disp.displayID)
        let rawW = max(disp.width, mode?.pixelWidth ?? disp.width)
        let rawH = max(disp.height, mode?.pixelHeight ?? disp.height)
        nativeRawDisplayWidth = rawW
        nativeRawDisplayHeight = rawH

        let maxCapW = didDownshiftWidthForCongestion ? 1920 : (isRouted ? 2560 : 3456)
        let dims = Self.computeTargetEncodeDimensions(rawW: rawW, rawH: rawH, maxCapW: maxCapW)
        let targetW = dims.width
        let targetH = dims.height

        stateLock.lock()
        guard let curActive = activeClient, curActive.isAlive else {
            stateLock.unlock()
            return
        }
        encWidth = targetW
        encHeight = targetH
        logicalWidth = logW
        logicalHeight = logH
        currentEncodeEpoch &+= 1
        let nextEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        if sendSlotTargetClient === curActive {
            sendSlotEncodeEpoch = nextEpoch
            awaitingFirstKeyframe = true
            forceNextKeyframe = true
            keyframeEncodeInFlightEpoch = 0
            pendingQueueHasKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoBytes = 0
            droppedReferenceFrame = false
        }
        sendSlotLock.unlock()
        stateLock.unlock()

        let initialTier = didDownshiftWidthForCongestion ? 3 : (isRouted ? 1 : 0)
        guard setupCompressionSessionOnCaptureQueue(width: targetW, height: targetH, initialTier: initialTier) else {
            return
        }

        let filter = SCContentFilter(display: disp, excludingApplications: ownApps, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = targetW
        cfg.height = targetH
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 5
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false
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
                    guard self.scStream === stream else { return }
                    self.teardownCaptureOnCaptureQueue()
                    if wantScAudio && !self.scAudioCaptureFallbackOff {
                        self.scAudioCaptureFallbackOff = true
                        self.attemptStartCaptureOrNotifyPermOnCaptureQueue()
                    }
                }
            }
        }
    }

    private func setupCompressionSessionOnCaptureQueue(width: Int, height: Int, initialTier: Int) -> Bool {
        destroyCompressionSessionOnCaptureQueue()
        lastEncodedPts = .invalid
        encodeErrorStreak = 0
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

        let clampedTier = max(0, min(Self.abrTiers.count - 1, initialTier))
        let spec = Self.abrTiers[clampedTier]

        let stRt = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let stProf = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        let stCabac = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let stNoB = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: Int32(0)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int32(1800)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: Double(30.0)))
        _ = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: Int32(60)))
        let stQual = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: spec.quality))
        let stAvg = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: spec.averageBitRate))
        let burstLimits: [NSNumber] = [
            NSNumber(value: spec.dataRateLimitBytes),
            NSNumber(value: Double(1.0))
        ]
        let stLim = VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: burstLimits as CFArray)
        let stPrep = VTCompressionSessionPrepareToEncodeFrames(vt)

        let corePropsOk = (stRt == noErr && stNoB == noErr && stAvg == noErr && stLim == noErr) &&
            (stProf == noErr || stProf == kVTPropertyNotSupportedErr) &&
            (stCabac == noErr || stCabac == kVTPropertyNotSupportedErr) &&
            (stQual == noErr || stQual == kVTPropertyNotSupportedErr)
        guard corePropsOk && stPrep == noErr else {
            VTCompressionSessionInvalidate(vt)
            lastAbrTransition = AbrTransitionRecord(
                requestedTier: clampedTier,
                effectiveTier: effectiveAbrTier,
                rollbackApplied: true,
                statusAvg: stAvg,
                statusLimits: stLim,
                statusQuality: stQual,
                statusPrepare: stPrep
            )
            fputs("[ARMux-ABR] VT initial setup failed: requestedTier=\(clampedTier) avg=\(stAvg) lim=\(stLim) qual=\(stQual) prep=\(stPrep)\n", stderr)
            return false
        }

        vtSupportsQualityProperty = (stQual == noErr)
        effectiveAbrTier = clampedTier
        lastAbrChangeUptime = ProcessInfo.processInfo.systemUptime
        lastAbrTransition = AbrTransitionRecord(
            requestedTier: clampedTier,
            effectiveTier: clampedTier,
            rollbackApplied: false,
            statusAvg: stAvg,
            statusLimits: stLim,
            statusQuality: stQual,
            statusPrepare: stPrep
        )
        vtSession = vt
        pendingAsyncVtRebuildTier = nil
        return true
    }

    private func destroyCompressionSessionOnCaptureQueue() {
        lastEncodedPts = .invalid
        lastEncodedBufferWidth = 0
        pendingStaticRefinementGen = 0
        if let vt = vtSession {
            VTCompressionSessionInvalidate(vt)
            vtSession = nil
        }
    }

    private func teardownCaptureOnCaptureQueue() {
        isStartingCapture = false
        captureStartAttemptGen &+= 1
        if let s = scStream {
            scStream = nil
            currentStreamConfig = nil
            s.stopCapture { _ in }
        }
        currentCaptureDisplay = nil
        currentExcludedApps = []
        lastPixelBuffer = nil
        lastEncodedBufferWidth = 0
        pacingSkipToggle = false
        hasUnencodedTrailingFrame = false
        pendingStaticRefinementGen = 0
        didDownshiftWidthForCongestion = false
        uncongestedSinceUptime = nil
        tier3SevereCongestionSinceUptime = nil
        tier0SustainedSinceUptime = nil
        encodeErrorStreak = 0
        consecutiveVtRebuildCount = 0
        nextAllowedVtRebuildUptime = 0
        pendingAsyncVtRebuildTier = nil
        isRebuildingVtSession = false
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
            guard !MacSessionLockController.isScreenLocked() else { return }
            handleSckAudioSampleBufferOnAudioQueue(sampleBuffer)
            return
        }
        if MacSessionLockController.isScreenLocked() {
            pushPermStateIfChangedOnCaptureQueue()
            return
        }
        guard type == .screen,
              stream === scStream,
              hasActiveClient,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        lastPixelBuffer = pixelBuffer
        pixelContentGen &+= 1
        lastCaptureArrivalUptime = nowUptime
        pendingStaticRefinementGen = 0 // New content arrived -> immediately cancel any prior static refinement!

        let sample = evaluateAbrStateMachineOnCaptureQueue(nowUptime: nowUptime)

        sendSlotLock.lock()
        let mustEncodeKeyframeNow = awaitingFirstKeyframe || forceNextKeyframe
        sendSlotLock.unlock()

        // Pre-encode congestion pacing (especially below Tier 3 < 4.8 Mbps): skip capture frames BEFORE VideoToolbox so DPB stays intact!
        if !mustEncodeKeyframeNow {
            if sample.queuedFrames >= 5 || (effectiveAbrTier == 3 && sample.totalBacklogBytes >= 420 * 1024) {
                captureSkippedFrames &+= 1
                hasUnencodedTrailingFrame = true
                return
            } else if sample.queuedFrames >= 3 ||
                      (effectiveAbrTier == 3 && (sample.totalBacklogBytes >= 220 * 1024 || sample.oldestFrameAge >= 0.11 || sample.queuedFrames >= 2)) {
                pacingSkipToggle.toggle()
                if pacingSkipToggle {
                    captureSkippedFrames &+= 1
                    hasUnencodedTrailingFrame = true
                    return
                }
            } else {
                pacingSkipToggle = false
            }
        } else {
            pacingSkipToggle = false
        }

        encodePixelBufferOnCaptureQueue(pixelBuffer, forceIdrOverride: false)
    }

    private func resetSckAudioStateOnQueue() {
        sckAudioAccum.removeAll(keepingCapacity: true)
        sckAudioAccum.reserveCapacity(1920)
        sckResamplePos = 0.0
        ensureSckAudioSocketOnQueue()
    }

    private func ensureSckAudioSocketOnQueue() {
        stateLock.lock()
        let targetSockPath = runtimeSckSockPath.isEmpty
            ? "\(RuntimeIpcDirectory.resolvePath())/sck-audio.sock"
            : runtimeSckSockPath
        stateLock.unlock()

        if sckAudioFd >= 0 && sckAudioBoundPath == targetSockPath {
            return
        }
        if sckAudioFd >= 0 {
            Darwin.close(sckAudioFd)
            sckAudioFd = -1
        }

        let sockPathBytes = Array(targetSockPath.utf8)
        guard !sockPathBytes.isEmpty, sockPathBytes.count <= 100 else { return }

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
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPtr in
            let dst = UnsafeMutableRawPointer(sunPtr).assumingMemoryBound(to: UInt8.self)
            let n = min(sockPathBytes.count, 103)
            for i in 0..<n { dst[i] = sockPathBytes[i] }
            dst[n] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        sckAudioAddr = addr
        sckAudioAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        sckAudioBoundPath = targetSockPath
        sckAudioFd = fd
    }

    private func closeSckAudioSocketOnQueue() {
        if sckAudioFd >= 0 {
            Darwin.close(sckAudioFd)
            sckAudioFd = -1
        }
        sckAudioBoundPath = ""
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
        defer { withExtendedLifetime(retainedBlock) {} }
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
        hasUnencodedTrailingFrame = false
        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let dimsChanged = (lastEncodedBufferWidth != 0 && lastEncodedBufferWidth != pbWidth)
        lastEncodedBufferWidth = pbWidth
        // Always consume `forceNextKeyframe` unconditionally BEFORE `||` so `forceIdrOverride == true`
        // NEVER leaves `forceNextKeyframe == true` to force a duplicate IDR on the next normal frame!
        let consumedForce = consumeForceKeyframeFlag()
        let wantKf = forceIdrOverride || dimsChanged || consumedForce
        let frameProps: CFDictionary? = wantKf
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        // Monotonic CMClockGetHostTimeClock() PTS (never fake +1/60s tick, never goes backwards!)
        let rawHostNow = CMClockGetTime(CMClockGetHostTimeClock())
        var pts = CMTimeConvertScale(rawHostNow, timescale: 1_000_000, method: .default)
        if !pts.isValid {
            pts = CMTime(value: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000.0), timescale: 1_000_000)
        }
        if lastEncodedPts.isValid && CMTimeCompare(pts, lastEncodedPts) <= 0 {
            pts = CMTime(value: lastEncodedPts.value + 1_000, timescale: 1_000_000)
        }
        lastEncodedPts = pts

        stateLock.lock()
        let epochTag = currentEncodeEpoch
        if wantKf {
            sendSlotLock.lock()
            if sendSlotEncodeEpoch == epochTag {
                keyframeEncodeInFlightEpoch = epochTag
            }
            sendSlotLock.unlock()
        }
        stateLock.unlock()

        var flagsOut = VTEncodeInfoFlags()
        let st = VTCompressionSessionEncodeFrame(
            vt,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: epochTag)),
            infoFlagsOut: &flagsOut
        )
        if st != noErr {
            sendSlotLock.lock()
            if keyframeEncodeInFlightEpoch == epochTag {
                keyframeEncodeInFlightEpoch = 0
            }
            forceNextKeyframe = true
            sendSlotLock.unlock()
            encodeErrorStreak += 1
            if st == kVTInvalidSessionErr || encodeErrorStreak >= 2 {
                scheduleBoundedVtRebuildOnCaptureQueue(targetTier: effectiveAbrTier)
            }
            return
        }
        if wantKf {
            sendSlotLock.lock()
            idrFramesEncodedCount &+= 1
            sendSlotLock.unlock()
        }
        encodeErrorStreak = 0

        // Arm single-shot 140ms static refinement ONLY when encoded at reduced ABR tier (tier >= 1) and not already refined
        if effectiveAbrTier >= 1 && refinedPixelContentGen != pixelContentGen {
            pendingStaticRefinementGen = pixelContentGen
        } else {
            pendingStaticRefinementGen = 0
        }
    }

    fileprivate func handleCompressionOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?, frameEpoch: UInt64) {
        stateLock.lock()
        let isMatchingEpoch = (activeClient?.isAlive == true && currentEncodeEpoch == frameEpoch)
        stateLock.unlock()
        guard isMatchingEpoch else { return }

        if status != noErr {
            sendSlotLock.lock()
            if keyframeEncodeInFlightEpoch == frameEpoch {
                keyframeEncodeInFlightEpoch = 0
            }
            forceNextKeyframe = true
            sendSlotLock.unlock()
            captureQueue.async { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let stillSame = (self.activeClient?.isAlive == true && self.currentEncodeEpoch == frameEpoch)
                self.stateLock.unlock()
                guard stillSame else { return }
                self.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: self.effectiveAbrTier)
            }
            return
        }

        guard let sbuf = sampleBuffer, CMSampleBufferDataIsReady(sbuf) else {
            sendSlotLock.lock()
            if keyframeEncodeInFlightEpoch == frameEpoch {
                keyframeEncodeInFlightEpoch = 0
            }
            sendSlotLock.unlock()
            return
        }
        captureQueue.async { [weak self] in
            self?.consecutiveVtRebuildCount = 0
        }
        handleEncodedSampleBuffer(sbuf, frameEpoch: frameEpoch)
    }

    private func handleEncodedSampleBuffer(_ sbuf: CMSampleBuffer, frameEpoch: UInt64) {
        guard let dataBuf = CMSampleBufferGetDataBuffer(sbuf) else { return }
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
            guard activeClient?.isAlive == true, currentEncodeEpoch == frameEpoch else {
                stateLock.unlock()
                return
            }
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
                pps: Data(bytes: pp, count: ppsLen),
                encodeEpoch: frameEpoch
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
        enqueueEncodedVideoBundle(bundle, isKeyframe: isKeyframe, frameEpoch: frameEpoch)
    }

    private func enqueueControlPacket(_ pkt: Data) {
        let nowUp = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let curActive = activeClient
        sendSlotLock.lock()
        guard let curActive = curActive, curActive.isAlive, sendSlotTargetClient === curActive else {
            sendSlotLock.unlock()
            stateLock.unlock()
            return
        }
        lastOutboundPacketUptime = nowUp
        pendingControlPackets.append(pkt)
        let shouldKick = !isDrainingSendQueue
        if shouldKick { isDrainingSendQueue = true }
        sendSlotLock.unlock()
        stateLock.unlock()
        if shouldKick {
            videoSendQueue.async { [weak self] in self?.drainSendQueue() }
        }
    }

    private func enqueueCursorSync(_ pkt: Data) {
        let nowUp = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let curActive = activeClient
        sendSlotLock.lock()
        guard let curActive = curActive, curActive.isAlive, sendSlotTargetClient === curActive else {
            sendSlotLock.unlock()
            stateLock.unlock()
            return
        }
        lastOutboundPacketUptime = nowUp
        pendingCursorPacket = pkt
        let shouldKick = !isDrainingSendQueue
        if shouldKick { isDrainingSendQueue = true }
        sendSlotLock.unlock()
        stateLock.unlock()
        if shouldKick {
            videoSendQueue.async { [weak self] in self?.drainSendQueue() }
        }
    }

    private func enqueueEncodedVideoBundle(_ bundle: Data, isKeyframe: Bool, frameEpoch: UInt64) {
        var shouldKick = false
        var triggerImmediateIdr = false
        let nowUptime = ProcessInfo.processInfo.systemUptime

        guard !MacSessionLockController.isScreenLocked() else { return }
        stateLock.lock()
        let curActive = activeClient
        let curEncEpoch = currentEncodeEpoch
        sendSlotLock.lock()
        guard let curActive = curActive,
              curActive.isAlive,
              sendSlotTargetClient === curActive,
              curEncEpoch == frameEpoch,
              sendSlotEncodeEpoch == frameEpoch else {
            sendSlotLock.unlock()
            stateLock.unlock()
            return
        }
        lastOutboundPacketUptime = nowUptime
        if isKeyframe {
            // Keyframe supersedes any stale queued P-frames and heals reference chain cleanly
            if keyframeEncodeInFlightEpoch == frameEpoch {
                keyframeEncodeInFlightEpoch = 0
            }
            awaitingFirstKeyframe = false
            pendingVideoFrames.removeAll(keepingCapacity: true)
            pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
            pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
            pendingVideoFrames.append(bundle)
            pendingVideoFrameIsKeyframe.append(true)
            pendingVideoFrameEnqueuedUptime.append(nowUptime)
            pendingQueueHasKeyframe = true
            pendingVideoBytes = bundle.count
            droppedReferenceFrame = false
            if !isDrainingSendQueue {
                isDrainingSendQueue = true
                shouldKick = true
            }
        } else if awaitingFirstKeyframe {
            forceNextKeyframe = true
            triggerImmediateIdr = true
        } else {
            if droppedReferenceFrame || pendingVideoFrames.count >= 16 || pendingVideoBytes >= 2 * 1024 * 1024 {
                queueDroppedFrames &+= UInt64(pendingVideoFrames.count + 1)
                pendingVideoFrames.removeAll(keepingCapacity: true)
                pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
                pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
                pendingQueueHasKeyframe = false
                pendingVideoBytes = 0
                droppedReferenceFrame = true
                forceNextKeyframe = true
                triggerImmediateIdr = true
            } else {
                pendingVideoFrames.append(bundle)
                pendingVideoFrameIsKeyframe.append(false)
                pendingVideoFrameEnqueuedUptime.append(nowUptime)
                pendingVideoBytes += bundle.count
                if !isDrainingSendQueue {
                    isDrainingSendQueue = true
                    shouldKick = true
                }
            }
        }
        sendSlotLock.unlock()
        stateLock.unlock()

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
            var nextVideoWasKeyframe = false
            var nextCursor: Data?
            var slotClient: VideoClientConn?

            sendSlotLock.lock()
            slotClient = sendSlotTargetClient
            guard let targetCli = slotClient else {
                pendingControlPackets.removeAll()
                pendingVideoFrames.removeAll()
                pendingVideoFrameIsKeyframe.removeAll()
                pendingVideoFrameEnqueuedUptime.removeAll()
                pendingQueueHasKeyframe = false
                pendingVideoBytes = 0
                pendingCursorPacket = nil
                isWritingVideoNow = false
                inFlightWriteIsKeyframe = false
                inFlightWriteClient = nil
                inFlightWriteBytes = 0
                isDrainingSendQueue = false
                sendSlotLock.unlock()
                return
            }

            if !pendingControlPackets.isEmpty {
                nextControl = pendingControlPackets.removeFirst()
            } else if let cur = pendingCursorPacket {
                pendingCursorPacket = nil
                if !MacSessionLockController.isScreenLocked() {
                    nextCursor = cur
                } else {
                    sendSlotLock.unlock()
                    continue
                }
            } else if !pendingVideoFrames.isEmpty {
                let vf = pendingVideoFrames.removeFirst()
                let vfKf = pendingVideoFrameIsKeyframe.isEmpty ? false : pendingVideoFrameIsKeyframe.removeFirst()
                pendingQueueHasKeyframe = pendingVideoFrameIsKeyframe.contains(true)
                let enqT = pendingVideoFrameEnqueuedUptime.isEmpty
                    ? ProcessInfo.processInfo.systemUptime
                    : pendingVideoFrameEnqueuedUptime.removeFirst()
                pendingVideoBytes = max(0, pendingVideoBytes - vf.count)
                if MacSessionLockController.isScreenLocked() {
                    pendingVideoFrames.removeAll(keepingCapacity: true)
                    pendingVideoFrameIsKeyframe.removeAll(keepingCapacity: true)
                    pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
                    pendingQueueHasKeyframe = false
                    pendingVideoBytes = 0
                    awaitingFirstKeyframe = true
                    forceNextKeyframe = true
                    sendSlotLock.unlock()
                    continue
                }
                nextVideo = vf
                nextVideoWasKeyframe = vfKf
                isWritingVideoNow = true
                inFlightWriteIsKeyframe = vfKf
                inFlightWriteClient = targetCli
                inFlightWriteBytes = vf.count
                inFlightWriteStartUptime = enqT
            } else {
                isDrainingSendQueue = false
                sendSlotLock.unlock()
                return
            }
            sendSlotLock.unlock()

            stateLock.lock()
            let currentActive = activeClient
            stateLock.unlock()

            guard targetCli === currentActive, targetCli.isAlive else {
                sendSlotLock.lock()
                if inFlightWriteClient === targetCli {
                    isWritingVideoNow = false
                    inFlightWriteIsKeyframe = false
                    inFlightWriteClient = nil
                    inFlightWriteBytes = 0
                }
                if sendSlotTargetClient === targetCli {
                    pendingControlPackets.removeAll()
                    pendingVideoFrames.removeAll()
                    pendingVideoFrameIsKeyframe.removeAll()
                    pendingVideoFrameEnqueuedUptime.removeAll()
                    pendingQueueHasKeyframe = false
                    pendingVideoBytes = 0
                    pendingCursorPacket = nil
                    isDrainingSendQueue = false
                    sendSlotLock.unlock()
                    return
                }
                // sendSlotTargetClient has already switched to newer Client B -> keep B's queues intact and continue draining B!
                sendSlotLock.unlock()
                continue
            }

            let pkt = nextControl ?? nextVideo ?? nextCursor!
            let ok = targetCli.sendAll(pkt)

            if nextVideo != nil {
                sendSlotLock.lock()
                if ok && nextVideoWasKeyframe {
                    idrFramesSentCount &+= 1
                }
                if inFlightWriteClient === targetCli {
                    isWritingVideoNow = false
                    inFlightWriteIsKeyframe = false
                    inFlightWriteClient = nil
                    inFlightWriteBytes = 0
                }
                sendSlotLock.unlock()
            }

            if !ok {
                targetCli.shutdownSocket()
                stateLock.lock()
                let isStillActive = (activeClient === targetCli)
                sendSlotLock.lock()
                // CRITICAL FIX: ONLY clear queues if BOTH activeClient and sendSlotTargetClient are STILL the failed client!
                // If Client B preempted Client A while A.sendAll() was failing, NEVER touch B's PERM_STATE or initial IDR!
                if isStillActive && sendSlotTargetClient === targetCli {
                    isDrainingSendQueue = false
                    pendingControlPackets.removeAll()
                    pendingVideoFrames.removeAll()
                    pendingVideoFrameIsKeyframe.removeAll()
                    pendingVideoFrameEnqueuedUptime.removeAll()
                    pendingQueueHasKeyframe = false
                    pendingVideoBytes = 0
                    pendingCursorPacket = nil
                    sendSlotLock.unlock()
                    stateLock.unlock()
                    return
                }
                sendSlotLock.unlock()
                stateLock.unlock()
                continue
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

    func queryVoiceSessionActive(completion: @escaping (Bool?) -> Void) {
        queue.async {
            let active = Self.queryVoiceSessionActiveSync()
            DispatchQueue.main.async {
                completion(active)
            }
        }
    }

    private static func isStopMenuItemTitle(_ loweredTitle: String) -> Bool {
        return loweredTitle == "stop voice" ||
            loweredTitle == "stop skydive" ||
            loweredTitle.contains("stop voice") ||
            loweredTitle.contains("stop skydive") ||
            loweredTitle.contains("停止语音") ||
            loweredTitle.contains("结束语音") ||
            loweredTitle.contains("停止 skydive") ||
            loweredTitle.contains("结束对话")
    }

    /// Tri-state Skydive session query:
    /// - `false`: Mac locked, Skydive not running/terminated, or menu explicitly shows Start Voice enabled without Stop Voice
    /// - `true`: Stop Voice / Stop Skydive (EN/ZH) is enabled and Start Voice is not enabled
    /// - `nil`: AX untrusted or menu bar unreadable/initializing (preserve last known state!)
    private static func queryVoiceSessionActiveSync() -> Bool? {
        if MacSessionLockController.isScreenLocked() {
            return false
        }
        guard let skydive = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first,
              !skydive.isTerminated else {
            return false
        }
        guard AXIsProcessTrusted() else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(skydive.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.12)
        let items = sessionMenuItems(appEl: appEl)
        guard !items.isEmpty else { return nil }
        var hasEnabledStartVoice = false
        var hasEnabledStopVoice = false
        for item in items {
            AXUIElementSetMessagingTimeout(item, 0.10)
            guard axBool(item, kAXEnabledAttribute, default: false) else { continue }
            let low = axString(item, kAXTitleAttribute).lowercased()
            if low == "start voice" || low.contains("start voice") || low.contains("resume voice") ||
               low.contains("开启语音") || low.contains("开始语音") || low.contains("继续语音") {
                hasEnabledStartVoice = true
            }
            if isStopMenuItemTitle(low) {
                hasEnabledStopVoice = true
            }
        }
        if hasEnabledStopVoice && !hasEnabledStartVoice {
            return true
        }
        if hasEnabledStartVoice && !hasEnabledStopVoice {
            return false
        }
        return false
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
        guard !MacSessionLockController.isScreenLocked() else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastWakeTime < 0.35 { return }
        lastWakeTime = now

        guard let skydive = findOrLaunchSkydive(launchIfNeeded: true) else { return }
        Self.ensurePureVoiceLauncherPreference()
        guard ensureAxTrustPromptedOnce() else {
            if allowFallbackShortcut && !MacSessionLockController.isScreenLocked() { Self.postRightOptionTap() }
            return
        }

        guard !MacSessionLockController.isScreenLocked() else { return }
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
        guard !MacSessionLockController.isScreenLocked() else { return }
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
            if low.contains("stop skydive and hide composer") ||
               (low.contains("stop") && low.contains("hide")) ||
               ((low.contains("停止") || low.contains("结束")) && low.contains("隐藏")) {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }

        // 2. Two-step fallback: click Stop Skydive / Stop Voice if active, then click Hide Composer so 0 windows remain!
        var clickedStop = false
        for item in items where Self.axBool(item, kAXEnabledAttribute, default: false) {
            let low = Self.axString(item, kAXTitleAttribute).lowercased()
            if Self.isStopMenuItemTitle(low) {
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

// MARK: - Startup Post-Upgrade TCC Permission Reconciler (Pure 4-Way State Machine)

enum StartupPermissionReconciler {
    enum LaunchKind: String {
        case sameBuild = "same_build"
        case knownUpgrade = "known_upgrade"
        case legacyMigration = "legacy_migration"
        case freshInstall = "fresh_install"
    }

    struct Decision {
        let kind: LaunchKind
        let resetSc: Bool
        let promptSc: Bool
        let resetAx: Bool
        let promptAx: Bool
        let updatedStamp: [String: Any]
    }

    static func evaluate(
        execSha: String,
        stamp initialStamp: [String: Any],
        hasPriorInstallEvidence: Bool,
        scGranted: Bool,
        axGranted: Bool
    ) -> Decision {
        var stamp = initialStamp
        let prevExecShaRaw = (stamp["last_exec_sha256"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prevExecSha = (prevExecShaRaw?.isEmpty == false) ? prevExecShaRaw : nil

        if scGranted { stamp["ever_granted_sc"] = true }
        if axGranted { stamp["ever_granted_ax"] = true }
        stamp["last_exec_sha256"] = execSha

        // 1) Same binary relaunch (prevExecSha == execSha):
        //    Respect user choice! If user manually turned off a permission on this build (or dismissed prompt),
        //    NEVER auto-reset TCC and NEVER auto-popup again; UI/menu passively shows missing permission state.
        if let prev = prevExecSha, prev == execSha {
            return Decision(
                kind: .sameBuild,
                resetSc: false,
                promptSc: false,
                resetAx: false,
                promptAx: false,
                updatedStamp: stamp
            )
        }

        // 2) Confirmed upgrade from an earlier stamped binary (prevExecSha != nil && prevExecSha != execSha):
        //    Only reset & re-prompt whichever permission became invalid across the binary change;
        //    if permissions stayed valid (e.g. persistent Developer ID signature), touch nothing.
        if prevExecSha != nil {
            if !scGranted { stamp["reset_sc_exec_sha256"] = execSha }
            if !axGranted { stamp["reset_ax_exec_sha256"] = execSha }
            return Decision(
                kind: .knownUpgrade,
                resetSc: !scGranted,
                promptSc: !scGranted,
                resetAx: !axGranted,
                promptAx: !axGranted,
                updatedStamp: stamp
            )
        }

        // 3) First migration from a legacy <= 1.7.4 installation that had no auth-perm-stamp.json yet:
        //    IMPORTANT: Check ONLY pre-launch `initialStamp` (NOT `stamp` mutated with current launch's scGranted/axGranted),
        //    so a brand-new fresh install with 1 of 2 permissions pre-granted is never misclassified as legacyMigration!
        let legacyEvidence = hasPriorInstallEvidence
            || ((initialStamp["ever_granted_sc"] as? Bool) == true)
            || ((initialStamp["ever_granted_ax"] as? Bool) == true)
        if legacyEvidence {
            if !scGranted { stamp["reset_sc_exec_sha256"] = execSha }
            if !axGranted { stamp["reset_ax_exec_sha256"] = execSha }
            return Decision(
                kind: .legacyMigration,
                resetSc: !scGranted,
                promptSc: !scGranted,
                resetAx: !axGranted,
                promptAx: !axGranted,
                updatedStamp: stamp
            )
        }

        // 4) Brand-new first install (no stamp, no prior config or legacy UserDefaults):
        //    Prompt once for missing permissions WITHOUT calling tccutil reset.
        return Decision(
            kind: .freshInstall,
            resetSc: false,
            promptSc: !scGranted,
            resetAx: false,
            promptAx: !axGranted,
            updatedStamp: stamp
        )
    }
}

// MARK: - Verified In-App macOS Updater (SHA-256 + Dual-Source Speed Guard + Self-Test + Atomic RENAME_SWAP)

final class MacInAppUpdater {
    struct VerifiedUpdatePlan: Equatable {
        let version: String
        let buildNumber: Int
        let voiceTag: String
        let zipName: String
        let zipSizeBytes: Int
        let zipSha256: String
        let githubZipUrl: String
        let cnbZipUrl: String
        let releasePageUrl: String
    }

    enum UpdateError: LocalizedError {
        case alreadyInFlight
        case stagingDirectoryFailed
        case downloadFailed(String)
        case digestMismatch(expected: String, actual: String)
        case sizeMismatch(expected: Int, actual: Int)
        case unpackOrStructureInvalid(String)
        case signatureVerificationFailed(String)
        case selfTestFailed(String)

        var errorDescription: String? {
            switch self {
            case .alreadyInFlight:
                return "已有正在执行的更新任务"
            case .stagingDirectoryFailed:
                return "无法创建私有更新暂存目录"
            case .downloadFailed(let detail):
                return "下载更新包失败（\(detail)）"
            case .digestMismatch:
                return "更新包 SHA-256 校验不一致，已安全中止"
            case .sizeMismatch:
                return "更新包大小不匹配，已安全中止"
            case .unpackOrStructureInvalid(let detail):
                return "更新包结构校验未通过（\(detail)）"
            case .signatureVerificationFailed(let detail):
                return "应用代码签名校验失败（\(detail)）"
            case .selfTestFailed(let detail):
                return "新版本启动前自检未通过（\(detail)）"
            }
        }
    }

    static let githubReleasesApiUrl = "https://api.github.com/repos/xinna2001/armux/releases?per_page=10"
    static let cnbReleasesWebUrl = "https://cnb.cool/xinna2001/armux/-/releases"
    static let githubDownloadBase = "https://github.com/xinna2001/armux/releases/download"
    static let cnbDownloadBase = "https://cnb.cool/xinna2001/armux/-/releases/download"
    /// Pinned 32-byte raw Ed25519 release-manifest signing public key (`ARMUX_MANIFEST_ED25519_PRIV_B64` in CI).
    /// Prevents untrusted/local ad-hoc archives or tampered mirrors from ever unpacking or running `--self-test`.
    static let defaultPinnedManifestPublicKeyHex = "b994000b25e8ccb38370c62287b5b4870acd7d66d99f8d01bb77abca4145febe"

    private let stateLock = NSLock()
    private var downloadInFlight: Bool = false

    static func isStrictStableTripleVersion(_ ver: String) -> Bool {
        let trimmed = ver.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rx = try? NSRegularExpression(pattern: #"^\d+\.\d+\.\d+$"#) else { return false }
        let ns = trimmed as NSString
        return rx.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func compareSemver(_ a: String, _ b: String) -> Int {
        func parseTriple(_ raw: String) -> [Int] {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.lowercased().hasPrefix("voice-v") {
                s = String(s.dropFirst("voice-v".count))
            } else if s.lowercased().hasPrefix("v"), let second = s.dropFirst().first, second.isNumber {
                s = String(s.dropFirst())
            }
            let core = String(s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let pa = parseTriple(a)
        let pb = parseTriple(b)
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    private static func decodeStrictLowercaseHex(_ hex: String, expectedByteCount: Int) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count == expectedByteCount * 2 else { return nil }
        func nibble(_ u: UInt8) -> UInt8? {
            if u >= 48 && u <= 57 { return u - 48 }
            if u >= 97 && u <= 102 { return u - 87 }
            return nil
        }
        var out = Data(capacity: expectedByteCount)
        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    static func buildCanonicalManifestSigningPayload(
        version: String,
        buildNumber: Int,
        voiceTag: String,
        zipName: String,
        zipSizeBytes: Int,
        zipSha256: String
    ) -> Data {
        return Data("ARMuxManifestV1|\(version)|\(buildNumber)|\(voiceTag)|\(zipName)|\(zipSizeBytes)|\(zipSha256)".utf8)
    }

    static func parseVerifiedManifest(
        data: Data,
        expectedVersion: String,
        currentBuildNumber: Int,
        publicKeyHex: String = defaultPinnedManifestPublicKeyHex
    ) -> VerifiedUpdatePlan? {
        let cleanVer = expectedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isStrictStableTripleVersion(cleanVer),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if (obj["is_prerelease"] as? Bool) == true {
            return nil
        }
        let manifestVer = ((obj["version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let voiceTag = ((obj["voice_tag"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedTag = "voice-v\(cleanVer)"
        guard manifestVer == cleanVer, voiceTag == expectedTag else {
            return nil
        }
        // Never truncate fractional JSON values or coerce booleans to integers.
        func exactInteger(_ value: Any?) -> Int? {
            if let number = value as? NSNumber {
                guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
                return Int(number.stringValue)
            }
            if let digits = value as? String, digits.utf8.allSatisfy({ (48...57).contains($0) }) {
                return Int(digits)
            }
            return nil
        }
        guard let buildNum = exactInteger(obj["build_number"]), buildNum > currentBuildNumber else {
            return nil
        }
        guard let assets = obj["assets"] as? [String: Any],
              let zipRec = assets["macos_app_zip"] as? [String: Any] else {
            return nil
        }
        let expectedZipName = "ARMux-Safe-\(cleanVer)-macos-app.zip"
        let zipName = ((zipRec["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let zipSize = exactInteger(zipRec["size_bytes"]) else { return nil }
        let zipSha = ((zipRec["sha256"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sigHex = ((obj["manifest_sig_ed25519"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normPubHex = publicKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard zipName == expectedZipName,
              zipSize >= 100_000,
              zipSize <= 250_000_000,
              zipSha.utf8.count == 64,
              zipSha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let pubKeyData = decodeStrictLowercaseHex(normPubHex, expectedByteCount: 32),
              let sigData = decodeStrictLowercaseHex(sigHex, expectedByteCount: 64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData) else {
            return nil
        }
        let signingPayload = buildCanonicalManifestSigningPayload(
            version: cleanVer,
            buildNumber: buildNum,
            voiceTag: expectedTag,
            zipName: expectedZipName,
            zipSizeBytes: zipSize,
            zipSha256: zipSha
        )
        guard pubKey.isValidSignature(sigData, for: signingPayload) else {
            return nil
        }
        return VerifiedUpdatePlan(
            version: cleanVer,
            buildNumber: buildNum,
            voiceTag: expectedTag,
            zipName: expectedZipName,
            zipSizeBytes: zipSize,
            zipSha256: zipSha,
            githubZipUrl: "\(githubDownloadBase)/\(expectedTag)/\(expectedZipName)",
            cnbZipUrl: "\(cnbDownloadBase)/\(expectedTag)/\(expectedZipName)",
            releasePageUrl: "https://github.com/xinna2001/armux/releases/tag/\(expectedTag)"
        )
    }

    private static func fetchUrlDataBounded(_ urlStr: String, timeoutSec: TimeInterval, acceptHeader: String? = nil) -> (status: Int, data: Data?) {
        guard let url = URL(string: urlStr) else { return (0, nil) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSec
        cfg.timeoutIntervalForResource = timeoutSec + 0.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let sess = URLSession(configuration: cfg)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
        req.setValue("ARMux-macOS/\(VoiceAppDelegate.appDisplayVersion)", forHTTPHeaderField: "User-Agent")
        if let accept = acceptHeader {
            req.setValue(accept, forHTTPHeaderField: "Accept")
        }
        let sem = DispatchSemaphore(value: 0)
        var outStatus = 0
        var outData: Data? = nil
        sess.dataTask(with: req) { data, resp, err in
            if err == nil, let http = resp as? HTTPURLResponse {
                outStatus = http.statusCode
                if let d = data, d.count <= 2_097_152 {
                    outData = d
                }
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.8)
        sess.finishTasksAndInvalidate()
        return (outStatus, outData)
    }

    func checkForUpdates(
        currentVersion: String,
        currentBuildNumber: Int,
        completion: @escaping (VerifiedUpdatePlan?, String?) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            var candidateVersion = ""

            // 1) Official GitHub Releases JSON API
            let ghResp = Self.fetchUrlDataBounded(Self.githubReleasesApiUrl, timeoutSec: 4.5, acceptHeader: "application/vnd.github+json")
            if ghResp.status == 200,
               let d = ghResp.data,
               let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
               let tagRx = try? NSRegularExpression(pattern: #"^voice-v(\d+\.\d+\.\d+)$"#) {
                for item in arr {
                    if (item["draft"] as? Bool) == true || (item["prerelease"] as? Bool) == true { continue }
                    let tag = ((item["tag_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let ns = tag as NSString
                    if let m = tagRx.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: ns.length)),
                       m.numberOfRanges >= 2 {
                        let ver = ns.substring(with: m.range(at: 1))
                        if candidateVersion.isEmpty || Self.compareSemver(ver, candidateVersion) > 0 {
                            candidateVersion = ver
                        }
                    }
                }
            }

            // 2) Automatic CNB Domestic Mirror HTML fallback when GitHub API is unreachable or rate-limited
            if candidateVersion.isEmpty {
                let cnbResp = Self.fetchUrlDataBounded(Self.cnbReleasesWebUrl, timeoutSec: 4.5)
                if cnbResp.status == 200,
                   let d = cnbResp.data,
                   let html = String(data: d, encoding: .utf8),
                   let rx = try? NSRegularExpression(pattern: #"voice-v(\d+\.\d+\.\d+)(?![0-9A-Za-z._-])"#) {
                    let ns = html as NSString
                    for m in rx.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 2 {
                        let ver = ns.substring(with: m.range(at: 1))
                        if candidateVersion.isEmpty || Self.compareSemver(ver, candidateVersion) > 0 {
                            candidateVersion = ver
                        }
                    }
                }
            }

            guard !candidateVersion.isEmpty else {
                DispatchQueue.main.async {
                    completion(nil, "暂无法连接更新源，请检查网络")
                }
                return
            }

            guard Self.compareSemver(candidateVersion, currentVersion) > 0 else {
                DispatchQueue.main.async {
                    completion(nil, nil)
                }
                return
            }

            // 3) Fetch & verify signed release-manifest.json (GitHub first -> CNB mirror fallback)
            let tag = "voice-v\(candidateVersion)"
            let manifestUrls = [
                "\(Self.githubDownloadBase)/\(tag)/release-manifest.json",
                "\(Self.cnbDownloadBase)/\(tag)/release-manifest.json"
            ]
            for mUrl in manifestUrls {
                let mResp = Self.fetchUrlDataBounded(mUrl, timeoutSec: 4.0, acceptHeader: "application/json")
                if mResp.status == 200,
                   let mData = mResp.data,
                   let verifiedPlan = Self.parseVerifiedManifest(
                       data: mData,
                       expectedVersion: candidateVersion,
                       currentBuildNumber: currentBuildNumber
                   ) {
                    DispatchQueue.main.async {
                        completion(verifiedPlan, nil)
                    }
                    return
                }
            }

            DispatchQueue.main.async {
                completion(nil, "新版本 v\(candidateVersion) 校验清单尚未同步完成，请稍后重试")
            }
        }
    }

    fileprivate static func runProcessChecked(_ executable: String, _ args: [String], envExtra: [String: String] = [:]) -> (status: Int32, stderrText: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if !envExtra.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in envExtra { env[k] = v }
            p.environment = env
        }
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let errStr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (p.terminationStatus, errStr)
    }

    private static func extractCodesignTeamIdentifier(_ bundlePath: String) -> String? {
        let info = runProcessChecked("/usr/bin/codesign", ["-dv", "--verbose=2", bundlePath])
        guard info.status == 0 else { return nil }
        for rawLine in info.stderrText.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("TeamIdentifier=") {
                let val = String(trimmed.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty && val.lowercased() != "not set" {
                    return val
                }
                return nil
            }
        }
        return nil
    }

    func downloadVerifyAndStageUpdate(
        plan: VerifiedUpdatePlan,
        stateRootDir: URL,
        onProgress: @escaping (String) -> Void,
        completion: @escaping (Result<(stageRoot: String, appBundle: String), Error>) -> Void
    ) {
        stateLock.lock()
        if downloadInFlight {
            stateLock.unlock()
            completion(.failure(UpdateError.alreadyInFlight))
            return
        }
        downloadInFlight = true
        stateLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                self?.stateLock.lock()
                self?.downloadInFlight = false
                self?.stateLock.unlock()
            }

            _ = RuntimeIpcDirectory.ensureOwned0700Directory(stateRootDir.path)
            let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10))
            let stageRoot = stateRootDir.appendingPathComponent("mac-update-\(ProcessInfo.processInfo.processIdentifier)-\(token)").path
            guard RuntimeIpcDirectory.ensureOwned0700Directory(stageRoot) else {
                DispatchQueue.main.async { completion(.failure(UpdateError.stagingDirectoryFailed)) }
                return
            }

            let failAndCleanup: (Error) -> Void = { err in
                try? FileManager.default.removeItem(atPath: stageRoot)
                DispatchQueue.main.async { completion(.failure(err)) }
            }

            let zipPath = "\(stageRoot)/\(plan.zipName)"
            DispatchQueue.main.async { onProgress("下载中…") }

            // Speed-guarded primary download from Official GitHub (>= 100 KB/s, connect <= 3s); automatic fallback to CNB mirror!
            let ghDl = Self.runProcessChecked(
                "/usr/bin/curl",
                ["-fL", "-sS", "--connect-timeout", "3", "--speed-time", "3", "--speed-limit", "102400", "--max-time", "300", plan.githubZipUrl, "-o", zipPath],
                envExtra: ["LC_ALL": "C"]
            )
            var downloadedOk = (ghDl.status == 0)
            if downloadedOk {
                let sz = (try? FileManager.default.attributesOfItem(atPath: zipPath)[.size] as? NSNumber)?.intValue ?? 0
                if sz != plan.zipSizeBytes { downloadedOk = false }
            }
            if !downloadedOk {
                try? FileManager.default.removeItem(atPath: zipPath)
                DispatchQueue.main.async { onProgress("国内源加速下载中…") }
                let cnbDl = Self.runProcessChecked(
                    "/usr/bin/curl",
                    ["-fL", "-sS", "--connect-timeout", "8", "--speed-time", "10", "--speed-limit", "16384", "--max-time", "300", plan.cnbZipUrl, "-o", zipPath],
                    envExtra: ["LC_ALL": "C"]
                )
                guard cnbDl.status == 0 else {
                    failAndCleanup(UpdateError.downloadFailed(cnbDl.stderrText.isEmpty ? "HTTP/网络异常" : cnbDl.stderrText))
                    return
                }
            }

            DispatchQueue.main.async { onProgress("校验 SHA-256…") }
            guard let zipData = try? Data(contentsOf: URL(fileURLWithPath: zipPath)) else {
                failAndCleanup(UpdateError.downloadFailed("无法读取已下载归档"))
                return
            }
            guard zipData.count == plan.zipSizeBytes else {
                failAndCleanup(UpdateError.sizeMismatch(expected: plan.zipSizeBytes, actual: zipData.count))
                return
            }
            let actualSha = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
            guard PhdvWireCodec.constantTimeEqual(actualSha, plan.zipSha256) else {
                failAndCleanup(UpdateError.digestMismatch(expected: plan.zipSha256, actual: actualSha))
                return
            }

            let unpackDir = "\(stageRoot)/unpacked"
            guard RuntimeIpcDirectory.ensureOwned0700Directory(unpackDir) else {
                failAndCleanup(UpdateError.stagingDirectoryFailed)
                return
            }
            let dittoRes = Self.runProcessChecked("/usr/bin/ditto", ["-x", "-k", zipPath, unpackDir])
            try? FileManager.default.removeItem(atPath: zipPath)
            guard dittoRes.status == 0 else {
                failAndCleanup(UpdateError.unpackOrStructureInvalid("ditto 解压失败"))
                return
            }

            let stagedApp = "\(unpackDir)/ARMux-Safe.app"
            var appSt = Darwin.stat()
            guard stagedApp.withCString({ Darwin.lstat($0, &appSt) }) == 0,
                  (appSt.st_mode & S_IFMT) == S_IFDIR,
                  (appSt.st_mode & S_IFMT) != S_IFLNK else {
                failAndCleanup(UpdateError.unpackOrStructureInvalid("缺少有效 ARMux-Safe.app 目录"))
                return
            }

            let plistPath = "\(stagedApp)/Contents/Info.plist"
            guard let plistData = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
                  let plistObj = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
                  (plistObj["CFBundleIdentifier"] as? String) == "com.pockethud.voice.macos",
                  let bStr = plistObj["CFBundleVersion"] as? String,
                  Int(bStr.trimmingCharacters(in: .whitespacesAndNewlines)) == plan.buildNumber else {
                failAndCleanup(UpdateError.unpackOrStructureInvalid("Info.plist 标识符或构建号不匹配"))
                return
            }

            for relBin in ["Contents/MacOS/ARMuxSafe", "Contents/MacOS/pockethud-voice-bridge"] {
                let bp = "\(stagedApp)/\(relBin)"
                var bst = Darwin.stat()
                guard bp.withCString({ Darwin.lstat($0, &bst) }) == 0,
                      (bst.st_mode & S_IFMT) == S_IFREG,
                      (bst.st_mode & S_IFMT) != S_IFLNK,
                      FileManager.default.isExecutableFile(atPath: bp) else {
                    failAndCleanup(UpdateError.unpackOrStructureInvalid("可执行文件缺失或非法链接: \(relBin)"))
                    return
                }
            }

            _ = Self.runProcessChecked("/usr/bin/xattr", ["-dr", "com.apple.quarantine", stagedApp])

            DispatchQueue.main.async { onProgress("签名与双自检…") }
            let csRes = Self.runProcessChecked("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp])
            guard csRes.status == 0 else {
                failAndCleanup(UpdateError.signatureVerificationFailed(csRes.stderrText))
                return
            }
            // Enforce TeamIdentifier continuity whenever the currently installed app is Developer-ID signed
            let currentAppPath = Bundle.main.bundleURL.standardizedFileURL.path
            if currentAppPath.hasSuffix(".app"),
               let currentTeamId = Self.extractCodesignTeamIdentifier(currentAppPath) {
                let stagedTeamId = Self.extractCodesignTeamIdentifier(stagedApp)
                guard stagedTeamId == currentTeamId else {
                    failAndCleanup(UpdateError.signatureVerificationFailed("发布者团队签名不匹配"))
                    return
                }
            }

            let brgTest = Self.runProcessChecked("\(stagedApp)/Contents/MacOS/pockethud-voice-bridge", ["--self-test"])
            guard brgTest.status == 0 else {
                failAndCleanup(UpdateError.selfTestFailed("pockethud-voice-bridge --self-test 退出码 \(brgTest.status)"))
                return
            }
            let appTest = Self.runProcessChecked("\(stagedApp)/Contents/MacOS/ARMuxSafe", ["--self-test"])
            guard appTest.status == 0 else {
                failAndCleanup(UpdateError.selfTestFailed("ARMuxSafe --self-test 退出码 \(appTest.status)"))
                return
            }

            DispatchQueue.main.async {
                completion(.success((stageRoot: stageRoot, appBundle: stagedApp)))
            }
        }
    }
}

// MARK: - Ultra-Minimalist Corporate Window (Bottom-Unified Update Capsule + In-App One-Click Update + Privacy Lock Guard)

final class BottomUpdateCapsuleControl: NSView {
    var onClick: (() -> Void)?
    private(set) var isInteractive: Bool = false
    private var isHovered: Bool = false
    private var trackingRef: NSTrackingArea?

    private let iconView: NSImageView = {
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let textLabel: NSTextField = {
        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .semibold)
        lbl.lineBreakMode = .byTruncatingTail
        lbl.alignment = .center
        lbl.translatesAutoresizingMaskIntoConstraints = false
        return lbl
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13.0
        layer?.borderWidth = 1.0

        let stack = NSStackView(views: [iconView, textLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26.0),
            iconView.widthAnchor.constraint(equalToConstant: 13.5),
            iconView.heightAnchor.constraint(equalToConstant: 13.5),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12.0),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12.0),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        refreshLayerColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, symbolImage: NSImage?, interactive: Bool, tooltip: String?) {
        let cyanText = NSColor(calibratedRed: 0.56, green: 0.88, blue: 1.0, alpha: 1.0)
        textLabel.stringValue = text
        textLabel.textColor = cyanText
        if let img = symbolImage {
            iconView.image = img
            iconView.contentTintColor = cyanText
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }
        isInteractive = interactive
        if !interactive { isHovered = false }
        self.toolTip = tooltip
        window?.invalidateCursorRects(for: self)
        refreshLayerColors()
    }

    private func refreshLayerColors() {
        let bgAlpha: CGFloat = isInteractive ? (isHovered ? 0.24 : 0.14) : 0.16
        let borderAlpha: CGFloat = isInteractive ? (isHovered ? 0.68 : 0.44) : 0.36
        layer?.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: bgAlpha).cgColor
        layer?.borderColor = NSColor(calibratedRed: 0.28, green: 0.78, blue: 0.99, alpha: borderAlpha).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingRef { removeTrackingArea(t) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        isHovered = true
        refreshLayerColors()
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            refreshLayerColors()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return super.hitTest(point) != nil ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return isInteractive
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return }
        layer?.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.32).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive else { return }
        let pt = convert(event.locationInWindow, from: nil)
        refreshLayerColors()
        if bounds.contains(pt) {
            onClick?()
        }
    }
}

final class VoiceAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static var appDisplayVersion: String {
        if let dv = Bundle.main.infoDictionary?["ARMuxDisplayVersion"] as? String {
            let clean = dv.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        }
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let clean = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        }
        return "1.8.6"
    }

    static var appBuildNumber: Int {
        if let bStr = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           let parsed = Int(bStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            return parsed
        }
        return 10806900
    }

    private static let menuBarIdleImage: NSImage = buildMenuBarBrandImage(connected: false)
    private static let menuBarConnectedImage: NSImage = buildMenuBarBrandImage(connected: true)

    static func makeMenuBarBrandImage(connected: Bool) -> NSImage {
        return connected ? menuBarConnectedImage : menuBarIdleImage
    }

    private static func buildMenuBarBrandImage(connected: Bool) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let fg = NSColor.black.cgColor
            ctx.setStrokeColor(fg)
            ctx.setFillColor(fg)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // 1. Left leg + Apex + Upper-Right leg (stops cleanly above wing for over-under negative-space break)
            ctx.setLineWidth(2.0)
            let archUpper = CGMutablePath()
            archUpper.move(to: CGPoint(x: 3.8, y: 2.8))
            archUpper.addQuadCurve(to: CGPoint(x: 9.4, y: 15.5), control: CGPoint(x: 7.5, y: 15.5))
            archUpper.addQuadCurve(to: CGPoint(x: 12.0, y: 11.2), control: CGPoint(x: 10.8, y: 15.5))
            ctx.addPath(archUpper)
            ctx.strokePath()

            // 2. Lower-Right leg (resumes cleanly below wing)
            let archLower = CGMutablePath()
            archLower.move(to: CGPoint(x: 13.9, y: 5.2))
            archLower.addLine(to: CGPoint(x: 14.8, y: 2.8))
            ctx.addPath(archLower)
            ctx.strokePath()

            // 3. Right-sweeping wing (tucked behind left leg, passing proudly over right leg)
            ctx.setLineWidth(2.0)
            let wingMain = CGMutablePath()
            wingMain.move(to: CGPoint(x: 7.7, y: 7.0))
            wingMain.addQuadCurve(to: CGPoint(x: 16.7, y: 8.4), control: CGPoint(x: 12.2, y: 8.6))
            ctx.addPath(wingMain)
            ctx.strokePath()

            // 4. Subtle left tail peeking out behind left leg
            ctx.setLineWidth(1.85)
            let wingTail = CGMutablePath()
            wingTail.move(to: CGPoint(x: 1.6, y: 5.2))
            wingTail.addLine(to: CGPoint(x: 2.6, y: 5.7))
            ctx.addPath(wingTail)
            ctx.strokePath()

            // 5. Status indicator dot at top-right (19.0, 13.8): solid = connected, hollow ring = idle
            if connected {
                let r: CGFloat = 2.05
                ctx.fillEllipse(in: CGRect(x: 19.0 - r, y: 13.8 - r, width: r * 2.0, height: r * 2.0))
            } else {
                let r: CGFloat = 1.8
                ctx.setLineWidth(1.25)
                ctx.strokeEllipse(in: CGRect(x: 19.0 - r, y: 13.8 - r, width: r * 2.0, height: r * 2.0))
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    private static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .medium) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let styled = base.withSymbolConfiguration(cfg) ?? base
        styled.isTemplate = true
        return styled
    }

    private let store = VoiceConfigStore()
    private let supervisor = VoiceBridgeSupervisor()
    private let videoServer = IntranetH264DesktopServer()
    private lazy var backlight = MacBacklightController(persistenceFile: store.savedBrightnessFile)
    private let privacyShield = LocalPrivacyShield()
    private let brightnessBlocker = BrightnessKeyBlocker()
    private let lockController = MacSessionLockController()
    private let caffeinate = CaffeinateSupervisor()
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
    private var lastEndedVideoClientId: UUID? = nil
    private var lastObservedVideoClientId: UUID? = nil
    private var sessionOwnership = CrossChannelSessionOwnershipTracker()
    private var sessionEndingCooldownUntil: CFAbsoluteTime = 0
    private var lockSequenceId: UInt64 = 0
    private var lockSequenceStartUptime: TimeInterval = 0
    private var didMidSequenceLockRetry: Bool = false
    private var awaitingLockConfirmation: Bool = false
    private var awaitingLockForceRequired: Bool = false
    private var lastLockRetryUptime: TimeInterval = 0
    private var wasConnected: Bool = false
    private var wasScreenLocked: Bool = false
    private var manualRevealOverride: Bool = false
    private var pendingAutoRelockUptime: TimeInterval? = nil
    private var pendingAutoRelockHardCapUptime: TimeInterval? = nil
    private var pendingBrightnessRestoreUptime: TimeInterval? = nil
    private var lastExplicitLockTime: CFAbsoluteTime = 0
    private var lastAutoBridgeHealTime: CFAbsoluteTime = 0
    private var didPerformShutdownCleanup: Bool = false
    private var pendingAppTerminateReply: Bool = false
    private var pendingSignalExitAfterLock: Bool = false
    private var pendingRelaunchBundlePath: String? = nil
    private var terminationWatchTimer: Timer? = nil
    private var lastDisconnectReason: String = ""
    private var lastDisconnectReasonKey: String = ""
    private var isSkydiveVoiceActive: Bool = false
    private var isQueryingSkydiveState: Bool = false
    private var lastSkydiveStatePollUptime: TimeInterval = 0

    private var statusItem: NSStatusItem!
    private var settingsMenu: NSMenu!
    private var showPanelItem: NSMenuItem!
    private var switchNetItem: NSMenuItem!
    private var scPermItem: NSMenuItem!
    private var axPermItem: NSMenuItem!
    private var permSeparatorItem: NSMenuItem!
    private var autoBlackoutItem: NSMenuItem!
    private var autoRelockItem: NSMenuItem!
    private var updateMenuItem: NSMenuItem!

    private var window: NSWindow!
    private var titlebarGearBtn: NSButton!
    private var hintLabel: NSTextField!
    private var codeLabel: NSTextField!
    private var copyAppCodeButton: NSButton!
    private var statusIconView: NSImageView!
    private var statusLabel: NSTextField!
    private var statusStack: NSStackView!
    private var bottomUpdateCapsule: BottomUpdateCapsuleControl!
    private var bottomStatusHasPriorityMessage: Bool = false
    private var fastPollTimer: Timer?
    private var periodicUpdateTimer: Timer?
    private var uiRefreshTicks: Int = 0

    private let macUpdater = MacInAppUpdater()
    private var pendingMacUpdatePlan: MacInAppUpdater.VerifiedUpdatePlan? = nil
    private var isApplyingMacUpdate: Bool = false
    private var macUpdateProgressText: String = ""
    private var transientStatusBannerText: String = ""
    private var transientStatusBannerUntil: CFAbsoluteTime = 0

    private var hadExistingConfigAtLaunch: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        hadExistingConfigAtLaunch = FileManager.default.fileExists(atPath: store.file.path)
        config = store.loadOrCreate()
        wasScreenLocked = MacSessionLockController.isScreenLocked()
        setupMenus()
        setupMinimalWindow()
        setupTerminationSignalGuards()
        registerWakeAndDisplayObservers()

        brightnessBlocker.onSwallowBrightnessKey = { [weak self] in
            self?.backlight.enforceZeroDuringActiveSession()
        }
        privacyShield.onRetryLockRequested = { [weak self] in
            self?.retryLockNowFromEmergencyShield()
        }
        privacyShield.onLocalManualDismissRequested = { [weak self] in
            self?.confirmLocalManualRecoveryAndUnshield()
        }
        videoServer.onClientBecameActive = { [weak self] newClientId in
            guard let self = self else { return }
            if newClientId != self.lastEndedVideoClientId {
                self.sessionEndingCooldownUntil = 0
                self.lastExplicitLockTime = 0
            }
            self.lastObservedVideoClientId = newClientId
            if let vidSnap = self.videoServer.activeClientSnapshot() {
                let vSnap = self.supervisor.readSessionSnapshot()
                let vidTok = self.videoServer.activeClientSessionToken(forOrigin: vidSnap.id)
                self.sessionOwnership.observeBridgePid(vSnap.bridgePid)
                self.sessionOwnership.observeActiveVideo(
                    id: vidSnap.id,
                    peerIp: vidSnap.peerIp,
                    attachedUptime: vidSnap.attachedUptime,
                    currentVoiceSessionId: vSnap.sessionId,
                    currentVoiceConnected: vSnap.connected,
                    currentVoicePeerIp: vSnap.peerIp,
                    sessionToken: vidTok,
                    currentVoiceSessionToken: vSnap.clientSessionToken
                )
            }
            self.pollSessionEventsAndStatus()
        }
        videoServer.onClientSessionTokenUpdated = { [weak self] origin, token in
            guard let self = self else { return }
            if let vidSnap = self.videoServer.activeClientSnapshot(), vidSnap.id == origin {
                let vSnap = self.supervisor.readSessionSnapshot()
                self.sessionOwnership.observeBridgePid(vSnap.bridgePid)
                self.sessionOwnership.observeActiveVideo(
                    id: vidSnap.id,
                    peerIp: vidSnap.peerIp,
                    attachedUptime: vidSnap.attachedUptime,
                    currentVoiceSessionId: vSnap.sessionId,
                    currentVoiceConnected: vSnap.connected,
                    currentVoicePeerIp: vSnap.peerIp,
                    sessionToken: token,
                    currentVoiceSessionToken: vSnap.clientSessionToken
                )
            }
        }
        videoServer.onExplicitEndSession = { [weak self] origin, reason in
            guard let self = self else { return }
            let vidTok = self.videoServer.activeClientSessionToken(forOrigin: origin)
            let dedupKey = !vidTok.isEmpty ? "tok:\(vidTok)" : "vid:\(origin.uuidString)"
            if self.lastDisconnectReasonKey != dedupKey || self.lastDisconnectReason.isEmpty || self.lastDisconnectReason == "VIDEO_END_SESSION" {
                self.lastDisconnectReasonKey = dedupKey
                self.lastDisconnectReason = reason
            }
            self.executeImmediateEndSessionLock(videoOrigin: origin)
        }
        videoServer.onWakeAiRequested = { [weak self] in
            guard let self = self, !MacSessionLockController.isScreenLocked() else { return }
            self.requestAudioIsolationSerial(isolated: true)
            // Do NOT broadcast unconfirmed `active=true` before Skydive actually wakes; let `scheduleSkydiveStateReconcile()` confirm via AX!
            self.skydiveController.wakeVoice(allowFallbackShortcut: true)
            self.scheduleSkydiveStateReconcile()
        }
        videoServer.onStopAiRequested = { [weak self] in
            guard let self = self, !MacSessionLockController.isScreenLocked() else { return }
            self.applySkydiveSessionActiveState(false)
            self.skydiveController.sleepVoice()
            self.scheduleSkydiveStateReconcile()
        }

        caffeinate.setEnabled(config.isKeepAwakeEnabled)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        reconcilePostUpgradePermissionsIfNeeded()
        startAllServices()
        writeAppStatusSnapshot()
        refreshFullUiStatus()
        showWindow()

        fastPollTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.pollSessionEventsAndStatus()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.triggerMacUpdateCheck(userInitiated: false)
        }
        periodicUpdateTimer = Timer.scheduledTimer(withTimeInterval: 1800.0, repeats: true) { [weak self] _ in
            self?.triggerMacUpdateCheck(userInitiated: false)
        }
    }

    private func registerWakeAndDisplayObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreensOrWakeChanged(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreensOrWakeChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreensOrWakeChanged(_ notification: Notification) {
        reconcileDisplayPrivacyAndBrightnessOnMain()
        // Built-in Apple Silicon panel often marks CGDisplayIsActive ~200-350ms after lid-open/wake
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
            self?.reconcileDisplayPrivacyAndBrightnessOnMain()
        }
    }

    private func reconcileDisplayPrivacyAndBrightnessOnMain() {
        guard !didPerformShutdownCleanup else { return }
        let lockedNow = MacSessionLockController.isScreenLocked()
        let activeSessionOrGrace = wasConnected || videoServer.hasActiveClient || (pendingAutoRelockUptime != nil)

        if activeSessionOrGrace {
            privacyShield.show(interactiveLockRetry: false)
            brightnessBlocker.setEnforced(true)
            backlight.enforceZeroDuringActiveSession()
            return
        }

        if awaitingLockConfirmation {
            if lockedNow || (!awaitingLockForceRequired && !config.isAutoLockOnDisconnectEnabled) {
                awaitingLockConfirmation = false
                awaitingLockForceRequired = false
                lastLockRetryUptime = 0
                brightnessBlocker.setEnforced(false)
                privacyShield.hide()
                backlight.restoreOriginal()
            } else {
                // Keep newly woken/attached displays covered in black until lock is confirmed!
                privacyShield.show(interactiveLockRetry: privacyShield.isInteractiveRetryMode)
                lockController.lockScreenImmediateOnly()
                if privacyShield.isInteractiveRetryMode {
                    backlight.completePendingWakeRestoreIfNeeded()
                }
            }
            return
        }

        if pendingBrightnessRestoreUptime == nil {
            backlight.completePendingWakeRestoreIfNeeded()
        }
    }

    private func computeCurrentLockStateTag(lockedNow: Bool) -> String {
        if lockedNow {
            return "LOCK_STATE:LOCKED"
        }
        let autoLockOn = config?.isAutoLockOnDisconnectEnabled ?? true
        if awaitingLockConfirmation || (pendingAutoRelockUptime != nil && autoLockOn) {
            return "LOCK_STATE:PENDING"
        }
        if !autoLockOn && !awaitingLockForceRequired {
            return "LOCK_STATE:DISABLED"
        }
        return "LOCK_STATE:UNLOCKED"
    }

    private func writeAppStatusSnapshot(terminating: Bool = false, running: Bool = true) {
        let lockedNow = MacSessionLockController.isScreenLocked()
        let snap = supervisor.readSessionSnapshot()
        let vidActive = videoServer.hasActiveClient
        let voiceActive = snap.connected && supervisor.currentBridgePid > 0 && (snap.bridgePid == 0 || snap.bridgePid == supervisor.currentBridgePid)
        let activeClientAny = wasConnected || vidActive || voiceActive
        let graceActive = (pendingAutoRelockUptime != nil || pendingBrightnessRestoreUptime != nil) && !lockedNow
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let execPath = (Bundle.main.executableURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ARMuxSafe")).standardizedFileURL.path
        let inEndingWindow = CFAbsoluteTimeGetCurrent() < sessionEndingCooldownUntil
        let payload: [String: Any] = [
            "running": running,
            "terminating": terminating || pendingAppTerminateReply || pendingSignalExitAfterLock,
            "session_ending": inEndingWindow,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "owner_uid": Int(Darwin.getuid()),
            "bundle_path": bundlePath,
            "executable_path": execPath,
            "bridge_pid": Int(supervisor.currentBridgePid),
            "has_active_client": activeClientAny,
            "video_connected": vidActive,
            "voice_connected": voiceActive,
            "disconnect_grace_active": graceActive,
            "awaiting_lock_confirmation": awaitingLockConfirmation,
            "screen_locked": lockedNow,
            "auto_lock_enabled": config?.isAutoLockOnDisconnectEnabled ?? true,
            "lock_state": computeCurrentLockStateTag(lockedNow: lockedNow),
            "last_disconnect_reason": lastDisconnectReason,
            "ts": Int(Date().timeIntervalSince1970)
        ]
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(supervisor.runDir)
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            _ = RuntimeIpcDirectory.writeOwnedAtomic0600(path: supervisor.appStatusFile, data: data)
        }
    }

    private func confirmLocalManualRecoveryAndUnshield() {
        awaitingLockConfirmation = false
        awaitingLockForceRequired = false
        lastLockRetryUptime = 0
        lockSequenceId &+= 1
        brightnessBlocker.setEnforced(false)
        privacyShield.hide()
        backlight.restoreOriginal()
        writeAppStatusSnapshot()
        completeDeferredTerminationIfReady()
    }

    private func ensureTerminationLockWatchRunning() {
        if !awaitingLockConfirmation || lastLockRetryUptime <= 0 {
            lockAndIlluminateLockScreen(forceLock: awaitingLockForceRequired)
        }
        guard terminationWatchTimer == nil else { return }
        terminationWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.completeDeferredTerminationIfReady()
        }
    }

    private func completeDeferredTerminationIfReady() {
        guard pendingAppTerminateReply || pendingSignalExitAfterLock || pendingRelaunchBundlePath != nil else {
            return
        }
        let lockedNow = MacSessionLockController.isScreenLocked()
        let lockAllowedToClear = lockedNow || !awaitingLockConfirmation || (!awaitingLockForceRequired && !(config?.isAutoLockOnDisconnectEnabled ?? true))
        guard lockAllowedToClear else {
            writeAppStatusSnapshot(terminating: pendingAppTerminateReply || pendingSignalExitAfterLock, running: true)
            return
        }
        terminationWatchTimer?.invalidate()
        terminationWatchTimer = nil
        awaitingLockConfirmation = false
        awaitingLockForceRequired = false
        lastLockRetryUptime = 0
        performGracefulShutdownAndCleanup()
        writeAppStatusSnapshot(terminating: true, running: false)

        if let relaunchPath = pendingRelaunchBundlePath {
            pendingRelaunchBundlePath = nil
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "sleep 0.30; /usr/bin/open -n -- \"$1\"", "armux-relaunch", relaunchPath]
            try? proc.run()
        }
        if pendingAppTerminateReply {
            pendingAppTerminateReply = false
            NSApp.reply(toApplicationShouldTerminate: true)
        } else if pendingSignalExitAfterLock {
            pendingSignalExitAfterLock = false
            exit(0)
        }
    }

    private func performGracefulShutdownAndCleanup() {
        guard !didPerformShutdownCleanup else { return }
        let lockedNow = MacSessionLockController.isScreenLocked()
        let mustConfirmLock = (wasConnected || videoServer.hasActiveClient || pendingAutoRelockUptime != nil || awaitingLockConfirmation || awaitingLockForceRequired)
            && (config.isAutoLockOnDisconnectEnabled || awaitingLockForceRequired)
            && !lockedNow

        fastPollTimer?.invalidate()
        fastPollTimer = nil
        periodicUpdateTimer?.invalidate()
        periodicUpdateTimer = nil
        videoServer.stop()
        caffeinate.stop()
        supervisor.shutdownPermanently()
        _ = supervisor.runAudioFlag("--restore-audio")

        if mustConfirmLock {
            // NEVER lift LocalPrivacyShield or expose unshielded brightness before macOS confirms screen lock!
            // Unify controlled quit with lockAndIlluminateLockScreen -> pollUntilLockedThenIlluminate so retries & emergency recovery UI engage!
            wasConnected = false
            pendingAutoRelockUptime = nil
            pendingAutoRelockHardCapUptime = nil
            if !awaitingLockConfirmation || lastLockRetryUptime <= 0 {
                lockAndIlluminateLockScreen(forceLock: awaitingLockForceRequired)
            } else {
                if !privacyShield.visible {
                    privacyShield.show(interactiveLockRetry: !backlight.isDimmedByApp)
                }
                lockController.lockScreenImmediateOnly()
            }
            return
        }

        didPerformShutdownCleanup = true
        awaitingLockConfirmation = false
        awaitingLockForceRequired = false
        lastLockRetryUptime = 0
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        brightnessBlocker.stop()
        privacyShield.hide()
        backlight.restoreOriginal()
    }

    private func handleSignalControlledExit() {
        let lockedNow = MacSessionLockController.isScreenLocked()
        let needsLock = (wasConnected || videoServer.hasActiveClient || pendingAutoRelockUptime != nil || awaitingLockConfirmation || awaitingLockForceRequired)
            && (config.isAutoLockOnDisconnectEnabled || awaitingLockForceRequired)
        if videoServer.hasActiveClient {
            let tag = lockedNow ? "LOCK_STATE:LOCKED" : (needsLock ? "LOCK_STATE:PENDING" : "LOCK_STATE:DISABLED")
            videoServer.sendClosingLockStateIfActive(tag)
        }
        performGracefulShutdownAndCleanup()
        if didPerformShutdownCleanup {
            writeAppStatusSnapshot(terminating: true, running: false)
            exit(0)
        }
        pendingSignalExitAfterLock = true
        writeAppStatusSnapshot(terminating: true, running: true)
        ensureTerminationLockWatchRunning()
    }

    private func setupTerminationSignalGuards() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.handleSignalControlledExit()
        }
        termSrc.resume()
        sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.handleSignalControlledExit()
        }
        intSrc.resume()
        sigIntSource = intSrc
    }

    private func startAllServices() {
        let keepIso = wasConnected || videoServer.hasActiveClient
        supervisor.startBridge(config: config, preserveIsolation: keepIso)
        videoServer.start(config: config, runDir: supervisor.runDir)
    }

    func windowWillClose(_ notification: Notification) {
        refreshDynamicMenuVisibility()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let lockedNow = MacSessionLockController.isScreenLocked()
        let needsLock = (wasConnected || videoServer.hasActiveClient || pendingAutoRelockUptime != nil || awaitingLockConfirmation || awaitingLockForceRequired)
            && (config.isAutoLockOnDisconnectEnabled || awaitingLockForceRequired)
        if videoServer.hasActiveClient {
            let tag = lockedNow ? "LOCK_STATE:LOCKED" : (needsLock ? "LOCK_STATE:PENDING" : "LOCK_STATE:DISABLED")
            videoServer.sendClosingLockStateIfActive(tag)
        }
        performGracefulShutdownAndCleanup()
        if didPerformShutdownCleanup {
            writeAppStatusSnapshot(terminating: true, running: false)
            if let relaunchPath = pendingRelaunchBundlePath {
                pendingRelaunchBundlePath = nil
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = ["-c", "sleep 0.30; /usr/bin/open -n -- \"$1\"", "armux-relaunch", relaunchPath]
                try? proc.run()
            }
            return .terminateNow
        }
        pendingAppTerminateReply = true
        writeAppStatusSnapshot(terminating: true, running: true)
        ensureTerminationLockWatchRunning()
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        performGracefulShutdownAndCleanup()
        writeAppStatusSnapshot(terminating: true, running: false)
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

    private func retryLockNowFromEmergencyShield() {
        guard !wasConnected, !videoServer.hasActiveClient else { return }
        if MacSessionLockController.isScreenLocked() || (!awaitingLockForceRequired && !config.isAutoLockOnDisconnectEnabled) {
            awaitingLockConfirmation = false
            awaitingLockForceRequired = false
            brightnessBlocker.setEnforced(false)
            privacyShield.hide()
            backlight.restoreOriginal()
            return
        }
        lastLockRetryUptime = ProcessInfo.processInfo.systemUptime
        lockController.wakeDisplayForLockScreenConfirmation()
        lockController.lockScreenImmediateOnly()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self, self.awaitingLockConfirmation, !self.wasConnected, !self.videoServer.hasActiveClient else { return }
            if MacSessionLockController.isScreenLocked() {
                self.awaitingLockConfirmation = false
                self.awaitingLockForceRequired = false
                self.brightnessBlocker.setEnforced(false)
                self.privacyShield.hide()
                self.backlight.restoreOriginal()
            }
        }
    }

    /// Locks macOS immediately while physical screen is covered by `LocalPrivacyShield` (0.0 brightness so unlocked desktop never flashes).
    /// Separates backlight restoration from shield dismissal: if `SACLockScreenImmediate` takes `> 1.0s`, hardware brightness is restored
    /// *behind* the opaque black shield (with emergency retry UI + 5x Esc), and `privacyShield.hide()` is ONLY called once `isScreenLocked() == true`!
    private func lockAndIlluminateLockScreen(forceLock: Bool = false) {
        lockSequenceId &+= 1
        let mySeq = lockSequenceId
        let nowUp = ProcessInfo.processInfo.systemUptime
        awaitingLockConfirmation = true
        awaitingLockForceRequired = forceLock
        lockSequenceStartUptime = nowUp
        didMidSequenceLockRetry = false
        lastLockRetryUptime = nowUp

        if !MacSessionLockController.isScreenLocked() {
            privacyShield.show(interactiveLockRetry: false)
            brightnessBlocker.setEnforced(true)
        }
        lockController.lockScreenImmediateOnly()
        writeAppStatusSnapshot()
        pollUntilLockedThenIlluminate(seq: mySeq, attempt: 0)
    }

    private func pollUntilLockedThenIlluminate(seq: UInt64, attempt: Int) {
        guard seq == lockSequenceId, !wasConnected, !videoServer.hasActiveClient else { return }

        if MacSessionLockController.isScreenLocked() {
            awaitingLockConfirmation = false
            awaitingLockForceRequired = false
            lockSequenceStartUptime = 0
            didMidSequenceLockRetry = false
            lastLockRetryUptime = 0
            brightnessBlocker.setEnforced(false)
            lockController.wakeDisplayForLockScreenConfirmation()
            privacyShield.hide()
            backlight.restoreOriginal()
            completeDeferredTerminationIfReady()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self = self, self.lockSequenceId == seq, !self.wasConnected, !self.videoServer.hasActiveClient else { return }
                self.backlight.restoreOriginal()
            }
            return
        }

        if !awaitingLockForceRequired && !config.isAutoLockOnDisconnectEnabled {
            awaitingLockConfirmation = false
            lockSequenceStartUptime = 0
            didMidSequenceLockRetry = false
            lastLockRetryUptime = 0
            brightnessBlocker.setEnforced(false)
            privacyShield.hide()
            backlight.restoreOriginal()
            completeDeferredTerminationIfReady()
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let seqElapsed = (lockSequenceStartUptime > 0) ? (nowUptime - lockSequenceStartUptime) : 0

        if !didMidSequenceLockRetry && (attempt == 8 || (lockSequenceStartUptime > 0 && seqElapsed >= 0.36)) {
            didMidSequenceLockRetry = true
            lastLockRetryUptime = nowUptime
            lockController.lockScreenImmediateOnly()
        }

        if attempt >= 22 || (lockSequenceStartUptime > 0 && seqElapsed >= 1.0) {
            // > 1.0s monotonic uptime without lock confirmation (even under locked-host timer coalescing):
            // restore hardware brightness BEHIND the opaque black LocalPrivacyShield, expose emergency retry UI / 5x Esc,
            // and retry SACLockScreenImmediate every 1.5s — NEVER dismiss shield while unlocked!
            brightnessBlocker.setEnforced(false)
            privacyShield.show(interactiveLockRetry: true)
            if attempt == 22 || backlight.isDimmedByApp {
                lockController.wakeDisplayForLockScreenConfirmation()
                backlight.restoreOriginal()
            }
            if (nowUptime - lastLockRetryUptime) >= 1.5 {
                lastLockRetryUptime = nowUptime
                lockController.lockScreenImmediateOnly()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.pollUntilLockedThenIlluminate(seq: seq, attempt: attempt + 1)
            }
            return
        }

        privacyShield.show(interactiveLockRetry: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            self?.pollUntilLockedThenIlluminate(seq: seq, attempt: attempt + 1)
        }
    }

    private func applySkydiveSessionActiveState(_ active: Bool) {
        let effective = MacSessionLockController.isScreenLocked() ? false : active
        isSkydiveVoiceActive = effective
        videoServer.updateAiSessionActive(effective)
        supervisor.writeSkydiveStateMeta(active: effective)
    }

    private func scheduleSkydiveStateReconcile() {
        for delay in [0.35, 0.90, 1.80] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                let nowUp = ProcessInfo.processInfo.systemUptime
                self.pollSkydiveActiveStateIfNeeded(
                    activeSession: self.wasConnected,
                    lockedNow: MacSessionLockController.isScreenLocked(),
                    nowUptime: nowUp,
                    force: true
                )
            }
        }
    }

    private func pollSkydiveActiveStateIfNeeded(activeSession: Bool, lockedNow: Bool, nowUptime: TimeInterval, force: Bool = false) {
        if !activeSession || lockedNow {
            if isSkydiveVoiceActive {
                applySkydiveSessionActiveState(false)
            }
            return
        }
        guard !isQueryingSkydiveState else { return }
        let minInterval: TimeInterval = force ? 0.12 : 0.48
        guard nowUptime - lastSkydiveStatePollUptime >= minInterval else { return }
        lastSkydiveStatePollUptime = nowUptime
        isQueryingSkydiveState = true
        skydiveController.queryVoiceSessionActive { [weak self] liveActive in
            guard let self = self else { return }
            self.isQueryingSkydiveState = false
            guard self.wasConnected && !MacSessionLockController.isScreenLocked() else {
                if self.isSkydiveVoiceActive {
                    self.applySkydiveSessionActiveState(false)
                }
                return
            }
            // Tri-state: `nil` means AX untrusted or Skydive menu still initializing -> keep current state untouched!
            guard let confirmedActive = liveActive else { return }
            if confirmedActive != self.isSkydiveVoiceActive {
                self.applySkydiveSessionActiveState(confirmedActive)
            } else {
                self.videoServer.updateAiSessionActive(confirmedActive)
                self.supervisor.writeSkydiveStateMeta(active: confirmedActive)
            }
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
        let nowUptime = ProcessInfo.processInfo.systemUptime

        // Clear sessionEndingCooldownUntil immediately whenever a brand-new VideoClientConn.identity (!= lastEndedVideoClientId) becomes active!
        let activeVidSnap = videoServer.activeClientSnapshot()
        let activeVidToken = activeVidSnap.map { videoServer.activeClientSessionToken(forOrigin: $0.id) } ?? ""
        if let vidSnap = activeVidSnap {
            if vidSnap.id != lastEndedVideoClientId && vidSnap.id != lastObservedVideoClientId {
                lastObservedVideoClientId = vidSnap.id
                sessionEndingCooldownUntil = 0
                lastExplicitLockTime = 0
            }
        } else {
            lastObservedVideoClientId = nil
        }

        if snapMatchesLiveBridge {
            sessionOwnership.observeBridgePid(snap.bridgePid > 0 ? snap.bridgePid : liveBridgePid)
            if let vidSnap = activeVidSnap {
                sessionOwnership.observeActiveVideo(
                    id: vidSnap.id,
                    peerIp: vidSnap.peerIp,
                    attachedUptime: vidSnap.attachedUptime,
                    currentVoiceSessionId: snap.sessionId,
                    currentVoiceConnected: snap.connected,
                    currentVoicePeerIp: snap.peerIp,
                    sessionToken: activeVidToken,
                    currentVoiceSessionToken: snap.clientSessionToken
                )
            }
            if snap.sessionId > 0 {
                sessionOwnership.observeVoiceSession(
                    sessionId: snap.sessionId,
                    connected: snap.connected,
                    peerIp: snap.peerIp,
                    nowUptime: nowUptime,
                    activeVideo: activeVidSnap,
                    sessionToken: snap.clientSessionToken,
                    activeVideoSessionToken: activeVidToken
                )
            }
        }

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
        let activeNow = !inEndingCooldown && (voiceConnectedValid || activeVidSnap != nil)
        let lockedNow = MacSessionLockController.isScreenLocked()

        var explicitEndRequested = false
        if snapMatchesLiveBridge {
            for ev in snap.events where ev.seq > lastHandledCmdSeq {
                lastHandledCmdSeq = ev.seq
                if ev.sessionId > 0 {
                    let evTok = !ev.clientSessionToken.isEmpty
                        ? ev.clientSessionToken
                        : ((snap.sessionId == ev.sessionId) ? snap.clientSessionToken : "")
                    sessionOwnership.observeVoiceSession(
                        sessionId: ev.sessionId,
                        connected: snap.connected && snap.sessionId == ev.sessionId,
                        peerIp: ev.peerIp,
                        nowUptime: nowUptime,
                        activeVideo: activeVidSnap,
                        sessionToken: evTok,
                        activeVideoSessionToken: activeVidToken
                    )
                }
                switch ev.cmd {
                case "CLIENT_SESS_BOUND":
                    break
                case "TOGGLE_MAC_BLACKOUT":
                    // Privacy hard-lock: while connected, NEVER allow un-dimming the unlocked Mac screen!
                    backlight.enforceZeroDuringActiveSession()
                    manualRevealOverride = false
                case "LOCK_MAC_NOW":
                    let voicePerm = sessionOwnership.evaluateVoiceTerminationOwnership(
                        voiceSessionId: ev.sessionId,
                        eventPeerIp: ev.peerIp,
                        currentVoiceConnected: snap.connected,
                        currentVoiceSessionId: snap.sessionId,
                        activeVideo: activeVidSnap
                    )
                    if voicePerm.allowLockMac {
                        executeImmediateEndSessionLock(voiceSessionOrigin: ev.sessionId, forceLock: true)
                        return
                    } else if voicePerm.allowEndVoice && ev.sessionId > 0 {
                        ignoredVoiceSessionId = ev.sessionId
                        ignoredVoiceBridgePid = snap.bridgePid
                    } else if ev.sessionId > 0 {
                        ignoredVoiceSessionId = ev.sessionId
                        ignoredVoiceBridgePid = snap.bridgePid
                    }
                case "MAC_UNLOCKED_DIM_NOW":
                    if !inEndingCooldown {
                        backlight.enforceZeroDuringActiveSession()
                        videoServer.notifyScreenLockStateChanged()
                    }
                case "AI_AUTO_WAKE":
                    guard !MacSessionLockController.isScreenLocked() else { break }
                    requestAudioIsolationSerial(isolated: true)
                    skydiveController.wakeVoice(allowFallbackShortcut: false)
                    scheduleSkydiveStateReconcile()
                case "AI_MANUAL_WAKE":
                    guard !MacSessionLockController.isScreenLocked() else { break }
                    requestAudioIsolationSerial(isolated: true)
                    skydiveController.wakeVoice(allowFallbackShortcut: true)
                    scheduleSkydiveStateReconcile()
                case "AI_AUTO_SLEEP", "AI_STOP_SKYDIVE":
                    guard !MacSessionLockController.isScreenLocked() else { break }
                    applySkydiveSessionActiveState(false)
                    skydiveController.sleepVoice()
                    scheduleSkydiveStateReconcile()
                case "END_SESSION":
                    // Strict token-bound cross-channel ownership gate:
                    // Unbound or superseded voice sessions NEVER disconnect an unbound active video stream or lock Mac!
                    let voicePerm = sessionOwnership.evaluateVoiceTerminationOwnership(
                        voiceSessionId: ev.sessionId,
                        eventPeerIp: ev.peerIp,
                        currentVoiceConnected: snap.connected,
                        currentVoiceSessionId: snap.sessionId,
                        activeVideo: activeVidSnap
                    )
                    if voicePerm.allowLockMac {
                        let evTok = !ev.clientSessionToken.isEmpty ? ev.clientSessionToken : snap.clientSessionToken
                        let dedupKey = !evTok.isEmpty ? "tok:\(evTok)" : "sid:\(ev.sessionId)"
                        let cleanEvReason = !ev.disconnectReason.isEmpty ? ev.disconnectReason : snap.disconnectReason
                        if !cleanEvReason.isEmpty && (lastDisconnectReasonKey != dedupKey || lastDisconnectReason.isEmpty || lastDisconnectReason == "VIDEO_END_SESSION") {
                            lastDisconnectReasonKey = dedupKey
                            lastDisconnectReason = cleanEvReason
                        }
                        explicitEndRequested = true
                        executeImmediateEndSessionLock(voiceSessionOrigin: ev.sessionId)
                        return
                    } else if ev.sessionId > 0 {
                        ignoredVoiceSessionId = ev.sessionId
                        ignoredVoiceBridgePid = snap.bridgePid
                    }
                case "DISCONNECTED":
                    let cleanDropReason = !ev.disconnectReason.isEmpty ? ev.disconnectReason : snap.disconnectReason
                    if !cleanDropReason.isEmpty {
                        let evTok = !ev.clientSessionToken.isEmpty ? ev.clientSessionToken : snap.clientSessionToken
                        let dedupKey = !evTok.isEmpty ? "tok:\(evTok)" : "sid:\(ev.sessionId)"
                        if lastDisconnectReasonKey != dedupKey || lastDisconnectReason.isEmpty {
                            lastDisconnectReasonKey = dedupKey
                            lastDisconnectReason = cleanDropReason
                        }
                    }
                default:
                    break
                }
            }
            if snap.cmdSeq > lastHandledCmdSeq {
                lastHandledCmdSeq = snap.cmdSeq
            }
        }

        // Notify video server immediately on any macOS Lock <-> Unlock transition so 60fps SCStream resumes in 0ms!
        if wasScreenLocked != lockedNow {
            videoServer.notifyScreenLockStateChanged()
        }
        wasScreenLocked = lockedNow
        pollSkydiveActiveStateIfNeeded(activeSession: activeNow, lockedNow: lockedNow, nowUptime: nowUptime)

        // Privacy ironclad rule: throughout the entire connected session (and during disconnect auto-lock grace window),
        // intercept hardware brightness keys, show pure-black shield (excluded from SCK), AND continuously clamp physical Mac brightness to 0.0!
        let enforcePrivacyBlackout = activeNow || (pendingAutoRelockUptime != nil)
        if enforcePrivacyBlackout {
            brightnessBlocker.setEnforced(true)
            privacyShield.show(interactiveLockRetry: false)
            backlight.enforceZeroDuringActiveSession()
        } else if !awaitingLockConfirmation {
            brightnessBlocker.setEnforced(false)
        }
        if activeNow && !lockedNow {
            caffeinate.pulseUserActivityIfNeeded()
            backlight.enforceZeroDuringActiveSession()
        }

        if activeNow && (!wasConnected || (voiceConnectedValid && snap.sessionId > 0 && snap.sessionId != lastHandledSessionId)) {
            wasConnected = true
            lockSequenceId &+= 1
            awaitingLockConfirmation = false
            awaitingLockForceRequired = false
            lastLockRetryUptime = 0
            lastExplicitLockTime = 0
            manualRevealOverride = false
            pendingAutoRelockUptime = nil
            pendingAutoRelockHardCapUptime = nil
            pendingBrightnessRestoreUptime = nil
            if voiceConnectedValid && snap.sessionId > 0 {
                lastHandledSessionId = snap.sessionId
                ignoredVoiceSessionId = 0
            }
            caffeinate.setSessionDisplayAwake(true)
            if !lockedNow {
                caffeinate.pulseUserActivityIfNeeded()
            }
            requestAudioIsolationSerial(isolated: true)
            privacyShield.show(interactiveLockRetry: false)
            backlight.enforceZeroDuringActiveSession()
            writeAppStatusSnapshot()
            refreshFullUiStatus()
            return
        } else if !activeNow && wasConnected {
            if explicitEndRequested || (nowTs - lastExplicitLockTime < 3.0) {
                executeImmediateEndSessionLock()
            } else {
                wasConnected = false
                manualRevealOverride = false
                caffeinate.setSessionDisplayAwake(false)
                applySkydiveSessionActiveState(false)
                skydiveController.sleepVoice()
                // Monotonic systemUptime relock grace: 6.0s grace + 8.0s hard cap even if remote :5900 VNC is active!
                if config.isAutoLockOnDisconnectEnabled {
                    pendingBrightnessRestoreUptime = nil
                    pendingAutoRelockUptime = nowUptime + 6.0
                    pendingAutoRelockHardCapUptime = nowUptime + 8.0
                } else {
                    pendingAutoRelockUptime = nil
                    pendingAutoRelockHardCapUptime = nil
                    pendingBrightnessRestoreUptime = nowUptime + 4.0
                }
                writeAppStatusSnapshot()
            }
            refreshFullUiStatus()
            return
        }

        // Only entered when user explicitly disabled auto-lock (`!config.isAutoLockOnDisconnectEnabled`)
        if !activeNow, pendingAutoRelockUptime == nil, !awaitingLockConfirmation,
           let restoreUptime = pendingBrightnessRestoreUptime, nowUptime >= restoreUptime {
            pendingBrightnessRestoreUptime = nil
            if !config.isAutoLockOnDisconnectEnabled || MacSessionLockController.isScreenLocked() {
                privacyShield.hide()
            }
            brightnessBlocker.setEnforced(false)
            requestAudioIsolationSerial(isolated: false)
            backlight.restoreOriginal()
            writeAppStatusSnapshot()
            refreshFullUiStatus()
        }

        // Execute safety auto-relock after 6.0s monotonic grace (with at most 8.0s hard cap if genuine remote :5900 VNC is established)
        if !activeNow, let relockUptime = pendingAutoRelockUptime, nowUptime >= relockUptime {
            let hardCapExpired = (pendingAutoRelockHardCapUptime != nil && nowUptime >= pendingAutoRelockHardCapUptime!)
            let vnc = hardCapExpired
                ? (listening: false, remoteEstablished: false)
                : MacSessionLockController.queryVncPortStateThrottled(minInterval: 1.5)
            if hardCapExpired || !vnc.remoteEstablished {
                pendingAutoRelockUptime = nil
                pendingAutoRelockHardCapUptime = nil
                requestAudioIsolationSerial(isolated: false)
                if config.isAutoLockOnDisconnectEnabled {
                    lockAndIlluminateLockScreen(forceLock: false)
                } else {
                    brightnessBlocker.setEnforced(false)
                    privacyShield.hide()
                    backlight.restoreOriginal()
                    writeAppStatusSnapshot()
                }
            }
        }

        uiRefreshTicks += 1
        if uiRefreshTicks % 4 == 0 {
            writeAppStatusSnapshot()
            refreshFullUiStatus()
        }
    }

    private func executeImmediateEndSessionLock(videoOrigin: UUID? = nil, voiceSessionOrigin: UInt64 = 0, forceLock: Bool = false) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let curSnap = supervisor.readSessionSnapshot()
        let activeVidSnap = videoServer.activeClientSnapshot()
        let activeVidTok = activeVidSnap.map { videoServer.activeClientSessionToken(forOrigin: $0.id) } ?? ""
        let liveBridgePid = supervisor.currentBridgePid
        if liveBridgePid > 0 && (curSnap.bridgePid == 0 || curSnap.bridgePid == liveBridgePid) {
            sessionOwnership.observeBridgePid(curSnap.bridgePid > 0 ? curSnap.bridgePid : liveBridgePid)
            if let vidSnap = activeVidSnap {
                sessionOwnership.observeActiveVideo(
                    id: vidSnap.id,
                    peerIp: vidSnap.peerIp,
                    attachedUptime: vidSnap.attachedUptime,
                    currentVoiceSessionId: curSnap.sessionId,
                    currentVoiceConnected: curSnap.connected,
                    currentVoicePeerIp: curSnap.peerIp,
                    sessionToken: activeVidTok,
                    currentVoiceSessionToken: curSnap.clientSessionToken
                )
            }
            if curSnap.sessionId > 0 {
                sessionOwnership.observeVoiceSession(
                    sessionId: curSnap.sessionId,
                    connected: curSnap.connected,
                    peerIp: curSnap.peerIp,
                    nowUptime: nowUptime,
                    activeVideo: activeVidSnap,
                    sessionToken: curSnap.clientSessionToken,
                    activeVideoSessionToken: activeVidTok
                )
            }
        }

        let lockedBefore = MacSessionLockController.isScreenLocked()
        let willRequestLock = forceLock || config.isAutoLockOnDisconnectEnabled
        let closingLockTag = lockedBefore ? "LOCK_STATE:LOCKED" : (willRequestLock ? "LOCK_STATE:PENDING" : "LOCK_STATE:DISABLED")
        var verifiedVoiceSessionToIgnore: UInt64 = 0

        if let expectedOrigin = videoOrigin {
            let perm = sessionOwnership.canVideoOriginTerminateOrLock(
                videoOrigin: expectedOrigin,
                currentVoiceConnected: curSnap.connected,
                currentVoiceSessionId: curSnap.sessionId,
                activeVideoId: activeVidSnap?.id
            )
            guard perm.allowDisconnectVideo else { return }
            if perm.allowEndVoiceAndLock {
                videoServer.sendClosingLockStateIfActive(closingLockTag, onlyIfOrigin: expectedOrigin)
            }
            guard videoServer.disconnectClientIfMatching(id: expectedOrigin) else {
                return
            }
            lastEndedVideoClientId = expectedOrigin
            guard perm.allowEndVoiceAndLock else {
                // Unbound or newer voice session is active on :48020 -> disconnect ONLY this video stream; keep voice & Mac untouched!
                writeAppStatusSnapshot()
                refreshFullUiStatus()
                return
            }
            // Re-verify right after video teardown that no newer voice or video session attached concurrently!
            let postSnap = supervisor.readSessionSnapshot()
            if postSnap.connected && postSnap.sessionId != (perm.boundVoiceSessionId ?? 0) {
                writeAppStatusSnapshot()
                refreshFullUiStatus()
                return
            }
            if let postVid = videoServer.activeClientIdentity, postVid != expectedOrigin {
                writeAppStatusSnapshot()
                refreshFullUiStatus()
                return
            }
            if let boundSid = perm.boundVoiceSessionId, boundSid > 0 {
                verifiedVoiceSessionToIgnore = boundSid
            }
        } else {
            if voiceSessionOrigin > 0 {
                let voicePerm = sessionOwnership.evaluateVoiceTerminationOwnership(
                    voiceSessionId: voiceSessionOrigin,
                    eventPeerIp: "",
                    currentVoiceConnected: curSnap.connected,
                    currentVoiceSessionId: curSnap.sessionId,
                    activeVideo: activeVidSnap
                )
                guard voicePerm.allowLockMac else {
                    if voicePerm.allowEndVoice {
                        ignoredVoiceSessionId = voiceSessionOrigin
                        ignoredVoiceBridgePid = curSnap.bridgePid
                        writeAppStatusSnapshot()
                        refreshFullUiStatus()
                    }
                    return
                }
                if voicePerm.allowDisconnectBoundVideo, let boundVidId = voicePerm.boundVideoId {
                    videoServer.sendClosingLockStateIfActive(closingLockTag, onlyIfOrigin: boundVidId)
                    guard videoServer.disconnectClientIfMatching(id: boundVidId) else {
                        return
                    }
                    lastEndedVideoClientId = boundVidId
                } else if activeVidSnap != nil {
                    // Active video is NOT bound to voiceSessionOrigin -> NEVER blindly disconnect active video!
                    return
                }
                // Re-verify right before locking that no brand-new video or newer voice session attached!
                if videoServer.activeClientIdentity != nil {
                    return
                }
                let postSnap = supervisor.readSessionSnapshot()
                if postSnap.connected && postSnap.sessionId > voiceSessionOrigin {
                    return
                }
                verifiedVoiceSessionToIgnore = voiceSessionOrigin
            } else {
                if let vidId = activeVidSnap?.id {
                    videoServer.sendClosingLockStateIfActive(closingLockTag, onlyIfOrigin: vidId)
                    guard videoServer.disconnectClientIfMatching(id: vidId) else {
                        return
                    }
                    lastEndedVideoClientId = vidId
                }
                if curSnap.sessionId > 0 {
                    verifiedVoiceSessionToIgnore = curSnap.sessionId
                }
            }
        }
        lastObservedVideoClientId = nil

        let now = CFAbsoluteTimeGetCurrent()
        let alreadyHandledRecently = (now - lastExplicitLockTime) < 2.0
        lastExplicitLockTime = now
        sessionEndingCooldownUntil = now + 1.4

        if verifiedVoiceSessionToIgnore > 0 {
            ignoredVoiceSessionId = verifiedVoiceSessionToIgnore
            ignoredVoiceBridgePid = curSnap.bridgePid
        }

        wasConnected = false
        manualRevealOverride = false
        pendingBrightnessRestoreUptime = nil
        pendingAutoRelockUptime = nil
        pendingAutoRelockHardCapUptime = nil
        caffeinate.setSessionDisplayAwake(false)
        requestAudioIsolationSerial(isolated: false)

        guard !alreadyHandledRecently else {
            writeAppStatusSnapshot()
            return
        }

        skydiveController.sleepVoice()
        if willRequestLock {
            lockAndIlluminateLockScreen(forceLock: forceLock)
        } else {
            awaitingLockConfirmation = false
            awaitingLockForceRequired = false
            lastLockRetryUptime = 0
            brightnessBlocker.setEnforced(false)
            privacyShield.hide()
            backlight.restoreOriginal()
        }
        writeAppStatusSnapshot()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: false)
            self.supervisor.writeVncUserMeta(allIps: ips.all)
        }
        refreshFullUiStatus()
    }

    private func setupMenus() {
        settingsMenu = NSMenu(title: "ARMux 设置")

        showPanelItem = NSMenuItem(title: "打开 ARMux 面板", action: #selector(showWindow), keyEquivalent: "p")
        showPanelItem.image = Self.symbol("macwindow", size: 13)
        showPanelItem.target = self
        settingsMenu.addItem(showPanelItem)

        switchNetItem = NSMenuItem(title: "选择配对网络：飞连", action: #selector(toggleNetworkCodeDisplay), keyEquivalent: "n")
        switchNetItem.image = Self.symbol("network", size: 13)
        switchNetItem.target = self
        settingsMenu.addItem(switchNetItem)

        scPermItem = NSMenuItem(title: "开启「录屏与系统录音」权限...", action: #selector(openSystemScreenRecordingSettings), keyEquivalent: "")
        scPermItem.image = Self.symbol("exclamationmark.triangle", size: 13)
        scPermItem.target = self
        settingsMenu.addItem(scPermItem)

        axPermItem = NSMenuItem(title: "开启「辅助功能」权限（自动语音唤醒）...", action: #selector(openSystemAccessibilitySettings), keyEquivalent: "")
        axPermItem.image = Self.symbol("exclamationmark.triangle", size: 13)
        axPermItem.target = self
        settingsMenu.addItem(axPermItem)

        permSeparatorItem = NSMenuItem.separator()
        settingsMenu.addItem(permSeparatorItem)

        autoBlackoutItem = NSMenuItem(title: "连接期间电脑自动黑屏防窥（已启用）", action: nil, keyEquivalent: "")
        autoBlackoutItem.image = Self.symbol("lock.fill", size: 13)
        autoBlackoutItem.state = .on
        autoBlackoutItem.isEnabled = false
        settingsMenu.addItem(autoBlackoutItem)

        autoRelockItem = NSMenuItem(title: "断开时电脑自动锁屏", action: #selector(toggleAutoRelock), keyEquivalent: "")
        autoRelockItem.target = self
        settingsMenu.addItem(autoRelockItem)

        settingsMenu.addItem(.separator())

        let regenItem = NSMenuItem(title: "重置连接码", action: #selector(regenerateSecret), keyEquivalent: "")
        regenItem.image = Self.symbol("key", size: 13)
        regenItem.target = self
        settingsMenu.addItem(regenItem)

        let restartItem = NSMenuItem(title: "重启服务并恢复外放/亮度", action: #selector(restartService), keyEquivalent: "r")
        restartItem.image = Self.symbol("arrow.triangle.2.circlepath", size: 13)
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        settingsMenu.addItem(.separator())

        updateMenuItem = NSMenuItem(title: "检查更新 (v\(Self.appDisplayVersion))...", action: #selector(handleUpdateMenuOrCapsuleAction), keyEquivalent: "u")
        updateMenuItem.image = Self.symbol("arrow.down.circle", size: 13)
        updateMenuItem.target = self
        settingsMenu.addItem(updateMenuItem)

        let quitItem = NSMenuItem(title: "退出 ARMux", action: #selector(quitAndRestore), keyEquivalent: "q")
        quitItem.image = Self.symbol("power", size: 13)
        quitItem.target = self
        settingsMenu.addItem(quitItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Self.makeMenuBarBrandImage(connected: false)
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.title = " ARMux"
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

    private func setWindowStatus(text: String, symbolName: String?, color: NSColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
        if let sym = symbolName, !text.isEmpty, let img = Self.symbol(sym, size: 12.5, weight: .semibold) {
            statusIconView.image = img
            statusIconView.contentTintColor = color
            statusIconView.isHidden = false
        } else {
            statusIconView.image = nil
            statusIconView.isHidden = true
        }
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
        window.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.10, alpha: 1.0)
        window.center()

        let gearAcc = NSTitlebarAccessoryViewController()
        gearAcc.layoutAttribute = .trailing
        let gearWrap = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 24))

        titlebarGearBtn = NSButton(frame: NSRect(x: 2, y: 1, width: 28, height: 22))
        titlebarGearBtn.title = ""
        titlebarGearBtn.image = Self.symbol("gearshape", size: 13.5, weight: .medium)
        titlebarGearBtn.imagePosition = .imageOnly
        titlebarGearBtn.contentTintColor = .secondaryLabelColor
        titlebarGearBtn.bezelStyle = .recessed
        titlebarGearBtn.isBordered = false
        titlebarGearBtn.target = self
        titlebarGearBtn.action = #selector(popMenu(_:))
        gearWrap.addSubview(titlebarGearBtn)

        gearAcc.view = gearWrap
        window.addTitlebarAccessoryViewController(gearAcc)

        let root = NSView(frame: rect)
        window.contentView = root

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 14
        card.fillColor = NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.18, alpha: 1.0)
        card.borderColor = NSColor(calibratedRed: 0.34, green: 0.72, blue: 0.96, alpha: 0.24)
        card.borderWidth = 1.0
        card.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(card)

        hintLabel = makeLabel("复制连接码到手机即可一键直连", size: 12, color: NSColor(calibratedRed: 0.64, green: 0.72, blue: 0.84, alpha: 1.0))
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        codeLabel = makeLabel("-------", size: 26, bold: true, mono: true, color: NSColor(calibratedRed: 0.38, green: 0.85, blue: 0.98, alpha: 1.0))
        codeLabel.alignment = .center
        codeLabel.isSelectable = true
        codeLabel.translatesAutoresizingMaskIntoConstraints = false

        copyAppCodeButton = NSButton(title: "复制连接码", target: self, action: #selector(copySmartLink))
        copyAppCodeButton.image = Self.symbol("doc.on.doc", size: 12.5, weight: .medium)
        copyAppCodeButton.imagePosition = .imageLeading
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

        statusIconView = NSImageView()
        statusIconView.imageScaling = .scaleProportionallyDown
        statusIconView.isHidden = true
        statusIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusIconView.widthAnchor.constraint(equalToConstant: 14),
            statusIconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        statusLabel = makeLabel("", size: 12, color: .secondaryLabelColor)
        statusLabel.alignment = .center

        statusStack = NSStackView(views: [statusIconView, statusLabel])
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = 5
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusStack)

        bottomUpdateCapsule = BottomUpdateCapsuleControl(frame: .zero)
        bottomUpdateCapsule.isHidden = true
        bottomUpdateCapsule.translatesAutoresizingMaskIntoConstraints = false
        bottomUpdateCapsule.onClick = { [weak self] in
            self?.handleUpdateMenuOrCapsuleAction()
        }
        root.addSubview(bottomUpdateCapsule)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            card.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            card.heightAnchor.constraint(equalToConstant: 152),
            statusStack.centerYAnchor.constraint(equalTo: card.bottomAnchor, constant: 23),
            statusStack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusStack.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            bottomUpdateCapsule.centerYAnchor.constraint(equalTo: card.bottomAnchor, constant: 23),
            bottomUpdateCapsule.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bottomUpdateCapsule.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 20),
            bottomUpdateCapsule.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20)
        ])
    }

    private func refreshFullUiStatus() {
        let cfgSnap = self.config!
        let dimmed = backlight.isDimmedByApp

        let preferLan = self.preferLanCodeDisplay
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self, !self.didPerformShutdownCleanup else { return }
            let ips = self.supervisor.detectIntranetIpv4s(preferLanOverSeal: preferLan)
            self.supervisor.writeVncUserMeta(allIps: ips.all)
            let running = self.supervisor.isBridgeRunning()
            let snap = self.supervisor.readSessionSnapshot()
            let scPerm = CGPreflightScreenCaptureAccess()
            let axPerm = AXIsProcessTrusted()
            let connected = snap.connected || self.videoServer.hasActiveClient

            DispatchQueue.main.async {
                guard !self.didPerformShutdownCleanup else { return }
                self.codeLabel.stringValue = cfgSnap.displayCode(primaryIp: ips.primary)
                let usingSealRoute: Bool = {
                    if let seal = ips.sealIp, ips.primary == seal { return true }
                    if let lan = ips.lanIp, ips.primary == lan { return false }
                    return !preferLan
                }()
                self.switchNetItem?.title = usingSealRoute ? "选择配对网络：飞连" : "选择配对网络：Wi-Fi"
                if ips.lanIp != nil && ips.sealIp != nil {
                    self.hintLabel.stringValue = "复制连接码到手机即可一键直连（当前：\(usingSealRoute ? "飞连" : "Wi-Fi")）"
                } else {
                    self.hintLabel.stringValue = "复制连接码到手机即可一键直连"
                }
                if connected {
                    self.autoBlackoutItem.title = "连接期间电脑纯黑防窥生效中"
                    self.autoBlackoutItem.state = .on
                    self.autoBlackoutItem.isEnabled = false
                } else {
                    self.autoBlackoutItem.title = "连接期间电脑自动黑屏防窥（已启用）"
                    self.autoBlackoutItem.state = .on
                    self.autoBlackoutItem.isEnabled = false
                }
                self.autoRelockItem.state = cfgSnap.isAutoLockOnDisconnectEnabled ? .on : .off
                self.refreshDynamicMenuVisibility()

                let menuConnected = running && scPerm && axPerm && ips.primary != "127.0.0.1" && connected
                self.statusItem.button?.image = Self.makeMenuBarBrandImage(connected: menuConnected)
                self.statusItem.button?.imagePosition = .imageLeading
                self.statusItem.button?.title = " ARMux"

                if !running {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastAutoBridgeHealTime > 2.5 {
                        self.lastAutoBridgeHealTime = now
                        let keepIso = self.wasConnected || self.videoServer.hasActiveClient
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            self?.supervisor.startBridge(config: cfgSnap, preserveIsolation: keepIso)
                        }
                    }
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(text: "正在自动拉起本地语音桥服务...", symbolName: "bolt.fill", color: .systemOrange)
                } else if ips.primary == "127.0.0.1" {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(text: "未检测到网络，请连接 Wi-Fi 或打开飞连", symbolName: "exclamationmark.triangle.fill", color: .systemOrange)
                } else if !scPerm && !axPerm {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(text: "未就绪：请先开启「录屏」与「辅助功能」权限", symbolName: "exclamationmark.triangle.fill", color: .systemOrange)
                } else if !scPerm {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(text: "未就绪：请开启「录屏与系统录音」（刚勾选请点复制重启生效）", symbolName: "exclamationmark.triangle.fill", color: .systemOrange)
                } else if !axPerm {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(text: "未就绪：请开启「辅助功能」权限", symbolName: "exclamationmark.triangle.fill", color: .systemOrange)
                } else if connected {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(
                        text: dimmed ? "已连接 · 电脑屏幕已熄屏" : "已连接",
                        symbolName: "checkmark.circle.fill",
                        color: .systemGreen
                    )
                } else if self.isApplyingMacUpdate {
                    // Rendered directly inside the unified bottom update capsule (never split across top & bottom!)
                    self.bottomStatusHasPriorityMessage = false
                    self.setWindowStatus(text: "", symbolName: nil, color: .secondaryLabelColor)
                } else if CFAbsoluteTimeGetCurrent() < self.transientStatusBannerUntil && !self.transientStatusBannerText.isEmpty {
                    self.bottomStatusHasPriorityMessage = true
                    self.setWindowStatus(
                        text: self.transientStatusBannerText,
                        symbolName: "info.circle.fill",
                        color: NSColor(calibratedRed: 0.49, green: 0.83, blue: 0.99, alpha: 1.0)
                    )
                } else {
                    self.bottomStatusHasPriorityMessage = false
                    self.setWindowStatus(text: "", symbolName: nil, color: .secondaryLabelColor)
                }
                self.refreshMacUpdateControlsOnMain()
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
        if !config.isAutoLockOnDisconnectEnabled && !awaitingLockForceRequired {
            pendingAutoRelockUptime = nil
            pendingAutoRelockHardCapUptime = nil
            if !wasConnected && !videoServer.hasActiveClient {
                if awaitingLockConfirmation {
                    awaitingLockConfirmation = false
                    lastLockRetryUptime = 0
                    lockSequenceId &+= 1
                }
                brightnessBlocker.setEnforced(false)
                privacyShield.hide()
                backlight.restoreOriginal()
                completeDeferredTerminationIfReady()
            }
        }
        writeAppStatusSnapshot()
        refreshFullUiStatus()
    }

    private static func computeCurrentExecutableSha256() -> String {
        guard let execUrl = Bundle.main.executableURL,
              let data = try? Data(contentsOf: execUrl),
              !data.isEmpty else {
            return ""
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func resetSingleTccServiceForOwnBundle(_ service: String, bundleId: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bundleId]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    private func reconcilePostUpgradePermissionsIfNeeded() {
        guard !MacSessionLockController.isScreenLocked() else { return }
        let execSha = Self.computeCurrentExecutableSha256()
        guard !execSha.isEmpty else { return }

        let stampFile = store.dir.appendingPathComponent("auth-perm-stamp.json")
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(store.dir.path)
        var initialStamp: [String: Any] = [:]
        if let raw = RuntimeIpcDirectory.readOwnedRegularFile(path: stampFile.path),
           let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            initialStamp = parsed
        }
        let priorEvidence = hadExistingConfigAtLaunch || UserDefaults.standard.bool(forKey: "armux_prompted_sc_access_v1")
        let decision = StartupPermissionReconciler.evaluate(
            execSha: execSha,
            stamp: initialStamp,
            hasPriorInstallEvidence: priorEvidence,
            scGranted: CGPreflightScreenCaptureAccess(),
            axGranted: AXIsProcessTrusted()
        )

        var stampPersisted = false
        if let outData = try? JSONSerialization.data(withJSONObject: decision.updatedStamp, options: [.sortedKeys]) {
            stampPersisted = RuntimeIpcDirectory.writeOwnedAtomic0600(path: stampFile.path, data: outData)
        }
        UserDefaults.standard.set(true, forKey: "armux_prompted_sc_access_v1")
        guard stampPersisted else { return }

        let bundleId = Bundle.main.bundleIdentifier ?? "com.pockethud.voice.macos"
        if decision.resetSc {
            Self.resetSingleTccServiceForOwnBundle("ScreenCapture", bundleId: bundleId)
        }
        if decision.promptSc {
            _ = CGRequestScreenCaptureAccess()
        }
        if decision.resetAx {
            Self.resetSingleTccServiceForOwnBundle("Accessibility", bundleId: bundleId)
        }
        if decision.promptAx {
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }

    private func isBusyWithSessionOrLockGuard() -> Bool {
        let snap = supervisor.readSessionSnapshot()
        let liveVoice = snap.connected && supervisor.currentBridgePid > 0 && (snap.bridgePid == 0 || snap.bridgePid == supervisor.currentBridgePid)
        return wasConnected || videoServer.hasActiveClient || liveVoice || pendingAutoRelockUptime != nil || awaitingLockConfirmation
    }

    private func showTransientBannerOnMain(_ text: String, durationSec: TimeInterval = 4.0) {
        transientStatusBannerText = text
        transientStatusBannerUntil = CFAbsoluteTimeGetCurrent() + durationSec
        refreshFullUiStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + durationSec + 0.1) { [weak self] in
            self?.refreshFullUiStatus()
        }
    }

    private func refreshMacUpdateControlsOnMain() {
        window?.title = "ARMux  v\(Self.appDisplayVersion)"
        guard let capsule = bottomUpdateCapsule, let stack = statusStack else { return }

        if isApplyingMacUpdate, let plan = pendingMacUpdatePlan {
            let pillText = macUpdateProgressText.isEmpty ? "正在准备 v\(plan.version) 更新…" : macUpdateProgressText
            capsule.configure(
                text: pillText,
                symbolImage: Self.symbol("arrow.down.circle.fill", size: 13, weight: .semibold),
                interactive: false,
                tooltip: "正在下载并校验 v\(plan.version)"
            )
            stack.isHidden = !bottomStatusHasPriorityMessage
            capsule.isHidden = bottomStatusHasPriorityMessage

            updateMenuItem?.title = "正在更新至 v\(plan.version)（\(pillText)）..."
            updateMenuItem?.image = Self.symbol("arrow.triangle.2.circlepath.circle", size: 13)
            updateMenuItem?.isEnabled = false
        } else if let plan = pendingMacUpdatePlan {
            let pillText = "\(Self.appDisplayVersion) → \(plan.version) · 点击更新"
            capsule.configure(
                text: pillText,
                symbolImage: Self.symbol("arrow.up.circle.fill", size: 13, weight: .semibold),
                interactive: true,
                tooltip: "点击一键更新至 v\(plan.version) 并自动重启"
            )
            stack.isHidden = !bottomStatusHasPriorityMessage
            capsule.isHidden = bottomStatusHasPriorityMessage

            updateMenuItem?.title = "一键更新至 v\(plan.version) 并重启"
            updateMenuItem?.image = Self.symbol("arrow.up.circle.fill", size: 13)
            updateMenuItem?.isEnabled = true
        } else {
            stack.isHidden = !bottomStatusHasPriorityMessage
            capsule.isHidden = true

            updateMenuItem?.title = "检查更新 (v\(Self.appDisplayVersion))..."
            updateMenuItem?.image = Self.symbol("arrow.down.circle", size: 13)
            updateMenuItem?.isEnabled = true
        }
    }

    private func triggerMacUpdateCheck(userInitiated: Bool) {
        guard !isApplyingMacUpdate else { return }
        if userInitiated {
            showTransientBannerOnMain("正在检查最新版本...", durationSec: 3.0)
        }
        macUpdater.checkForUpdates(
            currentVersion: Self.appDisplayVersion,
            currentBuildNumber: Self.appBuildNumber
        ) { [weak self] plan, errMsg in
            guard let self = self, !self.didPerformShutdownCleanup else { return }
            if let plan = plan {
                self.pendingMacUpdatePlan = plan
                self.refreshMacUpdateControlsOnMain()
                if userInitiated {
                    self.startOneClickMacUpdate(plan: plan)
                }
            } else {
                self.pendingMacUpdatePlan = nil
                self.refreshMacUpdateControlsOnMain()
                if userInitiated {
                    if let err = errMsg, !err.isEmpty {
                        self.showTransientBannerOnMain(err, durationSec: 4.5)
                        self.openGithubReleasesPage()
                    } else {
                        self.showTransientBannerOnMain("当前已是最新版本 v\(Self.appDisplayVersion)", durationSec: 3.5)
                    }
                }
            }
        }
    }

    @objc private func handleUpdateMenuOrCapsuleAction() {
        guard !isApplyingMacUpdate else { return }
        if let plan = pendingMacUpdatePlan {
            startOneClickMacUpdate(plan: plan)
        } else {
            triggerMacUpdateCheck(userInitiated: true)
        }
    }

    private static func shellSingleQuote(_ raw: String) -> String {
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func startOneClickMacUpdate(plan: MacInAppUpdater.VerifiedUpdatePlan) {
        guard !isApplyingMacUpdate else { return }
        if isBusyWithSessionOrLockGuard() {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "请先断开远程连接后再更新"
            alert.informativeText = "当前正在远程连接或等待锁屏确认。为保护工位屏幕与音频隐私，请断开连接后再点击一键更新。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }

        isApplyingMacUpdate = true
        macUpdateProgressText = "准备下载…"
        refreshMacUpdateControlsOnMain()
        refreshFullUiStatus()

        macUpdater.downloadVerifyAndStageUpdate(
            plan: plan,
            stateRootDir: store.dir,
            onProgress: { [weak self] msg in
                guard let self = self else { return }
                self.macUpdateProgressText = msg
                self.refreshMacUpdateControlsOnMain()
                self.refreshFullUiStatus()
            },
            completion: { [weak self] result in
                guard let self = self, !self.didPerformShutdownCleanup else { return }
                switch result {
                case .failure(let err):
                    self.isApplyingMacUpdate = false
                    self.macUpdateProgressText = ""
                    self.refreshMacUpdateControlsOnMain()
                    self.showTransientBannerOnMain(err.localizedDescription, durationSec: 5.0)
                case .success(let staged):
                    self.applyVerifiedStagedAppAndRelaunch(
                        stageRoot: staged.stageRoot,
                        stagedAppPath: staged.appBundle,
                        plan: plan
                    )
                }
            }
        )
    }

    private func applyVerifiedStagedAppAndRelaunch(
        stageRoot: String,
        stagedAppPath: String,
        plan: MacInAppUpdater.VerifiedUpdatePlan
    ) {
        if isBusyWithSessionOrLockGuard() {
            try? FileManager.default.removeItem(atPath: stageRoot)
            isApplyingMacUpdate = false
            macUpdateProgressText = ""
            refreshMacUpdateControlsOnMain()
            showTransientBannerOnMain("检测到新连接，已暂缓替换更新", durationSec: 4.5)
            return
        }

        let currentBundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let targetBundlePath = currentBundlePath.hasSuffix(".app") ? currentBundlePath : "/Applications/ARMux-Safe.app"
        let parentDir = (targetBundlePath as NSString).deletingLastPathComponent

        // Store rollback backup inside user-owned 0700 state directory (never world-writable /tmp)
        _ = RuntimeIpcDirectory.ensureOwned0700Directory(store.dir.path)
        let backupPath = store.dir.appendingPathComponent("ARMux-Safe-rollback-backup.app").path
        var targetSt = Darwin.stat()
        let targetExists = targetBundlePath.withCString({ Darwin.lstat($0, &targetSt) }) == 0
        if targetExists && (targetSt.st_mode & S_IFMT) == S_IFLNK {
            try? FileManager.default.removeItem(atPath: stageRoot)
            isApplyingMacUpdate = false
            macUpdateProgressText = ""
            refreshMacUpdateControlsOnMain()
            showTransientBannerOnMain("目标应用路径为异常符号链接，已拒绝替换", durationSec: 5.0)
            return
        }
        if targetExists {
            try? FileManager.default.removeItem(atPath: backupPath)
            let backup = MacInAppUpdater.runProcessChecked("/usr/bin/ditto", [targetBundlePath, backupPath])
            guard backup.status == 0 else {
                try? FileManager.default.removeItem(atPath: stageRoot)
                isApplyingMacUpdate = false
                macUpdateProgressText = ""
                refreshMacUpdateControlsOnMain()
                showTransientBannerOnMain("无法备份当前版本，已取消更新", durationSec: 5.0)
                return
            }
        }

        // Fast path: passwordless same-volume staging + atomic Darwin.renamex_np(RENAME_SWAP)
        // Only run passwordless RENAME_SWAP when target bundle does not exist or is owned by current UID
        // (avoids leaving an unremovable root-owned swapped-out hidden directory in /Applications).
        var swappedPasswordless = false
        if !targetExists || targetSt.st_uid == Darwin.getuid() {
            let siblingStagePath = (parentDir as NSString).appendingPathComponent(".ARMux-Safe-stage-\(UUID().uuidString.prefix(8)).app")
            let dittoStageProc = Process()
            dittoStageProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            dittoStageProc.arguments = [stagedAppPath, siblingStagePath]
            dittoStageProc.standardOutput = FileHandle.nullDevice
            dittoStageProc.standardError = FileHandle.nullDevice
            if (try? dittoStageProc.run()) != nil {
                dittoStageProc.waitUntilExit()
                if dittoStageProc.terminationStatus == 0 {
                    if targetExists {
                        let swapRc = siblingStagePath.withCString { srcPtr in
                            targetBundlePath.withCString { dstPtr in
                                Darwin.renamex_np(srcPtr, dstPtr, UInt32(RENAME_SWAP))
                            }
                        }
                        if swapRc == 0 {
                            try? FileManager.default.removeItem(atPath: siblingStagePath)
                            swappedPasswordless = true
                        }
                    } else if Darwin.rename(siblingStagePath, targetBundlePath) == 0 {
                        swappedPasswordless = true
                    }
                }
            }
            if !swappedPasswordless {
                try? FileManager.default.removeItem(atPath: siblingStagePath)
            }
        }

        if swappedPasswordless {
            try? FileManager.default.removeItem(atPath: stageRoot)
            pendingRelaunchBundlePath = targetBundlePath
            NSApp.terminate(nil)
            return
        }

        // Only a legacy root-owned installation may request administrator authorization.
        guard targetExists, (targetSt.st_mode & S_IFMT) == S_IFDIR, targetSt.st_uid == 0 else {
            try? FileManager.default.removeItem(atPath: stageRoot)
            isApplyingMacUpdate = false
            macUpdateProgressText = ""
            refreshMacUpdateControlsOnMain()
            showTransientBannerOnMain("无法直接替换当前应用，请检查安装位置与权限", durationSec: 5.0)
            return
        }
        macUpdateProgressText = "等待系统授权替换…"
        refreshMacUpdateControlsOnMain()
        refreshFullUiStatus()

        let helperPath = "\(stageRoot)/admin-swap.sh"
        let helperScript = """
        #!/bin/sh
        set -eu
        STAGE_SRC="$1"
        DEST_APP="$2"
        OWNER_UID="$3"
        SIB_TMP="${DEST_APP}.armux-new.$$"
        OLD_TMP="${DEST_APP}.armux-old.$$"
        rm -rf "$SIB_TMP" "$OLD_TMP"
        /usr/bin/ditto "$STAGE_SRC" "$SIB_TMP"
        /usr/sbin/chown -R "${OWNER_UID}:staff" "$SIB_TMP"
        if [ -e "$DEST_APP" ]; then
          /bin/mv "$DEST_APP" "$OLD_TMP"
        fi
        if ! /bin/mv "$SIB_TMP" "$DEST_APP"; then
          [ -e "$OLD_TMP" ] && /bin/mv "$OLD_TMP" "$DEST_APP" || true
          exit 1
        fi
        rm -rf "$OLD_TMP"
        """
        guard RuntimeIpcDirectory.writeOwnedAtomic0600(path: helperPath, data: Data(helperScript.utf8)),
              Darwin.chmod(helperPath, mode_t(0o700)) == 0 else {
            try? FileManager.default.removeItem(atPath: stageRoot)
            isApplyingMacUpdate = false
            macUpdateProgressText = ""
            refreshMacUpdateControlsOnMain()
            showTransientBannerOnMain("无法准备授权替换脚本", durationSec: 4.5)
            return
        }

        let shellCmd = "/bin/sh \(Self.shellSingleQuote(helperPath)) \(Self.shellSingleQuote(stagedAppPath)) \(Self.shellSingleQuote(targetBundlePath)) \(Darwin.getuid())"
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", "do shell script \"\(escapedForAppleScript)\" with administrator privileges"]
        osa.standardOutput = FileHandle.nullDevice
        osa.standardError = FileHandle.nullDevice
        let osaRan = (try? osa.run()) != nil
        if osaRan {
            osa.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: stageRoot)

        if osaRan && osa.terminationStatus == 0 {
            pendingRelaunchBundlePath = targetBundlePath
            NSApp.terminate(nil)
        } else {
            isApplyingMacUpdate = false
            macUpdateProgressText = ""
            refreshMacUpdateControlsOnMain()
            showTransientBannerOnMain("已取消管理员授权，未改动当前 v\(Self.appDisplayVersion)", durationSec: 4.0)
        }
    }

    @objc private func openGithubReleasesPage() {
        let ghUrl = URL(string: "https://github.com/xinna2001/armux/releases")!
        let mirrorUrl = URL(string: "https://cnb.cool/xinna2001/armux/-/releases")!
        guard let probeUrl = URL(string: "https://github.com/xinna2001/armux/releases/latest") else {
            NSWorkspace.shared.open(ghUrl)
            return
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 2.5
        let sess = URLSession(configuration: cfg)
        var req = URLRequest(url: probeUrl)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 2.5
        sess.dataTask(with: req) { _, resp, err in
            sess.finishTasksAndInvalidate()
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let target = (err == nil && code >= 200 && code < 400) ? ghUrl : mirrorUrl
            DispatchQueue.main.async {
                NSWorkspace.shared.open(target)
            }
        }.resume()
    }

    @objc private func toggleNetworkCodeDisplay() {
        preferLanCodeDisplay.toggle()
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
        // Copy pure 14-char connection code directly (no phudvoice:// URL wrapper; multi-NIC IPs sync automatically upon connect!)
        let clipText = config.displayCode(primaryIp: ips.primary)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clipText, forType: .string)
        copyAppCodeButton.title = "已复制"
        copyAppCodeButton.image = Self.symbol("checkmark", size: 12.5, weight: .semibold)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            self.copyAppCodeButton.title = "复制连接码"
            self.copyAppCodeButton.image = Self.symbol("doc.on.doc", size: 12.5, weight: .medium)
        }
    }

    private func makePermissionStatusRow(granted: Bool, text: String, y: CGFloat) -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: y, width: 380, height: 22))
        let icon = NSImageView(frame: NSRect(x: 0, y: 3, width: 16, height: 16))
        icon.imageScaling = .scaleProportionallyDown
        icon.image = Self.symbol(granted ? "checkmark.circle.fill" : "xmark.circle.fill", size: 13.5, weight: .semibold)
        icon.contentTintColor = granted ? .systemGreen : .systemRed
        row.addSubview(icon)

        let lbl = makeLabel(text, size: 12.5, color: granted ? .labelColor : .secondaryLabelColor)
        lbl.frame = NSRect(x: 22, y: 2, width: 356, height: 18)
        row.addSubview(lbl)
        return row
    }

    private func showMissingPermissionsGateAlert(scGranted: Bool, axGranted: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "系统权限尚未全部生效，暂不复制连接码"
        alert.informativeText = "请完成以下系统权限授权后再复制连接码："

        let acc = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 52))
        let scText = scGranted
            ? "录屏与系统录音：已就绪"
            : "录屏与系统录音：未生效（勾选后需重启本软件）"
        let axText = axGranted
            ? "辅助功能：已就绪"
            : "辅助功能：未开启（用于鼠标触控与唤醒语音）"
        acc.addSubview(makePermissionStatusRow(granted: scGranted, text: scText, y: 28))
        acc.addSubview(makePermissionStatusRow(granted: axGranted, text: axText, y: 2))
        alert.accessoryView = acc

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
        pendingRelaunchBundlePath = Bundle.main.bundleURL.path
        NSApp.terminate(nil)
    }

    @objc private func regenerateSecret() {
        config.secret = PocketHudVoiceConfig.randomSecret(length: 6)
        store.save(config)
        startAllServices()
        writeAppStatusSnapshot()
        refreshFullUiStatus()
    }

    @objc private func restartService() {
        let safeToReveal = !wasConnected
            && !videoServer.hasActiveClient
            && (pendingAutoRelockUptime == nil)
            && (!awaitingLockConfirmation || MacSessionLockController.isScreenLocked() || (!config.isAutoLockOnDisconnectEnabled && !awaitingLockForceRequired))
        if safeToReveal {
            awaitingLockConfirmation = false
            awaitingLockForceRequired = false
            brightnessBlocker.setEnforced(false)
            privacyShield.hide()
            backlight.restoreOriginal()
            _ = supervisor.runAudioFlag("--restore-audio")
        }
        caffeinate.setEnabled(config.isKeepAwakeEnabled)
        startAllServices()
        writeAppStatusSnapshot()
        refreshFullUiStatus()
    }

    @objc private func quitAndRestore() {
        NSApp.terminate(nil)
    }
}

extension IntranetH264DesktopServer {
    func runHandoverAndClaritySelfTest() -> Bool {
        // Simulate an unlocked desktop for this synthetic handover only.
        let priorLockOverride = MacSessionLockController.testOverrideLockedState
        MacSessionLockController.testOverrideLockedState = false
        defer { MacSessionLockController.testOverrideLockedState = priorLockOverride }
        var af = [Int32](repeating: -1, count: 2)
        var bf = [Int32](repeating: -1, count: 2)
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &af) == 0 else { return false }
        defer {
            if af[1] >= 0 { Darwin.close(af[1]) }
            if bf[1] >= 0 { Darwin.close(bf[1]) }
        }
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &bf) == 0 else { return false }

        let a = VideoClientConn(fd: af[0], peerIp: "10.79.241.59")
        let b = VideoClientConn(fd: bf[0], peerIp: "10.79.241.88")

        func attachSim(_ cli: VideoClientConn) {
            stateLock.lock()
            activeClient = cli
            currentOrJustActiveSessionOrigin = cli.identity
            currentClientEpoch &+= 1
            currentEncodeEpoch &+= 1
            let encEpoch = currentEncodeEpoch
            sendSlotLock.lock()
            resetSendSlotLocked(for: cli, encodeEpoch: encEpoch)
            sendSlotLock.unlock()
            stateLock.unlock()
        }

        func streamSetupSim() {
            stateLock.lock()
            guard let curActive = activeClient, curActive.isAlive else {
                stateLock.unlock()
                return
            }
            currentEncodeEpoch &+= 1
            let nextEpoch = currentEncodeEpoch
            sendSlotLock.lock()
            if sendSlotTargetClient === curActive {
                sendSlotEncodeEpoch = nextEpoch
                awaitingFirstKeyframe = true
                forceNextKeyframe = true
                pendingVideoFrames.removeAll(keepingCapacity: true)
                pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
                pendingVideoBytes = 0
                droppedReferenceFrame = false
            }
            sendSlotLock.unlock()
            stateLock.unlock()
        }

        func checkIdrAccepted() -> Bool {
            sendSlotLock.lock()
            isDrainingSendQueue = true
            sendSlotLock.unlock()
            stateLock.lock()
            let curEnc = currentEncodeEpoch
            stateLock.unlock()
            enqueueEncodedVideoBundle(Data([0x01, 0x02, 0x03, 0x04]), isKeyframe: true, frameEpoch: curEnc)
            sendSlotLock.lock()
            let ok = (pendingVideoFrames.count == 1 && !awaitingFirstKeyframe)
            sendSlotLock.unlock()
            return ok
        }

        // Verify stale encodeEpoch callback is rejected while current encodeEpoch succeeds across A -> B(reuse) -> B(rebuild) -> A(reuse) -> A(rebuild)
        attachSim(a)
        streamSetupSim() // client=1, encoder=2, slot=2
        guard checkIdrAccepted() else { return false }

        let staleEpochFromA = currentEncodeEpoch
        attachSim(b) // B reuses capture: client=2, encoder=3, slot=3!
        enqueueEncodedVideoBundle(Data([0xAA]), isKeyframe: true, frameEpoch: staleEpochFromA)
        sendSlotLock.lock()
        let staleRejected = pendingVideoFrames.isEmpty && awaitingFirstKeyframe
        sendSlotLock.unlock()
        guard staleRejected, checkIdrAccepted(), checkIdrAccepted() else { return false }

        streamSetupSim() // B rebuilds capture: client=2, encoder=4, slot=4
        guard checkIdrAccepted() else { return false }

        attachSim(a) // A retakes over reusing capture: client=3, encoder=5, slot=5
        guard checkIdrAccepted() else { return false }

        streamSetupSim() // A after rebuild: client=3, encoder=6, slot=6
        guard checkIdrAccepted() else { return false }

        // Verify congestion width downshift flag is cleared on teardown so subsequent LAN connection gets 3456!
        didDownshiftWidthForCongestion = true
        teardownCaptureOnCaptureQueue()
        guard !didDownshiftWidthForCongestion else { return false }

        // Verify busy-send 0x10 IDR request coalescing + unconditional consumeForceKeyframeFlag():
        // When an IDR for currentEncodeEpoch is already queued (or in-flight), repeated 0x10 requests MUST coalesce!
        attachSim(a)
        sendSlotLock.lock()
        isDrainingSendQueue = true
        forceNextKeyframe = false
        awaitingFirstKeyframe = false
        idrRequestsReceivedCount = 0
        sendSlotLock.unlock()
        lastIdrReqTime = 0
        let firstAccepted = handleKeyframeRequestOnCaptureQueue(now: 100.0)
        // With vtSession == nil, forceNextKeyframe is now armed; second request in same epoch must coalesce!
        let dupWhileArmed = handleKeyframeRequestOnCaptureQueue(now: 102.0)
        guard firstAccepted && !dupWhileArmed else { return false }

        stateLock.lock()
        let coalesceEpoch = currentEncodeEpoch
        stateLock.unlock()
        _ = consumeForceKeyframeFlag()
        enqueueEncodedVideoBundle(Data([0x11, 0x22, 0x33]), isKeyframe: true, frameEpoch: coalesceEpoch)
        enqueueEncodedVideoBundle(Data([0x44, 0x55]), isKeyframe: false, frameEpoch: coalesceEpoch)
        let dupWhileQueued = handleKeyframeRequestOnCaptureQueue(now: 104.0)
        sendSlotLock.lock()
        let queuedCount = pendingVideoFrames.count
        let forceStillClear = !forceNextKeyframe
        let reqTotal = idrRequestsReceivedCount
        sendSlotLock.unlock()
        guard !dupWhileQueued && queuedCount == 2 && forceStillClear && reqTotal == 3 else { return false }

        // Verify per-peer sticky weak-network isolation (Peer A weak VPN never downshifts Peer B!)
        stickyRoutedPeerUntilUptime["100.64.12.8"] = ProcessInfo.processInfo.systemUptime + 60.0
        guard stickyRoutedPeerUntilUptime["100.64.99.9"] == nil else { return false }
        stickyRoutedPeerUntilUptime.removeAll()

        stateLock.lock()
        activeClient = nil
        sendSlotLock.lock()
        isDrainingSendQueue = false
        resetSendSlotLocked(for: nil, encodeEpoch: currentEncodeEpoch)
        sendSlotLock.unlock()
        stateLock.unlock()
        return true
    }
}

// MARK: - Self-Test (Intranet Codec + /20 Subnet + PHDV Preemption + OTA IPA/HMAC + VNC Inspector)

private func buildMinimalStoredZipForSelfTest(entryPath: String, content: Data) -> Data {
    let nameData = Data(entryPath.utf8)
    let crc: UInt32 = content.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return 0 }
        return UInt32(truncatingIfNeeded: zlib.crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(content.count)))
    }
    func appendU16LE(_ out: inout Data, _ v: UInt16) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }
    func appendU32LE(_ out: inout Data, _ v: UInt32) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }

    var zip = Data()
    // Local file header
    appendU32LE(&zip, 0x0403_4B50)
    appendU16LE(&zip, 20)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0) // Stored (method 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU32LE(&zip, crc)
    appendU32LE(&zip, UInt32(content.count))
    appendU32LE(&zip, UInt32(content.count))
    appendU16LE(&zip, UInt16(nameData.count))
    appendU16LE(&zip, 0)
    zip.append(nameData)
    zip.append(content)

    let cdOffset = UInt32(zip.count)
    // Central directory header
    appendU32LE(&zip, 0x0201_4B50)
    appendU16LE(&zip, 20)
    appendU16LE(&zip, 20)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU32LE(&zip, crc)
    appendU32LE(&zip, UInt32(content.count))
    appendU32LE(&zip, UInt32(content.count))
    appendU16LE(&zip, UInt16(nameData.count))
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU32LE(&zip, 0)
    appendU32LE(&zip, 0) // local header offset = 0
    zip.append(nameData)

    let cdSize = UInt32(zip.count) - cdOffset
    // End of central directory
    appendU32LE(&zip, 0x0605_4B50)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 0)
    appendU16LE(&zip, 1)
    appendU16LE(&zip, 1)
    appendU32LE(&zip, cdSize)
    appendU32LE(&zip, cdOffset)
    appendU16LE(&zip, 0)
    return zip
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

    // /20 corporate subnet & VPN/CGNAT classification self-test
    let ip244: UInt32 = (10 << 24) | (79 << 16) | (244 << 8) | 249
    let ip241: UInt32 = (10 << 24) | (79 << 16) | (241 << 8) | 59
    let ipOther: UInt32 = (10 << 24) | (37 << 16) | (115 << 8) | 130
    let cgnatA: UInt32 = (100 << 24) | (64 << 16) | (12 << 8) | 8
    let cgnatB: UInt32 = (100 << 24) | (64 << 16) | (12 << 8) | 9
    let mask20: UInt32 = 0xFFFF_F000
    guard IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ip241, maskHostOrder: mask20, ifName: "en0", ifFlags: IFF_UP),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ipOther, maskHostOrder: mask20, ifName: "en0", ifFlags: IFF_UP),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ip241, maskHostOrder: mask20, ifName: "utun3", ifFlags: IFF_UP),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ip241, maskHostOrder: mask20, ifName: "en0", ifFlags: IFF_UP | IFF_POINTOPOINT),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: cgnatA, peerHostOrder: cgnatB, maskHostOrder: 0xFFFF_0000, ifName: "en0", ifFlags: IFF_UP),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ip241, maskHostOrder: 0, ifName: "en0", ifFlags: IFF_UP),
          !IntranetH264DesktopServer.isSameIpv4Subnet(localHostOrder: ip244, peerHostOrder: ip241, maskHostOrder: 0xFFFF_FFFF, ifName: "en0", ifFlags: IFF_UP) else {
        fputs("[FAIL] /20 subnet & VPN/CGNAT classifier check failed\n", stderr)
        return 1
    }

    // Strict column-4 .5900 VNC parser self-test
    let sampleLoopbackAndOutbound = """
    tcp4       0      0  *.5900                 *.*                    LISTEN
    tcp4       0      0  127.0.0.1.5900         127.0.0.1.54321        ESTABLISHED
    tcp6       0      0  ::1.5900               ::1.54322              ESTABLISHED
    tcp4       0      0  10.79.244.249.55123    10.79.241.59.5900      ESTABLISHED
    """
    let parsedIdle = MacSessionLockController.parseNetstatVncOutput(sampleLoopbackAndOutbound)
    let parsedRemote = MacSessionLockController.parseNetstatVncOutput(
        sampleLoopbackAndOutbound + "\ntcp4       0      0  10.79.244.249.5900     10.79.241.59.60122     ESTABLISHED\n"
    )
    guard parsedIdle.listening && !parsedIdle.remoteEstablished && parsedRemote.listening && parsedRemote.remoteEstablished else {
        fputs("[FAIL] VNC :5900 column-4 / loopback parser check failed\n", stderr)
        return 1
    }

    // Private runtime directory <= 100-byte Unix socket path limit check (createIfMissing: false avoids leaving /private/tmp/phud-<uid> side effects)
    let runDir = RuntimeIpcDirectory.resolvePath(createIfMissing: false)
    let longHomeRunDir = RuntimeIpcDirectory.resolvePath(homeOverride: "/Users/" + String(repeating: "a", count: 110), createIfMissing: false)
    guard runDir.hasPrefix("/"),
          ("\(runDir)/sck-audio.sock").utf8.count <= 100,
          ("\(longHomeRunDir)/sck-audio.sock").utf8.count <= 100,
          longHomeRunDir.hasPrefix("/private/tmp/phud-") else {
        fputs("[FAIL] RuntimeIpcDirectory <= 100-byte socket path check failed\n", stderr)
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
    let supFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeSuperseded, payload: Data("SUPERSEDED".utf8))
    let hbFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeIdleHeartbeat, flags: 0x03)
    let lockPendingFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeLockState, payload: Data("LOCK_STATE:PENDING".utf8))
    let phdvCfgWithEpoch = PhdvWireCodec.buildVideoConfigPayload(
        encW: 1920,
        encH: 1080,
        logicalW: 1440,
        logicalH: 900,
        sps: Data([0x67, 0x64, 0x00, 0x2A]),
        pps: Data([0x68, 0xEE, 0x3C, 0x80]),
        encodeEpoch: 0x0102030405060708
    )
    let lockSyncPayload = PhdvWireCodec.buildLockSyncPayload(stateByte: 1, lockSeq: 7, encodeEpoch: 19)
    let lockSyncFrame = PhdvWireCodec.buildFrame(type: PhdvWireCodec.typeLockSync, payload: lockSyncPayload)
    guard phdvCfg.count == 20,
          phdvCfgWithEpoch.count == 28,
          phdvCfgWithEpoch[20] == 0x01, phdvCfgWithEpoch[27] == 0x08,
          phdvFrame.count == 30,
          phdvFrame[0] == 0x50, phdvFrame[1] == 0x48, phdvFrame[2] == 0x44, phdvFrame[3] == 0x56,
          phdvFrame[4] == 0x02, phdvFrame[9] == 20,
          supFrame.count == 20, supFrame[4] == 0x16, supFrame[9] == 10,
          hbFrame.count == 10, hbFrame[4] == 0x17, hbFrame[5] == 0x03, hbFrame[9] == 0,
          lockPendingFrame[4] == 0x18,
          lockSyncPayload.count == 17, lockSyncFrame[4] == 0x1A, lockSyncPayload[0] == 1, lockSyncPayload[8] == 7, lockSyncPayload[16] == 19,
          PhdvWireCodec.sanitizeDisconnectReason(Array("glasses_unplug\n".utf8)) == "GLASSES_UNPLUG",
          PhdvWireCodec.sanitizeDisconnectReason(Array("user_btn\"bad".utf8)) == "USER_BTN" else {
        fputs("[FAIL] PHDV 10-byte framing / SUPERSEDED / IDLE_HEARTBEAT / LOCK_STATE / LOCK_SYNC self-test failed\n", stderr)
        return 1
    }

    // Port 65534 -> derived video port 65535 boundary check
    guard PocketHudVoiceConfig.isValidVoicePort(1024),
          PocketHudVoiceConfig.isValidVoicePort(65534),
          !PocketHudVoiceConfig.isValidVoicePort(65535),
          PocketHudVoiceConfig.clampVoicePort(65534) == 65534,
          PocketHudVoiceConfig.derivedVideoPort(forVoicePort: 65534) == 65535,
          PocketHudVoiceConfig.isValidDerivedVideoPort(65535) else {
        fputs("[FAIL] Port 65534 -> 65535 boundary check failed\n", stderr)
        return 1
    }

    // Same-network handover epoch synchronization & congestion downshift teardown recovery check
    let testVideoServer = IntranetH264DesktopServer()
    guard testVideoServer.runHandoverAndClaritySelfTest() else {
        fputs("[FAIL] Same-network handover sendSlotEncodeEpoch / teardown clarity self-test failed\n", stderr)
        return 1
    }

    // Strict token-bound CrossChannelSessionOwnershipTracker self-tests (6 scenarios):
    // 1) Bound voice-first + video across dual IPs (LAN + Seal VPN)
    // 2) Bound video-first + voice across dual IPs
    // 3) Unbound different IP (2s apart, video first then voice) -> isolated!
    // 4) Unbound same NAT egress IP (2s apart, video first then voice) -> isolated!
    // 5) Unbound reverse order (voice first then video) -> isolated!
    // 6) Rapid Phone A -> Phone B handover (late END_SESSION & late 0x13 strictly rejected!)
    do {
        let tokA = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
        let tokB = "f0e1d2c3b4a5968778695a4b3c2d1e0f"

        // Case 1: Bound (voice first on LAN IP, then video on Seal CGNAT IP with matching token)
        var boundVoiceFirst = CrossChannelSessionOwnershipTracker()
        boundVoiceFirst.observeBridgePid(4200)
        let bfVid = (id: UUID(), peerIp: "100.64.12.8", attachedUptime: 101.2)
        boundVoiceFirst.observeVoiceSession(sessionId: 1, connected: true, peerIp: "10.79.241.59", nowUptime: 100.0, activeVideo: nil, sessionToken: tokA)
        boundVoiceFirst.observeActiveVideo(id: bfVid.id, peerIp: bfVid.peerIp, attachedUptime: bfVid.attachedUptime, currentVoiceSessionId: 1, currentVoiceConnected: true, currentVoicePeerIp: "10.79.241.59", sessionToken: tokA, currentVoiceSessionToken: tokA)
        let bfVidPerm = boundVoiceFirst.canVideoOriginTerminateOrLock(videoOrigin: bfVid.id, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideoId: bfVid.id)
        let bfVoicePerm = boundVoiceFirst.evaluateVoiceTerminationOwnership(voiceSessionId: 1, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideo: bfVid)
        guard bfVidPerm.allowDisconnectVideo && bfVidPerm.allowEndVoiceAndLock && bfVidPerm.boundVoiceSessionId == 1,
              bfVoicePerm.allowEndVoice && bfVoicePerm.allowDisconnectBoundVideo && bfVoicePerm.boundVideoId == bfVid.id && bfVoicePerm.allowLockMac else {
            fputs("[FAIL] CrossChannelSessionOwnershipTracker Case 1 (bound voice-first dual-IP) failed\n", stderr)
            return 1
        }

        // Case 2: Bound (video first on LAN IP, then voice on Seal CGNAT IP with matching token)
        var boundVidFirst = CrossChannelSessionOwnershipTracker()
        boundVidFirst.observeBridgePid(4200)
        let vfVid = (id: UUID(), peerIp: "10.79.241.59", attachedUptime: 200.0)
        boundVidFirst.observeActiveVideo(id: vfVid.id, peerIp: vfVid.peerIp, attachedUptime: vfVid.attachedUptime, currentVoiceSessionId: 0, currentVoiceConnected: false, currentVoicePeerIp: "", sessionToken: tokA)
        boundVidFirst.observeVoiceSession(sessionId: 1, connected: true, peerIp: "100.64.12.8", nowUptime: 201.5, activeVideo: vfVid, sessionToken: tokA, activeVideoSessionToken: tokA)
        let vfVidPerm = boundVidFirst.canVideoOriginTerminateOrLock(videoOrigin: vfVid.id, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideoId: vfVid.id)
        let vfVoicePerm = boundVidFirst.evaluateVoiceTerminationOwnership(voiceSessionId: 1, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideo: vfVid)
        guard vfVidPerm.allowDisconnectVideo && vfVidPerm.allowEndVoiceAndLock && vfVidPerm.boundVoiceSessionId == 1,
              vfVoicePerm.allowEndVoice && vfVoicePerm.allowDisconnectBoundVideo && vfVoicePerm.boundVideoId == vfVid.id && vfVoicePerm.allowLockMac else {
            fputs("[FAIL] CrossChannelSessionOwnershipTracker Case 2 (bound video-first dual-IP) failed\n", stderr)
            return 1
        }

        // Case 3 & 4: Unbound video A (192.168.1.42) then voice B 2s later (different IP 192.168.1.43 AND same NAT egress 192.168.1.42)
        for peerB in ["192.168.1.43", "192.168.1.42"] {
            var unboundVidFirst = CrossChannelSessionOwnershipTracker()
            unboundVidFirst.observeBridgePid(100)
            let uVid = (id: UUID(), peerIp: "192.168.1.42", attachedUptime: 103.0)
            unboundVidFirst.observeActiveVideo(id: uVid.id, peerIp: uVid.peerIp, attachedUptime: uVid.attachedUptime, currentVoiceSessionId: 0, currentVoiceConnected: false, currentVoicePeerIp: "")
            unboundVidFirst.observeActiveVideo(id: uVid.id, peerIp: uVid.peerIp, attachedUptime: uVid.attachedUptime, currentVoiceSessionId: 1, currentVoiceConnected: true, currentVoicePeerIp: peerB)
            unboundVidFirst.observeVoiceSession(sessionId: 1, connected: true, peerIp: peerB, nowUptime: 105.0, activeVideo: uVid)
            let uRes = unboundVidFirst.canVideoOriginTerminateOrLock(videoOrigin: uVid.id, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideoId: uVid.id)
            guard uRes.allowDisconnectVideo && !uRes.allowEndVoiceAndLock && uRes.boundVoiceSessionId == nil else {
                fputs("[FAIL] CrossChannelSessionOwnershipTracker Case 3/4 (unbound video-first \(peerB)) failed\n", stderr)
                return 1
            }
        }

        // Case 5: Unbound reverse order (voice A first, then video B 1.5s later on same IP with mismatched/empty tokens)
        var unboundRev = CrossChannelSessionOwnershipTracker()
        unboundRev.observeBridgePid(100)
        let revVid = (id: UUID(), peerIp: "192.168.1.42", attachedUptime: 101.5)
        unboundRev.observeVoiceSession(sessionId: 1, connected: true, peerIp: "192.168.1.42", nowUptime: 100.0, activeVideo: nil)
        unboundRev.observeActiveVideo(id: revVid.id, peerIp: revVid.peerIp, attachedUptime: revVid.attachedUptime, currentVoiceSessionId: 1, currentVoiceConnected: true, currentVoicePeerIp: "192.168.1.42")
        let revVoicePerm = unboundRev.evaluateVoiceTerminationOwnership(voiceSessionId: 1, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideo: revVid)
        let revVidPerm = unboundRev.canVideoOriginTerminateOrLock(videoOrigin: revVid.id, currentVoiceConnected: true, currentVoiceSessionId: 1, activeVideoId: revVid.id)
        guard revVoicePerm.allowEndVoice && !revVoicePerm.allowDisconnectBoundVideo && revVoicePerm.boundVideoId == nil && !revVoicePerm.allowLockMac,
              revVidPerm.allowDisconnectVideo && !revVidPerm.allowEndVoiceAndLock else {
            fputs("[FAIL] CrossChannelSessionOwnershipTracker Case 5 (unbound reverse order) failed\n", stderr)
            return 1
        }

        // Case 6: Rapid Phone A (tokA) -> Phone B (tokB) handover
        var tracker = CrossChannelSessionOwnershipTracker()
        tracker.observeBridgePid(4200)
        let uuidA = UUID()
        let uuidB = UUID()
        tracker.observeVoiceSession(sessionId: 1, connected: true, peerIp: "10.79.241.59", nowUptime: 100.0, activeVideo: nil, sessionToken: tokA)
        tracker.observeActiveVideo(id: uuidA, peerIp: "10.79.241.59", attachedUptime: 100.4, currentVoiceSessionId: 1, currentVoiceConnected: true, currentVoicePeerIp: "10.79.241.59", sessionToken: tokA, currentVoiceSessionToken: tokA)
        // Phone B takes over :48021 video BEFORE Phone A's :48020 voice session 1 closes
        tracker.observeActiveVideo(id: uuidB, peerIp: "10.79.241.59", attachedUptime: 100.9, currentVoiceSessionId: 1, currentVoiceConnected: true, currentVoicePeerIp: "10.79.241.59", sessionToken: tokB, currentVoiceSessionToken: tokA)
        let allowStaleVoiceEnd = tracker.canVoiceSessionTerminateOrLock(
            voiceSessionId: 1,
            eventPeerIp: "10.79.241.59",
            currentVoiceConnected: false,
            currentVoiceSessionId: 1,
            activeVideo: (id: uuidB, peerIp: "10.79.241.59", attachedUptime: 100.9)
        )
        // Phone B now connects :48020 voice session 2 with tokB; late 0x13 from uuidA arrives
        tracker.observeVoiceSession(sessionId: 2, connected: true, peerIp: "10.79.241.59", nowUptime: 101.1, activeVideo: (id: uuidB, peerIp: "10.79.241.59", attachedUptime: 100.9), sessionToken: tokB, activeVideoSessionToken: tokB)
        let staleVidPerm = tracker.canVideoOriginTerminateOrLock(
            videoOrigin: uuidA,
            currentVoiceConnected: true,
            currentVoiceSessionId: 2,
            activeVideoId: uuidB
        )
        let staleVidAfterIdlePerm = tracker.canVideoOriginTerminateOrLock(
            videoOrigin: uuidA,
            currentVoiceConnected: true,
            currentVoiceSessionId: 2,
            activeVideoId: nil
        )
        let activeBPerm = tracker.canVoiceSessionTerminateOrLock(
            voiceSessionId: 2,
            eventPeerIp: "10.79.241.59",
            currentVoiceConnected: true,
            currentVoiceSessionId: 2,
            activeVideo: (id: uuidB, peerIp: "10.79.241.59", attachedUptime: 100.9)
        )
        guard !allowStaleVoiceEnd,
              !staleVidPerm.allowDisconnectVideo && !staleVidPerm.allowEndVoiceAndLock,
              !staleVidAfterIdlePerm.allowDisconnectVideo && !staleVidAfterIdlePerm.allowEndVoiceAndLock,
              activeBPerm else {
            fputs("[FAIL] CrossChannelSessionOwnershipTracker Case 6 (rapid A->B handover) failed\n", stderr)
            return 1
        }
    }

    // OTA IPA Info.plist ZIP validation + HMAC<SHA256> formula check (v1.8.6 build 10806900; rejects <= 10805900 & 10804900 & 10704907)
    let validPlistXml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleIdentifier</key>
        <string>com.pockethud.voice.ios</string>
        <key>CFBundleShortVersionString</key>
        <string>1.8.6</string>
        <key>CFBundleVersion</key>
        <string>10806900</string>
    </dict>
    </plist>
    """
    let staleC1PlistXml = validPlistXml
        .replacingOccurrences(of: "<string>1.8.6</string>", with: "<string>1.8.5</string>")
        .replacingOccurrences(of: "<string>10806900</string>", with: "<string>10805900</string>")
    let stale174PlistXml = validPlistXml
        .replacingOccurrences(of: "<string>1.8.6</string>", with: "<string>1.7.4</string>")
        .replacingOccurrences(of: "<string>10806900</string>", with: "<string>10704907</string>")
    let validZip = buildMinimalStoredZipForSelfTest(
        entryPath: "Payload/PocketHUDVoiceiOS.app/Info.plist",
        content: Data(validPlistXml.utf8)
    )
    let staleC1Zip = buildMinimalStoredZipForSelfTest(
        entryPath: "Payload/PocketHUDVoiceiOS.app/Info.plist",
        content: Data(staleC1PlistXml.utf8)
    )
    let stale174Zip = buildMinimalStoredZipForSelfTest(
        entryPath: "Payload/PocketHUDVoiceiOS.app/Info.plist",
        content: Data(stale174PlistXml.utf8)
    )
    let traversalZip = buildMinimalStoredZipForSelfTest(
        entryPath: "Payload/../PocketHUDVoiceiOS.app/Info.plist",
        content: Data(validPlistXml.utf8)
    )
    let otaMac = PhdvWireCodec.computeOtaManifestHmacHex(
        authHex: authHex,
        version: "1.8.6",
        build: 10806900,
        size: validZip.count,
        sha256Hex: String(repeating: "a", count: 64)
    )
    guard let parsedIpa = OtaIpaValidator.validateIpaArchive(validZip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10806900),
          parsedIpa.version == "1.8.6",
          parsedIpa.buildNumber == 10806900,
          OtaIpaValidator.validateIpaArchive(validZip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10805900) == nil,
          OtaIpaValidator.validateIpaArchive(validZip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10704907) == nil,
          OtaIpaValidator.validateIpaArchive(staleC1Zip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10806900) == nil,
          OtaIpaValidator.validateIpaArchive(stale174Zip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10806900) == nil,
          OtaIpaValidator.validateIpaArchive(traversalZip, expectedBundleId: "com.pockethud.voice.ios", expectedMarketingVersion: "1.8.6", expectedBuildNumber: 10806900) == nil,
          otaMac.count == 64 else {
        fputs("[FAIL] OtaIpaValidator / OTA HMAC self-test failed\n", stderr)
        return 1
    }

    // MacInAppUpdater Ed25519 manifest signature verification & anti-downgrade / prerelease / digest-format gate check
    do {
        let validSha = String(repeating: "b", count: 64)
        let validSig = "2fd2a5aabde07fccef08aa50c1efb284ef974f8dc8b553cd98dee341e87fd0c4a2b3f61c9b073777e64544f6e19d02341191227e20d39ebe3e2e2dc75dc83e0e"
        let goodManifest: [String: Any] = [
            "version": "1.8.3",
            "marketing_version": "1.8.3",
            "build_number": 10803900,
            "is_prerelease": false,
            "voice_tag": "voice-v1.8.3",
            "manifest_sig_ed25519": validSig,
            "assets": [
                "macos_app_zip": [
                    "name": "ARMux-Safe-1.8.3-macos-app.zip",
                    "size_bytes": 1_240_000,
                    "sha256": validSha
                ]
            ]
        ]
        let goodData = try! JSONSerialization.data(withJSONObject: goodManifest)
        var unsignedManifest = goodManifest
        unsignedManifest.removeValue(forKey: "manifest_sig_ed25519")
        let unsignedData = try! JSONSerialization.data(withJSONObject: unsignedManifest)
        var forgedSigManifest = goodManifest
        forgedSigManifest["manifest_sig_ed25519"] = "3" + String(validSig.dropFirst())
        let forgedSigData = try! JSONSerialization.data(withJSONObject: forgedSigManifest)
        var tamperedZipManifest = goodManifest
        tamperedZipManifest["assets"] = [
            "macos_app_zip": [
                "name": "ARMux-Safe-1.8.3-macos-app.zip",
                "size_bytes": 1_240_000,
                "sha256": String(repeating: "c", count: 64)
            ]
        ]
        let tamperedZipData = try! JSONSerialization.data(withJSONObject: tamperedZipManifest)
        var fractionalManifest = goodManifest
        fractionalManifest["build_number"] = 10803900.75
        let fractionalData = try! JSONSerialization.data(withJSONObject: fractionalManifest)
        var prereleaseManifest = goodManifest
        prereleaseManifest["is_prerelease"] = true
        let prereleaseData = try! JSONSerialization.data(withJSONObject: prereleaseManifest)

        guard let parsedPlan = MacInAppUpdater.parseVerifiedManifest(data: goodData, expectedVersion: "1.8.3", currentBuildNumber: 10802900),
              parsedPlan.version == "1.8.3",
              parsedPlan.buildNumber == 10803900,
              parsedPlan.zipSha256 == validSha,
              MacInAppUpdater.parseVerifiedManifest(data: unsignedData, expectedVersion: "1.8.3", currentBuildNumber: 10802900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: forgedSigData, expectedVersion: "1.8.3", currentBuildNumber: 10802900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: tamperedZipData, expectedVersion: "1.8.3", currentBuildNumber: 10802900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: fractionalData, expectedVersion: "1.8.3", currentBuildNumber: 10802900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: goodData, expectedVersion: "1.8.3", currentBuildNumber: 10803900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: goodData, expectedVersion: "1.8.2", currentBuildNumber: 10802900) == nil,
              MacInAppUpdater.parseVerifiedManifest(data: prereleaseData, expectedVersion: "1.8.3", currentBuildNumber: 10802900) == nil else {
            fputs("[FAIL] MacInAppUpdater manifest verification self-test failed\n", stderr)
            return 1
        }
    }

    // StartupPermissionReconciler full 16-combination matrix + multi-step relaunch regression gate
    do {
        let curSha = "sha-v180-c3"
        let oldSha = "sha-v174-c7"
        let contexts: [(StartupPermissionReconciler.LaunchKind, [String: Any], Bool)] = [
            (.sameBuild, ["last_exec_sha256": curSha, "ever_granted_sc": true, "ever_granted_ax": true], true),
            (.knownUpgrade, ["last_exec_sha256": oldSha, "ever_granted_sc": true, "ever_granted_ax": true], true),
            (.legacyMigration, [:], true),
            (.freshInstall, [:], false),
        ]
        for (expectedKind, initStamp, hasPrior) in contexts {
            for sc in [false, true] {
                for ax in [false, true] {
                    let d = StartupPermissionReconciler.evaluate(
                        execSha: curSha,
                        stamp: initStamp,
                        hasPriorInstallEvidence: hasPrior,
                        scGranted: sc,
                        axGranted: ax
                    )
                    let expActions: [Bool]
                    switch expectedKind {
                    case .sameBuild:
                        expActions = [false, false, false, false]
                    case .knownUpgrade, .legacyMigration:
                        expActions = [!sc, !sc, !ax, !ax]
                    case .freshInstall:
                        expActions = [false, !sc, false, !ax]
                    }
                    let gotActions = [d.resetSc, d.promptSc, d.resetAx, d.promptAx]
                    guard d.kind == expectedKind, gotActions == expActions,
                          (d.updatedStamp["last_exec_sha256"] as? String) == curSha else {
                        fputs("[FAIL] StartupPermissionReconciler 16-matrix mismatch for \(expectedKind.rawValue) sc=\(sc) ax=\(ax): got kind=\(d.kind.rawValue) actions=\(gotActions)\n", stderr)
                        return 1
                    }
                }
            }
        }
        // Verify subsequent relaunch after freshInstall / knownUpgrade / legacyMigration becomes sameBuild (zero reset, zero prompt)
        let firstFresh = StartupPermissionReconciler.evaluate(execSha: curSha, stamp: [:], hasPriorInstallEvidence: false, scGranted: true, axGranted: false)
        let secondRelaunch = StartupPermissionReconciler.evaluate(execSha: curSha, stamp: firstFresh.updatedStamp, hasPriorInstallEvidence: true, scGranted: false, axGranted: false)
        guard firstFresh.kind == .freshInstall, !firstFresh.resetSc, !firstFresh.promptSc, !firstFresh.resetAx, firstFresh.promptAx,
              secondRelaunch.kind == .sameBuild, !secondRelaunch.resetSc, !secondRelaunch.promptSc, !secondRelaunch.resetAx, !secondRelaunch.promptAx else {
            fputs("[FAIL] StartupPermissionReconciler freshInstall -> sameBuild relaunch transition failed\n", stderr)
            return 1
        }
    }

    // Compiled -O subprocess --status-json 4-state verification (connected / idle_running / not_running / unknown)
    do {
        let selfExec = CommandLine.arguments[0]
        func runStatusSubprocess(extraEnv: [String: String]) -> [String: Any]? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: selfExec)
            p.arguments = ["--status-json"]
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "ARMUX_IPC_RUN_DIR_OVERRIDE")
            env.removeValue(forKey: "ARMUX_STATUS_RUN_DIRS_OVERRIDE")
            env.removeValue(forKey: "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID")
            env.removeValue(forKey: "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE")
            for (k, v) in extraEnv { env[k] = v }
            p.environment = env
            let outPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            try? p.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }

        // Default un-overridden path resolution check under compiled -O
        guard let defaultObj = runStatusSubprocess(extraEnv: [:]),
              let defaultResolved = defaultObj["resolved_run_dir"] as? String,
              defaultResolved.hasPrefix("/") else {
            fputs("[FAIL] --status-json default resolved_run_dir check failed\n", stderr)
            return 1
        }

        let tmpBase = (NSTemporaryDirectory() as NSString).appendingPathComponent("armux-st4-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(atPath: tmpBase) }
        guard RuntimeIpcDirectory.ensureOwned0700Directory(tmpBase) else {
            fputs("[FAIL] Failed to create 0700 self-test temp dir\n", stderr)
            return 1
        }
        let myPid = Int(ProcessInfo.processInfo.processIdentifier)
        let myUid = Int(Darwin.getuid())

        // 1) not_running
        guard let sNotRun = runStatusSubprocess(extraEnv: [
            "ARMUX_STATUS_RUN_DIRS_OVERRIDE": tmpBase,
            "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID": "0",
            "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE": "0"
        ]),
        (sNotRun["status_state"] as? String) == "not_running",
        (sNotRun["app_running"] as? Bool) == false,
        (sNotRun["state_unknown"] as? Bool) == false else {
            fputs("[FAIL] --status-json 4-state (not_running) check failed\n", stderr)
            return 1
        }

        // 2) idle_running
        let idleJson: [String: Any] = [
            "running": true,
            "terminating": false,
            "pid": myPid,
            "owner_uid": myUid,
            "bundle_path": "/Applications/ARMux-Safe.app",
            "has_active_client": false,
            "disconnect_grace_active": false,
            "awaiting_lock_confirmation": false,
            "auto_lock_enabled": true,
            "screen_locked": false,
            "lock_state": "LOCK_STATE:UNLOCKED",
            "ts": Int(Date().timeIntervalSince1970)
        ]
        _ = RuntimeIpcDirectory.writeOwnedAtomic0600(
            path: "\(tmpBase)/app-status.json",
            data: try! JSONSerialization.data(withJSONObject: idleJson)
        )
        guard let sIdle = runStatusSubprocess(extraEnv: [
            "ARMUX_STATUS_RUN_DIRS_OVERRIDE": tmpBase,
            "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID": "0",
            "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE": "0"
        ]),
        (sIdle["status_state"] as? String) == "idle_running",
        (sIdle["app_running"] as? Bool) == true,
        (sIdle["state_unknown"] as? Bool) == false,
        (sIdle["has_active_client"] as? Bool) == false else {
            fputs("[FAIL] --status-json 4-state (idle_running) check failed\n", stderr)
            return 1
        }

        // 3) connected
        var connJson = idleJson
        connJson["has_active_client"] = true
        connJson["video_connected"] = true
        _ = RuntimeIpcDirectory.writeOwnedAtomic0600(
            path: "\(tmpBase)/app-status.json",
            data: try! JSONSerialization.data(withJSONObject: connJson)
        )
        guard let sConn = runStatusSubprocess(extraEnv: [
            "ARMUX_STATUS_RUN_DIRS_OVERRIDE": tmpBase,
            "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID": "0",
            "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE": "0"
        ]),
        (sConn["status_state"] as? String) == "connected",
        (sConn["app_running"] as? Bool) == true,
        (sConn["state_unknown"] as? Bool) == false,
        (sConn["has_active_client"] as? Bool) == true else {
            fputs("[FAIL] --status-json 4-state (connected) check failed\n", stderr)
            return 1
        }

        // 4a) unknown (corrupt app-status.json)
        _ = RuntimeIpcDirectory.writeOwnedAtomic0600(
            path: "\(tmpBase)/app-status.json",
            data: Data("{corrupt_json".utf8)
        )
        guard let sUnkCorrupt = runStatusSubprocess(extraEnv: [
            "ARMUX_STATUS_RUN_DIRS_OVERRIDE": tmpBase,
            "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID": "0",
            "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE": "0"
        ]),
        (sUnkCorrupt["status_state"] as? String) == "unknown",
        (sUnkCorrupt["state_unknown"] as? Bool) == true else {
            fputs("[FAIL] --status-json 4-state (unknown corrupt json) check failed\n", stderr)
            return 1
        }

        // 4b) unknown (running process exists without app-status.json snapshot)
        try? FileManager.default.removeItem(atPath: "\(tmpBase)/app-status.json")
        guard let sUnkMissing = runStatusSubprocess(extraEnv: [
            "ARMUX_STATUS_RUN_DIRS_OVERRIDE": tmpBase,
            "ARMUX_STATUS_FORCE_EXTRA_LIVE_PID": "\(myPid)",
            "ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE": "0"
        ]),
        (sUnkMissing["status_state"] as? String) == "unknown",
        (sUnkMissing["state_unknown"] as? Bool) == true,
        (sUnkMissing["app_running"] as? Bool) == true else {
            fputs("[FAIL] --status-json 4-state (unknown missing snapshot with live proc) check failed\n", stderr)
            return 1
        }
    }

    _ = MacSessionLockController.isScreenLocked()
    _ = MacSessionLockController.queryVncPortStateThrottled()

    print("[OK] ARMux-Safe v\(VoiceAppDelegate.appDisplayVersion) 60fps VideoToolbox + 4-Tier ABR + Skydive Voice + ARD Unlock self-test passed.")
    return 0
}

private func isPosixPidAlive(_ pid: Int32) -> Bool {
    guard pid > 1 else { return false }
    if Darwin.kill(pid, 0) == 0 {
        return true
    }
    return Darwin.errno == EPERM
}

private func findLiveOwnedArmuxPidsExcludingSelf() -> [Int32] {
    let env = ProcessInfo.processInfo.environment
    if let forcedRaw = env["ARMUX_STATUS_FORCE_EXTRA_LIVE_PID"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
        if let forcedPid = Int32(forcedRaw), forcedPid > 1, isPosixPidAlive(forcedPid) {
            return [forcedPid]
        }
        return []
    }

    let myUid = Darwin.getuid()
    let selfPid = ProcessInfo.processInfo.processIdentifier
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(myUid)]
    var byteSize: Int = 0
    guard Darwin.sysctl(&mib, 4, nil, &byteSize, nil, 0) == 0, byteSize > 0 else {
        return []
    }
    let allocBytes = byteSize + 16 * MemoryLayout<kinfo_proc>.stride
    let count = allocBytes / MemoryLayout<kinfo_proc>.stride
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
    var actualBytes = allocBytes
    let rc = procs.withUnsafeMutableBytes { rawBuf -> Int32 in
        guard let base = rawBuf.baseAddress else { return -1 }
        return Darwin.sysctl(&mib, 4, base, &actualBytes, nil, 0)
    }
    guard rc == 0, actualBytes >= MemoryLayout<kinfo_proc>.stride else {
        return []
    }

    typealias ProcPidPathFn = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32) -> Int32
    let pidPathSym = Darwin.dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pidpath")
    let procPidPath: ProcPidPathFn? = pidPathSym.map { unsafeBitCast($0, to: ProcPidPathFn.self) }

    let actualCount = actualBytes / MemoryLayout<kinfo_proc>.stride
    var found: [Int32] = []
    for idx in 0..<actualCount {
        let kp = procs[idx]
        let pid = kp.kp_proc.p_pid
        if pid <= 1 || pid == selfPid { continue }
        if kp.kp_eproc.e_ucred.cr_uid != myUid { continue }
        if kp.kp_proc.p_stat == SZOMB { continue }

        var commTuple = kp.kp_proc.p_comm
        let comm = withUnsafePointer(to: &commTuple) { ptr -> String in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cPtr in
                String(cString: cPtr)
            }
        }
        if comm == "ARMuxSafe" || comm.hasPrefix("pockethud-voice") {
            if let fn = procPidPath {
                var pathBuf = [CChar](repeating: 0, count: 4096)
                let n = pathBuf.withUnsafeMutableBytes { rb -> Int32 in
                    guard let b = rb.baseAddress else { return 0 }
                    return fn(pid, b, UInt32(rb.count))
                }
                if n > 0 {
                    let fullPath = String(cString: pathBuf)
                    if fullPath.hasSuffix("/Contents/MacOS/ARMuxSafe") || fullPath.hasSuffix("/Contents/MacOS/pockethud-voice-bridge") {
                        found.append(pid)
                    }
                    continue
                }
            }
            found.append(pid)
        }
    }
    return found
}

private func readLiveAppIpcState() -> (
    appRunning: Bool,
    appPid: Int32,
    ownerUid: UInt32,
    bundlePath: String,
    hasActiveClient: Bool,
    disconnectGraceActive: Bool,
    awaitingLockConfirmation: Bool,
    autoLockEnabled: Bool,
    screenLocked: Bool,
    statusState: String,
    stateUnknown: Bool,
    diagnosticReason: String,
    resolvedRunDir: String,
    checkedDirs: [String]
) {
    let env = ProcessInfo.processInfo.environment
    let myUid = Darwin.getuid()
    let lockedNow: Bool = {
        if let ov = env["ARMUX_STATUS_SCREEN_LOCKED_OVERRIDE"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return ov == "1" || ov.lowercased() == "true"
        }
        return MacSessionLockController.isScreenLocked()
    }()

    var candidateDirs: [String] = []
    func addCandidateDir(_ raw: String) {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.count > 1 && clean.hasSuffix("/") { clean.removeLast() }
        if clean.hasPrefix("/") && !candidateDirs.contains(clean) {
            candidateDirs.append(clean)
        }
    }

    if let listOv = env["ARMUX_STATUS_RUN_DIRS_OVERRIDE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !listOv.isEmpty {
        for part in listOv.split(separator: ":") {
            addCandidateDir(String(part))
        }
    } else if let singleOv = env["ARMUX_IPC_RUN_DIR_OVERRIDE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !singleOv.isEmpty {
        addCandidateDir(singleOv)
    } else {
        let primaryCalc = RuntimeIpcDirectory.resolvePath(createIfMissing: false)
        addCandidateDir(primaryCalc)
        let acctHome = RuntimeIpcDirectory.resolveAccountHomeDirectory()
        if !acctHome.isEmpty {
            addCandidateDir("\(acctHome)/.pockethud-voice/run")
        }
        if let envHome = env["HOME"], envHome.hasPrefix("/") {
            var cleanHome = envHome
            while cleanHome.count > 1 && cleanHome.hasSuffix("/") { cleanHome.removeLast() }
            addCandidateDir("\(cleanHome)/.pockethud-voice/run")
        }
        addCandidateDir("/private/tmp/phud-\(myUid)")
    }

    var defaultAutoLock = true
    let acctHomeForCfg = RuntimeIpcDirectory.resolveAccountHomeDirectory()
    if !acctHomeForCfg.isEmpty {
        let cfgPath = "\(acctHomeForCfg)/.pockethud-voice/config.json"
        if let cfgObj = RuntimeIpcDirectory.readOwnedJsonObjectReadOnly(path: cfgPath).dict,
           let al = cfgObj["autoLockOnDisconnect"] as? Bool {
            defaultAutoLock = al
        }
    }

    var probeErrors: [String] = []
    var bestSnapshot: (
        dir: String,
        pid: Int32,
        ts: Int,
        running: Bool,
        terminating: Bool,
        bundlePath: String,
        hasActive: Bool,
        graceActive: Bool,
        awaitingLock: Bool,
        autoLock: Bool,
        lockState: String
    )? = nil
    var liveVoiceConnected = false
    var liveVoiceBridgePid: Int32 = 0
    var selectedRunDir = candidateDirs.first ?? "/private/tmp/phud-\(myUid)"

    for dir in candidateDirs {
        let dirCheck = RuntimeIpcDirectory.inspectOwnedDirectoryReadOnly(dir)
        if !dirCheck.exists {
            continue
        }
        if !dirCheck.valid {
            probeErrors.append("\(dir):\(dirCheck.error ?? "invalid_dir")")
            continue
        }

        let appStatusPath = "\(dir)/app-status.json"
        let appRead = RuntimeIpcDirectory.readOwnedJsonObjectReadOnly(path: appStatusPath)
        if appRead.exists {
            if let err = appRead.error {
                probeErrors.append("\(appStatusPath):\(err)")
            } else if let obj = appRead.dict {
                guard let hasActiveVal = obj["has_active_client"] as? Bool,
                      let awaitLockVal = obj["awaiting_lock_confirmation"] as? Bool else {
                    probeErrors.append("\(appStatusPath):missing_required_bool_fields")
                    continue
                }
                let recordedUid = (obj["owner_uid"] as? NSNumber)?.uint32Value ?? UInt32.max
                let pid = (obj["pid"] as? NSNumber)?.int32Value ?? 0
                if recordedUid != myUid {
                    probeErrors.append("\(appStatusPath):owner_uid_mismatch")
                } else if isPosixPidAlive(pid) {
                    let ts = (obj["ts"] as? NSNumber)?.intValue ?? 0
                    let runningFlag = (obj["running"] as? Bool) ?? true
                    let terminatingFlag = (obj["terminating"] as? Bool) ?? false
                    let bp = (obj["bundle_path"] as? String) ?? Bundle.main.bundleURL.standardizedFileURL.path
                    let vidConn = (obj["video_connected"] as? Bool) ?? false
                    let voxConn = (obj["voice_connected"] as? Bool) ?? false
                    let graceVal = (obj["disconnect_grace_active"] as? Bool) ?? false
                    let alVal = (obj["auto_lock_enabled"] as? Bool) ?? defaultAutoLock
                    let lockStateStr = (obj["lock_state"] as? String) ?? ""
                    let combinedActive = hasActiveVal || vidConn || voxConn
                    if bestSnapshot == nil || ts >= bestSnapshot!.ts {
                        bestSnapshot = (
                            dir: dir,
                            pid: pid,
                            ts: ts,
                            running: runningFlag,
                            terminating: terminatingFlag,
                            bundlePath: bp.isEmpty ? Bundle.main.bundleURL.standardizedFileURL.path : bp,
                            hasActive: combinedActive,
                            graceActive: graceVal,
                            awaitingLock: awaitLockVal,
                            autoLock: alVal,
                            lockState: lockStateStr
                        )
                        selectedRunDir = dir
                    }
                }
            }
        }

        let voiceStatusPath = "\(dir)/voice-session.json"
        let voiceRead = RuntimeIpcDirectory.readOwnedJsonObjectReadOnly(path: voiceStatusPath)
        if voiceRead.exists {
            if let err = voiceRead.error {
                probeErrors.append("\(voiceStatusPath):\(err)")
            } else if let vobj = voiceRead.dict {
                let bpid = (vobj["bridge_pid"] as? NSNumber)?.int32Value ?? 0
                if isPosixPidAlive(bpid) {
                    liveVoiceBridgePid = bpid
                    if (vobj["connected"] as? Bool) == true {
                        liveVoiceConnected = true
                    }
                }
            }
        }
    }

    let extraLivePids = findLiveOwnedArmuxPidsExcludingSelf()
    var appRunning = false
    var appPid: Int32 = 0
    var bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
    var hasActive = liveVoiceConnected
    var graceActive = false
    var awaitingLock = false
    var autoLock = defaultAutoLock
    var statusState = "not_running"
    var stateUnknown = false
    var diagReason = "ok"

    if let snap = bestSnapshot {
        appPid = snap.pid
        appRunning = snap.running || snap.terminating
        bundlePath = snap.bundlePath
        hasActive = snap.hasActive || liveVoiceConnected
        graceActive = lockedNow ? false : snap.graceActive
        awaitingLock = lockedNow ? false : snap.awaitingLock
        autoLock = snap.autoLock
        let lockPendingUnlocked = !lockedNow && (graceActive || awaitingLock || snap.lockState == "LOCK_STATE:PENDING")

        if !probeErrors.isEmpty {
            statusState = "unknown"
            stateUnknown = true
            diagReason = probeErrors.joined(separator: ";")
        } else if !snap.running && !snap.terminating {
            statusState = "unknown"
            stateUnknown = true
            diagReason = "live_pid_marked_not_running"
        } else if hasActive || snap.terminating || lockPendingUnlocked {
            statusState = "connected"
            stateUnknown = false
            diagReason = hasActive ? "active_session" : (snap.terminating ? "terminating_in_progress" : "lock_confirmation_pending")
        } else {
            statusState = "idle_running"
            stateUnknown = false
            diagReason = "idle_verified"
        }
    } else if !probeErrors.isEmpty {
        appRunning = !extraLivePids.isEmpty || liveVoiceBridgePid > 0
        appPid = extraLivePids.first ?? liveVoiceBridgePid
        statusState = "unknown"
        stateUnknown = true
        diagReason = probeErrors.joined(separator: ";")
    } else if !extraLivePids.isEmpty || liveVoiceBridgePid > 0 {
        appRunning = true
        appPid = extraLivePids.first ?? liveVoiceBridgePid
        statusState = "unknown"
        stateUnknown = true
        diagReason = "live_process_without_app_status_snapshot"
    } else {
        appRunning = false
        appPid = 0
        statusState = "not_running"
        stateUnknown = false
        diagReason = "no_live_process_or_snapshot"
    }

    return (
        appRunning,
        appPid,
        myUid,
        bundlePath,
        hasActive,
        graceActive,
        awaitingLock,
        autoLock,
        lockedNow,
        statusState,
        stateUnknown,
        diagReason,
        selectedRunDir,
        candidateDirs
    )
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

if CommandLine.arguments.contains("--status-json") {
    let st = readLiveAppIpcState()
    let payload: [String: Any] = [
        "app_running": st.appRunning,
        "pid": Int(st.appPid),
        "owner_uid": Int(st.ownerUid),
        "bundle_path": st.bundlePath,
        "has_active_client": st.hasActiveClient,
        "disconnect_grace_active": st.disconnectGraceActive,
        "awaiting_lock_confirmation": st.awaitingLockConfirmation,
        "auto_lock_enabled": st.autoLockEnabled,
        "screen_locked": st.screenLocked,
        "status_state": st.statusState,
        "state_unknown": st.stateUnknown,
        "diagnostic_reason": st.diagnosticReason,
        "resolved_run_dir": st.resolvedRunDir,
        "checked_dirs": st.checkedDirs
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
    exit(0)
}

if CommandLine.arguments.contains("--restore-backlight") {
    let forceRestore = CommandLine.arguments.contains("--force")
    let st = readLiveAppIpcState()
    // NEVER blindly restore unshielded screen brightness while state is unknown, active, in disconnect grace, or unconfirmed lock!
    if !forceRestore && (st.stateUnknown || (st.autoLockEnabled && !st.screenLocked && (st.hasActiveClient || st.disconnectGraceActive || st.awaitingLockConfirmation))) {
        fputs("[ARMux] Refusing unshielded --restore-backlight while state unknown, session active, in disconnect grace, or lock confirmation pending.\n", stderr)
        exit(2)
    }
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
