import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import Network
import QuartzCore
import Security
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - PocketHUD-Voice iOS v1.7.4 All-in-One (Hardware H.264 + Verified Speed-Probed SideStore OTA + Spatial Obsidian HUD)

enum IOSVoiceCodeParser {
    static let alphabet: [Character] = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    /// Canonicalizes a dotted-quad IPv4 host string, strictly rejecting loopback (`127.0.0.0/8`),
    /// unspecified (`0.0.0.0/8`), multicast/broadcast (`>= 224.0.0.0`), IPv6/mapped forms, and non-canonical encodings.
    static func sanitizeHostIp(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              !clean.contains(":"),
              !clean.contains("/"),
              !clean.contains("%") else {
            return nil
        }
        let octets = clean.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        for part in octets {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            if part.count > 1 && part.first == "0" { return nil }
            guard UInt8(part) != nil else { return nil }
        }
        var addr = in_addr()
        guard clean.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let topOctet = UInt8((hostOrder >> 24) & 0xFF)
        if topOctet == 0 || topOctet == 127 || topOctet >= 224 {
            return nil
        }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        let normalized = String(cString: buf)
        return normalized == clean ? normalized : nil
    }

    static func sanitizeHostList(_ rawHosts: [String], maxCount: Int = 6) -> [String] {
        var out: [String] = []
        out.reserveCapacity(min(maxCount, rawHosts.count))
        for raw in rawHosts {
            guard let clean = sanitizeHostIp(raw), !out.contains(clean) else { continue }
            out.append(clean)
            if out.count >= maxCount { break }
        }
        return out
    }

    static func encodeIpv4(_ ip: String) -> String? {
        guard let clean = sanitizeHostIp(ip) else { return nil }
        let parts = clean.split(separator: ".").compactMap { UInt8($0) }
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
        guard chk == (((a ^ b ^ c ^ d) ^ 0x5A) & 0x07) else { return nil }
        return sanitizeHostIp("\(a).\(b).\(c).\(d)")
    }

    struct IOSVoiceTarget: Equatable {
        let hosts: [String]
        let port: UInt16
        let secret: String
        let displayShortCode: String
        let canonicalPairingSpec: String
    }

    static func isValidVoicePort(_ port: Int) -> Bool {
        return (1024...65534).contains(port)
    }

    static func isValidVoicePort(_ port: UInt16) -> Bool {
        return (1024...65534).contains(Int(port))
    }

    static func isValidVideoOrOtaPort(_ port: Int) -> Bool {
        return (1025...65535).contains(port)
    }

    static func isValidVideoOrOtaPort(_ port: UInt16) -> Bool {
        return (1025...65535).contains(Int(port))
    }

    static func canonicalPairingSpec(
        hosts: [String],
        port: UInt16,
        secret: String,
        fallbackDisplayCode: String = ""
    ) -> String {
        let cleanHosts = sanitizeHostList(hosts, maxCount: 6)
        let cleanSec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let validPort = isValidVoicePort(port) ? port : 48020
        guard let primaryIp = cleanHosts.first, !cleanSec.isEmpty else {
            return fallbackDisplayCode.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let baseCode: String
        if let tok = encodeIpv4(primaryIp) {
            baseCode = "\(tok)-\(cleanSec)"
        } else {
            baseCode = "\(primaryIp)-\(cleanSec)"
        }
        if cleanHosts.count == 1 && validPort == 48020 {
            return baseCode
        }
        var queryParts: [String] = []
        if cleanHosts.count > 1 {
            let extra = cleanHosts.dropFirst().joined(separator: ",")
            queryParts.append("ips=\(extra)")
        }
        if validPort != 48020 {
            queryParts.append("port=\(validPort)")
        }
        return queryParts.isEmpty ? baseCode : "phudvoice://\(baseCode)?\(queryParts.joined(separator: "&"))"
    }

    static func displayShortCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("phudvoice://") {
            guard let parsed = parse(trimmed, includeCachedIps: false),
                  let comps = URLComponents(string: trimmed) else {
                return trimmed
            }
            let code = (comps.host ?? "").uppercased()
            if !code.isEmpty {
                return code
            }
            if let ip0 = parsed.hosts.first, let tok = encodeIpv4(ip0) {
                return "\(tok)-\(parsed.secret)"
            }
            return trimmed
        }
        if parse(trimmed, includeCachedIps: false) != nil {
            return trimmed.replacingOccurrences(of: " ", with: "").uppercased()
        }
        return trimmed
    }

    static func parseTarget(_ raw: String, includeCachedIps: Bool = true) -> IOSVoiceTarget? {
        guard let parsed = parse(raw, includeCachedIps: includeCachedIps), !parsed.hosts.isEmpty else {
            return nil
        }
        let disp = displayShortCode(raw)
        let spec = canonicalPairingSpec(
            hosts: parsed.hosts,
            port: parsed.port,
            secret: parsed.secret,
            fallbackDisplayCode: disp
        )
        return IOSVoiceTarget(
            hosts: parsed.hosts,
            port: parsed.port,
            secret: parsed.secret,
            displayShortCode: disp,
            canonicalPairingSpec: spec
        )
    }

    static func parse(_ raw: String, includeCachedIps: Bool = true) -> (hosts: [String], port: UInt16, secret: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("phudvoice://"), let comps = URLComponents(string: trimmed) {
            let code = (comps.host ?? "").uppercased()
            let parts = code.split(separator: "-")
            if parts.count == 2, parts[0].count == 7 {
                let secret = String(parts[1]).uppercased()
                guard secret.count >= 4, secret.count <= 16, secret.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                    return nil
                }
                var rawHosts: [String] = []
                if let ip = decodeIpv4(String(parts[0])) { rawHosts.append(ip) }
                if let ipsStr = comps.queryItems?.first(where: { $0.name == "ips" })?.value {
                    for h in ipsStr.split(separator: ",") {
                        rawHosts.append(String(h))
                    }
                }
                let p: UInt16
                if let pStr = comps.queryItems?.first(where: { $0.name == "port" })?.value {
                    guard let parsedPort = UInt16(pStr), isValidVoicePort(parsedPort) else { return nil }
                    p = parsedPort
                } else {
                    p = 48020
                }
                let hosts = sanitizeHostList(rawHosts, maxCount: 6)
                if !hosts.isEmpty {
                    return (hosts, p, secret)
                }
            }
            return nil
        }

        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        let parts = compact.split(separator: "-")
        if parts.count == 2 {
            let left = String(parts[0])
            let right = String(parts[1]).uppercased()
            guard right.count >= 4, right.count <= 16, right.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                return nil
            }
            let cachedPort = savedPort(forSecret: right)
            let extraCached = includeCachedIps ? savedIps(forSecret: right) : []
            if left.count == 7, let ip = decodeIpv4(left.uppercased()) {
                return (sanitizeHostList([ip] + extraCached, maxCount: 6), cachedPort, right)
            }
            if left.contains(":") {
                let hp = left.split(separator: ":")
                if hp.count == 2,
                   let validIp = sanitizeHostIp(String(hp[0])),
                   let explicitPort = UInt16(hp[1]), isValidVoicePort(explicitPort) {
                    return (sanitizeHostList([validIp] + extraCached, maxCount: 6), explicitPort, right)
                }
                return nil
            }
            if let validIp = sanitizeHostIp(left) {
                return (sanitizeHostList([validIp] + extraCached, maxCount: 6), cachedPort, right)
            }
        }
        return nil
    }

    static func cleanShortCode(_ raw: String) -> String {
        return displayShortCode(raw)
    }

    static func savedPort(forSecret secret: String) -> UInt16 {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty else { return 48020 }
        let key = "saved_mac_port_\(sec)"
        let v = UserDefaults.standard.integer(forKey: key)
        return isValidVoicePort(v) ? UInt16(v) : 48020
    }

    static func savePort(secret: String, port: UInt16) {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty, isValidVoicePort(port) else { return }
        UserDefaults.standard.set(Int(port), forKey: "saved_mac_port_\(sec)")
    }

    static func savedIps(forSecret secret: String) -> [String] {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty else { return [] }
        let key = "saved_mac_ips_\(sec)"
        let raw = UserDefaults.standard.stringArray(forKey: key) ?? []
        return sanitizeHostList(raw, maxCount: 6)
    }

    static func mergeSavedIps(secret: String, ips: [String]) {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty else { return }
        let key = "saved_mac_ips_\(sec)"
        let existing = UserDefaults.standard.stringArray(forKey: key) ?? []
        var merged = sanitizeHostList(ips + existing, maxCount: 6)
        if merged.count > 6 {
            merged = Array(merged.prefix(6))
        }
        UserDefaults.standard.set(merged, forKey: key)
    }

    static func authHex(secret: String) -> String {
        let digest = SHA256.hash(data: Data(("PHUD-VOICE-V1:" + secret.uppercased()).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func deriveSessionSymmetricKey(authHex: String) -> SymmetricKey {
        let digest = SHA256.hash(data: Data(("PHUD-UNLOCK-KEY-V1:" + authHex.lowercased()).utf8))
        return SymmetricKey(data: Data(digest))
    }

    static func computeAuth2HmacHex(authHex: String, srvNonceHex: String) -> String {
        let symKey = deriveSessionSymmetricKey(authHex: authHex)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("AUTH2|" + srvNonceHex.lowercased()).utf8), using: symKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func generateSessionTokenHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let st = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if st != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isValidSessionTokenHex(_ raw: String) -> Bool {
        let utf8 = Array(raw.utf8)
        guard utf8.count == 32 else { return false }
        return utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func verifyOtaManifestHmac(
        authHex: String,
        version: String,
        build: Int,
        size: Int64,
        sha256Lower: String,
        providedHmacHex: String
    ) -> Bool {
        let cleanAuth = authHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanSha = sha256Lower.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanMac = providedHmacHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanAuth.count == 64,
              cleanSha.count == 64, cleanSha.allSatisfy({ $0.isHexDigit }),
              cleanMac.count == 64, cleanMac.allSatisfy({ $0.isHexDigit }),
              build > 0, size > 0 else {
            return false
        }
        let symKey = SymmetricKey(data: Data(cleanAuth.utf8))
        let msg = Data("ARMuxOTA|\(version)|\(build)|\(size)|\(cleanSha)".utf8)
        let expected = HMAC<SHA256>.authenticationCode(for: msg, using: symKey)
            .map { String(format: "%02x", $0) }
            .joined()
        let a = Array(expected.utf8)
        let b = Array(cleanMac.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= (a[i] ^ b[i]) }
        return diff == 0
    }

    static func verifyServerPubMac(authHex: String, srvNonceHex: String, srvEphPubHex: String, srvMacHex: String) -> Bool {
        guard srvNonceHex.count == 32, srvEphPubHex.count == 64, srvMacHex.count == 64 else { return false }
        let symKey = deriveSessionSymmetricKey(authHex: authHex)
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data("SRVPUB|\(srvNonceHex.lowercased())|\(srvEphPubHex.lowercased())".utf8),
            using: symKey
        ).map { String(format: "%02x", $0) }.joined()
        let a = Array(expected.utf8)
        let b = Array(srvMacHex.lowercased().utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= (a[i] ^ b[i]) }
        return diff == 0
    }

    private static func decodeHex(_ hex: String) -> Data? {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard (chars.count & 1) == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(chars[i..<(i + 2)]), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }

    static func sealUnlockEnvelope(authHex: String, srvNonceHex: String, srvEphPubHex: String, macUser: String, macPass: String) -> String? {
        let sn = srvNonceHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard sn.count == 32, !macPass.isEmpty,
              let srvPubBytes = decodeHex(srvEphPubHex), srvPubBytes.count == 32,
              let srvPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: srvPubBytes) else {
            return nil
        }
        let u = macUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "bytedance" : macUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let pt = Array("\(u)\t\(macPass)".utf8)
        guard !pt.isEmpty, pt.count <= 224 else { return nil }

        let cliPrivKey = Curve25519.KeyAgreement.PrivateKey()
        guard let sharedSecret = try? cliPrivKey.sharedSecretFromKeyAgreement(with: srvPubKey) else {
            return nil
        }
        let sharedBytes = sharedSecret.withUnsafeBytes { Data($0) }
        guard sharedBytes.count == 32, sharedBytes.contains(where: { $0 != 0 }) else { return nil }

        let cpubHex = cliPrivKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let pskSym = deriveSessionSymmetricKey(authHex: authHex)
        var kdfMsg = Data()
        kdfMsg.append(sharedBytes)
        kdfMsg.append(Data("|\(sn)|\(cpubHex)".utf8))
        let fsKeyBytes = HMAC<SHA256>.authenticationCode(for: kdfMsg, using: pskSym)
        let fsSymKey = SymmetricKey(data: Data(fsKeyBytes))

        var ct = [UInt8](repeating: 0, count: pt.count)
        var ks: [UInt8] = []
        for i in 0..<pt.count {
            if (i % 32) == 0 {
                let blk = i / 32
                let mac = HMAC<SHA256>.authenticationCode(for: Data("ENC|\(sn)|\(cpubHex)|\(blk)".utf8), using: fsSymKey)
                ks = Array(mac)
            }
            ct[i] = pt[i] ^ ks[i % 32]
        }
        let cipherHex = ct.map { String(format: "%02x", $0) }.joined()
        let tagMac = HMAC<SHA256>.authenticationCode(for: Data("TAG|\(sn)|\(cpubHex)|\(cipherHex)".utf8), using: fsSymKey)
        let tagHex = tagMac.map { String(format: "%02x", $0) }.joined()
        return "UNLOCK_MAC_ENC:\(cpubHex):\(cipherHex):\(tagHex)"
    }

    static func discoveryTag(secret: String) -> String {
        return String(authHex(secret: secret).prefix(12)).uppercased()
    }

    /// Broadcasts an authenticated 1-packet UDP probe (`PHUD_VDISC:<tag>`) so if Mac's office/home DHCP IP changed overnight,
    /// iPhone automatically discovers the new IP in ~15ms without ever re-typing the pairing code!
    static func discoverMacViaUdpBroadcast(secret: String, port: UInt16, completion: @escaping (String?) -> Void) {
        let cleanSec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanSec.isEmpty else {
            completion(nil)
            return
        }
        let tag = discoveryTag(secret: cleanSec)
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            defer { Darwin.close(fd) }
            var yes: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 320_000)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let probe = Array("PHUD_VDISC:\(tag)".utf8)
            var bcast = sockaddr_in()
            bcast.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bcast.sin_family = sa_family_t(AF_INET)
            bcast.sin_port = port.bigEndian
            bcast.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

            _ = probe.withUnsafeBytes { raw in
                withUnsafePointer(to: &bcast) { aptr in
                    aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.sendto(fd, raw.baseAddress, probe.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            let expectedPrefix = "PHUD_VHERE:\(tag):"
            var rxBuf = [UInt8](repeating: 0, count: 160)
            var peer = sockaddr_in()
            var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = rxBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &peer) { pptr in
                    pptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.recvfrom(fd, base, 159, 0, saPtr, &plen)
                    }
                }
            }
            guard n > 0,
                  let msg = String(bytes: rxBuf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  msg.hasPrefix(expectedPrefix) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var ipStrBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = peer.sin_addr
            let rawFoundIp: String? = inet_ntop(AF_INET, &sinAddr, &ipStrBuf, socklen_t(INET_ADDRSTRLEN)) != nil
                ? String(cString: ipStrBuf)
                : nil
            let cleanFoundIp = rawFoundIp.flatMap { Self.sanitizeHostIp($0) }
            DispatchQueue.main.async {
                completion(cleanFoundIp)
            }
        }
    }
}

/// Hardware-backed iOS Keychain Pairing + Password Vault (`AfterFirstUnlockThisDeviceOnly`).
/// Separates non-secret pairing route metadata from the sensitive Mac unlock password, uses tri-state
/// `.found / .notFound / .temporarilyLocked` reads + atomic `SecItemUpdate`, and never wipes a saved password
/// during locked-pocket Wi-Fi/Feilian roaming!
enum IOSMacPasswordVault {
    struct SavedMacProfile: Codable {
        var rememberEnabled: Bool
        var shortCode: String
        var secret: String
        var candidateIps: [String]
        var port: UInt16
        var macUser: String
        var macPassword: String
    }

    private struct NonSecretRouteRecord: Codable {
        var rememberEnabled: Bool
        var shortCode: String
        var secret: String
        var candidateIps: [String]
        var port: UInt16
        var macUser: String
    }

    private enum KeychainReadResult {
        case found(Data)
        case notFound
        case temporarilyLocked(OSStatus)
    }

    private static let legacyService = "com.pockethud.voice.ios.macpass"
    private static let legacyAccount = "default_mac_unlock"
    private static let profileV2Service = "com.pockethud.voice.ios.pairing_v2"
    private static let profileV2Account = "active_mac_profile"
    private static let secretV3Service = "com.pockethud.voice.ios.macpass_v3"
    private static let secretV3Account = "active_mac_unlock_secret"
    private static let routeRecordKey = "saved_route_record_v3"
    private static let rememberKey = "remember_mac_pass_v1"
    private static let legacyPlainKey = "saved_mac_pass"

    private static let vaultLock = NSLock()
    private static var cachedUnlockedPassword: String? = nil
    private static var cachedUnlockedSecret: String = ""

    private static func readKeychainData(service: String, account: String) -> KeychainReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return .found(data)
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        return .temporarilyLocked(status)
    }

    @discardableResult
    private static func upsertKeychainData(service: String, account: String, data: Data) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrsWithAccess: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updStatus = SecItemUpdate(baseQuery as CFDictionary, attrsWithAccess as CFDictionary)
        if updStatus == errSecSuccess {
            return true
        }
        if updStatus == errSecParam {
            // Existing item had an older kSecAttrAccessible attribute; update data atomically first without risking loss!
            let dataOnly: [String: Any] = [kSecValueData as String: data]
            if SecItemUpdate(baseQuery as CFDictionary, dataOnly as CFDictionary) == errSecSuccess {
                return true
            }
        }
        if updStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func deleteKeychainItem(service: String, account: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
    }

    private struct KeychainSecretEnvelopeV3: Codable {
        var version: Int
        var shortCode: String
        var secret: String
        var port: UInt16
        var macUser: String
        var macPassword: String
    }

    private static func normalizeOwnerShortCode(_ raw: String) -> String {
        return IOSVoiceCodeParser.displayShortCode(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
    }

    private static func normalizeOwnerSecret(_ raw: String) -> String {
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private static func normalizeOwnerUser(_ raw: String) -> String {
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeOwnerBindingKey(shortCode: String, secret: String, port: UInt16, macUser: String) -> String {
        let sc = normalizeOwnerShortCode(shortCode)
        let sec = normalizeOwnerSecret(secret)
        let usr = normalizeOwnerUser(macUser)
        let vp = IOSVoiceCodeParser.isValidVoicePort(port) ? port : 48020
        guard !sc.isEmpty, !sec.isEmpty else { return "" }
        return "\(sc)|\(sec)|\(vp)|\(usr)"
    }

    private static func envelopeMatchesRoute(_ env: KeychainSecretEnvelopeV3, route: NonSecretRouteRecord) -> Bool {
        let routeCode = normalizeOwnerShortCode(route.shortCode)
        let routeSec = normalizeOwnerSecret(route.secret)
        let routePort = IOSVoiceCodeParser.isValidVoicePort(route.port) ? route.port : 48020
        let routeUser = normalizeOwnerUser(route.macUser)
        guard !routeCode.isEmpty, !routeSec.isEmpty else { return false }
        return normalizeOwnerShortCode(env.shortCode) == routeCode &&
               normalizeOwnerSecret(env.secret) == routeSec &&
               (IOSVoiceCodeParser.isValidVoicePort(env.port) ? env.port : 48020) == routePort &&
               normalizeOwnerUser(env.macUser) == routeUser
    }

    private static func v2ProfileMatchesRoute(_ prof: SavedMacProfile, route: NonSecretRouteRecord) -> Bool {
        guard prof.rememberEnabled else { return false }
        let routeCode = normalizeOwnerShortCode(route.shortCode)
        let routeSec = normalizeOwnerSecret(route.secret)
        let routePort = IOSVoiceCodeParser.isValidVoicePort(route.port) ? route.port : 48020
        let routeUser = normalizeOwnerUser(route.macUser)
        guard !routeCode.isEmpty, !routeSec.isEmpty else { return false }
        return normalizeOwnerShortCode(prof.shortCode) == routeCode &&
               normalizeOwnerSecret(prof.secret) == routeSec &&
               (IOSVoiceCodeParser.isValidVoicePort(prof.port) ? prof.port : 48020) == routePort &&
               normalizeOwnerUser(prof.macUser) == routeUser
    }

    private static func saveNonSecretRoute(_ rec: NonSecretRouteRecord) {
        let ud = UserDefaults.standard
        if let enc = try? JSONEncoder().encode(rec) {
            ud.set(enc, forKey: routeRecordKey)
        }
        ud.set(rec.rememberEnabled, forKey: rememberKey)
        if rec.rememberEnabled {
            if !rec.shortCode.isEmpty {
                ud.set(rec.shortCode, forKey: "saved_voice_code")
            }
            if !rec.macUser.isEmpty {
                ud.set(rec.macUser, forKey: "saved_mac_user")
            }
            if !rec.secret.isEmpty {
                if !rec.candidateIps.isEmpty {
                    IOSVoiceCodeParser.mergeSavedIps(secret: rec.secret, ips: rec.candidateIps)
                }
                if IOSVoiceCodeParser.isValidVoicePort(rec.port) {
                    IOSVoiceCodeParser.savePort(secret: rec.secret, port: rec.port)
                }
            }
        }
    }

    static func loadRouteMetadataOnly() -> SavedMacProfile {
        let ud = UserDefaults.standard
        if let raw = ud.data(forKey: routeRecordKey),
           let rec = try? JSONDecoder().decode(NonSecretRouteRecord.self, from: raw) {
            if !rec.rememberEnabled {
                return SavedMacProfile(
                    rememberEnabled: false,
                    shortCode: "",
                    secret: "",
                    candidateIps: [],
                    port: 48020,
                    macUser: "",
                    macPassword: ""
                )
            }
            let cleanSec = normalizeOwnerSecret(rec.secret)
            let cleanIps = IOSVoiceCodeParser.sanitizeHostList(
                rec.candidateIps + (cleanSec.isEmpty ? [] : IOSVoiceCodeParser.savedIps(forSecret: cleanSec)),
                maxCount: 6
            )
            let validPort = IOSVoiceCodeParser.isValidVoicePort(rec.port) ? rec.port : 48020
            return SavedMacProfile(
                rememberEnabled: true,
                shortCode: normalizeOwnerShortCode(rec.shortCode),
                secret: cleanSec,
                candidateIps: cleanIps,
                port: validPort,
                macUser: normalizeOwnerUser(rec.macUser),
                macPassword: ""
            )
        }
        return loadProfile()
    }

    static func loadProfile() -> SavedMacProfile {
        let ud = UserDefaults.standard
        let legacyPlain = ud.string(forKey: legacyPlainKey) ?? ""
        if ud.object(forKey: legacyPlainKey) != nil {
            ud.removeObject(forKey: legacyPlainKey)
        }

        // 1. Load or migrate non-secret route metadata
        var routeRec: NonSecretRouteRecord? = nil
        var migratedFromV1Defaults = false
        if let raw = ud.data(forKey: routeRecordKey),
           let decoded = try? JSONDecoder().decode(NonSecretRouteRecord.self, from: raw) {
            routeRec = decoded
        }

        var v2MatchedCandidate: SavedMacProfile? = nil
        if routeRec == nil {
            switch readKeychainData(service: profileV2Service, account: profileV2Account) {
            case .found(let v2Data):
                if let v2Prof = try? JSONDecoder().decode(SavedMacProfile.self, from: v2Data) {
                    let cleanSec = normalizeOwnerSecret(v2Prof.secret)
                    let normCode = normalizeOwnerShortCode(v2Prof.shortCode)
                    let validPort = IOSVoiceCodeParser.isValidVoicePort(v2Prof.port) ? v2Prof.port : 48020
                    let normUser = normalizeOwnerUser(v2Prof.macUser)
                    let rec = NonSecretRouteRecord(
                        rememberEnabled: v2Prof.rememberEnabled && !normCode.isEmpty && !cleanSec.isEmpty,
                        shortCode: v2Prof.rememberEnabled ? normCode : "",
                        secret: v2Prof.rememberEnabled ? cleanSec : "",
                        candidateIps: v2Prof.rememberEnabled ? IOSVoiceCodeParser.sanitizeHostList(v2Prof.candidateIps, maxCount: 6) : [],
                        port: validPort,
                        macUser: v2Prof.rememberEnabled ? normUser : ""
                    )
                    routeRec = rec
                    saveNonSecretRoute(rec)
                    if rec.rememberEnabled {
                        v2MatchedCandidate = v2Prof
                    }
                }
            case .notFound, .temporarilyLocked:
                break
            }
        }

        if routeRec == nil {
            let explicitRememberObj = ud.object(forKey: rememberKey) as? Bool
            let rawUdCode = ud.string(forKey: "saved_voice_code") ?? ""
            let udCode = normalizeOwnerShortCode(rawUdCode)
            let parsedUd = IOSVoiceCodeParser.parse(rawUdCode)
            let sec = normalizeOwnerSecret(parsedUd?.secret ?? "")
            let ips = IOSVoiceCodeParser.sanitizeHostList(
                parsedUd?.hosts ?? (sec.isEmpty ? [] : IOSVoiceCodeParser.savedIps(forSecret: sec)),
                maxCount: 6
            )
            let port = parsedUd.map { IOSVoiceCodeParser.isValidVoicePort($0.port) ? $0.port : 48020 } ?? 48020
            let udUser = normalizeOwnerUser(ud.string(forKey: "saved_mac_user") ?? "")
            let remember = explicitRememberObj.map { $0 || (!udCode.isEmpty && !sec.isEmpty) } ?? (!udCode.isEmpty && !sec.isEmpty)
            let rec = NonSecretRouteRecord(
                rememberEnabled: remember && !udCode.isEmpty && !sec.isEmpty,
                shortCode: (remember && parsedUd != nil) ? udCode : "",
                secret: remember ? sec : "",
                candidateIps: remember ? ips : [],
                port: port,
                macUser: remember ? udUser : ""
            )
            routeRec = rec
            migratedFromV1Defaults = rec.rememberEnabled
            if !rec.shortCode.isEmpty || explicitRememberObj != nil {
                saveNonSecretRoute(rec)
            }
        }

        guard let activeRoute = routeRec,
              activeRoute.rememberEnabled,
              !normalizeOwnerShortCode(activeRoute.shortCode).isEmpty,
              !normalizeOwnerSecret(activeRoute.secret).isEmpty else {
            return SavedMacProfile(
                rememberEnabled: false,
                shortCode: "",
                secret: "",
                candidateIps: [],
                port: 48020,
                macUser: "",
                macPassword: ""
            )
        }

        let normCode = normalizeOwnerShortCode(activeRoute.shortCode)
        let cleanSec = normalizeOwnerSecret(activeRoute.secret)
        let cleanUser = normalizeOwnerUser(activeRoute.macUser)
        let validPort = IOSVoiceCodeParser.isValidVoicePort(activeRoute.port) ? activeRoute.port : 48020
        let cleanIps = IOSVoiceCodeParser.sanitizeHostList(
            activeRoute.candidateIps + IOSVoiceCodeParser.savedIps(forSecret: cleanSec),
            maxCount: 6
        )
        let activeOwnerKey = makeOwnerBindingKey(shortCode: normCode, secret: cleanSec, port: validPort, macUser: cleanUser)

        // 2. Read secret password with strict owner-binding (`shortCode` + `secret` + `port` + `macUser`) and tri-state lock handling!
        var resolvedPass = ""
        switch readKeychainData(service: secretV3Service, account: secretV3Account) {
        case .found(let d):
            if let env = try? JSONDecoder().decode(KeychainSecretEnvelopeV3.self, from: d) {
                if envelopeMatchesRoute(env, route: activeRoute) {
                    resolvedPass = env.macPassword
                    vaultLock.lock()
                    cachedUnlockedPassword = resolvedPass
                    cachedUnlockedSecret = activeOwnerKey
                    vaultLock.unlock()
                } else {
                    resolvedPass = ""
                }
            } else if let legacyRawPass = String(data: d, encoding: .utf8),
                      case .found(let v2Data) = readKeychainData(service: profileV2Service, account: profileV2Account),
                      let v2Prof = try? JSONDecoder().decode(SavedMacProfile.self, from: v2Data),
                      v2ProfileMatchesRoute(v2Prof, route: activeRoute) {
                // Upgrade legacy un-enveloped V3 item ONLY when V2 profile proves exact target ownership!
                resolvedPass = legacyRawPass
                let upgradedEnv = KeychainSecretEnvelopeV3(
                    version: 3,
                    shortCode: normCode,
                    secret: cleanSec,
                    port: validPort,
                    macUser: cleanUser,
                    macPassword: resolvedPass
                )
                if let enc = try? JSONEncoder().encode(upgradedEnv) {
                    _ = upsertKeychainData(service: secretV3Service, account: secretV3Account, data: enc)
                }
                vaultLock.lock()
                cachedUnlockedPassword = resolvedPass
                cachedUnlockedSecret = activeOwnerKey
                vaultLock.unlock()
            } else {
                resolvedPass = ""
            }
        case .temporarilyLocked:
            vaultLock.lock()
            if !activeOwnerKey.isEmpty && cachedUnlockedSecret == activeOwnerKey {
                resolvedPass = cachedUnlockedPassword ?? ""
            }
            vaultLock.unlock()
        case .notFound:
            if let v2Prof = v2MatchedCandidate, v2ProfileMatchesRoute(v2Prof, route: activeRoute) {
                resolvedPass = v2Prof.macPassword
            } else {
                switch readKeychainData(service: profileV2Service, account: profileV2Account) {
                case .found(let v2Data):
                    if let v2Prof = try? JSONDecoder().decode(SavedMacProfile.self, from: v2Data),
                       v2ProfileMatchesRoute(v2Prof, route: activeRoute) {
                        resolvedPass = v2Prof.macPassword
                    }
                case .temporarilyLocked:
                    vaultLock.lock()
                    if !activeOwnerKey.isEmpty && cachedUnlockedSecret == activeOwnerKey {
                        resolvedPass = cachedUnlockedPassword ?? ""
                    }
                    vaultLock.unlock()
                    return SavedMacProfile(
                        rememberEnabled: true,
                        shortCode: normCode,
                        secret: cleanSec,
                        candidateIps: cleanIps,
                        port: validPort,
                        macUser: cleanUser,
                        macPassword: resolvedPass
                    )
                case .notFound:
                    if migratedFromV1Defaults,
                       case .found(let legData) = readKeychainData(service: legacyService, account: legacyAccount),
                       let legStr = String(data: legData, encoding: .utf8) {
                        resolvedPass = legStr
                    }
                }
            }
            if resolvedPass.isEmpty && migratedFromV1Defaults && !legacyPlain.isEmpty {
                resolvedPass = legacyPlain
            }
            if !resolvedPass.isEmpty {
                let env = KeychainSecretEnvelopeV3(
                    version: 3,
                    shortCode: normCode,
                    secret: cleanSec,
                    port: validPort,
                    macUser: cleanUser,
                    macPassword: resolvedPass
                )
                if let envData = try? JSONEncoder().encode(env),
                   upsertKeychainData(service: secretV3Service, account: secretV3Account, data: envData) {
                    deleteKeychainItem(service: legacyService, account: legacyAccount)
                    vaultLock.lock()
                    cachedUnlockedPassword = resolvedPass
                    cachedUnlockedSecret = activeOwnerKey
                    vaultLock.unlock()
                }
            }
        }

        return SavedMacProfile(
            rememberEnabled: true,
            shortCode: normCode,
            secret: cleanSec,
            candidateIps: cleanIps,
            port: validPort,
            macUser: cleanUser,
            macPassword: resolvedPass
        )
    }

    static func load() -> (password: String, remember: Bool) {
        let p = loadProfile()
        return (p.rememberEnabled ? p.macPassword : "", p.rememberEnabled)
    }

    /// Transactional Keychain-first persistence:
    /// - Writes owner-bound `KeychainSecretEnvelopeV3` FIRST; if Keychain write fails, preserves the previously
    ///   confirmed `UserDefaults` route intact and returns `false` so Target B can NEVER inherit Target A's password!
    @discardableResult
    static func savePairing(
        shortCode: String,
        secret: String,
        ips: [String],
        port: UInt16,
        macUser: String,
        password: String,
        remember: Bool
    ) -> Bool {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: legacyPlainKey)

        if !remember {
            clear()
            return true
        }

        let normCode = normalizeOwnerShortCode(shortCode)
        let cleanSec = normalizeOwnerSecret(secret)
        guard !normCode.isEmpty, !cleanSec.isEmpty else { return false }

        let validPort = IOSVoiceCodeParser.isValidVoicePort(port) ? port : 48020
        let cleanUser = normalizeOwnerUser(macUser)
        let prevRoute = loadRouteMetadataOnly()
        let prevOwnerKey = prevRoute.rememberEnabled
            ? makeOwnerBindingKey(shortCode: prevRoute.shortCode, secret: prevRoute.secret, port: prevRoute.port, macUser: prevRoute.macUser)
            : ""
        let nextOwnerKey = makeOwnerBindingKey(shortCode: normCode, secret: cleanSec, port: validPort, macUser: cleanUser)
        let sameOwner = !prevOwnerKey.isEmpty && (prevOwnerKey == nextOwnerKey)

        let existingIps = sameOwner ? IOSVoiceCodeParser.savedIps(forSecret: cleanSec) : []
        let mergedIps = IOSVoiceCodeParser.sanitizeHostList(ips + existingIps, maxCount: 6)
        guard !mergedIps.isEmpty else { return false }

        let rec = NonSecretRouteRecord(
            rememberEnabled: true,
            shortCode: normCode,
            secret: cleanSec,
            candidateIps: mergedIps,
            port: validPort,
            macUser: cleanUser
        )

        // Preserve existing confirmed record without overwriting locked Keychain ONLY when reconnecting to the EXACT same owner!
        if password.isEmpty && sameOwner {
            if case .temporarilyLocked = readKeychainData(service: secretV3Service, account: secretV3Account) {
                saveNonSecretRoute(rec)
                return true
            }
        }

        let env = KeychainSecretEnvelopeV3(
            version: 3,
            shortCode: normCode,
            secret: cleanSec,
            port: validPort,
            macUser: cleanUser,
            macPassword: password
        )
        guard let envData = try? JSONEncoder().encode(env),
              upsertKeychainData(service: secretV3Service, account: secretV3Account, data: envData) else {
            // Keychain write failed (or temporarily locked while attempting to switch target): DO NOT commit new route!
            return false
        }

        let syncedProf = SavedMacProfile(
            rememberEnabled: true,
            shortCode: normCode,
            secret: cleanSec,
            candidateIps: mergedIps,
            port: validPort,
            macUser: cleanUser,
            macPassword: password
        )
        if let enc = try? JSONEncoder().encode(syncedProf) {
            _ = upsertKeychainData(service: profileV2Service, account: profileV2Account, data: enc)
        }
        deleteKeychainItem(service: legacyService, account: legacyAccount)

        vaultLock.lock()
        cachedUnlockedPassword = password
        cachedUnlockedSecret = nextOwnerKey
        vaultLock.unlock()

        saveNonSecretRoute(rec)
        return true
    }

    @discardableResult
    static func saveOrClear(password: String, remember: Bool) -> Bool {
        if !remember {
            clear()
            return true
        }
        let cur = loadRouteMetadataOnly()
        guard cur.rememberEnabled, !cur.shortCode.isEmpty, !cur.secret.isEmpty else {
            return false
        }
        return savePairing(
            shortCode: cur.shortCode,
            secret: cur.secret,
            ips: cur.candidateIps,
            port: cur.port,
            macUser: cur.macUser,
            password: password,
            remember: true
        )
    }

    /// Updates non-secret route cache (`candidateIps`, and when unlocked `shortCode` / `macUser` synced with Keychain owner envelope)
    /// so locked-pocket roaming NEVER desynchronizes owner identity or overwrites the Keychain password item!
    static func updateDiscoveredRouteIfRemembered(secret: String, ips: [String], latestShortCode: String? = nil, macUser: String? = nil) {
        let cleanSec = normalizeOwnerSecret(secret)
        guard !cleanSec.isEmpty else { return }
        let cur = loadRouteMetadataOnly()
        guard cur.rememberEnabled, normalizeOwnerSecret(cur.secret) == cleanSec else { return }
        let mergedIps = IOSVoiceCodeParser.sanitizeHostList(ips + cur.candidateIps, maxCount: 6)
        guard !mergedIps.isEmpty else { return }

        let candidateCode = (latestShortCode?.isEmpty == false) ? normalizeOwnerShortCode(latestShortCode!) : cur.shortCode
        let trimmedUser = normalizeOwnerUser(macUser ?? "")
        let candidateUser = !trimmedUser.isEmpty ? trimmedUser : cur.macUser
        let ownerChanged = (candidateCode != cur.shortCode) || (candidateUser != cur.macUser)

        if !ownerChanged {
            let rec = NonSecretRouteRecord(
                rememberEnabled: true,
                shortCode: cur.shortCode,
                secret: cleanSec,
                candidateIps: mergedIps,
                port: cur.port,
                macUser: cur.macUser
            )
            saveNonSecretRoute(rec)
            return
        }

        // Owner metadata (`shortCode` via DHCP or `macUser` via handshake) changed: update Keychain envelope FIRST if unlocked;
        // if Keychain is temporarily locked, update ONLY `candidateIps` so owner binding stays 100% intact!
        let curRouteRec = NonSecretRouteRecord(
            rememberEnabled: true,
            shortCode: cur.shortCode,
            secret: cleanSec,
            candidateIps: cur.candidateIps,
            port: cur.port,
            macUser: cur.macUser
        )
        switch readKeychainData(service: secretV3Service, account: secretV3Account) {
        case .found(let d):
            let existingPass: String
            if let env = try? JSONDecoder().decode(KeychainSecretEnvelopeV3.self, from: d),
               envelopeMatchesRoute(env, route: curRouteRec) {
                existingPass = env.macPassword
            } else {
                existingPass = ""
            }
            _ = savePairing(
                shortCode: candidateCode,
                secret: cleanSec,
                ips: mergedIps,
                port: cur.port,
                macUser: candidateUser,
                password: existingPass,
                remember: true
            )
        case .notFound:
            _ = savePairing(
                shortCode: candidateCode,
                secret: cleanSec,
                ips: mergedIps,
                port: cur.port,
                macUser: candidateUser,
                password: "",
                remember: true
            )
        case .temporarilyLocked:
            let rec = NonSecretRouteRecord(
                rememberEnabled: true,
                shortCode: cur.shortCode,
                secret: cleanSec,
                candidateIps: mergedIps,
                port: cur.port,
                macUser: cur.macUser
            )
            saveNonSecretRoute(rec)
        }
    }

    private static func clearSavedPreferencesOnly() {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: legacyPlainKey)
        ud.removeObject(forKey: routeRecordKey)
        ud.removeObject(forKey: "saved_voice_code")
        ud.removeObject(forKey: "saved_mac_user")
        for k in ud.dictionaryRepresentation().keys {
            if k.hasPrefix("saved_mac_ips_") || k.hasPrefix("saved_mac_port_") {
                ud.removeObject(forKey: k)
            }
        }
    }

    static func clear() {
        vaultLock.lock()
        cachedUnlockedPassword = nil
        cachedUnlockedSecret = ""
        vaultLock.unlock()
        clearSavedPreferencesOnly()
        let disabledRec = NonSecretRouteRecord(
            rememberEnabled: false,
            shortCode: "",
            secret: "",
            candidateIps: [],
            port: 48020,
            macUser: ""
        )
        if let enc = try? JSONEncoder().encode(disabledRec) {
            UserDefaults.standard.set(enc, forKey: routeRecordKey)
        }
        UserDefaults.standard.set(false, forKey: rememberKey)
        deleteKeychainItem(service: secretV3Service, account: secretV3Account)
        deleteKeychainItem(service: profileV2Service, account: profileV2Account)
        deleteKeychainItem(service: legacyService, account: legacyAccount)
    }
}

// MARK: - Zero-Copy 60fps AVSampleBufferDisplayLayer + Dynamic Cursor Handoff Canvas

final class DesktopCanvasUIView: UIView {
    private let imageLayer = CALayer()
    private let videoLayer = AVSampleBufferDisplayLayer()
    private let remoteCursorLayer = CAShapeLayer()
    private let cursorLayer = CALayer()
    private let videoRenderQueue = DispatchQueue(
        label: "com.pockethud.voice.canvas.render",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )
    private let renderStateLock = NSLock()
    private var boxedSampleRenderer: AnyObject?
    private var decodeFailObservers: [NSObjectProtocol] = []
    private var offMainRenderAllowed: Bool = false
    private var primedForOffMain: Bool = false
    private var mainBootstrapPending: Bool = false
    private var phoneBackgroundPaused: Bool = false
    private var renderEpoch: UInt64 = 0
    private var streamEpoch: UInt64 = 0
    private var formatVersion: UInt64 = 0
    private var needsLiveKeyframe: Bool = true
    private var isActivelyPlayingLive: Bool = false
    private var previewedStreamEpoch: UInt64 = 0
    private var previewedFormatVersion: UInt64 = 0

    var onNeedVideoKeyframe: (() -> Void)?
    var onDecoderFailedNeedKeyframe: (() -> Void)?
    var onVideoFrameEnqueuedForDisplay: ((CMTime, UInt64) -> Void)?
    var onPostUnlockKeyframeDisplayed: ((UInt64) -> Void)?
    var onBoundsChanged: ((CGSize) -> Void)?

    var acceptsVisibleLiveVideo: Bool {
        renderStateLock.lock()
        let ok = showImage && !phoneBackgroundPaused
        renderStateLock.unlock()
        return ok
    }

    var requiresLiveKeyframe: Bool {
        renderStateLock.lock()
        let need = showImage && !phoneBackgroundPaused && hasVideoFrame && needsLiveKeyframe
        renderStateLock.unlock()
        return need
    }

    var fillFullScreen: Bool = false {
        didSet {
            if oldValue != fillFullScreen {
                updateLayerFrames()
            }
        }
    }
    var showImage: Bool = true {
        didSet {
            if oldValue != showImage {
                renderStateLock.lock()
                if !showImage {
                    offMainRenderAllowed = false
                    primedForOffMain = false
                    mainBootstrapPending = false
                    isActivelyPlayingLive = false
                    needsLiveKeyframe = true
                    previewedStreamEpoch = 0
                    previewedFormatVersion = 0
                    renderEpoch &+= 1
                } else {
                    mainBootstrapPending = false
                    isActivelyPlayingLive = false
                    needsLiveKeyframe = true
                }
                renderStateLock.unlock()

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if !showImage {
                    flushVideoLayerAndRenderer(removeImage: true)
                } else {
                    applyGeometryNoTransaction()
                }
                updateLayerVisibilityNoTransaction()
                CATransaction.commit()
                if showImage {
                    SharedVoiceDesktopHub.shared.recoverSingleCanvas(self, forceFlush: false)
                }
            }
        }
    }
    var enableHIDInput: Bool = false {
        didSet {
            if enableHIDInput && !hidInstalled {
                installHIDRecognizers()
            }
        }
    }

    private var logicalSize = CGSize(width: 1440, height: 900)
    private var viewportZoomScale: CGFloat = 1.0
    private var normCursor = CGPoint(x: 0.5, y: 0.5)
    private var hasVideoFrame = false
    private var hasVncFrame = false
    private var userTouchingCursor = false
    private var hidInstalled = false
    private var lastHoverLoc: CGPoint?
    private var scrollAccumY: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    deinit {
        for obs in decodeFailObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        decodeFailObservers.removeAll()
    }

    private func setupLayers() {
        backgroundColor = .black
        isOpaque = true

        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        imageLayer.isOpaque = true
        imageLayer.isHidden = true
        layer.addSublayer(imageLayer)

        videoLayer.videoGravity = .resizeAspect
        videoLayer.preventsDisplaySleepDuringVideoPlayback = true
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.isOpaque = true
        videoLayer.isHidden = true
        let nc = NotificationCenter.default
        decodeFailObservers.append(
            nc.addObserver(
                forName: NSNotification.Name.AVSampleBufferDisplayLayerFailedToDecode,
                object: videoLayer,
                queue: nil
            ) { [weak self] _ in
                self?.handleIsolatedCanvasDecodeFailure()
            }
        )
        if #available(iOS 17.0, *) {
            let renderer = videoLayer.sampleBufferRenderer
            boxedSampleRenderer = renderer
            decodeFailObservers.append(
                nc.addObserver(
                    forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                    object: renderer,
                    queue: nil
                ) { [weak self] _ in
                    self?.handleIsolatedCanvasDecodeFailure()
                }
            )
        }
        layer.addSublayer(videoLayer)

        // Crisp white macOS vector arrow with black border (shown ONLY on VNC fallback when !userTouchingCursor)
        let arrow = UIBezierPath()
        arrow.move(to: CGPoint(x: 0, y: 0))
        arrow.addLine(to: CGPoint(x: 0, y: 16.5))
        arrow.addLine(to: CGPoint(x: 4.2, y: 12.8))
        arrow.addLine(to: CGPoint(x: 7.1, y: 19.2))
        arrow.addLine(to: CGPoint(x: 9.5, y: 18.1))
        arrow.addLine(to: CGPoint(x: 6.6, y: 11.7))
        arrow.addLine(to: CGPoint(x: 11.8, y: 11.7))
        arrow.close()
        remoteCursorLayer.path = arrow.cgPath
        remoteCursorLayer.fillColor = UIColor.white.cgColor
        remoteCursorLayer.strokeColor = UIColor.black.cgColor
        remoteCursorLayer.lineWidth = 1.3
        remoteCursorLayer.lineJoin = .round
        remoteCursorLayer.shadowColor = UIColor.black.cgColor
        remoteCursorLayer.shadowOpacity = 0.55
        remoteCursorLayer.shadowRadius = 1.8
        remoteCursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        remoteCursorLayer.isHidden = true
        layer.addSublayer(remoteCursorLayer)

        // 120Hz Emerald Green Dot (shown ONLY when userTouchingCursor == true for 0ms local tracking!)
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
        cursorLayer.cornerRadius = 6
        cursorLayer.backgroundColor = UIColor(red: 0.06, green: 0.85, blue: 0.58, alpha: 1.0).cgColor
        cursorLayer.borderColor = UIColor.white.cgColor
        cursorLayer.borderWidth = 1.8
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.65
        cursorLayer.shadowRadius = 2.0
        cursorLayer.shadowOffset = .zero
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)

        syncContentsScale()
    }

    private func handleIsolatedCanvasDecodeFailure() {
        renderStateLock.lock()
        renderEpoch &+= 1
        isActivelyPlayingLive = false
        needsLiveKeyframe = true
        previewedStreamEpoch = 0
        previewedFormatVersion = 0
        renderStateLock.unlock()

        flushVideoLayerAndRenderer(removeImage: false)
        DispatchQueue.main.async { [weak self] in
            self?.onDecoderFailedNeedKeyframe?()
        }
    }

    private func syncContentsScale() {
        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        layer.contentsScale = scale
        videoLayer.contentsScale = scale
        imageLayer.contentsScale = scale
        remoteCursorLayer.contentsScale = scale
        cursorLayer.contentsScale = scale
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncContentsScale()
        updateLayerFrames()
        if enableHIDInput && bounds.width > 1 && bounds.height > 1 {
            onBoundsChanged?(bounds.size)
        }
        if window != nil && showImage && !phoneBackgroundPaused && SharedVoiceDesktopHub.shared.video.hasFirstFrame {
            SharedVoiceDesktopHub.shared.recoverSingleCanvas(self, forceFlush: false)
        }
    }

    override func layoutSubviews() {
        let wasEmpty = (videoLayer.frame.width <= 1 || videoLayer.frame.height <= 1)
        super.layoutSubviews()
        syncContentsScale()
        updateLayerFrames()
        if enableHIDInput && bounds.width > 1 && bounds.height > 1 {
            onBoundsChanged?(bounds.size)
        }
        if wasEmpty && bounds.width > 1 && bounds.height > 1 && showImage && SharedVoiceDesktopHub.shared.video.hasFirstFrame {
            SharedVoiceDesktopHub.shared.recoverSingleCanvas(self, forceFlush: false)
        }
    }

    func setPhoneBackgroundSuspended(_ suspended: Bool) {
        renderStateLock.lock()
        guard phoneBackgroundPaused != suspended else {
            renderStateLock.unlock()
            return
        }
        phoneBackgroundPaused = suspended
        if suspended {
            offMainRenderAllowed = false
            primedForOffMain = false
            mainBootstrapPending = false
            isActivelyPlayingLive = false
            needsLiveKeyframe = true
            previewedStreamEpoch = 0
            previewedFormatVersion = 0
            renderEpoch &+= 1
        } else {
            let canOffMain = showImage && hasVideoFrame
            offMainRenderAllowed = canOffMain
            primedForOffMain = canOffMain
            mainBootstrapPending = false
            isActivelyPlayingLive = false
            needsLiveKeyframe = true
        }
        renderStateLock.unlock()

        if suspended {
            flushVideoLayerAndRenderer(removeImage: false)
        } else if showImage && SharedVoiceDesktopHub.shared.video.hasFirstFrame {
            SharedVoiceDesktopHub.shared.recoverSingleCanvas(self, forceFlush: true)
        }
    }

    var isBackgroundSuspended: Bool {
        renderStateLock.lock()
        let v = phoneBackgroundPaused
        renderStateLock.unlock()
        return v
    }

    /// Authoritative thread-safe stream & format advancement gate:
    /// - ONLY advances `(streamEpoch, formatVersion)` when strictly newer;
    /// - Atomically bumps `renderEpoch` under `renderStateLock` and flushes queued decoder state so no stale
    ///   in-flight IDR, P-frame, or static preview can ever render or downgrade the active format!
    @discardableResult
    func configureStreamFormat(streamEpoch newEpoch: UInt64, formatVersion newFormatVer: UInt64) -> Bool {
        guard newEpoch != 0, newFormatVer != 0 else { return false }
        renderStateLock.lock()
        let isNewer = (newEpoch > streamEpoch) || (newEpoch == streamEpoch && newFormatVer > formatVersion)
        if isNewer {
            streamEpoch = newEpoch
            formatVersion = newFormatVer
            renderEpoch &+= 1
            isActivelyPlayingLive = false
            needsLiveKeyframe = true
            previewedStreamEpoch = 0
            previewedFormatVersion = 0
        }
        renderStateLock.unlock()
        if isNewer {
            flushVideoLayerAndRenderer(removeImage: false)
        }
        return isNewer
    }

    func onVideoFormatChanged(streamEpoch newEpoch: UInt64, formatVersion newFormatVer: UInt64, logicalSize newSize: CGSize) {
        _ = configureStreamFormat(streamEpoch: newEpoch, formatVersion: newFormatVer)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if logicalSize != newSize {
            logicalSize = newSize
            applyGeometryNoTransaction()
        }
        CATransaction.commit()
    }

    /// Unified per-canvas recovery gate across mount, reappear, zero-to-nonzero bounds layout, foreground resume,
    /// decode failure, and SPS/PPS format change.
    /// - NEVER re-injects `cachedKeyframe` when the canvas is already actively playing `(streamEpoch, formatVersion)`!
    /// - NEVER regresses `(streamEpoch, formatVersion)` if called with stale metadata!
    /// - Bumps `renderEpoch` whenever `(streamEpoch, formatVersion)` advances or `forceFlush` is requested!
    func recoverVideoPresentationIfNeeded(
        streamEpoch targetEpoch: UInt64,
        formatVersion targetFormatVer: UInt64,
        logicalSize newLogicalSize: CGSize,
        normCursor newNormCursor: CGPoint,
        userTouching: Bool,
        cachedKeyframe: CMSampleBuffer?,
        cachedEpoch: UInt64,
        cachedFormatVer: UInt64,
        cachedServerEncodeEpoch: UInt64 = 0,
        forceFlush: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let sizeChanged = (self.logicalSize != newLogicalSize)
        let becameVisible = !self.hasVideoFrame
        self.logicalSize = newLogicalSize
        self.normCursor = newNormCursor
        self.userTouchingCursor = userTouching
        self.hasVideoFrame = true
        if sizeChanged || becameVisible || videoLayer.frame.isEmpty || imageLayer.frame.isEmpty {
            applyGeometryNoTransaction()
        } else {
            applyCursorPositionNoTransaction()
        }
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()

        renderStateLock.lock()
        let isStaleTarget = (targetEpoch == 0) ||
            (targetFormatVer == 0) ||
            (targetEpoch < self.streamEpoch) ||
            (targetEpoch == self.streamEpoch && targetFormatVer < self.formatVersion)
        if isStaleTarget {
            renderStateLock.unlock()
            return
        }
        if !forceFlush &&
           showImage &&
           !phoneBackgroundPaused &&
           isActivelyPlayingLive &&
           !needsLiveKeyframe &&
           self.streamEpoch == targetEpoch &&
           self.formatVersion == targetFormatVer &&
           targetEpoch != 0 {
            primedForOffMain = true
            offMainRenderAllowed = true
            mainBootstrapPending = false
            renderStateLock.unlock()
            return
        }

        let canOffMain = showImage && !phoneBackgroundPaused
        let generationChanged = (self.streamEpoch != targetEpoch) || (self.formatVersion != targetFormatVer)
        if generationChanged || forceFlush {
            self.renderEpoch &+= 1
        }
        self.streamEpoch = targetEpoch
        self.formatVersion = targetFormatVer
        self.isActivelyPlayingLive = false
        self.needsLiveKeyframe = true
        self.primedForOffMain = canOffMain
        self.offMainRenderAllowed = canOffMain
        self.mainBootstrapPending = false

        let canUsePreview = canOffMain &&
            cachedKeyframe != nil &&
            cachedEpoch == targetEpoch &&
            cachedFormatVer == targetFormatVer &&
            (forceFlush || generationChanged || self.previewedStreamEpoch != cachedEpoch || self.previewedFormatVersion != cachedFormatVer)
        if canUsePreview {
            self.previewedStreamEpoch = cachedEpoch
            self.previewedFormatVersion = cachedFormatVer
        }
        renderStateLock.unlock()

        if forceFlush || generationChanged {
            flushVideoLayerAndRenderer(removeImage: false)
        }
        if canUsePreview, let kf = cachedKeyframe {
            enqueueSampleToDecoder(
                kf,
                isKeyframe: true,
                isStaticPreview: true,
                sampleStreamEpoch: cachedEpoch,
                sampleFormatVersion: cachedFormatVer,
                sampleServerEncodeEpoch: cachedServerEncodeEpoch
            )
        }
        if canOffMain {
            onNeedVideoKeyframe?()
        }
    }

    private func flushVideoLayerAndRenderer(removeImage: Bool) {
        if #available(iOS 17.0, *), let renderer = boxedSampleRenderer as? AVSampleBufferVideoRenderer {
            videoRenderQueue.async {
                if removeImage {
                    renderer.flush(removingDisplayedImage: true, completionHandler: nil)
                } else {
                    renderer.flush()
                }
            }
        } else {
            if Thread.isMainThread {
                if removeImage {
                    videoLayer.flushAndRemoveImage()
                } else {
                    videoLayer.flush()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if removeImage {
                        self.videoLayer.flushAndRemoveImage()
                    } else {
                        self.videoLayer.flush()
                    }
                }
            }
        }
    }

    private func enqueueSampleToDecoder(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool,
        isStaticPreview: Bool,
        sampleStreamEpoch: UInt64,
        sampleFormatVersion: UInt64,
        sampleServerEncodeEpoch: UInt64 = 0
    ) {
        renderStateLock.lock()
        let epoch = renderEpoch
        let allowedNow = showImage &&
            !phoneBackgroundPaused &&
            sampleStreamEpoch != 0 &&
            sampleFormatVersion != 0 &&
            self.streamEpoch == sampleStreamEpoch &&
            self.formatVersion == sampleFormatVersion
        renderStateLock.unlock()
        guard allowedNow else { return }

        if #available(iOS 17.0, *), let renderer = boxedSampleRenderer as? AVSampleBufferVideoRenderer {
            videoRenderQueue.async { [weak self] in
                guard let self = self else { return }
                self.renderStateLock.lock()
                guard self.offMainRenderAllowed &&
                      !self.phoneBackgroundPaused &&
                      self.renderEpoch == epoch &&
                      sampleStreamEpoch != 0 &&
                      sampleFormatVersion != 0 &&
                      self.streamEpoch == sampleStreamEpoch &&
                      self.formatVersion == sampleFormatVersion else {
                    self.renderStateLock.unlock()
                    return
                }
                if isStaticPreview {
                    if self.isActivelyPlayingLive || !self.needsLiveKeyframe {
                        self.renderStateLock.unlock()
                        return
                    }
                } else if !isKeyframe && self.needsLiveKeyframe {
                    self.renderStateLock.unlock()
                    DispatchQueue.main.async { [weak self] in
                        self?.onNeedVideoKeyframe?()
                    }
                    return
                }
                self.renderStateLock.unlock()

                if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                    renderer.flush()
                    self.renderStateLock.lock()
                    self.isActivelyPlayingLive = false
                    self.needsLiveKeyframe = true
                    self.renderStateLock.unlock()
                    if !isKeyframe || isStaticPreview {
                        DispatchQueue.main.async { [weak self] in
                            self?.onDecoderFailedNeedKeyframe?()
                        }
                        return
                    }
                }

                guard renderer.isReadyForMoreMediaData else {
                    if !isStaticPreview {
                        self.renderStateLock.lock()
                        self.isActivelyPlayingLive = false
                        self.needsLiveKeyframe = true
                        self.renderStateLock.unlock()
                        DispatchQueue.main.async { [weak self] in
                            self?.onNeedVideoKeyframe?()
                        }
                    }
                    return
                }

                renderer.enqueue(sbuf)
                var acceptedLive = false
                var acceptedPreviewKeyframe = false
                self.renderStateLock.lock()
                self.desktopContentGeneration &+= 1
                if self.renderEpoch == epoch &&
                   !self.phoneBackgroundPaused &&
                   self.streamEpoch == sampleStreamEpoch &&
                   self.formatVersion == sampleFormatVersion {
                    if !isStaticPreview {
                        if isKeyframe {
                            self.needsLiveKeyframe = false
                            self.isActivelyPlayingLive = true
                        }
                        acceptedLive = true
                    } else if isKeyframe && sampleServerEncodeEpoch > 0 {
                        acceptedPreviewKeyframe = true
                    }
                }
                self.renderStateLock.unlock()
                if acceptedLive {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sbuf)
                    self.onVideoFrameEnqueuedForDisplay?(pts, sampleStreamEpoch)
                    if isKeyframe {
                        self.onPostUnlockKeyframeDisplayed?(sampleServerEncodeEpoch)
                    }
                } else if acceptedPreviewKeyframe {
                    self.onPostUnlockKeyframeDisplayed?(sampleServerEncodeEpoch)
                }
            }
            return
        }

        let performLegacyEnqueue = { [weak self] in
            guard let self = self else { return }
            self.renderStateLock.lock()
            guard self.showImage &&
                  !self.phoneBackgroundPaused &&
                  self.renderEpoch == epoch &&
                  sampleStreamEpoch != 0 &&
                  sampleFormatVersion != 0 &&
                  self.streamEpoch == sampleStreamEpoch &&
                  self.formatVersion == sampleFormatVersion else {
                self.renderStateLock.unlock()
                return
            }
            if isStaticPreview {
                if self.isActivelyPlayingLive || !self.needsLiveKeyframe {
                    self.renderStateLock.unlock()
                    return
                }
            } else if !isKeyframe && self.needsLiveKeyframe {
                self.renderStateLock.unlock()
                self.onNeedVideoKeyframe?()
                return
            }
            self.renderStateLock.unlock()

            if self.videoLayer.status == .failed {
                self.videoLayer.flush()
                self.renderStateLock.lock()
                self.isActivelyPlayingLive = false
                self.needsLiveKeyframe = true
                self.renderStateLock.unlock()
                if !isKeyframe || isStaticPreview {
                    self.onDecoderFailedNeedKeyframe?()
                    return
                }
            }

            guard self.videoLayer.isReadyForMoreMediaData else {
                if !isStaticPreview {
                    self.renderStateLock.lock()
                    self.isActivelyPlayingLive = false
                    self.needsLiveKeyframe = true
                    self.renderStateLock.unlock()
                    self.onNeedVideoKeyframe?()
                }
                return
            }

            self.videoLayer.enqueue(sbuf)
            var acceptedLive = false
            var acceptedPreviewKeyframe = false
            self.renderStateLock.lock()
            self.desktopContentGeneration &+= 1
            if self.renderEpoch == epoch &&
               !self.phoneBackgroundPaused &&
               self.streamEpoch == sampleStreamEpoch &&
               self.formatVersion == sampleFormatVersion {
                if !isStaticPreview {
                    if isKeyframe {
                        self.needsLiveKeyframe = false
                        self.isActivelyPlayingLive = true
                    }
                    acceptedLive = true
                } else if isKeyframe && sampleServerEncodeEpoch > 0 {
                    acceptedPreviewKeyframe = true
                }
            }
            self.renderStateLock.unlock()
            if acceptedLive {
                let pts = CMSampleBufferGetPresentationTimeStamp(sbuf)
                self.onVideoFrameEnqueuedForDisplay?(pts, sampleStreamEpoch)
                if isKeyframe {
                    self.onPostUnlockKeyframeDisplayed?(sampleServerEncodeEpoch)
                }
            } else if acceptedPreviewKeyframe {
                self.onPostUnlockKeyframeDisplayed?(sampleServerEncodeEpoch)
            }
        }

        if Thread.isMainThread {
            performLegacyEnqueue()
        } else {
            DispatchQueue.main.async(execute: performLegacyEnqueue)
        }
    }

    @available(iOS 17.0, *)
    func enqueueVideoSampleOffMain(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool,
        streamEpoch sampleStreamEpoch: UInt64,
        formatVersion sampleFormatVersion: UInt64
    ) {
        renderStateLock.lock()
        let allowed = offMainRenderAllowed
        var needMainBootstrap = false
        if allowed {
            desktopContentGeneration &+= 1
        } else if !primedForOffMain && !mainBootstrapPending && !phoneBackgroundPaused && showImage {
            mainBootstrapPending = true
            needMainBootstrap = true
        }
        renderStateLock.unlock()

        if needMainBootstrap {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let hub = SharedVoiceDesktopHub.shared
                guard hub.video.connected else {
                    self.renderStateLock.lock()
                    self.mainBootstrapPending = false
                    self.renderStateLock.unlock()
                    return
                }
                if isKeyframe {
                    self.enqueueVideoSampleBuffer(
                        sbuf,
                        isKeyframe: true,
                        streamEpoch: sampleStreamEpoch,
                        formatVersion: sampleFormatVersion,
                        logicalSize: hub.activeLogicalSize,
                        normCursor: hub.normCursor,
                        userTouching: hub.userTouchingCursor
                    )
                } else {
                    hub.recoverSingleCanvas(self, forceFlush: false)
                }
            }
            return
        }
        guard allowed else { return }
        enqueueSampleToDecoder(
            sbuf,
            isKeyframe: isKeyframe,
            isStaticPreview: false,
            sampleStreamEpoch: sampleStreamEpoch,
            sampleFormatVersion: sampleFormatVersion
        )
    }

    func enqueueVideoSampleBuffer(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool = false,
        streamEpoch sampleStreamEpoch: UInt64,
        formatVersion sampleFormatVersion: UInt64,
        serverEncodeEpoch sampleServerEncodeEpoch: UInt64 = 0,
        logicalSize: CGSize,
        normCursor: CGPoint,
        userTouching: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let sizeChanged = (self.logicalSize != logicalSize)
        let becameVisible = !self.hasVideoFrame
        self.logicalSize = logicalSize
        self.normCursor = normCursor
        self.userTouchingCursor = userTouching
        self.hasVideoFrame = true
        if sizeChanged || becameVisible || videoLayer.frame.isEmpty || imageLayer.frame.isEmpty {
            applyGeometryNoTransaction()
        } else {
            applyCursorPositionNoTransaction()
        }
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()

        renderStateLock.lock()
        let canOffMain = showImage && hasVideoFrame && !phoneBackgroundPaused
        primedForOffMain = canOffMain
        offMainRenderAllowed = canOffMain
        mainBootstrapPending = false
        desktopContentGeneration &+= 1
        renderStateLock.unlock()

        guard showImage && !phoneBackgroundPaused else { return }
        enqueueSampleToDecoder(
            sbuf,
            isKeyframe: isKeyframe,
            isStaticPreview: false,
            sampleStreamEpoch: sampleStreamEpoch,
            sampleFormatVersion: sampleFormatVersion,
            sampleServerEncodeEpoch: sampleServerEncodeEpoch
        )
    }

    @discardableResult
    func renderVncFrame(
        _ cgImg: CGImage,
        logicalSize: CGSize,
        normCursor: CGPoint,
        userTouching: Bool
    ) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = cgImg
        self.hasVncFrame = true
        let sizeChanged = (self.logicalSize != logicalSize)
        self.logicalSize = logicalSize
        self.normCursor = normCursor
        self.userTouchingCursor = userTouching
        if sizeChanged || imageLayer.frame.isEmpty {
            applyGeometryNoTransaction()
        } else {
            applyCursorPositionNoTransaction()
        }
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
        renderStateLock.lock()
        desktopContentGeneration &+= 1
        let visibleNow = showImage && !phoneBackgroundPaused
        renderStateLock.unlock()
        return visibleNow
    }

    func updateCursorState(normCursor: CGPoint, logicalSize: CGSize, userTouching: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let sizeChanged = (self.logicalSize != logicalSize)
        self.logicalSize = logicalSize
        self.normCursor = normCursor
        self.userTouchingCursor = userTouching
        if sizeChanged || imageLayer.frame.isEmpty {
            applyGeometryNoTransaction()
        } else {
            applyCursorPositionNoTransaction()
        }
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
    }

    func clearVideoFrame() {
        renderStateLock.lock()
        offMainRenderAllowed = false
        primedForOffMain = false
        mainBootstrapPending = false
        isActivelyPlayingLive = false
        needsLiveKeyframe = true
        streamEpoch = 0
        formatVersion = 0
        previewedStreamEpoch = 0
        previewedFormatVersion = 0
        renderEpoch &+= 1
        desktopContentGeneration &+= 1
        renderStateLock.unlock()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hasVideoFrame = false
        flushVideoLayerAndRenderer(removeImage: true)
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
    }

    func clearVncFrame() {
        renderStateLock.lock()
        desktopContentGeneration &+= 1
        renderStateLock.unlock()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hasVncFrame = false
        imageLayer.contents = nil
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
    }

    private func updateLayerVisibilityNoTransaction() {
        let canShow = showImage && (hasVideoFrame || hasVncFrame)
        videoLayer.isHidden = !(showImage && hasVideoFrame)
        imageLayer.isHidden = !(showImage && hasVncFrame && !hasVideoFrame)
        cursorLayer.isHidden = !(canShow && userTouchingCursor)
        // Show crisp remote macOS arrow on BOTH 60fps H.264 video (where SCStream hides system cursor for 0-stall) & VNC fallback!
        remoteCursorLayer.isHidden = !(canShow && !userTouchingCursor)
    }

    private func updateLayerFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometryNoTransaction()
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
    }

    func setViewportZoom(scale: CGFloat) {
        let clamped = max(1.0, min(3.5, scale))
        viewportZoomScale = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometryNoTransaction()
        CATransaction.commit()
    }

    private(set) var desktopContentGeneration: UInt64 = 0

    func hasAvailableEyeDesktopFrame() -> Bool {
        guard window != nil, showImage, acceptsVisibleLiveVideo else { return false }
        if hasVideoFrame {
            if #available(iOS 17.4, *) {
                return videoLayer.sampleBufferRenderer.displayedPixelBuffer() != nil
            }
            return false
        }
        if hasVncFrame, let contents = imageLayer.contents,
           CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
            return true
        }
        return false
    }

    func withTransientEyeDesktopSource<R>(
        _ body: (_ cropped: CIImage, _ sourceToken: UInt, _ surfaceSeed: UInt32, _ contentGeneration: UInt64, _ zoomMilli: Int) -> R
    ) -> R? {
        guard window != nil, showImage, acceptsVisibleLiveVideo else { return nil }
        let zMilli = Int((viewportZoomScale * 1000.0).rounded())
        renderStateLock.lock()
        let cGen = desktopContentGeneration
        renderStateLock.unlock()
        return autoreleasepool {
            if hasVideoFrame {
                if #available(iOS 17.4, *), let frame = videoLayer.sampleBufferRenderer.displayedPixelBuffer() {
                    let tok = UInt(bitPattern: Unmanaged.passUnretained(frame).toOpaque())
                    let seed = EyePlane.pixelBufferContentSeed(frame)
                    let cropped = EyeComposition.viewport(CIImage(cvPixelBuffer: frame), zoom: viewportZoomScale, cursor: normCursor)
                    return body(cropped, tok, seed, cGen, zMilli)
                }
            } else if hasVncFrame, let contents = imageLayer.contents,
                      CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                let cg = contents as! CGImage
                let tok = UInt(bitPattern: Unmanaged.passUnretained(cg).toOpaque())
                let cropped = EyeComposition.viewport(CIImage(cgImage: cg), zoom: viewportZoomScale, cursor: normCursor)
                return body(cropped, tok, 0, cGen, zMilli)
            }
            return nil
        }
    }

    func eyeDesktopImage() -> CIImage? {
        guard window != nil, showImage, acceptsVisibleLiveVideo else { return nil }
        if hasVideoFrame {
            if #available(iOS 17.4, *), let frame = videoLayer.sampleBufferRenderer.displayedPixelBuffer() {
                return EyeComposition.viewport(CIImage(cvPixelBuffer:frame), zoom:viewportZoomScale, cursor:normCursor)
            }
        } else if hasVncFrame, let contents = imageLayer.contents,
                  CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
            return EyeComposition.viewport(CIImage(cgImage:contents as! CGImage), zoom:viewportZoomScale, cursor:normCursor)
        }
        return nil
    }

    func currentDisplayedContentRect() -> CGRect {
        return computeContentRect()
    }

    private func computeContentRect() -> CGRect {
        let W = bounds.width
        let H = bounds.height
        guard W > 1, H > 1 else { return .zero }
        let baseW: CGFloat
        let baseH: CGFloat
        if fillFullScreen {
            baseW = W
            baseH = H
        } else {
            let fw = max(1.0, logicalSize.width)
            let fh = max(1.0, logicalSize.height)
            let baseScale = min(W / fw, H / fh)
            baseW = fw * baseScale
            baseH = fh * baseScale
        }
        let z = max(1.0, min(3.5, viewportZoomScale))
        let dw = baseW * z
        let dh = baseH * z
        var ox = (W - dw) * 0.5
        var oy = (H - dh) * 0.5
        if z > 1.001 {
            // Smoothly follow cursor across the zoomed desktop on both AR glasses & phone!
            let nx = max(0.0, min(1.0, normCursor.x))
            let ny = max(0.0, min(1.0, normCursor.y))
            if dw > W {
                ox = min(0, max(W - dw, W * 0.5 - nx * dw))
            }
            if dh > H {
                oy = min(0, max(H - dh, H * 0.5 - ny * dh))
            }
        }
        return CGRect(x: ox, y: oy, width: dw, height: dh)
    }

    private func applyGeometryNoTransaction() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let cr = computeContentRect()
        if viewportZoomScale > 1.001 {
            videoLayer.frame = cr
            videoLayer.videoGravity = fillFullScreen ? .resize : .resizeAspect
        } else {
            videoLayer.frame = bounds
            videoLayer.videoGravity = fillFullScreen ? .resize : .resizeAspect
        }
        imageLayer.frame = cr
        let pt = CGPoint(
            x: cr.minX + max(0.0, min(1.0, normCursor.x)) * cr.width,
            y: cr.minY + max(0.0, min(1.0, normCursor.y)) * cr.height
        )
        cursorLayer.position = pt
        remoteCursorLayer.position = pt
    }

    private func applyCursorPositionNoTransaction() {
        if viewportZoomScale > 1.001 {
            applyGeometryNoTransaction()
            return
        }
        let cr = imageLayer.frame.isEmpty ? computeContentRect() : imageLayer.frame
        guard cr.width > 1, cr.height > 1 else { return }
        let pt = CGPoint(
            x: cr.minX + max(0.0, min(1.0, normCursor.x)) * cr.width,
            y: cr.minY + max(0.0, min(1.0, normCursor.y)) * cr.height
        )
        cursorLayer.position = pt
        remoteCursorLayer.position = pt
    }

    private func installHIDRecognizers() {
        hidInstalled = true

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        addGestureRecognizer(hover)

        let rightClick = UITapGestureRecognizer(target: self, action: #selector(onIndirectSecondaryClick(_:)))
        rightClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        rightClick.buttonMaskRequired = .secondary
        addGestureRecognizer(rightClick)

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(onScrollWheel(_:)))
        scrollPan.allowedTouchTypes = []
        scrollPan.allowedScrollTypesMask = .all
        addGestureRecognizer(scrollPan)
    }

    @objc private func onHover(_ gr: UIHoverGestureRecognizer) {
        switch gr.state {
        case .began:
            lastHoverLoc = gr.location(in: self)
        case .changed:
            let loc = gr.location(in: self)
            if let prev = lastHoverLoc {
                SharedVoiceDesktopHub.shared.routePointerDelta(
                    rawDx: loc.x - prev.x,
                    rawDy: loc.y - prev.y,
                    surfaceWidth: max(360.0, bounds.width)
                )
            }
            lastHoverLoc = loc
        default:
            lastHoverLoc = nil
        }
    }

    @objc private func onIndirectSecondaryClick(_ gr: UITapGestureRecognizer) {
        if gr.state == .ended {
            SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: true)
        }
    }

    @objc private func onScrollWheel(_ gr: UIPanGestureRecognizer) {
        if gr.state == .began {
            scrollAccumY = 0
        }
        let ty = gr.translation(in: self).y
        let delta = ty - scrollAccumY
        if abs(delta) >= 2 {
            scrollAccumY = ty
            SharedVoiceDesktopHub.shared.routePixelScroll(dyPx: Int16(clamping: Int((delta * 1.6).rounded())), dxPx: 0)
        }
    }
}

/// Pure Hardware-Style Multi-Touch Trackpad Surface (Zero UIGestureRecognizer Contention!):
/// - 1-finger glide = 0ms cursor move;
/// - 1-finger tap = Left Click; rapid double-tap = true macOS Double-Click (`clickState = 2`);
/// - 1-finger double-tap & hold/drag = Left Mouse Drag (window move / text select / video scrub);
/// - 2-finger parallel slide = silky continuous 2D scroll + inertial flick;
/// - 2-finger spread/pinch = smooth 1.0x–3.5x desktop zoom on BOTH AR glasses & phone;
/// - 2-finger tap OR 0.50s stationary 1-finger hold = Right Click.
final class MultiTouchTrackpadUIView: UIView {
    private enum TwoFingerMode {
        case undecided
        case scroll
        case pinchZoom
    }

    var isBlackoutMode: Bool = false
    var hasDesktopFrame: Bool = false
    var onGlidePointChanged: ((CGPoint?) -> Void)?

    private var activeTouchesCount: Int = 0
    private var maxSimultaneousTouches: Int = 0
    private var touchDownPos: CGPoint = .zero
    private var lastSinglePos: CGPoint?
    private var touchDownTime: CFAbsoluteTime = 0
    private var maxMoveDist: CGFloat = 0
    private var longPressTimer: Timer?
    private var doubleTapDragTimer: Timer?
    private var inertialScrollWorkItems: [DispatchWorkItem] = []
    private var didFireLongPressRightClick = false
    private var potentialDoubleTapDrag = false
    private var isLeftDragActive = false
    private var gestureInvalidatedUntilAllLift = false
    private var lastSingleTapEndTime: CFAbsoluteTime = 0
    private var lastSingleTapEndPos: CGPoint = .zero

    private var twoFingerMode: TwoFingerMode = .undecided
    private var twoFingerDownTime: CFAbsoluteTime = 0
    private var twoFingerInitialMid: CGPoint = .zero
    private var twoFingerPrevMid: CGPoint = .zero
    private var twoFingerInitialSpan: CGFloat = 0
    private var pinchAnchorSpan: CGFloat = 100
    private var pinchAnchorZoom: CGFloat = 1.0
    private var lastScrollMoveTime: CFAbsoluteTime = 0
    private var lastScrollVelocityY: CGFloat = 0
    private var threeFingerDownTime: CFAbsoluteTime = 0
    private var threeFingerAnchors: [ObjectIdentifier: CGPoint] = [:]
    private var threeFingerMaxDrift: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        SharedVoiceDesktopHub.shared.registerTrackpadSurface(self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            cancelAllPendingInteraction(endActiveDrag: true)
        } else {
            SharedVoiceDesktopHub.shared.registerTrackpadSurface(self)
        }
    }

    private func cancelTimers() {
        longPressTimer?.invalidate()
        longPressTimer = nil
        doubleTapDragTimer?.invalidate()
        doubleTapDragTimer = nil
    }

    private func cancelInertialScrollOnly() {
        for item in inertialScrollWorkItems {
            item.cancel()
        }
        inertialScrollWorkItems.removeAll()
    }

    func cancelAllPendingInteraction(endActiveDrag: Bool = true) {
        cancelTimers()
        cancelInertialScrollOnly()
        potentialDoubleTapDrag = false
        twoFingerMode = .undecided
        lastScrollVelocityY = 0
        lastSinglePos = nil
        onGlidePointChanged?(nil)
        if endActiveDrag && isLeftDragActive {
            isLeftDragActive = false
            SharedVoiceDesktopHub.shared.routeMouseDragEnd()
        }
    }

    private func liveTouches(from touches: Set<UITouch>, event: UIEvent?) -> [UITouch] {
        if let all = event?.allTouches {
            let inView = all.filter { ($0.view === self || $0.view == nil) && $0.phase != .ended && $0.phase != .cancelled }
            if !inView.isEmpty { return Array(inView) }
        }
        return touches.filter { $0.phase != .ended && $0.phase != .cancelled }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        SharedVoiceDesktopHub.shared.dismissCapturePopoverIfNeeded()
        cancelInertialScrollOnly()
        let active = liveTouches(from: touches, event: event)
        if active.count <= touches.count {
            gestureInvalidatedUntilAllLift = false
            maxSimultaneousTouches = 0
            maxMoveDist = 0
            twoFingerMode = .undecided
            threeFingerAnchors.removeAll()
            threeFingerMaxDrift = 0
        }
        activeTouchesCount = active.count
        maxSimultaneousTouches = max(maxSimultaneousTouches, activeTouchesCount)
        let now = CFAbsoluteTimeGetCurrent()

        if gestureInvalidatedUntilAllLift {
            cancelTimers()
            return
        }

        if activeTouchesCount >= 3 {
            let canArmCleanThreeFingerTap = (twoFingerMode == .undecided && maxMoveDist < 10.0 && !isLeftDragActive)
            cancelTimers()
            potentialDoubleTapDrag = false
            twoFingerMode = .undecided
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            if isLeftDragActive {
                isLeftDragActive = false
                SharedVoiceDesktopHub.shared.routeMouseDragEnd()
            }
            if activeTouchesCount == 3 && threeFingerAnchors.isEmpty {
                if canArmCleanThreeFingerTap {
                    threeFingerDownTime = now
                    threeFingerMaxDrift = 0
                    for t in active {
                        threeFingerAnchors[ObjectIdentifier(t)] = t.location(in: self)
                    }
                } else {
                    threeFingerDownTime = 0
                    threeFingerMaxDrift = 999.0
                }
            }
            return
        }

        if activeTouchesCount >= 2 {
            cancelTimers()
            potentialDoubleTapDrag = false
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            if isLeftDragActive {
                isLeftDragActive = false
                SharedVoiceDesktopHub.shared.routeMouseDragEnd()
            }
            let p0 = active[0].location(in: self)
            let p1 = active[1].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            let span = max(12.0, hypot(p1.x - p0.x, p1.y - p0.y))
            twoFingerMode = .undecided
            twoFingerDownTime = now
            twoFingerInitialMid = mid
            twoFingerPrevMid = mid
            twoFingerInitialSpan = span
            pinchAnchorSpan = span
            pinchAnchorZoom = SharedVoiceDesktopHub.shared.desktopZoomScale
            lastScrollVelocityY = 0
            lastScrollMoveTime = now
            return
        }

        guard let t = active.first else { return }
        let loc = t.location(in: self)
        touchDownPos = loc
        lastSinglePos = loc
        touchDownTime = now
        maxMoveDist = 0
        didFireLongPressRightClick = false
        cancelTimers()

        // Rapid 2nd touch (< 0.36s): DO NOT swallow into drag immediately — allow quick lift to fire true Double-Click,
        // and only engage Left-Button Drag if finger holds >= 0.22s OR drags >= 7pt!
        if (now - lastSingleTapEndTime) < 0.36 && hypot(loc.x - lastSingleTapEndPos.x, loc.y - lastSingleTapEndPos.y) < 28.0 {
            potentialDoubleTapDrag = true
            doubleTapDragTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
                guard let self = self,
                      !self.gestureInvalidatedUntilAllLift,
                      self.activeTouchesCount == 1,
                      self.maxSimultaneousTouches == 1,
                      self.potentialDoubleTapDrag,
                      !self.isLeftDragActive else { return }
                self.potentialDoubleTapDrag = false
                self.isLeftDragActive = true
                self.lastSingleTapEndTime = 0
                UISelectionFeedbackGenerator().selectionChanged()
                SharedVoiceDesktopHub.shared.routeMouseDragBegin()
            }
            return
        }

        potentialDoubleTapDrag = false
        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.50, repeats: false) { [weak self] _ in
            guard let self = self,
                  !self.gestureInvalidatedUntilAllLift,
                  self.activeTouchesCount == 1,
                  self.maxSimultaneousTouches == 1,
                  !self.isLeftDragActive,
                  self.maxMoveDist < 8.0 else { return }
            self.didFireLongPressRightClick = true
            SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: true)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = liveTouches(from: touches, event: event)
        activeTouchesCount = active.count
        maxSimultaneousTouches = max(maxSimultaneousTouches, activeTouchesCount)
        let now = CFAbsoluteTimeGetCurrent()

        if gestureInvalidatedUntilAllLift {
            cancelTimers()
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            return
        }

        if activeTouchesCount >= 3 {
            cancelTimers()
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            for t in active {
                let cur = t.location(in: self)
                if let start = threeFingerAnchors[ObjectIdentifier(t)] {
                    let drift = hypot(cur.x - start.x, cur.y - start.y)
                    if drift > threeFingerMaxDrift {
                        threeFingerMaxDrift = drift
                    }
                } else {
                    threeFingerAnchors[ObjectIdentifier(t)] = cur
                }
            }
            return
        }

        if activeTouchesCount >= 2 && maxSimultaneousTouches == 2 {
            cancelTimers()
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            let p0 = active[0].location(in: self)
            let p1 = active[1].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            let span = max(12.0, hypot(p1.x - p0.x, p1.y - p0.y))
            let midDist = hypot(mid.x - twoFingerInitialMid.x, mid.y - twoFingerInitialMid.y)
            let spanDelta = abs(span - twoFingerInitialSpan)

            if twoFingerMode == .undecided {
                if spanDelta > 20.0 && spanDelta > midDist * 1.15 {
                    twoFingerMode = .pinchZoom
                    pinchAnchorSpan = span
                    pinchAnchorZoom = SharedVoiceDesktopHub.shared.desktopZoomScale
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } else if midDist > 4.5 {
                    twoFingerMode = .scroll
                    twoFingerPrevMid = mid
                    lastScrollMoveTime = now
                }
            }

            if twoFingerMode == .pinchZoom {
                let ratio = span / max(12.0, pinchAnchorSpan)
                let targetZoom = max(1.0, min(3.5, pinchAnchorZoom * ratio))
                SharedVoiceDesktopHub.shared.setDesktopZoom(scale: targetZoom < 1.04 ? 1.0 : targetZoom)
            } else if twoFingerMode == .scroll {
                let dy = mid.y - twoFingerPrevMid.y
                let dx = mid.x - twoFingerPrevMid.x
                let dt = max(0.004, now - lastScrollMoveTime)
                if abs(dy) >= 0.8 || abs(dx) >= 0.8 {
                    lastScrollVelocityY = dy / CGFloat(dt)
                    lastScrollMoveTime = now
                    twoFingerPrevMid = mid
                    let scaledDy = Int16(clamping: Int((dy * 2.35).rounded()))
                    let scaledDx = Int16(clamping: Int((dx * 1.65).rounded()))
                    if scaledDy != 0 || scaledDx != 0 {
                        SharedVoiceDesktopHub.shared.routePixelScroll(dyPx: scaledDy, dxPx: scaledDx)
                    }
                }
            }
            return
        }

        guard activeTouchesCount == 1, maxSimultaneousTouches == 1, let t = active.first else {
            cancelTimers()
            lastSinglePos = nil
            onGlidePointChanged?(nil)
            return
        }
        let loc = t.location(in: self)
        let totalDist = hypot(loc.x - touchDownPos.x, loc.y - touchDownPos.y)
        if totalDist > maxMoveDist {
            maxMoveDist = totalDist
        }
        if totalDist >= 8.0 {
            cancelTimers()
            if potentialDoubleTapDrag && !isLeftDragActive {
                potentialDoubleTapDrag = false
                isLeftDragActive = true
                lastSingleTapEndTime = 0
                UISelectionFeedbackGenerator().selectionChanged()
                SharedVoiceDesktopHub.shared.routeMouseDragBegin()
            }
        }
        if let prev = lastSinglePos {
            SharedVoiceDesktopHub.shared.routePointerDelta(
                rawDx: loc.x - prev.x,
                rawDy: loc.y - prev.y,
                surfaceWidth: max(320.0, bounds.width)
            )
        }
        lastSinglePos = loc
        if isBlackoutMode || !hasDesktopFrame {
            onGlidePointChanged?(loc)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = liveTouches(from: touches, event: event)
        let remaining = active.count
        activeTouchesCount = remaining
        let now = CFAbsoluteTimeGetCurrent()

        if remaining > 0 {
            return
        }

        cancelTimers()
        onGlidePointChanged?(nil)
        lastSinglePos = nil
        SharedVoiceDesktopHub.shared.onFingerGestureEnded()

        if gestureInvalidatedUntilAllLift {
            gestureInvalidatedUntilAllLift = false
            potentialDoubleTapDrag = false
            twoFingerMode = .undecided
            maxSimultaneousTouches = 0
            didFireLongPressRightClick = false
            return
        }

        if isLeftDragActive {
            isLeftDragActive = false
            potentialDoubleTapDrag = false
            SharedVoiceDesktopHub.shared.routeMouseDragEnd()
            maxSimultaneousTouches = 0
            threeFingerAnchors.removeAll()
            threeFingerMaxDrift = 0
            return
        }

        if maxSimultaneousTouches == 3 {
            let hub = SharedVoiceDesktopHub.shared
            if (now - threeFingerDownTime) < 0.28 &&
               threeFingerMaxDrift < 18.0 &&
               hub.externalGlassesConnected &&
               !hub.desktopKeyboardVisible &&
               !hub.phonePocketLocked &&
               !hub.isDesktopInputBlockedByLock {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                hub.toggleGlassesCornerFocusMode()
            }
            twoFingerMode = .undecided
            maxSimultaneousTouches = 0
            didFireLongPressRightClick = false
            threeFingerAnchors.removeAll()
            threeFingerMaxDrift = 0
            return
        }

        if maxSimultaneousTouches == 2 {
            if twoFingerMode == .undecided && (now - twoFingerDownTime) < 0.28 {
                didFireLongPressRightClick = true
                SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: true)
            } else if twoFingerMode == .scroll && abs(lastScrollVelocityY) > 380 && (now - lastScrollMoveTime) < 0.08 {
                let flickStep = Int16(clamping: Int((lastScrollVelocityY * 0.048).rounded()))
                if flickStep != 0 {
                    cancelInertialScrollOnly()
                    for i in 1...5 {
                        let decayed = Int16(Double(flickStep) * pow(0.68, Double(i)))
                        if decayed == 0 { break }
                        weak var weakItem: DispatchWorkItem?
                        let item = DispatchWorkItem { [weak self] in
                            SharedVoiceDesktopHub.shared.routePixelScroll(dyPx: decayed, dxPx: 0)
                            if let ref = weakItem {
                                self?.inertialScrollWorkItems.removeAll(where: { $0 === ref })
                            }
                        }
                        weakItem = item
                        inertialScrollWorkItems.append(item)
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.026, execute: item)
                    }
                }
            }
            twoFingerMode = .undecided
            maxSimultaneousTouches = 0
            didFireLongPressRightClick = false
            return
        }

        potentialDoubleTapDrag = false
        if !didFireLongPressRightClick && maxSimultaneousTouches == 1 && maxMoveDist < 10.0 {
            if let t = touches.first {
                let loc = t.location(in: self)
                lastSingleTapEndTime = now
                lastSingleTapEndPos = loc
                if !isBlackoutMode && hasDesktopFrame {
                    if bounds.width > 1 && bounds.height > 1 {
                        let viewNorm = CGPoint(x: loc.x / bounds.width, y: loc.y / bounds.height)
                        if SharedVoiceDesktopHub.shared.handleDirectPhoneOverlayTap(atOverlayNorm: viewNorm) {
                            maxSimultaneousTouches = 0
                            return
                        }
                    }
                    if SharedVoiceDesktopHub.shared.isKeyboardHoldingCursorFocus {
                        SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: false)
                        maxSimultaneousTouches = 0
                        return
                    }
                    let cr = SharedVoiceDesktopHub.shared.phoneDisplayedContentRect(fallbackBounds: bounds.size)
                    if cr.width > 1 && cr.height > 1 && loc.x >= cr.minX && loc.x <= cr.maxX && loc.y >= cr.minY && loc.y <= cr.maxY {
                        SharedVoiceDesktopHub.shared.routeMouseClick(
                            rightButton: false,
                            atNormPoint: CGPoint(x: (loc.x - cr.minX) / cr.width, y: (loc.y - cr.minY) / cr.height)
                        )
                        maxSimultaneousTouches = 0
                        return
                    }
                }
            }
            SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: false)
        }

        maxSimultaneousTouches = 0
        didFireLongPressRightClick = false
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelTimers()
        cancelInertialScrollOnly()
        let remaining = liveTouches(from: touches, event: event).count
        activeTouchesCount = remaining
        potentialDoubleTapDrag = false
        twoFingerMode = .undecided
        lastSinglePos = nil
        onGlidePointChanged?(nil)
        if isLeftDragActive {
            isLeftDragActive = false
            SharedVoiceDesktopHub.shared.routeMouseDragEnd()
        }
        if remaining > 0 {
            // Partial touch cancellation while other finger(s) remain down: poison this gesture so lifting remaining finger never misfires a click!
            gestureInvalidatedUntilAllLift = true
            maxSimultaneousTouches = max(maxSimultaneousTouches, 2)
        } else {
            gestureInvalidatedUntilAllLift = false
            maxSimultaneousTouches = 0
            didFireLongPressRightClick = false
            SharedVoiceDesktopHub.shared.onFingerGestureEnded()
        }
    }
}

struct TrackpadGestureOverlayRepresentable: UIViewRepresentable {
    var isBlackoutMode: Bool
    var hasDesktopFrame: Bool
    var onGlidePointChanged: (CGPoint?) -> Void

    func makeUIView(context: Context) -> MultiTouchTrackpadUIView {
        let v = MultiTouchTrackpadUIView()
        v.isBlackoutMode = isBlackoutMode
        v.hasDesktopFrame = hasDesktopFrame
        v.onGlidePointChanged = onGlidePointChanged
        return v
    }

    func updateUIView(_ uiView: MultiTouchTrackpadUIView, context: Context) {
        uiView.isBlackoutMode = isBlackoutMode
        uiView.hasDesktopFrame = hasDesktopFrame
        uiView.onGlidePointChanged = onGlidePointChanged
    }
}

struct DesktopCanvasRepresentable: UIViewRepresentable {
    let hub: SharedVoiceDesktopHub
    var fillFullScreen: Bool
    var showImage: Bool
    var enableHIDInput: Bool

    func makeUIView(context: Context) -> DesktopCanvasUIView {
        let v = DesktopCanvasUIView()
        v.fillFullScreen = fillFullScreen
        v.showImage = showImage
        v.enableHIDInput = enableHIDInput
        hub.registerCanvas(v)
        return v
    }

    func updateUIView(_ uiView: DesktopCanvasUIView, context: Context) {
        uiView.fillFullScreen = fillFullScreen
        uiView.showImage = showImage
        uiView.enableHIDInput = enableHIDInput
        hub.registerCanvas(uiView)
    }
}

/// Absorbs 100% of direct pocket finger/thigh touches while STILL forwarding external Bluetooth/HID air-pointer hover, clicks & scroll!
final class PocketLockAbsorberUIView: UIView {
    private var lastHoverLoc: CGPoint?
    private var scrollAccumY: CGFloat = 0
    private var blindDownTime: CFAbsoluteTime = 0
    private var blindDownPos: CGPoint = .zero
    private var blindMaxDist: CGFloat = 0
    private var blindMaxTouches: Int = 0
    private var blindTapCount: Int = 0
    private var blindLastTapTime: CFAbsoluteTime = 0
    private var blindPendingTapWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = true

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        addGestureRecognizer(hover)

        let leftClick = UITapGestureRecognizer(target: self, action: #selector(onIndirectPrimary(_:)))
        leftClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        leftClick.buttonMaskRequired = .primary
        addGestureRecognizer(leftClick)

        let rightClick = UITapGestureRecognizer(target: self, action: #selector(onIndirectSecondary(_:)))
        rightClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        rightClick.buttonMaskRequired = .secondary
        addGestureRecognizer(rightClick)

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scrollPan.allowedTouchTypes = []
        scrollPan.allowedScrollTypesMask = .all
        addGestureRecognizer(scrollPan)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled } ?? touches
        blindMaxTouches = max(blindMaxTouches, all.count)
        if all.count == 1, let t = all.first {
            blindDownTime = CFAbsoluteTimeGetCurrent()
            blindDownPos = t.location(in: self)
            blindMaxDist = 0
        } else {
            blindPendingTapWork?.cancel()
            blindPendingTapWork = nil
            blindTapCount = 0
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled } ?? touches
        blindMaxTouches = max(blindMaxTouches, all.count)
        if let t = all.first {
            let d = hypot(t.location(in: self).x - blindDownPos.x, t.location(in: self).y - blindDownPos.y)
            if d > blindMaxDist { blindMaxDist = d }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = (event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count) ?? 0
        let now = CFAbsoluteTimeGetCurrent()
        if remaining == 0 && blindMaxTouches == 1 && (now - blindDownTime) < 0.24 && blindMaxDist < 22.0 {
            if (now - blindLastTapTime) < 0.34 {
                blindTapCount += 1
            } else {
                blindTapCount = 1
            }
            blindLastTapTime = now
            blindPendingTapWork?.cancel()

            if blindTapCount >= 3 {
                blindTapCount = 0
                blindPendingTapWork = nil
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                SharedVoiceDesktopHub.shared.voice.blindMuteAndInterrupt()
                SharedVoiceDesktopHub.shared.showGlassesToast("已打断并静音")
            } else if blindTapCount == 2 {
                let work = DispatchWorkItem {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    SharedVoiceDesktopHub.shared.voice.wakeAiEnsuringUnmuted()
                    SharedVoiceDesktopHub.shared.showGlassesToast("已发送唤醒指令")
                }
                blindPendingTapWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        } else if remaining == 0 {
            blindTapCount = 0
        }
        if remaining == 0 {
            blindMaxTouches = 0
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        blindMaxTouches = 0
        blindTapCount = 0
        blindPendingTapWork?.cancel()
        blindPendingTapWork = nil
    }

    @objc private func onHover(_ gr: UIHoverGestureRecognizer) {
        switch gr.state {
        case .began:
            lastHoverLoc = gr.location(in: self)
        case .changed:
            let loc = gr.location(in: self)
            if let prev = lastHoverLoc {
                SharedVoiceDesktopHub.shared.routePointerDelta(
                    rawDx: loc.x - prev.x,
                    rawDy: loc.y - prev.y,
                    surfaceWidth: max(360.0, bounds.width)
                )
            }
            lastHoverLoc = loc
        default:
            lastHoverLoc = nil
        }
    }

    @objc private func onIndirectPrimary(_ gr: UITapGestureRecognizer) {
        if gr.state == .ended {
            SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: false)
        }
    }

    @objc private func onIndirectSecondary(_ gr: UITapGestureRecognizer) {
        if gr.state == .ended {
            SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: true)
        }
    }

    @objc private func onScroll(_ gr: UIPanGestureRecognizer) {
        if gr.state == .began { scrollAccumY = 0 }
        let ty = gr.translation(in: self).y
        let delta = ty - scrollAccumY
        if abs(delta) >= 18 {
            scrollAccumY = ty
            SharedVoiceDesktopHub.shared.routeScroll(up: delta > 0)
        }
    }
}

struct PocketLockAbsorberRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> PocketLockAbsorberUIView {
        PocketLockAbsorberUIView()
    }
    func updateUIView(_ uiView: PocketLockAbsorberUIView, context: Context) {}
}

// MARK: - 60fps Hardware H.264 Intranet Stream Engine (:48021) — Zero-Copy AVSampleBufferDisplayLayer

final class IOSHardwareVideoEngine: ObservableObject {
    @Published var connected = false {
        didSet {
            videoSessionLock.lock()
            lockedConnected = connected
            videoSessionLock.unlock()
        }
    }
    @Published var connecting = false
    @Published var hasFirstFrame = false
    @Published var hadSessionFrameOnce = false
    @Published var decoderStalled = false
    @Published var permissionNeeded = false
    @Published var axPermissionNeeded = false
    @Published var congestionDownshifted = false
    @Published var logicalSize = CGSize(width: 1440, height: 900)
    @Published var encodedSize = CGSize(width: 1920, height: 1080)

    private let videoSessionLock = NSLock()
    private var lockedConnected = false
    private var lockedAttempt: UInt64 = 0
    private var lockedLogicalEpoch: UInt64 = 0
    private var _connection: NWConnection?
    private var lastInboundPacketTime: CFAbsoluteTime = 0
    private var lastPartialVideoPacketProgressAt: CFAbsoluteTime = 0
    private var lastVideoFrameRxAt: CFAbsoluteTime = 0
    private var lastServerIdleHeartbeatAt: CFAbsoluteTime = 0
    private var videoFramesRxCount: UInt64 = 0
    private var connectedEstablishedAt: CFAbsoluteTime = 0
    private var healthPrevVideoFramesRx: UInt64 = 0
    private var healthPrevCanvasEnqueued: UInt64 = 0
    private var healthDecoderStallTicks: Int = 0
    private var healthNeedsKeyframeSince: CFAbsoluteTime = 0

    private func currentLockedVideoConn() -> NWConnection? {
        videoSessionLock.lock()
        let c = _connection
        videoSessionLock.unlock()
        return c
    }

    private func setLockedVideoConn(_ conn: NWConnection?) {
        videoSessionLock.lock()
        _connection = conn
        videoSessionLock.unlock()
    }

    @discardableResult
    private func takeLockedVideoConn() -> NWConnection? {
        videoSessionLock.lock()
        let old = _connection
        _connection = nil
        videoSessionLock.unlock()
        return old
    }

    private func updatePartialVideoPacketProgress(activeIncompleteVideoPacket: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        videoSessionLock.lock()
        lastPartialVideoPacketProgressAt = activeIncompleteVideoPacket ? now : 0
        videoSessionLock.unlock()
    }

    private func recordInboundVideoPacket(isVideoFrame: Bool = false, isIdleHeartbeat: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        videoSessionLock.lock()
        lastInboundPacketTime = now
        if isVideoFrame {
            lastVideoFrameRxAt = now
            videoFramesRxCount &+= 1
        }
        if isIdleHeartbeat {
            lastServerIdleHeartbeatAt = now
        }
        videoSessionLock.unlock()
    }

    var isIdleHeartbeatFresh: Bool {
        videoSessionLock.lock()
        let hb = lastServerIdleHeartbeatAt
        videoSessionLock.unlock()
        return hb > 0 && (CFAbsoluteTimeGetCurrent() - hb) <= 2.6
    }

    private func currentVideoHealthSnapshot() -> (lastPacketAt: CFAbsoluteTime, lastPartialVideoAt: CFAbsoluteTime, lastVideoRxAt: CFAbsoluteTime, lastIdleHeartbeatAt: CFAbsoluteTime, videoRxCount: UInt64) {
        videoSessionLock.lock()
        let snap = (lastInboundPacketTime, lastPartialVideoPacketProgressAt, lastVideoFrameRxAt, lastServerIdleHeartbeatAt, videoFramesRxCount)
        videoSessionLock.unlock()
        return snap
    }

    private func currentLastInboundPacketTime() -> CFAbsoluteTime {
        videoSessionLock.lock()
        let ts = lastInboundPacketTime
        videoSessionLock.unlock()
        return ts
    }

    private var candidateConnections: [NWConnection] = []
    private var standbyReadyCandidates: [NWConnection] = []
    private var handshakeInFlightConn: NWConnection?
    private var handshakeWatchdogWorkItem: DispatchWorkItem?
    private var connectWatchdogWorkItem: DispatchWorkItem?
    private var settledCandidates: Set<ObjectIdentifier> = []
    private var settledFailureCount: Int = 0
    private var totalCandidateCount: Int = 0
    private var rapidCleanEofCount: Int = 0
    private var healthTimer: Timer?

    private var attemptId: UInt64 = 0 {
        didSet {
            videoSessionLock.lock()
            lockedAttempt = attemptId
            videoSessionLock.unlock()
        }
    }
    private var boundLogicalEpoch: UInt64 = 0 {
        didSet {
            videoSessionLock.lock()
            lockedLogicalEpoch = boundLogicalEpoch
            videoSessionLock.unlock()
        }
    }

    private func isCurrentActiveVideoConn(_ conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64) -> Bool {
        videoSessionLock.lock()
        let ok = lockedConnected && (lockedAttempt == attempt) && (lockedLogicalEpoch == logicalEpoch) && (_connection === conn)
        videoSessionLock.unlock()
        return ok
    }

    private var sessionDesired = false
    private var savedHosts: [String] = []
    private var savedPort: UInt16 = 48021
    private var savedAuthHex: String = ""
    private var reconnectWorkItem: DispatchWorkItem?

    private let rxQueue = DispatchQueue(
        label: "com.pockethud.voice.video.rx",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )
    private let decoderLock = NSLock()
    private var currentFormatDesc: CMFormatDescription?
    private var latestKeyframeSample: CMSampleBuffer?
    private var latestKeyframeStreamEpoch: UInt64 = 0
    private var latestKeyframeFormatVersion: UInt64 = 0
    private var latestKeyframeServerEncodeEpoch: UInt64 = 0
    private var latestServerEncodeEpoch: UInt64 = 0
    private var minUnlockedServerEncodeEpoch: UInt64 = 0
    private var highestVideoLockSeq: UInt64 = 0
    private var videoLockedAtomic: Bool = false
    private var streamEpoch: UInt64 = 0
    private var formatVersion: UInt64 = 0
    private var waitingForKeyframe = true
    private var ptsTick: Int64 = 0
    private var rxStreamBuf = Data()
    private var rxDeliveredFirstFrame = false
    private var lastKeyframeReqTime: CFAbsoluteTime = 0
    private var trailingKeyframeWorkItem: DispatchWorkItem?

    // Coalesced 120Hz upstream pointer-move slot so weak cellular VPN never queues stale moves
    private let moveLock = NSLock()
    private var moveInFlight = false
    private var pendingMoveNorm: (CGFloat, CGFloat)?
    private var lastSentPointerNorm = CGPoint(x: -1, y: -1)

    func start(hosts: [String], port: UInt16, secret: String, logicalEpoch: UInt64) {
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        guard !cleanHosts.isEmpty, IOSVoiceCodeParser.isValidVideoOrOtaPort(port) else { return }

        stop(notifyHub: false)
        boundLogicalEpoch = logicalEpoch
        sessionDesired = true
        hadSessionFrameOnce = false
        decoderStalled = false
        congestionDownshifted = false
        rapidCleanEofCount = 0
        savedHosts = cleanHosts
        savedPort = port
        savedAuthHex = IOSVoiceCodeParser.authHex(secret: secret)
        beginConnectAttempt()
    }

    func clearSavedEndpointMemory() {
        savedHosts = []
        savedAuthHex = ""
        savedPort = 48021
    }

    func addDiscoveredHosts(_ extraHosts: [String], logicalEpoch: UInt64) {
        guard sessionDesired, boundLogicalEpoch == logicalEpoch,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else { return }
        let cleanExtra = IOSVoiceCodeParser.sanitizeHostList(extraHosts, maxCount: 6)
        guard !cleanExtra.isEmpty else { return }
        let merged = IOSVoiceCodeParser.sanitizeHostList(cleanExtra + savedHosts, maxCount: 6)
        let addedNew = (merged != savedHosts)
        savedHosts = merged
        if addedNew && !connected && !connecting {
            beginConnectAttempt()
        }
    }

    private func beginConnectAttempt() {
        let myEpoch = boundLogicalEpoch
        guard sessionDesired, !savedHosts.isEmpty,
              SharedVoiceDesktopHub.shared.isEpochActive(myEpoch) else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        cancelActiveConnectionsOnly()

        attemptId &+= 1
        let myAttempt = attemptId
        settledCandidates.removeAll()
        standbyReadyCandidates.removeAll()
        handshakeInFlightConn = nil
        settledFailureCount = 0
        connecting = true
        connected = false
        decoderStalled = false
        congestionDownshifted = false
        moveLock.lock()
        lastSentPointerNorm = CGPoint(x: -1, y: -1)
        pendingMoveNorm = nil
        moveInFlight = false
        moveLock.unlock()

        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        latestKeyframeStreamEpoch = 0
        latestKeyframeFormatVersion = 0
        latestServerEncodeEpoch = 0
        minUnlockedServerEncodeEpoch = 0
        highestVideoLockSeq = 0
        videoLockedAtomic = false
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()
        rxQueue.async { [weak self] in
            self?.rxStreamBuf.removeAll(keepingCapacity: true)
        }

        let hostsSnap = savedHosts
        totalCandidateCount = hostsSnap.count
        let portSnap = savedPort
        let authSnap = savedAuthHex

        // Hard 4.5s connect-attempt watchdog so `.waiting` or handshake stalls NEVER wedge `connecting = true`!
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.attemptId == myAttempt,
                  self.boundLogicalEpoch == myEpoch,
                  self.connecting,
                  !self.connected else {
                return
            }
            self.cancelActiveConnectionsOnly()
            self.connecting = false
            self.scheduleRetryIfNeeded(attempt: myAttempt, logicalEpoch: myEpoch)
        }
        connectWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: watchdog)

        for (idx, host) in hostsSnap.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self,
                      self.sessionDesired,
                      self.boundLogicalEpoch == myEpoch,
                      self.attemptId == myAttempt,
                      self.connecting,
                      !self.connected,
                      SharedVoiceDesktopHub.shared.isEpochActive(myEpoch) else {
                    return
                }
                let tcpOpts = NWProtocolTCP.Options()
                tcpOpts.noDelay = true
                tcpOpts.connectionTimeout = 4
                tcpOpts.enableKeepalive = true
                tcpOpts.keepaliveIdle = 5
                tcpOpts.keepaliveInterval = 2
                tcpOpts.keepaliveCount = 3
                let params = NWParameters(tls: nil, tcp: tcpOpts)
                guard let nwPort = NWEndpoint.Port(rawValue: portSnap) else { return }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
                self.candidateConnections.append(conn)

                conn.stateUpdateHandler = { [weak self] state in
                    DispatchQueue.main.async {
                        guard let self = self,
                              self.attemptId == myAttempt,
                              self.boundLogicalEpoch == myEpoch else { return }
                        switch state {
                        case .ready:
                            self.handleCandidateReady(conn: conn, attempt: myAttempt, logicalEpoch: myEpoch, authHex: authSnap)
                        case .failed:
                            if self.currentLockedVideoConn() === conn {
                                self.handleStreamDisconnected(attempt: myAttempt, logicalEpoch: myEpoch, cleanServerEOF: false)
                            } else {
                                self.settleCandidateFailure(conn: conn, attempt: myAttempt, logicalEpoch: myEpoch, authHex: authSnap)
                            }
                        case .cancelled:
                            if self.currentLockedVideoConn() === conn {
                                self.handleStreamDisconnected(attempt: myAttempt, logicalEpoch: myEpoch, cleanServerEOF: false)
                            } else if !self.connected {
                                self.settleCandidateFailure(conn: conn, attempt: myAttempt, logicalEpoch: myEpoch, authHex: authSnap)
                            }
                        default:
                            break
                        }
                    }
                }
                conn.start(queue: self.rxQueue)
            }
        }
    }

    private func handleCandidateReady(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64, authHex: String) {
        guard sessionDesired, !connected, connecting,
              attemptId == attempt, boundLogicalEpoch == logicalEpoch,
              !settledCandidates.contains(ObjectIdentifier(conn)) else {
            return
        }
        if handshakeInFlightConn == nil {
            startSingleFlightHandshake(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
        } else if !standbyReadyCandidates.contains(where: { $0 === conn }) {
            standbyReadyCandidates.append(conn)
        }
    }

    private func startSingleFlightHandshake(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64, authHex: String) {
        handshakeInFlightConn = conn
        handshakeWatchdogWorkItem?.cancel()
        let hsWatchdog = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.attemptId == attempt,
                  self.boundLogicalEpoch == logicalEpoch,
                  self.handshakeInFlightConn === conn,
                  !self.connected else {
                return
            }
            self.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
        }
        handshakeWatchdogWorkItem = hsWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: hsWatchdog)
        performHandshake(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
    }

    private func settleCandidateFailure(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64, authHex: String) {
        guard attemptId == attempt, boundLogicalEpoch == logicalEpoch else { return }
        if connected {
            if currentLockedVideoConn() !== conn { conn.cancel() }
            return
        }
        let oid = ObjectIdentifier(conn)
        guard !settledCandidates.contains(oid) else { return }
        settledCandidates.insert(oid)
        standbyReadyCandidates.removeAll(where: { $0 === conn })
        conn.cancel()
        settledFailureCount += 1

        if handshakeInFlightConn === conn {
            handshakeInFlightConn = nil
            handshakeWatchdogWorkItem?.cancel()
            handshakeWatchdogWorkItem = nil
            while !standbyReadyCandidates.isEmpty {
                let nextConn = standbyReadyCandidates.removeFirst()
                if !settledCandidates.contains(ObjectIdentifier(nextConn)) {
                    startSingleFlightHandshake(conn: nextConn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                    return
                }
            }
        }

        if handshakeInFlightConn == nil && standbyReadyCandidates.isEmpty && settledFailureCount >= totalCandidateCount {
            connectWatchdogWorkItem?.cancel()
            connectWatchdogWorkItem = nil
            connecting = false
            scheduleRetryIfNeeded(attempt: attempt, logicalEpoch: logicalEpoch)
        }
    }

    private func performHandshake(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64, authHex: String) {
        let hello = Data("HELLO PHDV2\n".utf8)
        conn.send(content: hello, completion: .contentProcessed { [weak self] err in
            if err != nil {
                DispatchQueue.main.async {
                    self?.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                }
                return
            }
            self?.readHandshakeLine(
                conn: conn,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                authHex: authHex,
                awaitingChallenge: true,
                lineBuf: Data()
            )
        })
    }

    /// Challenge-response PHDV2 handshake ("CHALLENGE <nonce>" -> "AUTH2 <hmac>" -> "OK PHDV1") while preserving coalesced binary PHDV bytes!
    private func readHandshakeLine(
        conn: NWConnection,
        attempt: UInt64,
        logicalEpoch: UInt64,
        authHex: String,
        awaitingChallenge: Bool,
        lineBuf: Data
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, rxErr in
            guard let self = self else { return }
            if rxErr != nil || ((chunk == nil || chunk!.isEmpty) && isComplete) {
                DispatchQueue.main.async {
                    self.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                }
                return
            }
            var accum = lineBuf
            if let c = chunk, !c.isEmpty {
                accum.append(c)
            }
            if let nlIdx = accum.firstIndex(of: 0x0A) {
                let lineData = accum.subdata(in: 0..<nlIdx)
                let remainder = (nlIdx + 1 < accum.count) ? accum.subdata(in: (nlIdx + 1)..<accum.count) : Data()
                let resp = (String(data: lineData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if awaitingChallenge, resp.hasPrefix("CHALLENGE ") {
                    let srvNonce = String(resp.dropFirst("CHALLENGE ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let hmacHex = IOSVoiceCodeParser.computeAuth2HmacHex(authHex: authHex, srvNonceHex: srvNonce)
                    let auth2 = Data("AUTH2 \(hmacHex)\n".utf8)
                    conn.send(content: auth2, completion: .contentProcessed { [weak self] sendErr in
                        if sendErr != nil {
                            DispatchQueue.main.async {
                                self?.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                            }
                            return
                        }
                        self?.readHandshakeLine(
                            conn: conn,
                            attempt: attempt,
                            logicalEpoch: logicalEpoch,
                            authHex: authHex,
                            awaitingChallenge: false,
                            lineBuf: remainder
                        )
                    })
                    return
                }
                guard resp.hasPrefix("OK PHDV1") else {
                    DispatchQueue.main.async {
                        self.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                    }
                    return
                }
                let capturedRemainder = remainder
                DispatchQueue.main.async { [weak self] in
                    let oid = ObjectIdentifier(conn)
                    guard let self = self,
                          self.sessionDesired,
                          self.connecting,
                          !self.connected,
                          self.attemptId == attempt,
                          self.boundLogicalEpoch == logicalEpoch,
                          SharedVoiceDesktopHub.shared.currentLogicalSessionEpoch() == logicalEpoch,
                          SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
                          self.handshakeInFlightConn === conn,
                          !self.settledCandidates.contains(oid) else {
                        conn.cancel()
                        return
                    }
                    self.settledCandidates.insert(oid)
                    self.connectWatchdogWorkItem?.cancel()
                    self.connectWatchdogWorkItem = nil
                    self.handshakeWatchdogWorkItem?.cancel()
                    self.handshakeWatchdogWorkItem = nil
                    self.handshakeInFlightConn = nil
                    self.standbyReadyCandidates.removeAll()
                    for other in self.candidateConnections where other !== conn {
                        self.settledCandidates.insert(ObjectIdentifier(other))
                        other.cancel()
                    }
                    self.candidateConnections.removeAll()

                    self.decoderLock.lock()
                    self.streamEpoch &+= 1
                    self.formatVersion = 0
                    self.latestServerEncodeEpoch = 0
                    self.minUnlockedServerEncodeEpoch = 0
                    self.highestVideoLockSeq = 0
                    self.videoLockedAtomic = false
                    self.currentFormatDesc = nil
                    self.latestKeyframeSample = nil
                    self.latestKeyframeStreamEpoch = 0
                    self.latestKeyframeFormatVersion = 0
                    self.waitingForKeyframe = true
                    self.rxDeliveredFirstFrame = false
                    self.decoderLock.unlock()

                    let now = CFAbsoluteTimeGetCurrent()
                    self.videoSessionLock.lock()
                    self._connection = conn
                    self.lastInboundPacketTime = now
                    self.lastPartialVideoPacketProgressAt = 0
                    self.lastVideoFrameRxAt = 0
                    self.lastServerIdleHeartbeatAt = now
                    self.videoFramesRxCount = 0
                    self.connectedEstablishedAt = now
                    self.videoSessionLock.unlock()
                    self.healthPrevVideoFramesRx = 0
                    self.healthPrevCanvasEnqueued = SharedVoiceDesktopHub.shared.currentCanvasEnqueuedCount()
                    self.healthDecoderStallTicks = 0
                    self.healthNeedsKeyframeSince = 0

                    self.connecting = false
                    self.connected = true
                    self.decoderStalled = false
                    let confirmedHost: String? = {
                        if case .hostPort(let h, _) = conn.endpoint {
                            return IOSVoiceCodeParser.sanitizeHostIp("\(h)")
                        }
                        return nil
                    }()
                    SharedVoiceDesktopHub.shared.confirmPendingPairingIfAuthenticated(
                        verifiedHost: confirmedHost,
                        resolvedMacUser: nil,
                        logicalEpoch: logicalEpoch,
                        configGen: SharedVoiceDesktopHub.shared.currentConfigGeneration()
                    )
                    self.startVideoHealthTimer(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)

                    let sessToken = SharedVoiceDesktopHub.shared.currentLogicalSessionToken()
                    if !sessToken.isEmpty {
                        self.sendClientSessionToken(sessToken)
                    }
                    self.sendTouchActive(SharedVoiceDesktopHub.shared.userTouchingCursor)
                    self.requestImmediateKeyframe()
                    self.rxQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.rxStreamBuf = capturedRemainder
                        self.drainAndReceiveVideoStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                    }
                }
                return
            }
            if accum.count > 256 || isComplete {
                DispatchQueue.main.async {
                    self.settleCandidateFailure(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch, authHex: authHex)
                }
                return
            }
            self.readHandshakeLine(
                conn: conn,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                authHex: authHex,
                awaitingChallenge: awaitingChallenge,
                lineBuf: accum
            )
        }
    }

    private func startVideoHealthTimer(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64) {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self,
                  self.connected,
                  self.attemptId == attempt,
                  self.boundLogicalEpoch == logicalEpoch,
                  self.currentLockedVideoConn() === conn,
                  SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else {
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            let hub = SharedVoiceDesktopHub.shared
            hub.tickVideoHealthAndFps()

            let snap = self.currentVideoHealthSnapshot()
            let curCanvasEnqueued = hub.currentCanvasEnqueuedCount()
            let rxDelta = snap.videoRxCount &- self.healthPrevVideoFramesRx
            let enqDelta = curCanvasEnqueued &- self.healthPrevCanvasEnqueued
            self.healthPrevVideoFramesRx = snap.videoRxCount
            self.healthPrevCanvasEnqueued = curCanvasEnqueued

            let anyCanvasNeedsIdr = hub.anyVisibleCanvasNeedsLiveKeyframe()
            let hasVisibleCanvas = hub.hasVisibleLiveVideoCanvas()
            let waitingInitial = !self.hasFirstFrame && !self.permissionNeeded && !hub.macReportedLocked
            let idleSec = now - snap.lastPacketAt
            let silenceSinceAnyProgress = now - max(snap.lastPacketAt, snap.lastPartialVideoAt)
            // ONLY an actively streaming multi-chunk `0x01 VIDEO_AU` / `0x02 VIDEO_CONFIG` suppresses recovery IDR;
            // `0x17` heartbeats and `0x03` cursor packets NEVER mask an unfulfilled keyframe request!
            let partialVideoStreaming = (snap.lastPartialVideoAt > 0) && ((now - snap.lastPartialVideoAt) < 2.5)

            // 1. Track unfulfilled keyframe / initial-frame demand (> 1.5s triggers recovery IDR; prolonged silence reconnects)
            if anyCanvasNeedsIdr || waitingInitial {
                if self.healthNeedsKeyframeSince <= 0 {
                    self.healthNeedsKeyframeSince = now
                }
                let unfulfilledSec = now - self.healthNeedsKeyframeSince
                if !partialVideoStreaming && (anyCanvasNeedsIdr || unfulfilledSec > 0.85) {
                    self.requestImmediateKeyframe()
                }
                if !partialVideoStreaming && anyCanvasNeedsIdr && unfulfilledSec > 1.5 {
                    hub.forceRecoverVisibleCanvasesNeedingKeyframe()
                }
                if unfulfilledSec > (partialVideoStreaming ? 9.0 : 5.0) && !self.decoderStalled {
                    self.decoderStalled = true
                }
                if unfulfilledSec > 18.0 || (!partialVideoStreaming && unfulfilledSec > 8.5 && silenceSinceAnyProgress > 6.5) {
                    self.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                    return
                }
            } else {
                self.healthNeedsKeyframeSince = 0
            }

            // 2. Detect local hardware decoder stall (`videoFramesRx` advancing while `canvasEnqueuedCount` stops on visible canvas)
            if self.hasFirstFrame && hasVisibleCanvas && rxDelta > 0 && enqDelta == 0 {
                self.healthDecoderStallTicks += 1
                if self.healthDecoderStallTicks >= 2 {
                    if !self.decoderStalled {
                        self.decoderStalled = true
                    }
                    hub.forceRecoverVisibleCanvases()
                    self.requestImmediateKeyframe()
                }
                if self.healthDecoderStallTicks >= 6 {
                    self.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                    return
                }
            } else if enqDelta > 0 || !hasVisibleCanvas {
                self.healthDecoderStallTicks = 0
            }

            // 3. Distinguish static desktop (`0x17 IDLE_HEARTBEAT` / incomplete video packet progress alive) from dead/half-open stream!
            if self.hasFirstFrame && !self.permissionNeeded && !hub.macReportedLocked {
                if !partialVideoStreaming && idleSec > 3.5 {
                    // No video frames AND no `0x17 IDLE_HEARTBEAT` on `:48021`: probe pipeline with IDR request first!
                    self.requestImmediateKeyframe()
                }
                if !partialVideoStreaming && idleSec > 6.0 {
                    if !self.decoderStalled {
                        self.decoderStalled = true
                    }
                }
                if idleSec > 18.0 || (!partialVideoStreaming && idleSec > 8.5 && silenceSinceAnyProgress > 6.5) {
                    self.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                    return
                }
            }

            if self.decoderStalled && !anyCanvasNeedsIdr && self.healthDecoderStallTicks == 0 && (partialVideoStreaming || idleSec <= 3.5) {
                self.decoderStalled = false
            }
        }
    }

    private func drainAndReceiveVideoStream(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64) {
        guard isCurrentActiveVideoConn(conn, attempt: attempt, logicalEpoch: logicalEpoch) else { return }

        while rxStreamBuf.count >= 10 {
            let base = rxStreamBuf.startIndex
            guard rxStreamBuf[base] == 0x50,
                  rxStreamBuf[base + 1] == 0x48,
                  rxStreamBuf[base + 2] == 0x44,
                  rxStreamBuf[base + 3] == 0x56 else {
                rxStreamBuf.removeAll(keepingCapacity: false)
                DispatchQueue.main.async { [weak self] in
                    self?.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                }
                return
            }
            let ptype = rxStreamBuf[base + 4]
            let pflags = rxStreamBuf[base + 5]
            let plen = (Int(rxStreamBuf[base + 6]) << 24) |
                       (Int(rxStreamBuf[base + 7]) << 16) |
                       (Int(rxStreamBuf[base + 8]) << 8) |
                       Int(rxStreamBuf[base + 9])
            guard plen >= 0, plen <= 8 * 1024 * 1024 else {
                rxStreamBuf.removeAll(keepingCapacity: false)
                DispatchQueue.main.async { [weak self] in
                    self?.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                }
                return
            }
            let totalNeeded = 10 + plen
            guard rxStreamBuf.count >= totalNeeded else {
                break
            }
            recordInboundVideoPacket(
                isVideoFrame: ptype == 0x01,
                isIdleHeartbeat: ptype == 0x17
            )
            if plen == 0 {
                rxStreamBuf.removeFirst(10)
                if ptype == 0x17 {
                    // `0x17 IDLE_HEARTBEAT` (0-byte payload): static desktop keepalive + authoritative bit 0x04 Mac lock + bit 0x08 congestion downshift!
                    let macLocked = (pflags & 0x04) != 0
                    let downshifted = (pflags & 0x08) != 0
                    if macLocked {
                        decoderLock.lock()
                        videoLockedAtomic = true
                        decoderLock.unlock()
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                        if self.congestionDownshifted != downshifted {
                            self.congestionDownshifted = downshifted
                        }
                        SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(
                            macLocked,
                            lockSeq: 0,
                            minEncodeEpoch: 0,
                            epoch: logicalEpoch
                        )
                    }
                    continue
                } else if ptype == 0x16 {
                    DispatchQueue.main.async {
                        SharedVoiceDesktopHub.shared.onLogicalSessionSuperseded(
                            epoch: logicalEpoch,
                            message: "已在另一台设备接管桌面，本机已自动释放"
                        )
                    }
                    return
                } else if ptype == 0x04 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                        self.permissionNeeded = true
                        SharedVoiceDesktopHub.shared.onVideoPermissionNeeded(epoch: logicalEpoch)
                    }
                } else if ptype == 0x05 {
                    let scNeed = (pflags & 0x01) != 0
                    let axNeed = (pflags & 0x02) != 0
                    let macLocked = (pflags & 0x04) != 0
                    let downshifted = (pflags & 0x08) != 0
                    if macLocked {
                        decoderLock.lock()
                        videoLockedAtomic = true
                        decoderLock.unlock()
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                        self.permissionNeeded = scNeed
                        self.axPermissionNeeded = axNeed
                        self.congestionDownshifted = downshifted
                        SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(
                            macLocked,
                            lockSeq: 0,
                            minEncodeEpoch: 0,
                            epoch: logicalEpoch
                        )
                        if scNeed {
                            SharedVoiceDesktopHub.shared.onVideoPermissionNeeded(epoch: logicalEpoch)
                        }
                    }
                }
            } else {
                let payload = rxStreamBuf.subdata(in: (base + 10)..<(base + totalNeeded))
                rxStreamBuf.removeFirst(totalNeeded)
                if rxStreamBuf.isEmpty {
                    rxStreamBuf.removeAll(keepingCapacity: true)
                } else if rxStreamBuf.startIndex > 65536 {
                    rxStreamBuf = Data(rxStreamBuf)
                }
                if ptype == 0x16 && payload.count <= 64 {
                    DispatchQueue.main.async {
                        SharedVoiceDesktopHub.shared.onLogicalSessionSuperseded(
                            epoch: logicalEpoch,
                            message: "已在另一台设备接管桌面，本机已自动释放"
                        )
                    }
                    return
                }
                processDownstreamPacket(type: ptype, flags: pflags, payload: payload, attempt: attempt, logicalEpoch: logicalEpoch)
            }
        }

        // Track byte-level progress ONLY when rxStreamBuf currently holds an incomplete `0x01 VIDEO_AU` or `0x02 VIDEO_CONFIG` packet!
        var hasIncompleteVideoFrame = false
        if rxStreamBuf.count >= 10 {
            let b0 = rxStreamBuf.startIndex
            let remType = rxStreamBuf[b0 + 4]
            let remLen = (Int(rxStreamBuf[b0 + 6]) << 24) |
                         (Int(rxStreamBuf[b0 + 7]) << 16) |
                         (Int(rxStreamBuf[b0 + 8]) << 8) |
                         Int(rxStreamBuf[b0 + 9])
            if (remType == 0x01 || remType == 0x02) && remLen > 0 && remLen <= 8 * 1024 * 1024 && rxStreamBuf.count < 10 + remLen {
                hasIncompleteVideoFrame = true
            }
        }
        updatePartialVideoPacketProgress(activeIncompleteVideoPacket: hasIncompleteVideoFrame)

        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] chunk, _, isComplete, err in
            guard let self = self, self.isCurrentActiveVideoConn(conn, attempt: attempt, logicalEpoch: logicalEpoch) else { return }
            if err != nil {
                DispatchQueue.main.async {
                    self.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: false)
                }
                return
            }
            if let c = chunk, !c.isEmpty {
                self.rxStreamBuf.append(c)
                self.drainAndReceiveVideoStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                return
            }
            if isComplete {
                DispatchQueue.main.async {
                    self.handleStreamDisconnected(attempt: attempt, logicalEpoch: logicalEpoch, cleanServerEOF: true)
                }
                return
            }
            self.drainAndReceiveVideoStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
        }
    }

    private func processDownstreamPacket(type: UInt8, flags: UInt8, payload: Data, attempt: UInt64, logicalEpoch: UInt64) {
        switch type {
        case 0x02: // VIDEO_CONFIG
            handleVideoConfigPayload(payload, attempt: attempt, logicalEpoch: logicalEpoch)
        case 0x01: // VIDEO_AU
            handleVideoAuPayload(payload, isKeyframe: (flags & 0x01) != 0, attempt: attempt, logicalEpoch: logicalEpoch)
        case 0x03: // CURSOR_SYNC (4 bytes: normX_u16_be + normY_u16_be)
            guard payload.count >= 4 else { return }
            let bytes = [UInt8](payload)
            let ux = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            let uy = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            let nx = CGFloat(ux) / 65535.0
            let ny = CGFloat(uy) / 65535.0
            DispatchQueue.main.async {
                SharedVoiceDesktopHub.shared.onServerNormalizedCursor(normX: nx, normY: ny, epoch: logicalEpoch)
            }
        case 0x04: // PERM_NEEDED
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                self.permissionNeeded = true
                SharedVoiceDesktopHub.shared.onVideoPermissionNeeded(epoch: logicalEpoch)
            }
        case 0x16: // SUPERSEDED
            if payload.count <= 64 {
                DispatchQueue.main.async {
                    SharedVoiceDesktopHub.shared.onLogicalSessionSuperseded(
                        epoch: logicalEpoch,
                        message: "已在另一台设备接管桌面，本机已自动释放"
                    )
                }
            }
        case 0x17: // IDLE_HEARTBEAT (optional timestamp/metrics payload + bit 0x04 lock flag + bit 0x08 congestion downshift)
            let macLocked = (flags & 0x04) != 0
            let downshifted = (flags & 0x08) != 0
            if macLocked {
                decoderLock.lock()
                videoLockedAtomic = true
                decoderLock.unlock()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                if self.congestionDownshifted != downshifted {
                    self.congestionDownshifted = downshifted
                }
                SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(
                    macLocked,
                    lockSeq: 0,
                    minEncodeEpoch: 0,
                    epoch: logicalEpoch
                )
            }
        case 0x18: // LOCK_STATE ("LOCK_STATE:LOCKED|UNLOCKED|PENDING|DISABLED")
            guard payload.count <= 96,
                  let text = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() else { return }
            if text == "LOCK_STATE:LOCKED" {
                decoderLock.lock()
                videoLockedAtomic = true
                decoderLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                    SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(true, lockSeq: 0, minEncodeEpoch: 0, epoch: logicalEpoch)
                }
            } else if text == "LOCK_STATE:UNLOCKED" {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                    SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(false, lockSeq: 0, minEncodeEpoch: 0, epoch: logicalEpoch)
                }
            }
        case 0x1A: // LOCK_SYNC (17 bytes: [stateByte(1), lockSeq_u64_be(8), encodeEpoch_u64_be(8)])
            guard payload.count >= 17 else { return }
            let b = [UInt8](payload)
            let stateByte = b[0]
            var seq: UInt64 = 0
            var epVal: UInt64 = 0
            for i in 1...8 { seq = (seq << 8) | UInt64(b[i]) }
            for i in 9...16 { epVal = (epVal << 8) | UInt64(b[i]) }
            decoderLock.lock()
            if seq < highestVideoLockSeq {
                decoderLock.unlock()
                return
            }
            highestVideoLockSeq = seq
            if stateByte == 1 {
                videoLockedAtomic = true
                let nextMin = epVal &+ 1
                if nextMin > minUnlockedServerEncodeEpoch {
                    minUnlockedServerEncodeEpoch = nextMin
                }
            } else if stateByte == 0 {
                if epVal > minUnlockedServerEncodeEpoch {
                    minUnlockedServerEncodeEpoch = epVal
                }
            }
            let minReq = minUnlockedServerEncodeEpoch
            decoderLock.unlock()
            if stateByte == 1 || stateByte == 0 {
                let isLocked = (stateByte == 1)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                    SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(
                        isLocked,
                        lockSeq: seq,
                        minEncodeEpoch: minReq,
                        epoch: logicalEpoch
                    )
                }
            }
        case 0x1B: // AI_SESSION_STATE (1 byte: 0 = Skydive idle, 1 = Skydive active)
            guard let first = payload.first else { return }
            let aiActive = (first != 0)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
                SharedVoiceDesktopHub.shared.voice.updateRemoteSkydiveActive(aiActive, epoch: logicalEpoch)
            }
        default:
            break
        }
    }

    func purgeDecoderForMacLock(minNextServerEncodeEpoch: UInt64 = 0) {
        decoderLock.lock()
        videoLockedAtomic = true
        streamEpoch &+= 1
        formatVersion &+= 1
        if minNextServerEncodeEpoch > minUnlockedServerEncodeEpoch {
            minUnlockedServerEncodeEpoch = minNextServerEncodeEpoch
        } else if latestServerEncodeEpoch > 0 && (latestServerEncodeEpoch &+ 1) > minUnlockedServerEncodeEpoch {
            minUnlockedServerEncodeEpoch = latestServerEncodeEpoch &+ 1
        }
        latestKeyframeSample = nil
        latestKeyframeStreamEpoch = 0
        latestKeyframeFormatVersion = 0
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        let newStreamEp = streamEpoch
        let newFmtVer = formatVersion
        decoderLock.unlock()

        if hasFirstFrame { hasFirstFrame = false }
        SharedVoiceDesktopHub.shared.advanceCanvasStreamFormatImmediately(
            streamEpoch: newStreamEp,
            formatVersion: newFmtVer
        )
    }

    func markVideoUnlockedOnHubApproval(minNextServerEncodeEpoch: UInt64 = 0) {
        decoderLock.lock()
        videoLockedAtomic = false
        if minNextServerEncodeEpoch > minUnlockedServerEncodeEpoch {
            minUnlockedServerEncodeEpoch = minNextServerEncodeEpoch
        }
        if latestServerEncodeEpoch > 0 && minUnlockedServerEncodeEpoch > 0 && latestServerEncodeEpoch < minUnlockedServerEncodeEpoch {
            latestKeyframeSample = nil
            waitingForKeyframe = true
            rxDeliveredFirstFrame = false
        }
        decoderLock.unlock()
    }

    private func handleVideoConfigPayload(_ payload: Data, attempt: UInt64, logicalEpoch: UInt64) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 12 else { return }
        let encW = (Int(bytes[0]) << 8) | Int(bytes[1])
        let encH = (Int(bytes[2]) << 8) | Int(bytes[3])
        let logW = (Int(bytes[4]) << 8) | Int(bytes[5])
        let logH = (Int(bytes[6]) << 8) | Int(bytes[7])
        let spsLen = (Int(bytes[8]) << 8) | Int(bytes[9])
        guard spsLen > 0, 10 + spsLen + 2 <= bytes.count else { return }
        let sps = Array(bytes[10..<(10 + spsLen)])
        let ppsOff = 10 + spsLen
        let ppsLen = (Int(bytes[ppsOff]) << 8) | Int(bytes[ppsOff + 1])
        guard ppsLen > 0, ppsOff + 2 + ppsLen <= bytes.count else { return }
        let pps = Array(bytes[(ppsOff + 2)..<(ppsOff + 2 + ppsLen)])
        var parsedServerEncodeEpoch: UInt64 = 0
        let epochOff = ppsOff + 2 + ppsLen
        if bytes.count >= epochOff + 8 {
            for i in 0..<8 {
                parsedServerEncodeEpoch = (parsedServerEncodeEpoch << 8) | UInt64(bytes[epochOff + i])
            }
        }

        var fmtOut: CMFormatDescription?
        let st: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                guard let spsBase = spsBuf.baseAddress, let ppsBase = ppsBuf.baseAddress else { return -1 }
                let ptrs: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return ptrs.withUnsafeBufferPointer { ptrsBuf in
                    sizes.withUnsafeBufferPointer { sizesBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrsBuf.baseAddress!,
                            parameterSetSizes: sizesBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &fmtOut
                        )
                    }
                }
            }
        }
        guard st == noErr, let desc = fmtOut else { return }

        decoderLock.lock()
        if parsedServerEncodeEpoch > 0 && minUnlockedServerEncodeEpoch > 0 && parsedServerEncodeEpoch < minUnlockedServerEncodeEpoch {
            decoderLock.unlock()
            return
        }
        let prevDesc = currentFormatDesc
        let serverEpochChanged = (parsedServerEncodeEpoch > 0 && parsedServerEncodeEpoch != latestServerEncodeEpoch)
        if parsedServerEncodeEpoch > 0 {
            latestServerEncodeEpoch = parsedServerEncodeEpoch
        }
        let formatChanged = (prevDesc == nil) || !CMFormatDescriptionEqual(prevDesc, otherFormatDescription: desc) || serverEpochChanged
        let hadPreviousDesc = (prevDesc != nil)
        if formatChanged {
            currentFormatDesc = desc
            formatVersion &+= 1
            latestKeyframeSample = nil
            latestKeyframeStreamEpoch = 0
            latestKeyframeFormatVersion = 0
            waitingForKeyframe = true
        }
        let curStreamEpoch = streamEpoch
        let curFormatVer = formatVersion
        decoderLock.unlock()

        if formatChanged {
            // Advance per-canvas `(streamEpoch, formatVersion)` & bump `renderEpoch` IMMEDIATELY before any subsequent
            // `0x01 VIDEO_AU` packet in the same TCP read buffer dispatches off-main to `AVSampleBufferVideoRenderer`!
            SharedVoiceDesktopHub.shared.advanceCanvasStreamFormatImmediately(
                streamEpoch: curStreamEpoch,
                formatVersion: curFormatVer
            )
            if hadPreviousDesc {
                requestImmediateKeyframe()
            }
        }

        let newEnc = CGSize(width: CGFloat(max(2, encW)), height: CGFloat(max(2, encH)))
        let newLog = CGSize(width: CGFloat(max(2, logW)), height: CGFloat(max(2, logH)))
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.attemptId == attempt, self.boundLogicalEpoch == logicalEpoch else { return }
            if self.encodedSize != newEnc { self.encodedSize = newEnc }
            if self.logicalSize != newLog {
                self.logicalSize = newLog
                SharedVoiceDesktopHub.shared.onVideoLogicalSizeChanged(newLog)
            }
            if formatChanged {
                SharedVoiceDesktopHub.shared.onVideoFormatChanged(
                    streamEpoch: curStreamEpoch,
                    formatVersion: curFormatVer,
                    logicalSize: newLog
                )
            }
            if self.permissionNeeded { self.permissionNeeded = false }
        }
    }

    func currentCachedKeyframeSnapshot() -> (sample: CMSampleBuffer?, streamEpoch: UInt64, formatVersion: UInt64, serverEncodeEpoch: UInt64) {
        decoderLock.lock()
        let snap = (
            latestKeyframeSample,
            latestKeyframeStreamEpoch,
            latestKeyframeFormatVersion,
            latestKeyframeSample != nil ? latestKeyframeServerEncodeEpoch : 0
        )
        decoderLock.unlock()
        return snap
    }

    func currentAuthoritativeStreamFormat() -> (streamEpoch: UInt64, formatVersion: UInt64) {
        decoderLock.lock()
        let snap = (streamEpoch, formatVersion)
        decoderLock.unlock()
        return snap
    }

    /// Per-canvas decode failure isolation: requests an immediate live IDR from Mac WITHOUT halting delivery to other healthy canvases!
    func onCanvasDecoderFailedNeedKeyframe() {
        requestImmediateKeyframe()
    }

    private func handleVideoAuPayload(_ payload: Data, isKeyframe: Bool, attempt: UInt64, logicalEpoch: UInt64) {
        let auLen = payload.count
        guard auLen > 4 else { return }

        let lockSnap = SharedVoiceDesktopHub.shared.atomicLockGateSnapshot()
        if lockSnap.locked {
            return
        }

        decoderLock.lock()
        if videoLockedAtomic {
            decoderLock.unlock()
            return
        }
        if minUnlockedServerEncodeEpoch > 0 && latestServerEncodeEpoch > 0 && latestServerEncodeEpoch < minUnlockedServerEncodeEpoch {
            decoderLock.unlock()
            requestImmediateKeyframe()
            return
        }
        if lockSnap.awaitingPostUnlockKeyframe && !isKeyframe {
            waitingForKeyframe = true
            decoderLock.unlock()
            requestImmediateKeyframe()
            return
        }
        let fmtDesc = currentFormatDesc
        let curStreamEpoch = streamEpoch
        let curFormatVer = formatVersion
        let curSrvEncodeEpoch = latestServerEncodeEpoch
        if isKeyframe && fmtDesc != nil {
            waitingForKeyframe = false
        }
        let stillWaiting = waitingForKeyframe
        ptsTick &+= 10
        let curPts = ptsTick
        decoderLock.unlock()

        guard !stillWaiting, let desc = fmtDesc else {
            requestImmediateKeyframe()
            return
        }

        guard let rawMem = Darwin.malloc(auLen) else { return }
        payload.withUnsafeBytes { srcRaw in
            if let srcBase = srcRaw.baseAddress {
                _ = Darwin.memcpy(rawMem, srcBase, auLen)
            }
        }

        var blockBuf: CMBlockBuffer?
        let bbSt = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: rawMem,
            blockLength: auLen,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: auLen,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard bbSt == kCMBlockBufferNoErr, let bb = blockBuf else {
            Darwin.free(rawMem)
            return
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: curPts, timescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleSize: Int = auLen
        var sbufOut: CMSampleBuffer?
        let sbSt = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sbufOut
        )
        guard sbSt == noErr, let sbuf = sbufOut else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            let dispImmKey: CFString = kCMSampleAttachmentKey_DisplayImmediately
            let cfTrue: CFBoolean = kCFBooleanTrue
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(dispImmKey).toOpaque(),
                Unmanaged.passUnretained(cfTrue).toOpaque()
            )
        }

        decoderLock.lock()
        guard streamEpoch == curStreamEpoch && formatVersion == curFormatVer else {
            decoderLock.unlock()
            return
        }
        if isKeyframe {
            latestKeyframeSample = sbuf
            latestKeyframeStreamEpoch = curStreamEpoch
            latestKeyframeFormatVersion = curFormatVer
            latestKeyframeServerEncodeEpoch = curSrvEncodeEpoch
        }
        let firstRxFrame = !rxDeliveredFirstFrame
        if firstRxFrame {
            rxDeliveredFirstFrame = true
        }
        decoderLock.unlock()

        // iOS 17+ zero-main-thread fast path: steady-state frames enqueue directly onto AVSampleBufferVideoRenderer
        // without contending with 120Hz finger tracking on DispatchQueue.main!
        // While awaiting a verified post-unlock keyframe, force main-thread verification so stale frames never bypass the lock shield!
        let liveGate = SharedVoiceDesktopHub.shared.atomicLockGateSnapshot()
        if liveGate.locked {
            return
        }
        if !firstRxFrame, !liveGate.awaitingPostUnlockKeyframe, #available(iOS 17.0, *) {
            SharedVoiceDesktopHub.shared.fastDeliverHardwareVideoSampleOffMain(
                sbuf,
                isKeyframe: isKeyframe,
                streamEpoch: curStreamEpoch,
                formatVersion: curFormatVer
            )
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.connected,
                  self.attemptId == attempt,
                  self.boundLogicalEpoch == logicalEpoch else { return }
            let gateNow = SharedVoiceDesktopHub.shared.atomicLockGateSnapshot()
            guard !SharedVoiceDesktopHub.shared.macReportedLocked && !gateNow.locked else { return }
            if gateNow.awaitingPostUnlockKeyframe {
                guard isKeyframe && (gateNow.minEncodeEpoch == 0 || curSrvEncodeEpoch >= gateNow.minEncodeEpoch) else {
                    self.requestImmediateKeyframe()
                    return
                }
            }
            if self.permissionNeeded { self.permissionNeeded = false }
            if self.decoderStalled { self.decoderStalled = false }
            let firstNow = !self.hasFirstFrame
            if firstNow {
                self.hasFirstFrame = true
                self.hadSessionFrameOnce = true
            }
            SharedVoiceDesktopHub.shared.deliverHardwareVideoSampleBuffer(
                sbuf,
                isKeyframe: isKeyframe,
                streamEpoch: curStreamEpoch,
                formatVersion: curFormatVer,
                serverEncodeEpoch: curSrvEncodeEpoch,
                logicalSize: self.logicalSize,
                isFirstFrame: firstNow
            )
        }
    }

    func requestImmediateKeyframe() {
        guard let conn = currentLockedVideoConn() else { return }
        let now = CFAbsoluteTimeGetCurrent()
        decoderLock.lock()
        let elapsed = now - lastKeyframeReqTime
        if elapsed < 0.15 {
            // Never silently drop a keyframe request (e.g. when AR glasses or canvas mounts 15ms after handshake)!
            if trailingKeyframeWorkItem == nil {
                let waitSec = max(0.02, 0.155 - elapsed)
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.decoderLock.lock()
                    self.trailingKeyframeWorkItem = nil
                    self.decoderLock.unlock()
                    self.requestImmediateKeyframe()
                }
                trailingKeyframeWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + waitSec, execute: work)
            }
            decoderLock.unlock()
            return
        }
        lastKeyframeReqTime = now
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    static func encodeClientSessionPacket(_ sessionToken: String) -> Data? {
        let clean = sessionToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard IOSVoiceCodeParser.isValidSessionTokenHex(clean) else { return nil }
        let utf8 = Array(clean.utf8)
        var pkt = Data(capacity: 42)
        pkt.append(contentsOf: [
            0x50, 0x48, 0x44, 0x56,
            0x19, 0x00,
            0x00, 0x00, 0x00, 0x20
        ])
        pkt.append(contentsOf: utf8)
        return pkt
    }

    func sendClientSessionToken(_ sessionToken: String) {
        guard let conn = currentLockedVideoConn(),
              let pkt = Self.encodeClientSessionPacket(sessionToken) else { return }
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendTouchActive(_ active: Bool) {
        guard let conn = currentLockedVideoConn() else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x11, 0x00, 0x00, 0x00, 0x00, 0x01, active ? 1 : 0])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendPointerOp(op: UInt8, arg: UInt8, normX: CGFloat, normY: CGFloat) {
        guard let conn = currentLockedVideoConn() else { return }
        let cx = max(0.0, min(1.0, normX))
        let cy = max(0.0, min(1.0, normY))

        if op == 0 {
            moveLock.lock()
            if moveInFlight {
                pendingMoveNorm = (cx, cy)
                moveLock.unlock()
                return
            }
            moveInFlight = true
            moveLock.unlock()
            sendMovePacket(conn: conn, normX: cx, normY: cy)
            return
        }

        // Flush any pending move before click/scroll so click lands at exact final coordinate
        moveLock.lock()
        let pending = pendingMoveNorm
        pendingMoveNorm = nil
        lastSentPointerNorm = CGPoint(x: cx, y: cy)
        moveLock.unlock()
        if let pm = pending {
            let mPkt = Self.encodePointerOpPacket(op: 0, arg: 0, normX: pm.0, normY: pm.1)
            conn.send(content: mPkt, completion: .contentProcessed { _ in })
        }
        let pkt = Self.encodePointerOpPacket(op: op, arg: arg, normX: cx, normY: cy)
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func sendMovePacket(conn: NWConnection, normX: CGFloat, normY: CGFloat) {
        moveLock.lock()
        lastSentPointerNorm = CGPoint(x: normX, y: normY)
        moveLock.unlock()
        let pkt = Self.encodePointerOpPacket(op: 0, arg: 0, normX: normX, normY: normY)
        conn.send(content: pkt, completion: .contentProcessed { [weak self] _ in
            guard let self = self else { return }
            self.moveLock.lock()
            if let next = self.pendingMoveNorm {
                self.pendingMoveNorm = nil
                self.moveLock.unlock()
                if let activeConn = self.currentLockedVideoConn(), activeConn === conn {
                    self.sendMovePacket(conn: activeConn, normX: next.0, normY: next.1)
                } else {
                    self.moveLock.lock()
                    self.moveInFlight = false
                    self.moveLock.unlock()
                }
            } else {
                self.moveInFlight = false
                self.moveLock.unlock()
            }
        })
    }

    private static func encodePointerOpPacket(op: UInt8, arg: UInt8, normX: CGFloat, normY: CGFloat) -> Data {
        let ux = UInt16((max(0.0, min(1.0, normX)) * 65535.0).rounded())
        let uy = UInt16((max(0.0, min(1.0, normY)) * 65535.0).rounded())
        return Data([
            0x50, 0x48, 0x44, 0x56,
            0x12, 0x00,
            0x00, 0x00, 0x00, 0x06,
            op, arg,
            UInt8((ux >> 8) & 0xFF), UInt8(ux & 0xFF),
            UInt8((uy >> 8) & 0xFF), UInt8(uy & 0xFF)
        ])
    }

    func sendPixelScroll(dyPx: Int16, dxPx: Int16, normX: CGFloat? = nil, normY: CGFloat? = nil) {
        guard let conn = currentLockedVideoConn() else { return }
        // Flush latest pointer coordinate BEFORE pixel scroll so rapid cross-pane hover + 2-finger scroll targets the exact pane!
        moveLock.lock()
        let pending = pendingMoveNorm
        pendingMoveNorm = nil
        var flushTarget: (CGFloat, CGFloat)? = pending
        if flushTarget == nil, let nx = normX, let ny = normY {
            let cx = max(0.0, min(1.0, nx))
            let cy = max(0.0, min(1.0, ny))
            if lastSentPointerNorm.x < 0 || hypot(cx - lastSentPointerNorm.x, cy - lastSentPointerNorm.y) > 0.0001 {
                flushTarget = (cx, cy)
            }
        }
        if let ft = flushTarget {
            lastSentPointerNorm = CGPoint(x: ft.0, y: ft.1)
        }
        moveLock.unlock()
        if let ft = flushTarget {
            let mPkt = Self.encodePointerOpPacket(op: 0, arg: 0, normX: ft.0, normY: ft.1)
            conn.send(content: mPkt, completion: .contentProcessed { _ in })
        }
        let uy = UInt16(bitPattern: dyPx)
        let ux = UInt16(bitPattern: dxPx)
        let pkt = Data([
            0x50, 0x48, 0x44, 0x56,
            0x12, 0x00,
            0x00, 0x00, 0x00, 0x06,
            5, 0,
            UInt8((uy >> 8) & 0xFF), UInt8(uy & 0xFF),
            UInt8((ux >> 8) & 0xFF), UInt8(ux & 0xFF)
        ])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendKeyCommand(_ cmd: String) {
        guard let conn = currentLockedVideoConn() else { return }
        let body = Array(cmd.utf8)
        guard !body.isEmpty, body.count <= 2048 else { return }
        let n = UInt32(body.count)
        var pkt = Data(capacity: 10 + body.count)
        pkt.append(contentsOf: [
            0x50, 0x48, 0x44, 0x56,
            0x16, 0x00,
            UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)
        ])
        pkt.append(contentsOf: body)
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func handleStreamDisconnected(attempt: UInt64, logicalEpoch: UInt64, cleanServerEOF: Bool) {
        guard attemptId == attempt, boundLogicalEpoch == logicalEpoch else { return }
        videoSessionLock.lock()
        let livedSec = CFAbsoluteTimeGetCurrent() - connectedEstablishedAt
        videoSessionLock.unlock()

        cancelActiveConnectionsOnly()
        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        latestKeyframeStreamEpoch = 0
        latestKeyframeFormatVersion = 0
        latestServerEncodeEpoch = 0
        minUnlockedServerEncodeEpoch = 0
        highestVideoLockSeq = 0
        videoLockedAtomic = false
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()

        connected = false
        connecting = false
        hasFirstFrame = false
        decoderStalled = false
        congestionDownshifted = false
        if !SharedVoiceDesktopHub.shared.voice.connected {
            SharedVoiceDesktopHub.shared.voice.skydiveVoiceActive = false
        }
        SharedVoiceDesktopHub.shared.onHardwareVideoStopped()

        guard SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else {
            sessionDesired = false
            return
        }

        // Backward compatibility with legacy Macs that close `:48021` on peer takeover without sending `0x16 SUPERSEDED`:
        // - If video-only (no `:48020` voice desired for this logical epoch) and server closed cleanly, stop instead of kicking Phone B!
        // - If server closed cleanly within < 8s twice in a row while voice stayed connected, stop `:48021` retry loop!
        if cleanServerEOF {
            if !SharedVoiceDesktopHub.shared.voice.isVoiceDesired(forEpoch: logicalEpoch) {
                sessionDesired = false
                SharedVoiceDesktopHub.shared.onLogicalSessionSuperseded(
                    epoch: logicalEpoch,
                    message: "桌面连接已由远端释放（可能已在其他设备接管）"
                )
                return
            }
            if livedSec < 8.0 {
                rapidCleanEofCount += 1
                if rapidCleanEofCount >= 2 {
                    sessionDesired = false
                    return
                }
            } else {
                rapidCleanEofCount = 0
            }
        } else {
            rapidCleanEofCount = 0
        }

        scheduleRetryIfNeeded(attempt: attempt, logicalEpoch: logicalEpoch)
    }

    private func scheduleRetryIfNeeded(attempt: UInt64, logicalEpoch: UInt64) {
        guard sessionDesired,
              attemptId == attempt,
              boundLogicalEpoch == logicalEpoch,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.sessionDesired,
                  self.boundLogicalEpoch == logicalEpoch,
                  SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
                  !self.connected,
                  !self.connecting else {
                return
            }
            self.beginConnectAttempt()
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func cancelActiveConnectionsOnly() {
        healthTimer?.invalidate()
        healthTimer = nil
        connectWatchdogWorkItem?.cancel()
        connectWatchdogWorkItem = nil
        handshakeWatchdogWorkItem?.cancel()
        handshakeWatchdogWorkItem = nil
        handshakeInFlightConn = nil
        standbyReadyCandidates.removeAll()
        for c in candidateConnections {
            settledCandidates.insert(ObjectIdentifier(c))
            c.cancel()
        }
        candidateConnections.removeAll()
        if let active = takeLockedVideoConn() {
            active.cancel()
        }
        moveLock.lock()
        moveInFlight = false
        pendingMoveNorm = nil
        moveLock.unlock()
    }

    func sendWakeAi() {
        guard let conn = currentLockedVideoConn() else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendStopAi() {
        guard let conn = currentLockedVideoConn() else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x15, 0x00, 0x00, 0x00, 0x00, 0x00])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendEndSessionAndStop(reasonCode: String = "USER_BTN") {
        sessionDesired = false
        attemptId &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        healthTimer?.invalidate()
        healthTimer = nil
        connectWatchdogWorkItem?.cancel()
        connectWatchdogWorkItem = nil
        handshakeWatchdogWorkItem?.cancel()
        handshakeWatchdogWorkItem = nil
        handshakeInFlightConn = nil
        standbyReadyCandidates.removeAll()

        let activeConn = takeLockedVideoConn()
        for c in candidateConnections where c !== activeConn {
            settledCandidates.insert(ObjectIdentifier(c))
            c.cancel()
        }
        candidateConnections.removeAll()
        moveLock.lock()
        moveInFlight = false
        pendingMoveNorm = nil
        moveLock.unlock()

        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        latestKeyframeStreamEpoch = 0
        latestKeyframeFormatVersion = 0
        latestServerEncodeEpoch = 0
        minUnlockedServerEncodeEpoch = 0
        highestVideoLockSeq = 0
        videoLockedAtomic = false
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()

        connected = false
        connecting = false
        hasFirstFrame = false
        hadSessionFrameOnce = false
        decoderStalled = false
        permissionNeeded = false
        axPermissionNeeded = false
        SharedVoiceDesktopHub.shared.onHardwareVideoStopped()

        if let conn = activeConn {
            let cleanReason = Array(reasonCode.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32).utf8)
            let plen = cleanReason.count
            var pkt = Data([
                0x50, 0x48, 0x44, 0x56,
                0x13, 0x00,
                UInt8((plen >> 24) & 0xFF),
                UInt8((plen >> 16) & 0xFF),
                UInt8((plen >> 8) & 0xFF),
                UInt8(plen & 0xFF)
            ])
            if !cleanReason.isEmpty {
                pkt.append(contentsOf: cleanReason)
            }
            conn.send(content: pkt, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.16) {
                    conn.cancel()
                }
            })
        }
    }

    func stop(notifyHub: Bool = true) {
        sessionDesired = false
        attemptId &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        cancelActiveConnectionsOnly()
        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        latestKeyframeStreamEpoch = 0
        latestKeyframeFormatVersion = 0
        latestServerEncodeEpoch = 0
        minUnlockedServerEncodeEpoch = 0
        highestVideoLockSeq = 0
        videoLockedAtomic = false
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()
        rxQueue.async { [weak self] in
            self?.rxStreamBuf.removeAll(keepingCapacity: true)
        }
        connected = false
        connecting = false
        hasFirstFrame = false
        hadSessionFrameOnce = false
        decoderStalled = false
        permissionNeeded = false
        axPermissionNeeded = false
        if notifyHub {
            SharedVoiceDesktopHub.shared.onHardwareVideoStopped()
        }
    }
}

// MARK: - Built-in C11 Apple ARD Type-30 VNC Engine Wrapper (Auto 16-bit Turbo Unlock & Fallback + PointerPos -232)

final class IOSBuiltinVncEngine: ObservableObject {
    private final class VncSessionHandle {
        let cli: OpaquePointer
        let attemptId: UInt64
        let logicalEpoch: UInt64
        private let lock = NSLock()
        private var activeLeases: Int = 1 // Initial 1 owned by `runStreamLoop`
        private var acceptingLeases: Bool = true
        private var closing: Bool = false
        private var closeCompleted: Bool = false
        private var destroyScheduled: Bool = false

        init(cli: OpaquePointer, attemptId: UInt64, logicalEpoch: UInt64) {
            self.cli = cli
            self.attemptId = attemptId
            self.logicalEpoch = logicalEpoch
        }

        func acquireLease() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard acceptingLeases && !closing && !destroyScheduled && activeLeases > 0 else { return false }
            activeLeases += 1
            return true
        }

        func releaseLease() {
            var shouldDestroy = false
            lock.lock()
            if activeLeases > 0 {
                activeLeases -= 1
            }
            if closing && closeCompleted && activeLeases == 0 && !destroyScheduled {
                destroyScheduled = true
                shouldDestroy = true
            }
            lock.unlock()
            if shouldDestroy {
                let rawCli = cli
                DispatchQueue.global(qos: .utility).async {
                    phud_rfb_destroy(rawCli)
                }
            }
        }

        func beginClose() {
            var ptrToClose: OpaquePointer? = nil
            lock.lock()
            acceptingLeases = false
            if !closing && !destroyScheduled {
                closing = true
                activeLeases += 1
                ptrToClose = cli
            }
            lock.unlock()

            guard let rawCli = ptrToClose else { return }
            phud_rfb_close(rawCli)

            var shouldDestroy = false
            lock.lock()
            closeCompleted = true
            if activeLeases > 0 {
                activeLeases -= 1
            }
            if closing && closeCompleted && activeLeases == 0 && !destroyScheduled {
                destroyScheduled = true
                shouldDestroy = true
            }
            lock.unlock()

            if shouldDestroy {
                DispatchQueue.global(qos: .utility).async {
                    phud_rfb_destroy(rawCli)
                }
            }
        }

        func beginCloseOffMain() {
            lock.lock()
            acceptingLeases = false
            let alreadyStarted = closing || destroyScheduled
            lock.unlock()
            guard !alreadyStarted else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                self.beginClose()
            }
        }
    }

    @Published var connected = false
    @Published var connecting = false
    @Published var hasFirstFrame = false
    @Published var fbSize = CGSize(width: 1280, height: 800)
    @Published var errorMessage = ""

    private(set) var cursorPos = CGPoint(x: 640, y: 400)
    private(set) var latestDesktopImage: CGImage?

    private var activeHandle: VncSessionHandle?
    private let ptrLock = NSLock()
    private var running = false
    private var connectAttemptId: UInt64 = 0
    private var boundLogicalEpoch: UInt64 = 0

    private let frameLock = NSLock()
    private var pendingImage: CGImage?
    private var pendingLogicalSize = CGSize(width: 1280, height: 800)
    private var pendingFrameAttemptId: UInt64 = 0
    private var pendingFrameLockGen: UInt64 = 0
    private var vncLockPurgeGen: UInt64 = 0
    private var framePushScheduled = false

    private func currentVncLockPurgeGen() -> UInt64 {
        frameLock.lock()
        let gen = vncLockPurgeGen
        frameLock.unlock()
        return gen
    }

    private let inputQueue = DispatchQueue(
        label: "com.pockethud.voice.vnc.input",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )
    private let pointerLock = NSLock()
    private var pendingPointerXY: (UInt16, UInt16)?
    private var heldButtonMask: UInt8 = 0
    private var pointerDrainScheduled = false

    private func currentActiveHandle() -> VncSessionHandle? {
        ptrLock.lock()
        let h = running ? activeHandle : nil
        ptrLock.unlock()
        return h
    }

    func start(host: String, username: String, password: String, logicalEpoch: UInt64) {
        start(hosts: [host], username: username, password: password, logicalEpoch: logicalEpoch)
    }

    func start(hosts: [String], username: String, password: String, logicalEpoch: UInt64) {
        stop(notifyHub: false)
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        guard !cleanHosts.isEmpty,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else { return }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "bytedance"
            : username.trimmingCharacters(in: .whitespacesAndNewlines)
        let use16Bit: Int32 = 1

        connecting = true
        connected = false
        hasFirstFrame = false
        errorMessage = ""

        ptrLock.lock()
        connectAttemptId &+= 1
        let myAttempt = connectAttemptId
        boundLogicalEpoch = logicalEpoch
        running = true
        ptrLock.unlock()

        pointerLock.lock()
        heldButtonMask = 0
        pendingPointerXY = nil
        pointerDrainScheduled = false
        pointerLock.unlock()

        let raceLock = NSLock()
        var won = false
        var finishedCount = 0
        var lastErr = ""

        for (idx, hCandidate) in cleanHosts.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                self.ptrLock.lock()
                let stillActive = self.running && (self.connectAttemptId == myAttempt) && (self.boundLogicalEpoch == logicalEpoch)
                self.ptrLock.unlock()
                if !stillActive || !SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) {
                    raceLock.lock()
                    finishedCount += 1
                    raceLock.unlock()
                    return
                }

                raceLock.lock()
                let alreadyWon = won
                raceLock.unlock()
                if alreadyWon { return }

                guard let cli = phud_rfb_create() else {
                    raceLock.lock()
                    finishedCount += 1
                    raceLock.unlock()
                    return
                }
                var errBuf = [CChar](repeating: 0, count: 256)
                let rc = hCandidate.withCString { hPtr in
                    cleanUser.withCString { uPtr in
                        password.withCString { pPtr in
                            phud_rfb_connect_ex(cli, hPtr, 5900, uPtr, pPtr, use16Bit, 2200, &errBuf, errBuf.count)
                        }
                    }
                }

                if rc == 0 {
                    var takeWinner = false
                    raceLock.lock()
                    if !won {
                        won = true
                        takeWinner = true
                    }
                    raceLock.unlock()

                    self.ptrLock.lock()
                    if takeWinner &&
                       self.running &&
                       self.connectAttemptId == myAttempt &&
                       self.boundLogicalEpoch == logicalEpoch &&
                       SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) {
                        let handle = VncSessionHandle(cli: cli, attemptId: myAttempt, logicalEpoch: logicalEpoch)
                        self.activeHandle = handle
                        self.ptrLock.unlock()
                        let cfgGenSnap = SharedVoiceDesktopHub.shared.currentConfigGeneration()
                        DispatchQueue.main.async {
                            SharedVoiceDesktopHub.shared.confirmPendingPairingIfAuthenticated(
                                verifiedHost: hCandidate,
                                resolvedMacUser: cleanUser,
                                logicalEpoch: logicalEpoch,
                                configGen: cfgGenSnap
                            )
                        }
                        self.runStreamLoop(handle: handle)
                    } else {
                        self.ptrLock.unlock()
                        phud_rfb_close(cli)
                        phud_rfb_destroy(cli)
                    }
                } else {
                    let msg = String(cString: errBuf)
                    phud_rfb_close(cli)
                    phud_rfb_destroy(cli)
                    var shouldReportFail = false
                    raceLock.lock()
                    finishedCount += 1
                    if rc == -2 || lastErr.isEmpty {
                        lastErr = msg
                    }
                    if !won && finishedCount >= cleanHosts.count {
                        shouldReportFail = true
                    }
                    raceLock.unlock()

                    if shouldReportFail {
                        let finalMsg = lastErr
                        let wrongPass = (rc == -2)
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self else { return }
                            self.ptrLock.lock()
                            let match = self.running &&
                                (self.connectAttemptId == myAttempt) &&
                                (self.boundLogicalEpoch == logicalEpoch)
                            self.ptrLock.unlock()
                            if match && SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) {
                                self.connecting = false
                                self.connected = false
                                if wrongPass && !SharedVoiceDesktopHub.shared.video.hasFirstFrame {
                                    self.errorMessage = finalMsg.isEmpty ? "锁屏密码错误" : finalMsg
                                }
                                self.stop()
                            }
                        }
                    }
                }
            }
        }
    }

    private func runStreamLoop(handle: VncSessionHandle) {
        let cli = handle.cli
        let attemptId = handle.attemptId
        let logicalEpoch = handle.logicalEpoch
        defer {
            handle.beginClose()
            handle.releaseLease()
        }

        var w: Int32 = 1280
        var h: Int32 = 800
        _ = phud_rfb_get_dimensions(cli, &w, &h)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let match = self.running && (self.activeHandle === handle) && (self.connectAttemptId == attemptId)
            self.ptrLock.unlock()
            guard match, SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else { return }
            self.fbSize = CGSize(width: CGFloat(w), height: CGFloat(h))
            self.cursorPos = CGPoint(x: CGFloat(w) * 0.5, y: CGFloat(h) * 0.5)
            self.connecting = false
            self.connected = true
            if SharedVoiceDesktopHub.shared.video.hasFirstFrame {
                self.stop()
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        var bmpCtx: CGContext?
        var ctxW: Int32 = 0
        var ctxH: Int32 = 0
        var lastServerCursorSeq: UInt64 = 0

        while true {
            var shouldBreak = false
            autoreleasepool {
                ptrLock.lock()
                let isRun = running && (activeHandle === handle) && (connectAttemptId == attemptId)
                ptrLock.unlock()
                if !isRun || !SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) {
                    shouldBreak = true
                    return
                }

                let stepLockGen = currentVncLockPurgeGen()
                let stepRc = phud_rfb_step(cli)
                if stepRc < 0 {
                    shouldBreak = true
                    return
                }
                if stepRc > 0 {
                    var sawPixelUpdate = (stepRc == 1)
                    let burstDeadline = CFAbsoluteTimeGetCurrent() + 0.006
                    var coalesced = 0
                    while coalesced < 4 && CFAbsoluteTimeGetCurrent() < burstDeadline && phud_rfb_has_pending_data(cli) == 1 {
                        let nextRc = phud_rfb_step(cli)
                        if nextRc < 0 {
                            shouldBreak = true
                            break
                        }
                        if nextRc == 1 { sawPixelUpdate = true }
                        coalesced += 1
                    }
                    if shouldBreak { return }

                    var lw: Int32 = 0
                    var lh: Int32 = 0
                    _ = phud_rfb_get_dimensions(cli, &lw, &lh)

                    var scx: Int32 = 0
                    var scy: Int32 = 0
                    var scSeq: UInt64 = 0
                    if phud_rfb_get_server_cursor(cli, &scx, &scy, &scSeq) == 1, scSeq > lastServerCursorSeq {
                        lastServerCursorSeq = scSeq
                        let curLw = CGFloat(max(1, lw))
                        let curLh = CGFloat(max(1, lh))
                        let cxPt = CGFloat(scx)
                        let cyPt = CGFloat(scy)
                        DispatchQueue.main.async {
                            SharedVoiceDesktopHub.shared.onVncServerCursor(
                                x: cxPt,
                                y: cyPt,
                                fbSize: CGSize(width: curLw, height: curLh),
                                epoch: logicalEpoch
                            )
                        }
                    }

                    if sawPixelUpdate {
                        var sw: Int32 = 0
                        var sh: Int32 = 0
                        let minNeed = phud_rfb_copy_bgra_scaled(cli, nil, 0, 0, 2560, &sw, &sh)
                        if minNeed > 0 && sw > 0 && sh > 0 && lw > 0 && lh > 0 {
                            if bmpCtx == nil || ctxW != sw || ctxH != sh {
                                bmpCtx = CGContext(
                                    data: nil,
                                    width: Int(sw),
                                    height: Int(sh),
                                    bitsPerComponent: 8,
                                    bytesPerRow: 0,
                                    space: colorSpace,
                                    bitmapInfo: bitmapInfo
                                )
                                ctxW = sw
                                ctxH = sh
                            }
                            if let ctx = bmpCtx, let rawData = ctx.data {
                                let stride = ctx.bytesPerRow
                                let cap = stride * Int(sh)
                                let ptr = rawData.assumingMemoryBound(to: UInt8.self)
                                _ = phud_rfb_copy_bgra_scaled(cli, ptr, cap, stride, 2560, &sw, &sh)
                                if let cgImg = ctx.makeImage() {
                                    scheduleFramePush(
                                        cgImg,
                                        logicalSize: CGSize(width: CGFloat(lw), height: CGFloat(lh)),
                                        attemptId: attemptId,
                                        logicalEpoch: logicalEpoch,
                                        lockGen: stepLockGen
                                    )
                                }
                            }
                        }
                    }
                }
            }
            if shouldBreak { break }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let match = self.running && (self.activeHandle === handle) && (self.connectAttemptId == attemptId)
            if match {
                self.running = false
                self.activeHandle = nil
            }
            self.ptrLock.unlock()
            if match {
                self.connected = false
                self.connecting = false
                self.hasFirstFrame = false
                self.latestDesktopImage = nil
                SharedVoiceDesktopHub.shared.onVncStopped()
            }
        }
    }

    func purgeFrameForMacLock() {
        frameLock.lock()
        pendingImage = nil
        framePushScheduled = false
        vncLockPurgeGen &+= 1
        frameLock.unlock()
        hasFirstFrame = false
        latestDesktopImage = nil
    }

    private func scheduleFramePush(_ cgImg: CGImage, logicalSize: CGSize, attemptId: UInt64, logicalEpoch: UInt64, lockGen: UInt64) {
        frameLock.lock()
        guard lockGen == vncLockPurgeGen else {
            frameLock.unlock()
            return
        }
        pendingImage = cgImg
        pendingLogicalSize = logicalSize
        pendingFrameAttemptId = attemptId
        pendingFrameLockGen = lockGen
        let needSchedule = !framePushScheduled
        framePushScheduled = true
        frameLock.unlock()

        if needSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingFrameOnMain(expectedEpoch: logicalEpoch)
            }
        }
    }

    private func flushPendingFrameOnMain(expectedEpoch: UInt64) {
        frameLock.lock()
        let img = pendingImage
        let sz = pendingLogicalSize
        let frameAttempt = pendingFrameAttemptId
        let frameLockGen = pendingFrameLockGen
        let curLockGen = vncLockPurgeGen
        pendingImage = nil
        framePushScheduled = false
        frameLock.unlock()

        guard frameLockGen == curLockGen else { return }

        ptrLock.lock()
        let stillMatching = running && (connectAttemptId == frameAttempt) && (boundLogicalEpoch == expectedEpoch)
        ptrLock.unlock()
        guard stillMatching, let cgImg = img, connected,
              SharedVoiceDesktopHub.shared.isEpochActive(expectedEpoch) else { return }
        if SharedVoiceDesktopHub.shared.video.hasFirstFrame {
            stop()
            return
        }
        latestDesktopImage = cgImg
        if fbSize != sz {
            fbSize = sz
        }
        if !hasFirstFrame {
            hasFirstFrame = true
        }
        SharedVoiceDesktopHub.shared.deliverVncFrame(cgImg, logicalSize: sz)
    }

    func stop(notifyHub: Bool = true) {
        ptrLock.lock()
        running = false
        connectAttemptId &+= 1
        let oldHandle = activeHandle
        activeHandle = nil
        ptrLock.unlock()

        frameLock.lock()
        pendingImage = nil
        framePushScheduled = false
        frameLock.unlock()

        pointerLock.lock()
        heldButtonMask = 0
        pendingPointerXY = nil
        pointerDrainScheduled = false
        pointerLock.unlock()

        // Signal non-blocking off-main shutdown (`beginCloseOffMain`); `phud_rfb_destroy` runs ONLY after `beginClose` completes AND all reader/input leases exit!
        oldHandle?.beginCloseOffMain()

        connected = false
        connecting = false
        hasFirstFrame = false
        latestDesktopImage = nil
        if notifyHub {
            SharedVoiceDesktopHub.shared.onVncStopped()
        }
    }

    func syncCursorFromNormalized(_ normPoint: CGPoint) {
        let nx = max(0, min(fbSize.width - 1, normPoint.x * fbSize.width))
        let ny = max(0, min(fbSize.height - 1, normPoint.y * fbSize.height))
        cursorPos = CGPoint(x: nx, y: ny)
    }

    func moveNormalized(nx: CGFloat, ny: CGFloat) {
        guard connected, let handle = currentActiveHandle() else { return }
        let px = max(0, min(fbSize.width - 1, nx * fbSize.width))
        let py = max(0, min(fbSize.height - 1, ny * fbSize.height))
        cursorPos = CGPoint(x: px, y: py)
        enqueueCoalescedPointer(ux: UInt16(px), uy: UInt16(py), handle: handle)
    }

    private func enqueueCoalescedPointer(ux: UInt16, uy: UInt16, handle: VncSessionHandle) {
        pointerLock.lock()
        pendingPointerXY = (ux, uy)
        let needDrain = !pointerDrainScheduled
        pointerDrainScheduled = true
        pointerLock.unlock()

        if needDrain {
            inputQueue.async { [weak self] in
                self?.drainPointerOnInputQueue(for: handle)
            }
        }
    }

    private func drainPointerOnInputQueue(for handle: VncSessionHandle) {
        while true {
            pointerLock.lock()
            guard let xy = pendingPointerXY else {
                pointerDrainScheduled = false
                pointerLock.unlock()
                return
            }
            let mask = heldButtonMask
            pendingPointerXY = nil
            pointerLock.unlock()

            guard handle.acquireLease() else {
                pointerLock.lock()
                pendingPointerXY = nil
                pointerDrainScheduled = false
                pointerLock.unlock()
                return
            }
            _ = phud_rfb_send_pointer(handle.cli, mask, xy.0, xy.1)
            handle.releaseLease()
        }
    }

    func setLeftDragActive(_ active: Bool) {
        guard connected, let handle = currentActiveHandle() else { return }
        let mask: UInt8 = active ? 1 : 0
        pointerLock.lock()
        heldButtonMask = mask
        pointerLock.unlock()
        let ux = UInt16(cursorPos.x)
        let uy = UInt16(cursorPos.y)
        inputQueue.async { [weak self] in
            self?.drainPointerOnInputQueue(for: handle)
            guard handle.acquireLease() else { return }
            defer { handle.releaseLease() }
            _ = phud_rfb_send_pointer(handle.cli, mask, ux, uy)
            _ = phud_rfb_request_update(handle.cli, 1)
        }
    }

    func click(buttonMask: UInt8 = 1, at normPoint: CGPoint? = nil) {
        guard connected, let handle = currentActiveHandle() else { return }
        if let np = normPoint {
            syncCursorFromNormalized(np)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let ux = UInt16(cursorPos.x)
        let uy = UInt16(cursorPos.y)
        inputQueue.async { [weak self] in
            self?.drainPointerOnInputQueue(for: handle)
            guard handle.acquireLease() else { return }
            defer { handle.releaseLease() }
            _ = phud_rfb_send_pointer(handle.cli, buttonMask, ux, uy)
            usleep(8_000)
            let releaseMask: UInt8 = {
                guard let self = self else { return 0 }
                self.pointerLock.lock()
                let m = self.heldButtonMask
                self.pointerLock.unlock()
                return m
            }()
            _ = phud_rfb_send_pointer(handle.cli, releaseMask, ux, uy)
            _ = phud_rfb_request_update(handle.cli, 1)
        }
    }

    func scroll(up: Bool) {
        click(buttonMask: up ? 8 : 16)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty, let handle = currentActiveHandle() else { return }
        inputQueue.async {
            guard handle.acquireLease() else { return }
            defer { handle.releaseLease() }
            text.withCString { cStr in
                _ = phud_rfb_send_ascii_text(handle.cli, cStr)
            }
            _ = phud_rfb_request_update(handle.cli, 1)
        }
    }

    func sendKeysym(_ keysym: UInt32, withShift: Bool = false) {
        guard let handle = currentActiveHandle() else { return }
        inputQueue.async {
            guard handle.acquireLease() else { return }
            defer { handle.releaseLease() }
            if withShift { _ = phud_rfb_send_key(handle.cli, 1, 0xFFE1) }
            _ = phud_rfb_send_key(handle.cli, 1, keysym)
            usleep(10_000)
            _ = phud_rfb_send_key(handle.cli, 0, keysym)
            if withShift { _ = phud_rfb_send_key(handle.cli, 0, 0xFFE1) }
            _ = phud_rfb_request_update(handle.cli, 1)
        }
    }

    func sendCommandCombo(_ combo: String) {
        let map: [String: (mod: UInt32, shift: Bool, key: UInt32)] = [
            "CMD_C": (0xFFE7, false, 0x0063),
            "CMD_V": (0xFFE7, false, 0x0076),
            "CMD_X": (0xFFE7, false, 0x0078),
            "CMD_Z": (0xFFE7, false, 0x007A),
            "CMD_A": (0xFFE7, false, 0x0061),
            "CMD_S": (0xFFE7, false, 0x0073),
            "CMD_W": (0xFFE7, false, 0x0077),
            "CMD_SHIFT_Z": (0xFFE7, true, 0x007A),
            "CTRL_SPACE": (0xFFE3, false, 0x0020),
            "CTRL_C": (0xFFE3, false, 0x0063)
        ]
        guard let spec = map[combo], let handle = currentActiveHandle() else { return }
        inputQueue.async {
            guard handle.acquireLease() else { return }
            defer { handle.releaseLease() }
            _ = phud_rfb_send_key(handle.cli, 1, spec.mod)
            if spec.shift { _ = phud_rfb_send_key(handle.cli, 1, 0xFFE1) }
            _ = phud_rfb_send_key(handle.cli, 1, spec.key)
            usleep(12_000)
            _ = phud_rfb_send_key(handle.cli, 0, spec.key)
            if spec.shift { _ = phud_rfb_send_key(handle.cli, 0, 0xFFE1) }
            _ = phud_rfb_send_key(handle.cli, 0, spec.mod)
            _ = phud_rfb_request_update(handle.cli, 1)
        }
    }
}

// MARK: - Floating Desktop Corner Virtual Keyboard (Operated Directly via Trackpad Cursor Slide + Click!)

struct CornerVirtualKey: Identifiable {
    enum Action {
        case vk(code: UInt16, normalChar: String, shiftedChar: String)
        case special(name: String, keysym: UInt32)
        case combo(String)
        case toggleShift
        case switchCorner
        case closeKeyboard
    }
    let id: String
    let symbolName: String?
    let label: String
    let normRect: CGRect
    let isAccent: Bool
    let isDanger: Bool
    let action: Action
}

enum DesktopCornerKeyboardSpec {
    enum LayoutMode: Equatable {
        case fullScreenHUD
        case phoneAboveDock(isPortrait: Bool)
    }

    static let videoScale: CGFloat = 0.65
    static func visibleDesktop(bottomKeyboard: Bool) -> CGRect {
        CGRect(x:(1-videoScale)/2, y:bottomKeyboard ? 0 : 1-videoScale,
               width:videoScale, height:videoScale)
    }

    static func miniToggleRectRight(layout: LayoutMode = .fullScreenHUD) -> CGRect {
        switch layout {
        case .fullScreenHUD:
            return CGRect(x: 0.938, y: 0.932, width: 0.050, height: 0.054)
        case .phoneAboveDock(let isPortrait):
            if isPortrait {
                // Cleanly above the bottom 5-tile Spatial Dock (`y ~ 0.855..1.0`), never occluded under `揣兜`!
                return CGRect(x: 0.872, y: 0.778, width: 0.098, height: 0.048)
            } else {
                return CGRect(x: 0.924, y: 0.742, width: 0.058, height: 0.054)
            }
        }
    }

    static func panelNormRect(rightAligned: Bool, layout: LayoutMode = .fullScreenHUD) -> CGRect {
        switch layout {
        case .fullScreenHUD:
            // On the external display the existing alignment flag selects bottom/top.
            return CGRect(x:0.11, y:rightAligned ? 0.657 : 0.007, width:0.78, height:0.336)
        case .phoneAboveDock(let isPortrait):
            if isPortrait {
                let w: CGFloat = 0.952
                let h: CGFloat = 0.335
                let x: CGFloat = 0.024
                let y: CGFloat = 0.832 - h
                return CGRect(x: x, y: y, width: w, height: h)
            } else {
                let w: CGFloat = 0.62
                let h: CGFloat = 0.43
                let x: CGFloat = rightAligned ? (0.984 - w) : 0.016
                let y: CGFloat = 0.802 - h
                return CGRect(x: x, y: y, width: w, height: h)
            }
        }
    }

    static func buildKeys(rightAligned: Bool, shifted: Bool, layout: LayoutMode = .fullScreenHUD) -> [CornerVirtualKey] {
        let box = panelNormRect(rightAligned: rightAligned, layout: layout)
        let padX: CGFloat = 0.006
        let padY: CGFloat = 0.008
        let inner = box.insetBy(dx: padX, dy: padY)
        let horizontal = layout != .fullScreenHUD
        let flipIcon = horizontal ? (rightAligned ? "arrow.down.left" : "arrow.down.right") : (rightAligned ? "arrow.up" : "arrow.down")
        let flipLabel = horizontal ? (rightAligned ? "左角" : "右角") : (rightAligned ? "移到上方" : "移到下方")
        let rows: [[(id: String, sym: String?, lbl: String, wt: CGFloat, accent: Bool, danger: Bool, act: CornerVirtualKey.Action)]] = [
            [
                ("ime", "globe", "中/英", 1.35, true, false, .combo("CTRL_SPACE")),
                ("cmdc", nil, "⌘C", 1.0, false, false, .combo("CMD_C")),
                ("cmdv", nil, "⌘V", 1.0, false, false, .combo("CMD_V")),
                ("cmdz", nil, "⌘Z", 1.0, false, false, .combo("CMD_Z")),
                ("cmda", nil, "⌘A", 1.0, false, false, .combo("CMD_A")),
                ("cmdw", nil, "⌘W", 1.0, false, false, .combo("CMD_W")),
                ("ctrlc", nil, "^C", 0.95, false, false, .combo("CTRL_C")),
                ("esc", nil, "Esc", 1.0, false, false, .special(name: "ESC", keysym: 0xFF1B)),
                ("flip", flipIcon, flipLabel, 1.35, false, false, .switchCorner),
                ("close", "keyboard.chevron.compact.down", "收起", 1.15, false, true, .closeKeyboard)
            ],
            [
                ("grv", nil, shifted ? "~" : "`", 0.9, false, false, .vk(code: 50, normalChar: "`", shiftedChar: "~")),
                ("1", nil, shifted ? "!" : "1", 1.0, false, false, .vk(code: 18, normalChar: "1", shiftedChar: "!")),
                ("2", nil, shifted ? "@" : "2", 1.0, false, false, .vk(code: 19, normalChar: "2", shiftedChar: "@")),
                ("3", nil, shifted ? "#" : "3", 1.0, false, false, .vk(code: 20, normalChar: "3", shiftedChar: "#")),
                ("4", nil, shifted ? "$" : "4", 1.0, false, false, .vk(code: 21, normalChar: "4", shiftedChar: "$")),
                ("5", nil, shifted ? "%" : "5", 1.0, false, false, .vk(code: 23, normalChar: "5", shiftedChar: "%")),
                ("6", nil, shifted ? "^" : "6", 1.0, false, false, .vk(code: 22, normalChar: "6", shiftedChar: "^")),
                ("7", nil, shifted ? "&" : "7", 1.0, false, false, .vk(code: 26, normalChar: "7", shiftedChar: "&")),
                ("8", nil, shifted ? "*" : "8", 1.0, false, false, .vk(code: 28, normalChar: "8", shiftedChar: "*")),
                ("9", nil, shifted ? "(" : "9", 1.0, false, false, .vk(code: 25, normalChar: "9", shiftedChar: "(")),
                ("0", nil, shifted ? ")" : "0", 1.0, false, false, .vk(code: 29, normalChar: "0", shiftedChar: ")")),
                ("min", nil, shifted ? "_" : "-", 0.95, false, false, .vk(code: 27, normalChar: "-", shiftedChar: "_")),
                ("eql", nil, shifted ? "+" : "=", 0.95, false, false, .vk(code: 24, normalChar: "=", shiftedChar: "+")),
                ("bksp", "delete.left", "", 1.45, false, false, .special(name: "BACKSPACE", keysym: 0xFF08))
            ],
            [
                ("tab", nil, "Tab", 1.35, false, false, .special(name: "TAB", keysym: 0xFF09)),
                ("q", nil, shifted ? "Q" : "q", 1.0, false, false, .vk(code: 12, normalChar: "q", shiftedChar: "Q")),
                ("w", nil, shifted ? "W" : "w", 1.0, false, false, .vk(code: 13, normalChar: "w", shiftedChar: "W")),
                ("e", nil, shifted ? "E" : "e", 1.0, false, false, .vk(code: 14, normalChar: "e", shiftedChar: "E")),
                ("r", nil, shifted ? "R" : "r", 1.0, false, false, .vk(code: 15, normalChar: "r", shiftedChar: "R")),
                ("t", nil, shifted ? "T" : "t", 1.0, false, false, .vk(code: 17, normalChar: "t", shiftedChar: "T")),
                ("y", nil, shifted ? "Y" : "y", 1.0, false, false, .vk(code: 16, normalChar: "y", shiftedChar: "Y")),
                ("u", nil, shifted ? "U" : "u", 1.0, false, false, .vk(code: 32, normalChar: "u", shiftedChar: "U")),
                ("i", nil, shifted ? "I" : "i", 1.0, false, false, .vk(code: 34, normalChar: "i", shiftedChar: "I")),
                ("o", nil, shifted ? "O" : "o", 1.0, false, false, .vk(code: 31, normalChar: "o", shiftedChar: "O")),
                ("p", nil, shifted ? "P" : "p", 1.0, false, false, .vk(code: 35, normalChar: "p", shiftedChar: "P")),
                ("lb", nil, shifted ? "{" : "[", 0.95, false, false, .vk(code: 33, normalChar: "[", shiftedChar: "{")),
                ("rb", nil, shifted ? "}" : "]", 0.95, false, false, .vk(code: 30, normalChar: "]", shiftedChar: "}")),
                ("bs", nil, shifted ? "|" : "\\", 0.95, false, false, .vk(code: 42, normalChar: "\\", shiftedChar: "|"))
            ],
            [
                ("shf", shifted ? "shift.fill" : "shift", shifted ? "大写" : "", 1.45, shifted, false, .toggleShift),
                ("a", nil, shifted ? "A" : "a", 1.0, false, false, .vk(code: 0, normalChar: "a", shiftedChar: "A")),
                ("s", nil, shifted ? "S" : "s", 1.0, false, false, .vk(code: 1, normalChar: "s", shiftedChar: "S")),
                ("d", nil, shifted ? "D" : "d", 1.0, false, false, .vk(code: 2, normalChar: "d", shiftedChar: "D")),
                ("f", nil, shifted ? "F" : "f", 1.0, false, false, .vk(code: 3, normalChar: "f", shiftedChar: "F")),
                ("g", nil, shifted ? "G" : "g", 1.0, false, false, .vk(code: 5, normalChar: "g", shiftedChar: "G")),
                ("h", nil, shifted ? "H" : "h", 1.0, false, false, .vk(code: 4, normalChar: "h", shiftedChar: "H")),
                ("j", nil, shifted ? "J" : "j", 1.0, false, false, .vk(code: 38, normalChar: "j", shiftedChar: "J")),
                ("k", nil, shifted ? "K" : "k", 1.0, false, false, .vk(code: 40, normalChar: "k", shiftedChar: "K")),
                ("l", nil, shifted ? "L" : "l", 1.0, false, false, .vk(code: 37, normalChar: "l", shiftedChar: "L")),
                ("sc", nil, shifted ? ":" : ";", 0.95, false, false, .vk(code: 41, normalChar: ";", shiftedChar: ":")),
                ("qt", nil, shifted ? "\"" : "'", 0.95, false, false, .vk(code: 39, normalChar: "'", shiftedChar: "\"")),
                ("ret", "return", "回车", 1.85, true, false, .special(name: "RETURN", keysym: 0xFF0D))
            ],
            [
                ("z", nil, shifted ? "Z" : "z", 1.0, false, false, .vk(code: 6, normalChar: "z", shiftedChar: "Z")),
                ("x", nil, shifted ? "X" : "x", 1.0, false, false, .vk(code: 7, normalChar: "x", shiftedChar: "X")),
                ("c", nil, shifted ? "C" : "c", 1.0, false, false, .vk(code: 8, normalChar: "c", shiftedChar: "C")),
                ("v", nil, shifted ? "V" : "v", 1.0, false, false, .vk(code: 9, normalChar: "v", shiftedChar: "V")),
                ("b", nil, shifted ? "B" : "b", 1.0, false, false, .vk(code: 11, normalChar: "b", shiftedChar: "B")),
                ("n", nil, shifted ? "N" : "n", 1.0, false, false, .vk(code: 45, normalChar: "n", shiftedChar: "N")),
                ("m", nil, shifted ? "M" : "m", 1.0, false, false, .vk(code: 46, normalChar: "m", shiftedChar: "M")),
                ("cm", nil, shifted ? "<" : ",", 0.95, false, false, .vk(code: 43, normalChar: ",", shiftedChar: "<")),
                ("dt", nil, shifted ? ">" : ".", 0.95, false, false, .vk(code: 47, normalChar: ".", shiftedChar: ">")),
                ("sl", nil, shifted ? "?" : "/", 0.95, false, false, .vk(code: 44, normalChar: "/", shiftedChar: "?")),
                ("spc", nil, "空格", 2.35, false, false, .special(name: "SPACE", keysym: 0x0020)),
                ("lft", nil, "←", 0.9, false, false, .special(name: "LEFT", keysym: 0xFF51)),
                ("up", nil, "↑", 0.9, false, false, .special(name: "UP", keysym: 0xFF52)),
                ("dn", nil, "↓", 0.9, false, false, .special(name: "DOWN", keysym: 0xFF54)),
                ("rgt", nil, "→", 0.9, false, false, .special(name: "RIGHT", keysym: 0xFF53))
            ]
        ]

        var out: [CornerVirtualKey] = []
        let rowCount = CGFloat(rows.count)
        let rowH = inner.height / rowCount
        for (rIdx, row) in rows.enumerated() {
            let totalWt = row.reduce(CGFloat(0)) { $0 + $1.wt }
            var curX = inner.minX
            let y = inner.minY + CGFloat(rIdx) * rowH
            for item in row {
                let w = inner.width * (item.wt / max(0.01, totalWt))
                let rect = CGRect(x: curX, y: y, width: w, height: rowH)
                out.append(CornerVirtualKey(
                    id: item.id,
                    symbolName: item.sym,
                    label: item.lbl,
                    normRect: rect,
                    isAccent: item.accent,
                    isDanger: item.danger,
                    action: item.act
                ))
                curX += w
            }
        }
        return out
    }
}

struct DesktopCornerKeyboardOverlay: View {
    @ObservedObject var hub: SharedVoiceDesktopHub

    var body: some View {
        GeometryReader { geo in
            let W = max(1.0, geo.size.width)
            let H = max(1.0, geo.size.height)
            let layout = hub.activeKeyboardLayoutMode
            let cur = hub.hudCursorNorm

            if hub.desktopKeyboardVisible {
                let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: hub.keyboardRightAligned, layout: layout)
                let keys = DesktopCornerKeyboardSpec.buildKeys(
                    rightAligned: hub.keyboardRightAligned,
                    shifted: hub.keyboardShifted,
                    layout: layout
                )

                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(red: 0.04, green: 0.08, blue: 0.11).opacity(0.88))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.32), lineWidth: 1.0)
                        )
                        .shadow(color: Color.black.opacity(0.65), radius: 12, x: 0, y: 6)
                        .frame(width: panel.width * W, height: panel.height * H)
                        .position(x: panel.midX * W, y: panel.midY * H)

                    ForEach(keys) { key in
                        let hovered = hub.keyboardHasFocus && key.normRect.contains(cur)
                        let kw = max(8.0, key.normRect.width * W - 3.0)
                        let kh = max(8.0, key.normRect.height * H - 3.0)
                        let fSize = min(14.0, max(9.5, kh * 0.33))
                        Button(action: {
                            hub.executeCornerVirtualKey(key)
                        }) {
                            HStack(spacing: 2.5) {
                                if let sym = key.symbolName {
                                    Image(systemName: sym)
                                        .font(.system(size: fSize * 0.92, weight: .semibold))
                                }
                                if !key.label.isEmpty {
                                    Text(key.label)
                                        .font(.system(size: fSize, weight: hovered || key.isAccent ? .bold : .semibold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.55)
                                }
                            }
                            .foregroundColor(
                                hovered ? Color.black :
                                (key.isDanger ? Color(red: 1.0, green: 0.68, blue: 0.68) :
                                 (key.isAccent ? Color(red: 0.43, green: 0.94, blue: 0.78) : Color.white.opacity(0.92)))
                            )
                            .frame(width: kw, height: kh)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(
                                        hovered ? Color(red: 0.32, green: 0.93, blue: 0.80) :
                                        (key.isDanger ? Color(red: 0.65, green: 0.16, blue: 0.16).opacity(0.45) :
                                         (key.isAccent ? Color(red: 0.06, green: 0.56, blue: 0.68).opacity(0.40) : Color.white.opacity(0.10)))
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(hovered ? Color.white : Color.white.opacity(0.12), lineWidth: hovered ? 1.4 : 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                        .position(x: key.normRect.midX * W, y: key.normRect.midY * H)
                    }

                    // Crisp glowing cursor dot bound to the exact same `hudCursorNorm` coordinate used for hit-testing!
                    if hub.keyboardHasFocus && (layout == .fullScreenHUD || panel.contains(cur)) {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 9, height: 9)
                            .shadow(color: Color.cyan, radius: 4)
                            .position(x: cur.x * W, y: cur.y * H)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                let pill = DesktopCornerKeyboardSpec.miniToggleRectRight(layout: layout)
                let hovered = pill.contains(cur)
                Button(action: {
                    hub.toggleDesktopKeyboard()
                }) {
                    Image(systemName: "keyboard")
                        .font(.system(size: min(15, max(10.5, pill.height * H * 0.44)), weight: .semibold))
                        .foregroundColor(hovered ? Color.black : Color(red: 0.82, green: 0.86, blue: 0.91))
                        .frame(width: max(26, pill.width * W), height: max(24, pill.height * H))
                        .background(
                            Capsule()
                                .fill(hovered ? Color(red: 0.43, green: 0.91, blue: 0.72) : Color.black.opacity(0.52))
                        )
                        .overlay(
                            Capsule()
                                .stroke(hovered ? Color.white : Color.white.opacity(0.16), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .position(x: pill.midX * W, y: pill.midY * H)
            }
        }
    }
}

// MARK: - Shared Session Coordinator + Skydive Dynamic Cursor Handoff + iOS 16+ Dual-WindowScene AR Glasses Engine

final class SharedVoiceDesktopHub: ObservableObject {
    enum LogicalSessionState {
        case idle
        case active
        case userStopped
        case superseded
        case cleared
    }

    struct PendingPairingCandidate: Equatable {
        var displayShortCode: String
        var canonicalSpec: String
        var secret: String
        var candidateIps: [String]
        var port: UInt16
        var macUser: String
        var macPassword: String
        var rememberRequested: Bool
        var logicalEpoch: UInt64
        var configGen: UInt64
    }

    static let shared = SharedVoiceDesktopHub()

    let voice = IOSDuplexAudioEngine()
    let video = IOSHardwareVideoEngine()
    let vnc = IOSBuiltinVncEngine()
    @Published var externalGlassesConnected: Bool = (UIScreen.screens.count > 1)
    @Published var externalResolutionLabel: String = ""
    let glassesFillFullScreen: Bool = true
    @Published var glassesCornerMode: Bool = false
    @Published var glassesFocusAnimTick: UInt64 = 0
    @Published var capturePopoverPresented: Bool = false
    @Published var isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var desktopZoomScale: CGFloat = 1.0
    @Published var desktopKeyboardVisible: Bool = false
    @Published var keyboardRightAligned: Bool = true
    @Published var keyboardShifted: Bool = false
    @Published var keyboardHasFocus: Bool = false
    @Published var hudCursorNorm: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @Published var measuredRenderFps: Int = 0
    @Published var confirmedPairingSecret: String = ""
    @Published var phonePocketLocked: Bool = false
    @Published var phoneManualBlackout: Bool = false
    @Published var hidePhoneSystemBars: Bool = false
    @Published var incomingDeepLink: String = ""
    @Published var userTouchingCursor: Bool = false
    @Published var glassesToastText: String = ""

    private struct WeakCanvasRef {
        weak var view: DesktopCanvasUIView?
    }

    private struct WeakTrackpadRef {
        weak var view: MultiTouchTrackpadUIView?
    }

    private let sessionStateLock = NSLock()
    private var logicalSessionEpoch: UInt64 = 0
    private var configGeneration: UInt64 = 1
    private var logicalSessionState: LogicalSessionState = .idle
    private var currentSessionToken: String = ""
    private var pendingPairing: PendingPairingCandidate? = nil

    private let lockGateLock = NSLock()
    private var voiceChannelLocked: Bool = false
    private var voiceHighestLockSeq: UInt64 = 0
    private var videoChannelLocked: Bool = false
    private var videoHighestLockSeq: UInt64 = 0
    private var effectiveLockEngagedAtomic: Bool = false
    private var awaitingPostUnlockKeyframeAtomic: Bool = false
    private var minPostUnlockServerEncodeEpoch: UInt64 = 0
    private var manualLockLatchedEpoch: UInt64 = 0
    private var hadVerifiedExternalGlassesInSession: Bool = (UIScreen.screens.count > 1)

    private let fpsLock = NSLock()
    private var maxCountedRenderedPts: CMTime = .invalid
    private var fpsStreamEpoch: UInt64 = 0
    private var renderedFramesInWindow: Int = 0
    private var canvasEnqueuedFrameTotal: UInt64 = 0
    private var fpsWindowStartTime: CFAbsoluteTime = 0
    private var lastRenderedFrameAt: CFAbsoluteTime = 0

    private(set) var normCursor = CGPoint(x: 0.5, y: 0.5)
    private var phoneCanvasBounds: CGSize = .zero
    private var lastSilentAudioPolicyKey: String = ""
    private let canvases = NSHashTable<DesktopCanvasUIView>.weakObjects()
    private let trackpads = NSHashTable<MultiTouchTrackpadUIView>.weakObjects()
    private let canvasSnapLock = NSLock()
    private var offMainCanvasRefs: [WeakCanvasRef] = []
    private var touchReleaseWorkItem: DispatchWorkItem?
    private var pendingVncFallbackWorkItem: DispatchWorkItem?
    private var glassesToastClearWorkItem: DispatchWorkItem?
    private var vncScrollAccumY: CGFloat = 0
    private var lastKnownHosts: [String] = []
    private var lastMacUser: String = "bytedance"
    private var lastMacPassword: String = ""

    weak var phoneScreen: UIScreen?
    weak var phoneHostingController: UIViewController?
    weak var activeUpdater: IOSGitHubUpdater?
    private var pendingUnplugWorkItem: DispatchWorkItem?
    private var glassesFocusAnimFrom: CGFloat = 1.0
    private var glassesFocusAnimTo: CGFloat = 1.0
    private var glassesFocusAnimStartRef: TimeInterval = 0
    private let glassesFocusAnimDuration: TimeInterval = 0.60
    private var glassesFocusSettleWorkItem: DispatchWorkItem?
    private var capturePopoverAutoDismissWorkItem: DispatchWorkItem?
    private var keepAwakePulseTimer: Timer?
    private var didRegisterPowerStateObserver: Bool = false
    private var didWarnLowPowerModeInSession: Bool = false

    private init() {}

    func currentGlassesFocusProgress(at refTime: TimeInterval = Date().timeIntervalSinceReferenceDate) -> CGFloat {
        let elapsed = refTime - glassesFocusAnimStartRef
        if elapsed >= glassesFocusAnimDuration || glassesFocusAnimStartRef <= 0 {
            return glassesFocusAnimTo
        }
        if elapsed <= 0 {
            return glassesFocusAnimFrom
        }
        let u = min(1.0, max(0.0, elapsed / glassesFocusAnimDuration))
        let oneMinusU = 1.0 - u
        let eased = 1.0 - (oneMinusU * oneMinusU * oneMinusU)
        return glassesFocusAnimFrom + (glassesFocusAnimTo - glassesFocusAnimFrom) * CGFloat(eased)
    }

    var isGlassesFocusTransitioning: Bool {
        guard glassesFocusAnimStartRef > 0 else { return false }
        return Date().timeIntervalSinceReferenceDate < (glassesFocusAnimStartRef + glassesFocusAnimDuration + 0.04)
    }

    func setGlassesCornerMode(_ corner: Bool, animated: Bool = true) {
        let target: CGFloat = corner ? 0.0 : 1.0
        let nowRef = Date().timeIntervalSinceReferenceDate
        let current = currentGlassesFocusProgress(at: nowRef)
        glassesFocusSettleWorkItem?.cancel()
        glassesFocusSettleWorkItem = nil
        if animated && abs(current - target) > 0.005 {
            glassesFocusAnimFrom = current
            glassesFocusAnimTo = target
            glassesFocusAnimStartRef = nowRef
            let settle = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.glassesFocusAnimFrom = self.glassesFocusAnimTo
                self.glassesFocusAnimStartRef = 0
                self.glassesFocusAnimTick &+= 1
            }
            glassesFocusSettleWorkItem = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + glassesFocusAnimDuration + 0.03, execute: settle)
        } else {
            glassesFocusAnimFrom = target
            glassesFocusAnimTo = target
            glassesFocusAnimStartRef = 0
        }
        if glassesCornerMode != corner {
            glassesCornerMode = corner
        }
        glassesFocusAnimTick &+= 1
    }

    func toggleGlassesCornerFocusMode() {
        dismissCapturePopoverIfNeeded()
        if desktopKeyboardVisible && !glassesCornerMode {
            closeFloatingKeyboardAndReleaseFocus()
        }
        let nextCorner = !glassesCornerMode
        setGlassesCornerMode(nextCorner, animated: true)
        showGlassesToast(nextCorner ? "已切换至右上角小窗" : "已切换至全视野聚焦")
    }

    func toggleCapturePopover() {
        if capturePopoverPresented {
            dismissCapturePopoverIfNeeded()
        } else {
            capturePopoverPresented = true
            scheduleCapturePopoverAutoDismiss()
        }
    }

    func scheduleCapturePopoverAutoDismiss() {
        capturePopoverAutoDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.capturePopoverPresented = false
        }
        capturePopoverAutoDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    func dismissCapturePopoverIfNeeded() {
        capturePopoverAutoDismissWorkItem?.cancel()
        capturePopoverAutoDismissWorkItem = nil
        if capturePopoverPresented {
            capturePopoverPresented = false
        }
    }

    func currentLogicalSessionEpoch() -> UInt64 {
        sessionStateLock.lock()
        let ep = logicalSessionEpoch
        sessionStateLock.unlock()
        return ep
    }

    func currentLogicalSessionToken() -> String {
        sessionStateLock.lock()
        let tok = (logicalSessionState == .active) ? currentSessionToken : ""
        sessionStateLock.unlock()
        return tok
    }

    func currentConfigGeneration() -> UInt64 {
        sessionStateLock.lock()
        let gen = configGeneration
        sessionStateLock.unlock()
        return gen
    }

    @discardableResult
    func bumpConfigGeneration() -> UInt64 {
        sessionStateLock.lock()
        configGeneration &+= 1
        let gen = configGeneration
        sessionStateLock.unlock()
        return gen
    }

    func beginNewLogicalSession(bumpConfigGen: Bool = false) -> (epoch: UInt64, configGen: UInt64) {
        let freshToken = IOSVoiceCodeParser.generateSessionTokenHex()
        sessionStateLock.lock()
        logicalSessionEpoch &+= 1
        if bumpConfigGen {
            configGeneration &+= 1
        }
        logicalSessionState = .active
        currentSessionToken = freshToken
        pendingPairing = nil
        let ep = logicalSessionEpoch
        let gen = configGeneration
        sessionStateLock.unlock()
        pendingUnplugWorkItem?.cancel()
        pendingUnplugWorkItem = nil
        hadVerifiedExternalGlassesInSession = externalGlassesConnected
        resetLockGateStateOnSessionEnd()
        resetMeasuredFps()
        cancelAllTrackpadInteractions(endActiveDrag: false)
        return (ep, gen)
    }

    func stagePendingPairing(_ candidate: PendingPairingCandidate) {
        sessionStateLock.lock()
        if logicalSessionEpoch == candidate.logicalEpoch && configGeneration == candidate.configGen && logicalSessionState == .active {
            pendingPairing = candidate
        }
        sessionStateLock.unlock()
    }

    func updatePendingPairingDiscoveredIps(secret: String, ips: [String], latestShortCode: String?, logicalEpoch: UInt64, configGen: UInt64) {
        let cleanSec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cleanIps = IOSVoiceCodeParser.sanitizeHostList(ips, maxCount: 6)
        guard !cleanSec.isEmpty, !cleanIps.isEmpty else { return }
        sessionStateLock.lock()
        if var p = pendingPairing,
           p.logicalEpoch == logicalEpoch,
           p.configGen == configGen,
           logicalSessionEpoch == logicalEpoch,
           configGeneration == configGen,
           logicalSessionState == .active,
           p.secret.uppercased() == cleanSec {
            p.candidateIps = IOSVoiceCodeParser.sanitizeHostList(cleanIps + p.candidateIps, maxCount: 6)
            if let code = latestShortCode, !code.isEmpty {
                p.displayShortCode = IOSVoiceCodeParser.displayShortCode(code)
            }
            pendingPairing = p
        }
        sessionStateLock.unlock()
    }

    /// Commits a pending pairing candidate to `IOSMacPasswordVault` ONLY AFTER peer authentication succeeds
    /// AND the transactional Keychain+UserDefaults write succeeds!
    func confirmPendingPairingIfAuthenticated(
        verifiedHost: String?,
        resolvedMacUser: String?,
        logicalEpoch: UInt64,
        configGen: UInt64
    ) {
        sessionStateLock.lock()
        guard epochIsCurrentLocked(logicalEpoch),
              configGeneration == configGen,
              let pending = pendingPairing,
              pending.logicalEpoch == logicalEpoch,
              pending.configGen == configGen else {
            sessionStateLock.unlock()
            return
        }
        sessionStateLock.unlock()

        guard pending.rememberRequested else {
            sessionStateLock.lock()
            if pendingPairing?.logicalEpoch == logicalEpoch && pendingPairing?.configGen == configGen {
                pendingPairing = nil
            }
            sessionStateLock.unlock()
            return
        }

        var finalIps = pending.candidateIps
        if let vh = verifiedHost, let cleanVh = IOSVoiceCodeParser.sanitizeHostIp(vh) {
            finalIps = IOSVoiceCodeParser.sanitizeHostList([cleanVh] + finalIps, maxCount: 6)
        }
        let trimmedResolvedUser = (resolvedMacUser ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalUser = !trimmedResolvedUser.isEmpty ? trimmedResolvedUser : pending.macUser

        // Re-check epoch/configGen right before committing to persistent vault so late callbacks after Clear/Switch NEVER write!
        guard isEpochActive(logicalEpoch), currentConfigGeneration() == configGen else { return }

        let persistedOk = IOSMacPasswordVault.savePairing(
            shortCode: pending.displayShortCode,
            secret: pending.secret,
            ips: finalIps,
            port: pending.port,
            macUser: finalUser,
            password: pending.macPassword,
            remember: true
        )
        if persistedOk {
            sessionStateLock.lock()
            if pendingPairing?.logicalEpoch == logicalEpoch && pendingPairing?.configGen == configGen {
                pendingPairing = nil
            }
            sessionStateLock.unlock()
            let confirmedSec = pending.secret
            if Thread.isMainThread {
                confirmedPairingSecret = confirmedSec
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.currentConfigGeneration() == configGen else { return }
                    self.confirmedPairingSecret = confirmedSec
                }
            }
        }
    }

    private func epochIsCurrentLocked(_ epoch: UInt64) -> Bool {
        return (epoch != 0) && (logicalSessionEpoch == epoch) && (logicalSessionState == .active)
    }

    func markLogicalSessionUserStopped() {
        endVoiceAndCaptureGestures()
        sessionStateLock.lock()
        logicalSessionEpoch &+= 1
        logicalSessionState = .userStopped
        currentSessionToken = ""
        pendingPairing = nil
        sessionStateLock.unlock()
        resetMeasuredFps()
        cancelAllTrackpadInteractions(endActiveDrag: false)
    }

    func isEpochActive(_ epoch: UInt64) -> Bool {
        sessionStateLock.lock()
        let ok = epochIsCurrentLocked(epoch)
        sessionStateLock.unlock()
        return ok
    }

    func onLogicalSessionSuperseded(epoch: UInt64, message: String) {
        sessionStateLock.lock()
        guard epochIsCurrentLocked(epoch) else {
            sessionStateLock.unlock()
            return
        }
        logicalSessionState = .superseded
        logicalSessionEpoch &+= 1
        currentSessionToken = ""
        pendingPairing = nil
        sessionStateLock.unlock()

        cancelAllTrackpadInteractions(endActiveDrag: false)
        closeFloatingKeyboardAndReleaseFocus()
        phonePocketLocked = false
        phoneManualBlackout = false
        stopAllDesktopStreams(explicitEnd: false)
        voice.stopUponLogicalSuperseded(message: message)
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func purgeSavedRecordsAndResetRuntime(disconnectIfNeeded: Bool = true) {
        sessionStateLock.lock()
        configGeneration &+= 1
        logicalSessionEpoch &+= 1
        logicalSessionState = .cleared
        currentSessionToken = ""
        pendingPairing = nil
        sessionStateLock.unlock()
        confirmedPairingSecret = ""

        cancelAllTrackpadInteractions(endActiveDrag: true)
        closeFloatingKeyboardAndReleaseFocus()
        phonePocketLocked = false
        phoneManualBlackout = false
        resetMeasuredFps()

        if disconnectIfNeeded && isAnySessionActive {
            stopAllDesktopStreams(explicitEnd: true, reasonCode: "PURGE")
            voice.sendEndAndTeardownForPurge()
        } else {
            stopAllDesktopStreams(explicitEnd: false)
            voice.teardownForPurgeOnly()
        }

        lastKnownHosts = []
        lastMacUser = "bytedance"
        lastMacPassword = ""
        voice.clearRuntimePairingMemory()
        video.clearSavedEndpointMemory()
        vnc.errorMessage = ""
        IOSMacPasswordVault.clear()
        activeUpdater?.invalidatePairedMacCache()
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func resetRuntimeTargetOnSecretSwitch(reasonCode: String = "SECRET_SWITCH") {
        sessionStateLock.lock()
        configGeneration &+= 1
        pendingPairing = nil
        sessionStateLock.unlock()
        if isAnySessionActive {
            voice.userDisconnect(reasonCode: reasonCode)
        }
        confirmedPairingSecret = ""
        lastKnownHosts = []
        lastMacPassword = ""
        voice.clearSensitiveTargetMemoryOnSwitch()
        video.clearSavedEndpointMemory()
        vnc.errorMessage = ""
        activeUpdater?.invalidatePairedMacCache()
    }

    var isAnySessionActive: Bool {
        voice.connected || video.connected || vnc.connected || voice.connecting || video.connecting || vnc.connecting
    }

    var shouldDimPhoneScreen: Bool {
        (voice.connected || video.connected || vnc.connected) && (externalGlassesConnected || phonePocketLocked || phoneManualBlackout)
    }

    var isOverlayDesktopVisible: Bool {
        externalGlassesConnected || (!phoneManualBlackout && !phonePocketLocked)
    }

    var isKeyboardHoldingCursorFocus: Bool {
        desktopKeyboardVisible && keyboardHasFocus && isOverlayDesktopVisible
    }

    var activeKeyboardLayoutMode: DesktopCornerKeyboardSpec.LayoutMode {
        if externalGlassesConnected {
            return .fullScreenHUD
        }
        let refSize = (phoneCanvasBounds.width > 1 && phoneCanvasBounds.height > 1)
            ? phoneCanvasBounds
            : (phoneScreen?.bounds.size ?? UIScreen.main.bounds.size)
        let isPortrait = refSize.height >= refSize.width
        return .phoneAboveDock(isPortrait: isPortrait)
    }

    var activeLogicalSize: CGSize {
        if video.hasFirstFrame {
            return video.logicalSize
        }
        if vnc.connected {
            return vnc.fbSize
        }
        return video.logicalSize
    }

    func registerTrackpadSurface(_ view: MultiTouchTrackpadUIView) {
        if !trackpads.contains(view) {
            trackpads.add(view)
        }
    }

    func cancelAllTrackpadInteractions(endActiveDrag: Bool = true) {
        for pad in trackpads.allObjects {
            pad.cancelAllPendingInteraction(endActiveDrag: endActiveDrag)
        }
    }

    /// Deduplicates multi-canvas presentation timestamps strictly monotonically (`CMTimeCompare(pts, maxCountedRenderedPts) > 0`)
    /// per `streamEpoch`, so two canvases rendering `[0, 1, 2, 3]` count `4` unique video frames, NEVER `8`!
    private func recordRenderedVideoFramePts(_ pts: CMTime, streamEpoch: UInt64 = 0) {
        guard pts.isValid else { return }
        let now = CFAbsoluteTimeGetCurrent()
        fpsLock.lock()
        if fpsWindowStartTime <= 0 {
            fpsWindowStartTime = now
        }
        if streamEpoch != 0 && streamEpoch != fpsStreamEpoch {
            fpsStreamEpoch = streamEpoch
            maxCountedRenderedPts = .invalid
        }
        canvasEnqueuedFrameTotal &+= 1
        if !maxCountedRenderedPts.isValid || CMTimeCompare(pts, maxCountedRenderedPts) > 0 {
            maxCountedRenderedPts = pts
            renderedFramesInWindow += 1
            lastRenderedFrameAt = now
        }
        fpsLock.unlock()
    }

    func currentCanvasEnqueuedCount() -> UInt64 {
        fpsLock.lock()
        let total = canvasEnqueuedFrameTotal
        fpsLock.unlock()
        return total
    }

    func tickVideoHealthAndFps() {
        let now = CFAbsoluteTimeGetCurrent()
        fpsLock.lock()
        let count = renderedFramesInWindow
        let elapsed = max(0.001, now - fpsWindowStartTime)
        let sinceLast = now - lastRenderedFrameAt
        renderedFramesInWindow = 0
        fpsWindowStartTime = now
        fpsLock.unlock()

        let nextFps: Int
        if count >= 2 && sinceLast <= 1.35 {
            nextFps = min(120, max(1, Int((Double(count) / elapsed).rounded())))
        } else if count == 1 && sinceLast <= 1.1 {
            nextFps = 1
        } else {
            nextFps = 0
        }
        if measuredRenderFps != nextFps {
            measuredRenderFps = nextFps
        }
    }

    private func resetMeasuredFps() {
        fpsLock.lock()
        maxCountedRenderedPts = .invalid
        fpsStreamEpoch = 0
        renderedFramesInWindow = 0
        canvasEnqueuedFrameTotal = 0
        fpsWindowStartTime = 0
        lastRenderedFrameAt = 0
        fpsLock.unlock()
        if measuredRenderFps != 0 {
            measuredRenderFps = 0
        }
    }

    func anyVisibleCanvasNeedsLiveKeyframe() -> Bool {
        for canvas in canvases.allObjects where canvas.requiresLiveKeyframe {
            return true
        }
        return false
    }

    func hasVisibleLiveVideoCanvas() -> Bool {
        for canvas in canvases.allObjects where canvas.acceptsVisibleLiveVideo {
            return true
        }
        return false
    }

    func forceRecoverVisibleCanvases() {
        for canvas in canvases.allObjects where canvas.acceptsVisibleLiveVideo {
            recoverSingleCanvas(canvas, forceFlush: true)
        }
    }

    func forceRecoverVisibleCanvasesNeedingKeyframe() {
        for canvas in canvases.allObjects where canvas.requiresLiveKeyframe {
            recoverSingleCanvas(canvas, forceFlush: true)
        }
    }

    func advanceCanvasStreamFormatImmediately(streamEpoch: UInt64, formatVersion: UInt64) {
        canvasSnapLock.lock()
        let refs = offMainCanvasRefs
        canvasSnapLock.unlock()
        for ref in refs {
            _ = ref.view?.configureStreamFormat(streamEpoch: streamEpoch, formatVersion: formatVersion)
        }
    }

    private func syncOffMainCanvasSnapshot() {
        let current = canvases.allObjects
        canvasSnapLock.lock()
        offMainCanvasRefs = current.map { WeakCanvasRef(view: $0) }
        canvasSnapLock.unlock()
    }

    private let eyeWorkspace = EyeWorkspace()

    func hasAvailableEyeDesktopSource() -> Bool {
        guard externalGlassesConnected, !phonePocketLocked, !isDesktopInputBlockedByLock,
              video.hasFirstFrame || vnc.hasFirstFrame else { return false }
        let phone = phoneScreen ?? UIScreen.main
        for canvas in canvases.allObjects {
            if let screen = canvas.window?.windowScene?.screen, screen !== phone,
               canvas.hasAvailableEyeDesktopFrame() {
                return true
            }
        }
        return false
    }

    func sampleDetachedEyeDesktop(into plane: EyePlane) {
        guard externalGlassesConnected, !phonePocketLocked, !isDesktopInputBlockedByLock,
              video.hasFirstFrame || vnc.hasFirstFrame else { return }
        let phone = phoneScreen ?? UIScreen.main
        let showKeys = desktopKeyboardVisible
        let point = showKeys ? hudCursorNorm : computeOverlayNorm(forDesktopNorm: normCursor)
        let touchingNow = userTouchingCursor || keyboardHasFocus
        let bottomNow = keyboardRightAligned
        let shiftedNow = keyboardShifted
        let screenRect = DesktopCornerKeyboardSpec.visibleDesktop(bottomKeyboard: bottomNow)
        let focusNow = currentGlassesFocusProgress()
        for canvas in canvases.allObjects {
            if let screen = canvas.window?.windowScene?.screen, screen !== phone {
                let didSample: Bool = canvas.withTransientEyeDesktopSource { cropped, tok, surfaceSeed, contentGen, zoomMilli in
                    let ext = cropped.extent
                    let key = EyePlane.SnapshotStateKey(
                        sourceToken: tok,
                        surfaceSeed: surfaceSeed,
                        contentGeneration: contentGen,
                        cropX: Int(ext.minX.rounded()),
                        cropY: Int(ext.minY.rounded()),
                        width: Int(ext.width.rounded()),
                        height: Int(ext.height.rounded()),
                        zoomMilli: zoomMilli,
                        cursorXPermille: Int((point.x * 1000.0).rounded()),
                        cursorYPermille: Int((point.y * 1000.0).rounded()),
                        touching: touchingNow,
                        keyboardVisible: showKeys,
                        keyboardBottom: bottomNow,
                        keyboardShifted: shiftedNow
                    )
                    plane.updateDetached(key: key, focusProgress: focusNow, sourceImage: cropped) { detached in
                        self.eyeWorkspace.render(
                            detached,
                            cursor: point,
                            touching: touchingNow,
                            keyboardVisible: showKeys,
                            bottom: bottomNow,
                            shifted: shiftedNow,
                            screen: screenRect
                        ) {
                            DesktopCornerKeyboardSpec.buildKeys(rightAligned: bottomNow, shifted: shiftedNow).map { key in
                                let fallback = key.id == "bksp" ? "⌫" : (key.id == "shf" ? "⇧" : " ")
                                return EyeWorkspace.Key(frame: key.normRect, legend: key.label.isEmpty ? fallback : key.label, accent: key.isAccent)
                            }
                        }
                    }
                    return true
                } ?? false
                if didSample { return }
            }
        }
    }

    func eyeDesktopImage() -> CIImage? {
        guard externalGlassesConnected, !phonePocketLocked, !isDesktopInputBlockedByLock,
              video.hasFirstFrame || vnc.hasFirstFrame else { return nil }
        let phone = phoneScreen ?? UIScreen.main
        for canvas in canvases.allObjects {
            if let screen = canvas.window?.windowScene?.screen, screen !== phone,
               let frame = canvas.eyeDesktopImage() {
                let showKeys = desktopKeyboardVisible
                let point = showKeys ? hudCursorNorm : computeOverlayNorm(forDesktopNorm:normCursor)
                return eyeWorkspace.render(frame, cursor:point, touching:userTouchingCursor || keyboardHasFocus,
                    keyboardVisible:showKeys, bottom:keyboardRightAligned, shifted:keyboardShifted,
                    screen:DesktopCornerKeyboardSpec.visibleDesktop(bottomKeyboard:keyboardRightAligned)) {
                        DesktopCornerKeyboardSpec.buildKeys(rightAligned:keyboardRightAligned,shifted:keyboardShifted).map { key in
                            let fallback = key.id == "bksp" ? "⌫" : (key.id == "shf" ? "⇧" : " ")
                            return EyeWorkspace.Key(frame:key.normRect,legend:key.label.isEmpty ? fallback : key.label,accent:key.isAccent)
                        }
                    }
            }
        }
        return nil
    }

    func endVoiceAndCaptureGestures() {
        dismissCapturePopoverIfNeeded()
        HoldDictation.shared.cancel()
        EyeCapture.shared.stop()
    }

    func showGlassesToast(_ text: String) {
        glassesToastClearWorkItem?.cancel()
        glassesToastText = text
        let work = DispatchWorkItem { [weak self] in
            self?.glassesToastText = ""
        }
        glassesToastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    func recoverSingleCanvas(_ view: DesktopCanvasUIView, forceFlush: Bool) {
        let gateSnap = atomicLockGateSnapshot()
        guard !gateSnap.locked else { return }
        if gateSnap.awaitingPostUnlockKeyframe {
            let authFmt = video.currentAuthoritativeStreamFormat()
            if authFmt.streamEpoch != 0 && authFmt.formatVersion != 0 {
                _ = view.configureStreamFormat(streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion)
            }
            let snap = video.currentCachedKeyframeSnapshot()
            guard video.hasFirstFrame,
                  snap.sample != nil,
                  (gateSnap.minEncodeEpoch == 0 || snap.serverEncodeEpoch >= gateSnap.minEncodeEpoch) else {
                if view.showImage && video.connected {
                    video.requestImmediateKeyframe()
                }
                return
            }
            let targetEp = authFmt.streamEpoch != 0 ? authFmt.streamEpoch : snap.streamEpoch
            let targetVer = authFmt.formatVersion != 0 ? authFmt.formatVersion : snap.formatVersion
            view.recoverVideoPresentationIfNeeded(
                streamEpoch: targetEp,
                formatVersion: targetVer,
                logicalSize: video.logicalSize,
                normCursor: normCursor,
                userTouching: userTouchingCursor || isKeyboardHoldingCursorFocus,
                cachedKeyframe: snap.sample,
                cachedEpoch: snap.streamEpoch,
                cachedFormatVer: snap.formatVersion,
                cachedServerEncodeEpoch: snap.serverEncodeEpoch,
                forceFlush: forceFlush
            )
            return
        }
        guard video.hasFirstFrame else { return }
        let snap = video.currentCachedKeyframeSnapshot()
        let authFmt = video.currentAuthoritativeStreamFormat()
        let targetEp = authFmt.streamEpoch != 0 ? authFmt.streamEpoch : snap.streamEpoch
        let targetVer = authFmt.formatVersion != 0 ? authFmt.formatVersion : snap.formatVersion
        view.recoverVideoPresentationIfNeeded(
            streamEpoch: targetEp,
            formatVersion: targetVer,
            logicalSize: video.logicalSize,
            normCursor: normCursor,
            userTouching: userTouchingCursor || isKeyboardHoldingCursorFocus,
            cachedKeyframe: snap.sample,
            cachedEpoch: snap.streamEpoch,
            cachedFormatVer: snap.formatVersion,
            cachedServerEncodeEpoch: snap.serverEncodeEpoch,
            forceFlush: forceFlush
        )
    }

    func registerCanvas(_ view: DesktopCanvasUIView) {
        let isNew = !canvases.contains(view)
        if isNew {
            view.onNeedVideoKeyframe = { [weak self] in
                self?.video.requestImmediateKeyframe()
            }
            view.onDecoderFailedNeedKeyframe = { [weak self] in
                self?.video.onCanvasDecoderFailedNeedKeyframe()
            }
            view.onVideoFrameEnqueuedForDisplay = { [weak self] pts, ep in
                self?.recordRenderedVideoFramePts(pts, streamEpoch: ep)
            }
            view.onPostUnlockKeyframeDisplayed = { [weak self] encEpoch in
                self?.confirmPostUnlockKeyframeDisplayed(serverEncodeEpoch: encEpoch)
            }
            view.onBoundsChanged = { [weak self] sz in
                guard let self = self, sz.width > 1, sz.height > 1 else { return }
                if abs(self.phoneCanvasBounds.width - sz.width) > 0.5 || abs(self.phoneCanvasBounds.height - sz.height) > 0.5 {
                    self.phoneCanvasBounds = sz
                    if self.desktopKeyboardVisible {
                        self.syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
                    }
                }
            }
            canvases.add(view)
            syncOffMainCanvasSnapshot()
        }
        let gateSnap = atomicLockGateSnapshot()
        if gateSnap.locked {
            view.clearVideoFrame()
            view.clearVncFrame()
            return
        }
        let authFmt = video.currentAuthoritativeStreamFormat()
        if authFmt.streamEpoch != 0 && authFmt.formatVersion != 0 {
            _ = view.configureStreamFormat(streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion)
        }
        if gateSnap.awaitingPostUnlockKeyframe {
            // Preserve `configureStreamFormat` while awaiting post-unlock keyframe so the first valid IDR decodes under the shield!
            view.clearVncFrame()
            recoverSingleCanvas(view, forceFlush: false)
        } else if video.hasFirstFrame {
            recoverSingleCanvas(view, forceFlush: false)
        } else if let img = vnc.latestDesktopImage {
            view.renderVncFrame(
                img,
                logicalSize: vnc.fbSize,
                normCursor: normCursor,
                userTouching: userTouchingCursor || isKeyboardHoldingCursorFocus
            )
        }
    }

    func onVideoLogicalSizeChanged(_ newSize: CGSize) {
        for canvas in canvases.allObjects {
            canvas.updateCursorState(
                normCursor: normCursor,
                logicalSize: newSize,
                userTouching: userTouchingCursor || isKeyboardHoldingCursorFocus
            )
        }
        if desktopKeyboardVisible {
            syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
        }
    }

    func onVideoFormatChanged(streamEpoch: UInt64, formatVersion: UInt64, logicalSize: CGSize) {
        for canvas in canvases.allObjects {
            canvas.onVideoFormatChanged(streamEpoch: streamEpoch, formatVersion: formatVersion, logicalSize: logicalSize)
        }
    }

    private func scheduleDelayedVncFallback(hosts: [String], username: String, password: String, logicalEpoch: UInt64) {
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        guard !password.isEmpty, !cleanHosts.isEmpty, isEpochActive(logicalEpoch) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingVncFallbackWorkItem = nil
            // CRITICAL (macOS 26 ScreensharingAgent): NEVER open a competing remote :5900 VNC viewer while :48021/:48020
            // are active and Screen Recording TCC is granted — disconnecting a second :5900 viewer triggers loginwindow re-lock!
            let needVncFallback = self.video.permissionNeeded || (!self.video.connected && !self.video.connecting)
            guard self.isEpochActive(logicalEpoch),
                  needVncFallback,
                  !self.video.hasFirstFrame,
                  !self.vnc.connected,
                  !self.vnc.connecting,
                  self.isAnySessionActive else { return }
            self.vnc.start(hosts: cleanHosts, username: username, password: password, logicalEpoch: logicalEpoch)
        }
        pendingVncFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.20, execute: work)
    }

    func startDesktopStreams(
        hosts: [String],
        voicePort: UInt16,
        secret: String,
        username: String,
        password: String,
        logicalEpoch: UInt64
    ) {
        guard isEpochActive(logicalEpoch) else { return }
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        lastKnownHosts = cleanHosts
        lastMacUser = username
        lastMacPassword = password
        vnc.errorMessage = ""
        touchReleaseWorkItem?.cancel()
        touchReleaseWorkItem = nil
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        userTouchingCursor = false
        closeFloatingKeyboardAndReleaseFocus()

        if IOSVoiceCodeParser.isValidVoicePort(voicePort) {
            let videoPortInt = Int(voicePort) + 1
            if IOSVoiceCodeParser.isValidVideoOrOtaPort(videoPortInt) {
                video.start(hosts: cleanHosts, port: UInt16(videoPortInt), secret: secret, logicalEpoch: logicalEpoch)
            }
        }
        if !password.isEmpty {
            scheduleDelayedVncFallback(hosts: cleanHosts, username: username, password: password, logicalEpoch: logicalEpoch)
        }
    }

    func onVoiceHandshakeSucceeded(
        host: String,
        voicePort: UInt16,
        macUser: String,
        macPass: String,
        logicalEpoch: UInt64,
        configGen: UInt64
    ) {
        guard isEpochActive(logicalEpoch), currentConfigGeneration() == configGen else { return }
        let cleanList = IOSVoiceCodeParser.sanitizeHostList([host] + lastKnownHosts, maxCount: 6)
        lastKnownHosts = cleanList
        lastMacUser = macUser
        lastMacPassword = macPass
        if let cleanHost = IOSVoiceCodeParser.sanitizeHostIp(host) {
            video.addDiscoveredHosts([cleanHost], logicalEpoch: logicalEpoch)
            if !macPass.isEmpty && !video.hasFirstFrame && !vnc.connected && !vnc.connecting {
                scheduleDelayedVncFallback(hosts: [cleanHost], username: macUser, password: macPass, logicalEpoch: logicalEpoch)
            }
        }
    }

    func updateDiscoveredMacIps(_ ips: [String], logicalEpoch: UInt64, configGen: UInt64) {
        guard currentConfigGeneration() == configGen else { return }
        let cleanIps = IOSVoiceCodeParser.sanitizeHostList(ips, maxCount: 6)
        guard !cleanIps.isEmpty else { return }
        lastKnownHosts = IOSVoiceCodeParser.sanitizeHostList(cleanIps + lastKnownHosts, maxCount: 6)
        if isEpochActive(logicalEpoch) {
            video.addDiscoveredHosts(cleanIps, logicalEpoch: logicalEpoch)
        }
    }

    func stopAllDesktopStreams(explicitEnd: Bool = false, reasonCode: String = "USER_BTN") {
        endVoiceAndCaptureGestures()
        touchReleaseWorkItem?.cancel()
        touchReleaseWorkItem = nil
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        userTouchingCursor = false
        cancelAllTrackpadInteractions(endActiveDrag: false)
        closeFloatingKeyboardAndReleaseFocus()
        resetMeasuredFps()
        resetLockGateStateOnSessionEnd()
        if explicitEnd {
            video.sendEndSessionAndStop(reasonCode: reasonCode)
        } else {
            video.stop()
        }
        vnc.stop()
    }

    @available(iOS 17.0, *)
    func fastDeliverHardwareVideoSampleOffMain(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool,
        streamEpoch: UInt64,
        formatVersion: UInt64
    ) {
        let gateSnap = atomicLockGateSnapshot()
        guard !gateSnap.locked && !gateSnap.awaitingPostUnlockKeyframe else { return }
        canvasSnapLock.lock()
        let refs = offMainCanvasRefs
        canvasSnapLock.unlock()
        for ref in refs {
            ref.view?.enqueueVideoSampleOffMain(
                sbuf,
                isKeyframe: isKeyframe,
                streamEpoch: streamEpoch,
                formatVersion: formatVersion
            )
        }
    }

    func deliverHardwareVideoSampleBuffer(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool,
        streamEpoch: UInt64,
        formatVersion: UInt64,
        serverEncodeEpoch: UInt64 = 0,
        logicalSize: CGSize,
        isFirstFrame: Bool
    ) {
        let gateSnap = atomicLockGateSnapshot()
        guard !gateSnap.locked else { return }
        if gateSnap.awaitingPostUnlockKeyframe {
            guard isKeyframe,
                  (gateSnap.minEncodeEpoch == 0 || serverEncodeEpoch >= gateSnap.minEncodeEpoch) else {
                video.requestImmediateKeyframe()
                return
            }
        }
        if isFirstFrame {
            pendingVncFallbackWorkItem?.cancel()
            pendingVncFallbackWorkItem = nil
            syncOffMainCanvasSnapshot()
            vnc.errorMessage = ""
            if vnc.connected || vnc.connecting {
                vnc.stop()
            }
        }
        let localActive = userTouchingCursor || isKeyboardHoldingCursorFocus
        let activeCanvases = canvases.allObjects
        if gateSnap.awaitingPostUnlockKeyframe && activeCanvases.isEmpty {
            video.requestImmediateKeyframe()
            return
        }
        for canvas in activeCanvases {
            canvas.enqueueVideoSampleBuffer(
                sbuf,
                isKeyframe: isKeyframe,
                streamEpoch: streamEpoch,
                formatVersion: formatVersion,
                serverEncodeEpoch: serverEncodeEpoch,
                logicalSize: logicalSize,
                normCursor: normCursor,
                userTouching: localActive
            )
        }
        if gateSnap.awaitingPostUnlockKeyframe &&
           !isOverlayDesktopVisible &&
           activeCanvases.contains(where: { !$0.isBackgroundSuspended }) {
            // Pure-black blind OLED trackpad mode (`!externalGlassesConnected && (phoneManualBlackout || phonePocketLocked)`):
            // phone canvas intentionally keeps `showImage == false` to preserve pure-black OLED, so confirm post-unlock
            // once the verified post-unlock IDR (`serverEncodeEpoch >= minEncodeEpoch`) arrives on a foreground canvas.
            confirmPostUnlockKeyframeDisplayed(serverEncodeEpoch: serverEncodeEpoch)
        }
    }

    func setPhoneAppBackgrounded(_ backgrounded: Bool) {
        let phoneScr = phoneScreen ?? UIScreen.main
        for canvas in canvases.allObjects {
            let isOnPhone = (canvas.window?.windowScene?.screen === phoneScr) || (canvas.window == nil)
            if isOnPhone {
                canvas.setPhoneBackgroundSuspended(backgrounded)
            }
        }
        if backgrounded {
            cancelAllTrackpadInteractions(endActiveDrag: true)
        } else if video.connected {
            video.requestImmediateKeyframe()
        }
    }

    func onHardwareVideoStopped() {
        resetMeasuredFps()
        for canvas in canvases.allObjects {
            canvas.clearVideoFrame()
        }
    }

    func onVideoPermissionNeeded(epoch: UInt64) {
        guard isEpochActive(epoch) else { return }
        if !lastMacPassword.isEmpty && !vnc.connected && !vnc.connecting && !lastKnownHosts.isEmpty {
            vnc.start(hosts: lastKnownHosts, username: lastMacUser, password: lastMacPassword, logicalEpoch: epoch)
        }
    }

    @Published var macReportedLocked: Bool = false
    @Published var awaitingUnlockedDesktopFrame: Bool = false

    var isCanvasDecodeBlockedByLock: Bool {
        let snap = atomicLockGateSnapshot()
        return macReportedLocked || snap.locked
    }

    var isDesktopInputBlockedByLock: Bool {
        let snap = atomicLockGateSnapshot()
        return macReportedLocked || awaitingUnlockedDesktopFrame || snap.locked || snap.awaitingPostUnlockKeyframe
    }

    func atomicLockGateSnapshot() -> (locked: Bool, awaitingPostUnlockKeyframe: Bool, minEncodeEpoch: UInt64) {
        lockGateLock.lock()
        let locked = voiceChannelLocked || videoChannelLocked
        let awaitingKf = awaitingPostUnlockKeyframeAtomic
        let minEp = minPostUnlockServerEncodeEpoch
        lockGateLock.unlock()
        return (locked, awaitingKf, minEp)
    }

    func latchManualMacLockForCurrentEpoch() {
        let ep = currentLogicalSessionEpoch()
        lockGateLock.lock()
        manualLockLatchedEpoch = ep
        lockGateLock.unlock()
    }

    func clearManualMacLockLatch() {
        lockGateLock.lock()
        manualLockLatchedEpoch = 0
        lockGateLock.unlock()
    }

    func isManualMacLockLatched(forEpoch epoch: UInt64) -> Bool {
        guard epoch != 0 else { return false }
        lockGateLock.lock()
        let latched = (manualLockLatchedEpoch == epoch)
        lockGateLock.unlock()
        return latched
    }

    private func resetLockGateStateOnSessionEnd() {
        lockGateLock.lock()
        voiceChannelLocked = false
        voiceHighestLockSeq = 0
        videoChannelLocked = false
        videoHighestLockSeq = 0
        effectiveLockEngagedAtomic = false
        awaitingPostUnlockKeyframeAtomic = false
        minPostUnlockServerEncodeEpoch = 0
        manualLockLatchedEpoch = 0
        lockGateLock.unlock()
        if Thread.isMainThread {
            if macReportedLocked { macReportedLocked = false }
            if awaitingUnlockedDesktopFrame { awaitingUnlockedDesktopFrame = false }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let snap = self.atomicLockGateSnapshot()
                if !snap.locked && self.macReportedLocked { self.macReportedLocked = false }
                if !snap.awaitingPostUnlockKeyframe && self.awaitingUnlockedDesktopFrame { self.awaitingUnlockedDesktopFrame = false }
            }
        }
    }

    func confirmPostUnlockKeyframeDisplayed(serverEncodeEpoch: UInt64) {
        lockGateLock.lock()
        let locked = voiceChannelLocked || videoChannelLocked
        let minEp = minPostUnlockServerEncodeEpoch
        guard !locked, (minEp == 0 || serverEncodeEpoch >= minEp) else {
            lockGateLock.unlock()
            return
        }
        awaitingPostUnlockKeyframeAtomic = false
        lockGateLock.unlock()
        if Thread.isMainThread {
            if awaitingUnlockedDesktopFrame {
                awaitingUnlockedDesktopFrame = false
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if !self.atomicLockGateSnapshot().awaitingPostUnlockKeyframe && self.awaitingUnlockedDesktopFrame {
                    self.awaitingUnlockedDesktopFrame = false
                }
            }
        }
    }

    func clearVoiceLockChannelOnDisconnect() {
        lockGateLock.lock()
        voiceChannelLocked = false
        voiceHighestLockSeq = 0
        let stillLocked = video.connected && videoChannelLocked
        effectiveLockEngagedAtomic = stillLocked
        lockGateLock.unlock()
        if !stillLocked && macReportedLocked {
            macReportedLocked = false
        }
    }

    private func reconcileDualChannelLockTransition(epoch: UInt64, minEncodeEpoch: UInt64) {
        guard isEpochActive(epoch) else { return }
        lockGateLock.lock()
        if !voice.connected { voiceChannelLocked = false }
        if !video.connected { videoChannelLocked = false }
        let effectiveLocked = (voice.connected && voiceChannelLocked) || (video.connected && videoChannelLocked)
        let newlyEnteredLock = effectiveLocked && !effectiveLockEngagedAtomic
        effectiveLockEngagedAtomic = effectiveLocked
        var minEpochAdvanced = false
        if minEncodeEpoch > minPostUnlockServerEncodeEpoch {
            minPostUnlockServerEncodeEpoch = minEncodeEpoch
            minEpochAdvanced = true
        }
        let targetMinEp = minPostUnlockServerEncodeEpoch
        if effectiveLocked {
            awaitingPostUnlockKeyframeAtomic = true
        }
        let awaitingKfNow = awaitingPostUnlockKeyframeAtomic
        lockGateLock.unlock()

        if effectiveLocked {
            endVoiceAndCaptureGestures()
            if !macReportedLocked { macReportedLocked = true }
            if !awaitingUnlockedDesktopFrame { awaitingUnlockedDesktopFrame = true }
            userTouchingCursor = false
            cancelAllTrackpadInteractions(endActiveDrag: true)
            closeFloatingKeyboardAndReleaseFocus()
            if newlyEnteredLock || minEpochAdvanced {
                video.purgeDecoderForMacLock(minNextServerEncodeEpoch: targetMinEp)
            }
            if newlyEnteredLock {
                // Execute canvas clear & auto-unlock strictly ONCE per unlocked -> locked transition!
                resetMeasuredFps()
                vnc.purgeFrameForMacLock()
                for canvas in canvases.allObjects {
                    canvas.clearVideoFrame()
                    canvas.clearVncFrame()
                }
                if !isManualMacLockLatched(forEpoch: epoch) {
                    if voice.connected {
                        voice.triggerEncryptedUnlock(force: false, userInitiated: false)
                    } else if !lastMacPassword.isEmpty && !vnc.connected && !vnc.connecting && !lastKnownHosts.isEmpty {
                        scheduleDelayedVncFallback(hosts: lastKnownHosts, username: lastMacUser, password: lastMacPassword, logicalEpoch: epoch)
                    }
                }
            }
        } else {
            if macReportedLocked { macReportedLocked = false }
            if awaitingUnlockedDesktopFrame != awaitingKfNow {
                awaitingUnlockedDesktopFrame = awaitingKfNow
            }
            video.markVideoUnlockedOnHubApproval(minNextServerEncodeEpoch: targetMinEp)
            if video.connected {
                video.requestImmediateKeyframe()
            }
        }
    }

    func onVoiceReportedMacLockState(_ locked: Bool, lockSeq: UInt64 = 0, epoch: UInt64) {
        guard isEpochActive(epoch) else { return }
        lockGateLock.lock()
        if lockSeq > 0 {
            if lockSeq < voiceHighestLockSeq {
                lockGateLock.unlock()
                return
            }
            voiceHighestLockSeq = lockSeq
            voiceChannelLocked = locked
        } else if locked || voiceHighestLockSeq == 0 {
            voiceChannelLocked = locked
        } else {
            lockGateLock.unlock()
            return
        }
        lockGateLock.unlock()
        reconcileDualChannelLockTransition(epoch: epoch, minEncodeEpoch: 0)
    }

    func onVideoReportedMacLockState(_ locked: Bool, lockSeq: UInt64 = 0, minEncodeEpoch: UInt64 = 0, epoch: UInt64) {
        guard isEpochActive(epoch) else { return }
        lockGateLock.lock()
        if lockSeq > 0 {
            if lockSeq < videoHighestLockSeq {
                lockGateLock.unlock()
                return
            }
            videoHighestLockSeq = lockSeq
            videoChannelLocked = locked
        } else if locked || videoHighestLockSeq == 0 {
            videoChannelLocked = locked
        } else {
            lockGateLock.unlock()
            return
        }
        lockGateLock.unlock()
        reconcileDualChannelLockTransition(epoch: epoch, minEncodeEpoch: minEncodeEpoch)
    }

    func deliverVncFrame(_ cgImg: CGImage, logicalSize: CGSize) {
        let gateSnap = atomicLockGateSnapshot()
        guard !gateSnap.locked, !video.hasFirstFrame else { return }
        if gateSnap.awaitingPostUnlockKeyframe && (video.connected || gateSnap.minEncodeEpoch > 0) {
            return
        }
        let localActive = userTouchingCursor || isKeyboardHoldingCursorFocus
        var displayedOnCanvasCount = 0
        for canvas in canvases.allObjects {
            if canvas.renderVncFrame(
                cgImg,
                logicalSize: logicalSize,
                normCursor: normCursor,
                userTouching: localActive
            ) {
                displayedOnCanvasCount += 1
            }
        }
        if gateSnap.awaitingPostUnlockKeyframe && displayedOnCanvasCount > 0 {
            confirmPostUnlockKeyframeDisplayed(serverEncodeEpoch: gateSnap.minEncodeEpoch)
        }
    }

    func onVncStopped() {
        for canvas in canvases.allObjects {
            canvas.clearVncFrame()
        }
    }

    private func computeOverlayNorm(forDesktopNorm desktopPt: CGPoint) -> CGPoint {
        let nx = max(0.0, min(1.0, desktopPt.x))
        let ny = max(0.0, min(1.0, desktopPt.y))
        if externalGlassesConnected {
            let z: CGFloat = desktopKeyboardVisible ? 1 : max(1.0, min(3.5, desktopZoomScale))
            if z > 1.001 {
                let ox = min(0.0, max(1.0 - z, 0.5 - nx * z))
                let oy = min(0.0, max(1.0 - z, 0.5 - ny * z))
                return CGPoint(x: max(0.0, min(1.0, ox + nx * z)), y: max(0.0, min(1.0, oy + ny * z)))
            }
            return CGPoint(x: nx, y: ny)
        }
        let b = (phoneCanvasBounds.width > 1 && phoneCanvasBounds.height > 1)
            ? phoneCanvasBounds
            : (phoneScreen?.bounds.size ?? UIScreen.main.bounds.size)
        let cr = phoneDisplayedContentRect(fallbackBounds: b)
        guard b.width > 1, b.height > 1, cr.width > 1, cr.height > 1 else {
            return CGPoint(x: nx, y: ny)
        }
        let vx = (cr.minX + nx * cr.width) / b.width
        let vy = (cr.minY + ny * cr.height) / b.height
        return CGPoint(x: max(0.0, min(1.0, vx)), y: max(0.0, min(1.0, vy)))
    }

    private func syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: Bool) {
        guard isOverlayDesktopVisible else {
            if keyboardHasFocus { keyboardHasFocus = false }
            return
        }
        if desktopKeyboardVisible && externalGlassesConnected {
            if keyboardHasFocus && !allowAcquiringFocus { return }
            let visible = DesktopCornerKeyboardSpec.visibleDesktop(bottomKeyboard:keyboardRightAligned)
            let point = computeOverlayNorm(forDesktopNorm:normCursor)
            hudCursorNorm = CGPoint(x:visible.minX + point.x * visible.width, y:visible.minY + point.y * visible.height)
            keyboardHasFocus = false
            return
        }
        let ovPt = computeOverlayNorm(forDesktopNorm: normCursor)
        let layout = activeKeyboardLayoutMode
        if desktopKeyboardVisible {
            if hudCursorNorm != ovPt {
                hudCursorNorm = ovPt
            }
            let inPanel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned, layout: layout).contains(ovPt)
            if inPanel {
                if allowAcquiringFocus && !keyboardHasFocus {
                    keyboardHasFocus = true
                }
            } else if keyboardHasFocus {
                keyboardHasFocus = false
            }
        } else {
            if keyboardHasFocus {
                keyboardHasFocus = false
            }
            let pill = DesktopCornerKeyboardSpec.miniToggleRectRight(layout: layout)
            let wasHover = pill.contains(hudCursorNorm)
            let nowHover = pill.contains(ovPt)
            if wasHover != nowHover {
                hudCursorNorm = ovPt
            }
        }
    }

    func closeFloatingKeyboardAndReleaseFocus() {
        let wasOpenOrFocused = desktopKeyboardVisible || keyboardHasFocus || keyboardShifted
        if desktopKeyboardVisible { desktopKeyboardVisible = false }
        if keyboardHasFocus { keyboardHasFocus = false }
        if keyboardShifted { keyboardShifted = false }
        if wasOpenOrFocused {
            let sz = activeLogicalSize
            for canvas in canvases.allObjects {
                if externalGlassesConnected { canvas.setViewportZoom(scale:desktopZoomScale) }
                canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: userTouchingCursor)
            }
        }
    }

    func onServerNormalizedCursor(normX: CGFloat, normY: CGFloat, epoch: UInt64) {
        guard isEpochActive(epoch), !userTouchingCursor, !isKeyboardHoldingCursorFocus else { return }
        normCursor = CGPoint(x: max(0.0, min(1.0, normX)), y: max(0.0, min(1.0, normY)))
        vnc.syncCursorFromNormalized(normCursor)
        syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
        let sz = activeLogicalSize
        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: false)
        }
    }

    func onVncServerCursor(x: CGFloat, y: CGFloat, fbSize: CGSize, epoch: UInt64) {
        guard isEpochActive(epoch), !video.hasFirstFrame, !userTouchingCursor, !isKeyboardHoldingCursorFocus else { return }
        let nx = max(0.0, min(1.0, x / max(1.0, fbSize.width)))
        let ny = max(0.0, min(1.0, y / max(1.0, fbSize.height)))
        normCursor = CGPoint(x: nx, y: ny)
        vnc.syncCursorFromNormalized(normCursor)
        syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: fbSize, userTouching: false)
        }
    }

    func markUserCursorTouchActive() {
        if !userTouchingCursor {
            userTouchingCursor = true
            video.sendTouchActive(true)
            let sz = activeLogicalSize
            for canvas in canvases.allObjects {
                canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: true)
            }
        }
        scheduleCursorTouchReleaseDebounce()
    }

    func onFingerGestureEnded() {
        if userTouchingCursor {
            scheduleCursorTouchReleaseDebounce()
        }
    }

    private func scheduleCursorTouchReleaseDebounce() {
        touchReleaseWorkItem?.cancel()
        let myEpoch = currentLogicalSessionEpoch()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.userTouchingCursor,
                  self.currentLogicalSessionEpoch() == myEpoch else { return }
            self.userTouchingCursor = false
            self.video.sendTouchActive(false)
            let keepLocalCursor = self.isKeyboardHoldingCursorFocus
            let sz = self.activeLogicalSize
            for canvas in self.canvases.allObjects {
                canvas.updateCursorState(normCursor: self.normCursor, logicalSize: sz, userTouching: keepLocalCursor)
            }
        }
        touchReleaseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func setPhoneSystemBarsHidden(_ hidden: Bool) {
        if hidePhoneSystemBars != hidden {
            hidePhoneSystemBars = hidden
        }
        phoneHostingController?.setNeedsStatusBarAppearanceUpdate()
        phoneHostingController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        phoneHostingController?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    func reapplyPhonePowerAndBrightnessPolicy() {
        if !didRegisterPowerStateObserver {
            didRegisterPowerStateObserver = true
            NotificationCenter.default.addObserver(
                forName: .NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                let low = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.isLowPowerModeEnabled = low
                if low && (self.isAnySessionActive || self.externalGlassesConnected) {
                    self.showGlassesToast("手机已开启低电量模式，系统可能在 30 秒后自动锁屏")
                }
                self.reapplyPhonePowerAndBrightnessPolicy()
            }
        }
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        if isAnySessionActive || externalGlassesConnected {
            UIApplication.shared.isIdleTimerDisabled = true
            if keepAwakePulseTimer == nil {
                let pulse = Timer(timeInterval: 12.0, repeats: true) { [weak self] _ in
                    guard let self = self else { return }
                    guard self.isAnySessionActive || self.externalGlassesConnected else { return }
                    if UIApplication.shared.applicationState == .active {
                        UIApplication.shared.isIdleTimerDisabled = false
                        UIApplication.shared.isIdleTimerDisabled = true
                    }
                }
                keepAwakePulseTimer = pulse
                RunLoop.main.add(pulse, forMode: .common)
            }
            if isLowPowerModeEnabled && !didWarnLowPowerModeInSession {
                didWarnLowPowerModeInSession = true
                showGlassesToast("低电量模式下 iPhone 可能强制 30 秒息屏，建议关闭低电量")
            }
        } else {
            keepAwakePulseTimer?.invalidate()
            keepAwakePulseTimer = nil
            didWarnLowPowerModeInSession = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if !isOverlayDesktopVisible && desktopKeyboardVisible {
            closeFloatingKeyboardAndReleaseFocus()
        }
        if shouldDimPhoneScreen {
            voice.dimPhoneScreenBrightness()
        } else {
            voice.restorePhoneScreenBrightnessOnly()
        }
        let hideBars = (voice.connected || video.connected || vnc.connected) && (phonePocketLocked || externalGlassesConnected || phoneManualBlackout)
        setPhoneSystemBarsHidden(hideBars)

        let audioPolicyKey = "\(phonePocketLocked)|\(phoneManualBlackout)|\(externalGlassesConnected)"
        if audioPolicyKey != lastSilentAudioPolicyKey {
            lastSilentAudioPolicyKey = audioPolicyKey
            voice.onSilentOrDisplayModeChanged()
        }
    }

    func markExternalGlassesAttached(screen: UIScreen) {
        pendingUnplugWorkItem?.cancel()
        pendingUnplugWorkItem = nil
        screen.overscanCompensation = .none
        let nw = Int(screen.nativeBounds.width.rounded())
        let nh = Int(screen.nativeBounds.height.rounded())
        externalResolutionLabel = (nw > 0 && nh > 0) ? "\(nw)×\(nh)" : ""
        hadVerifiedExternalGlassesInSession = true
        if !externalGlassesConnected {
            externalGlassesConnected = true
        }
        if desktopKeyboardVisible {
            syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
        }
        video.requestImmediateKeyframe()
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func scheduleGlassesUnplugCheck() {
        pendingUnplugWorkItem?.cancel()
        pendingUnplugWorkItem = nil
        // CRITICAL: Never arm an unplug disconnect check when no external glasses display was ever attached in this session!
        guard externalGlassesConnected || hadVerifiedExternalGlassesInSession else { return }
        let checkEpoch = currentLogicalSessionEpoch()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingUnplugWorkItem = nil
            guard (self.externalGlassesConnected || self.hadVerifiedExternalGlassesInSession),
                  self.currentLogicalSessionEpoch() == checkEpoch else { return }
            let stillHasExternalScene = UIApplication.shared.connectedScenes.contains { sc in
                guard let ws = sc as? UIWindowScene, sc.activationState != .unattached else { return false }
                let r = ws.session.role.rawValue
                return ws.session.role == .windowExternalDisplayNonInteractive ||
                       r.contains("ExternalDisplay") ||
                       (self.phoneScreen != nil && ws.screen !== self.phoneScreen)
            }
            if !stillHasExternalScene && UIScreen.screens.count <= 1 {
                self.handleGlassesUnplugged(expectedEpoch: checkEpoch)
            }
        }
        pendingUnplugWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    func handleGlassesUnplugged(expectedEpoch: UInt64? = nil) {
        guard externalGlassesConnected || hadVerifiedExternalGlassesInSession else { return }
        if let exp = expectedEpoch, currentLogicalSessionEpoch() != exp {
            return
        }
        endVoiceAndCaptureGestures()
        hadVerifiedExternalGlassesInSession = false
        externalGlassesConnected = false
        externalResolutionLabel = ""
        if isAnySessionActive {
            phonePocketLocked = false
            phoneManualBlackout = false
            // CRITICAL: Call `voice.userDisconnect` directly (DO NOT call `stopAllDesktopStreams()` first!)
            // so `:48021` sends `0x13 END_SESSION` before tearing down its socket, and report honest lock request status!
            voice.userDisconnect(reason: "", contextPrefix: "检测到头显拔出", reasonCode: "GLASSES_UNPLUG")
        }
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func routePointerDelta(rawDx: CGFloat, rawDy: CGFloat, surfaceWidth: CGFloat) {
        guard !isDesktopInputBlockedByLock else { return }
        let stepDist = hypot(rawDx, rawDy)
        guard stepDist > 0 else { return }

        markUserCursorTouchActive()
        let sz = activeLogicalSize
        let fw = max(1.0, sz.width)
        let fh = max(1.0, sz.height)
        let baseGain = (video.connected || vnc.connected)
            ? max(1.85, (fw / max(360.0, surfaceWidth)) * 0.55)
            : 1.85
        let accel = min(2.15, 1.0 + stepDist * 0.032)
        let dx = rawDx * baseGain * accel
        let dy = rawDy * baseGain * accel

        var nx = max(0.0, min(1.0, normCursor.x + dx / fw))
        var ny = max(0.0, min(1.0, normCursor.y + dy / fh))
        if desktopKeyboardVisible && externalGlassesConnected {
            // The HUD pointer can leave the scaled desktop without moving the
            // Mac mouse, panning the desktop or clicking through a key.
            let visible = DesktopCornerKeyboardSpec.visibleDesktop(bottomKeyboard:keyboardRightAligned)
            let pt = CGPoint(x:max(0,min(0.99999,hudCursorNorm.x + dx/fw)),
                             y:max(0,min(0.99999,hudCursorNorm.y + dy/fh)))
            hudCursorNorm = pt
            keyboardHasFocus = !visible.contains(pt)
            guard !keyboardHasFocus else { return }
            nx = (pt.x - visible.minX) / visible.width
            ny = (pt.y - visible.minY) / visible.height
            normCursor = CGPoint(x:nx,y:ny)
        } else {
            normCursor = CGPoint(x:nx,y:ny)
            syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus:true)
        }

        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: true)
        }

        // While the Floating Desktop Corner Keyboard holds focus, keep Mac window underneath undisturbed!
        if isKeyboardHoldingCursorFocus {
            return
        }

        if video.connected {
            video.sendPointerOp(op: 0, arg: 0, normX: nx, normY: ny)
        } else if vnc.connected {
            vnc.moveNormalized(nx: nx, ny: ny)
        } else if voice.connected {
            let ix = Int(dx.rounded())
            let iy = Int(dy.rounded())
            if ix != 0 || iy != 0 {
                voice.sendCommand("MOUSE_REL:\(ix),\(iy)", haptic: false)
            }
        }
    }

    func setDesktopZoom(scale: CGFloat) {
        if desktopKeyboardVisible && externalGlassesConnected { return }
        let clamped = max(1.0, min(3.5, scale))
        if abs(desktopZoomScale - clamped) > 0.004 {
            desktopZoomScale = clamped
        }
        for canvas in canvases.allObjects {
            canvas.setViewportZoom(scale: clamped)
        }
        if desktopKeyboardVisible || isOverlayDesktopVisible {
            syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: false)
        }
    }

    func phoneDisplayedContentRect(fallbackBounds: CGSize) -> CGRect {
        let phoneScr = phoneScreen ?? UIScreen.main
        for canvas in canvases.allObjects {
            let isOnPhone = (canvas.window?.windowScene?.screen === phoneScr) || (canvas.window == nil)
            if isOnPhone && canvas.enableHIDInput {
                let cr = canvas.currentDisplayedContentRect()
                if cr.width > 1 && cr.height > 1 { return cr }
            }
        }
        let sz = activeLogicalSize
        let fw = max(1.0, sz.width)
        let fh = max(1.0, sz.height)
        let sc = min(fallbackBounds.width / fw, fallbackBounds.height / fh)
        let dw = fw * sc
        let dh = fh * sc
        return CGRect(x: (fallbackBounds.width - dw) * 0.5, y: (fallbackBounds.height - dh) * 0.5, width: dw, height: dh)
    }

    func toggleDesktopKeyboard() {
        guard !isDesktopInputBlockedByLock else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        cancelAllTrackpadInteractions(endActiveDrag: true)
        if desktopKeyboardVisible {
            closeFloatingKeyboardAndReleaseFocus()
        } else {
            guard isOverlayDesktopVisible else { return }
            if externalGlassesConnected && glassesCornerMode {
                setGlassesCornerMode(false, animated: true)
            }
            desktopKeyboardVisible = true
            if externalGlassesConnected {
                let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned:keyboardRightAligned)
                hudCursorNorm = CGPoint(x:panel.midX,y:panel.midY)
                keyboardHasFocus = true
                for canvas in canvases.allObjects { canvas.setViewportZoom(scale:1) }
                return
            }
            let ovPt = computeOverlayNorm(forDesktopNorm: normCursor)
            hudCursorNorm = ovPt
            let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned, layout: activeKeyboardLayoutMode)
            keyboardHasFocus = panel.contains(ovPt)
        }
    }

    func executeCornerVirtualKey(_ key: CornerVirtualKey) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch key.action {
        case .vk(let code, let normalChar, let shiftedChar):
            let useShift = keyboardShifted
            routeKeyVk(code: code, shift: useShift, fallbackChar: useShift ? shiftedChar : normalChar)
            if keyboardShifted {
                keyboardShifted = false
            }
        case .special(let name, let keysym):
            routeKeySpecial(name, keysym: keysym)
        case .combo(let cb):
            routeKeyCombo(cb)
        case .toggleShift:
            keyboardShifted.toggle()
        case .switchCorner:
            keyboardRightAligned.toggle()
            let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned, layout: activeKeyboardLayoutMode)
            if externalGlassesConnected { hudCursorNorm = CGPoint(x:panel.midX,y:panel.midY) }
            keyboardHasFocus = panel.contains(hudCursorNorm)
        case .closeKeyboard:
            cancelAllTrackpadInteractions(endActiveDrag: true)
            closeFloatingKeyboardAndReleaseFocus()
        }
    }

    @discardableResult
    func handleDirectPhoneOverlayTap(atOverlayNorm tapOverlayPt: CGPoint) -> Bool {
        guard !isDesktopInputBlockedByLock, isOverlayDesktopVisible, (video.hasFirstFrame || vnc.hasFirstFrame) else { return false }
        let layout = activeKeyboardLayoutMode
        if desktopKeyboardVisible {
            let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned, layout: layout)
            if panel.contains(tapOverlayPt) {
                hudCursorNorm = tapOverlayPt
                keyboardHasFocus = true
                let keys = DesktopCornerKeyboardSpec.buildKeys(
                    rightAligned: keyboardRightAligned,
                    shifted: keyboardShifted,
                    layout: layout
                )
                if let hit = keys.first(where: { $0.normRect.contains(tapOverlayPt) }) {
                    executeCornerVirtualKey(hit)
                }
                return true
            }
            return false
        } else {
            let pill = DesktopCornerKeyboardSpec.miniToggleRectRight(layout: layout)
            if pill.contains(tapOverlayPt) {
                hudCursorNorm = tapOverlayPt
                toggleDesktopKeyboard()
                return true
            }
            return false
        }
    }

    @discardableResult
    func handleHudOverlayClickIfHit() -> Bool {
        // NEVER swallow `(0.95, 0.95)` Mac clicks when in blackout trackpad mode without AR glasses!
        guard !isDesktopInputBlockedByLock, isOverlayDesktopVisible, (video.hasFirstFrame || vnc.hasFirstFrame) else { return false }
        let layout = activeKeyboardLayoutMode
        if desktopKeyboardVisible {
            // Single authoritative coordinate (`hudCursorNorm`) shared 1:1 with `DesktopCornerKeyboardOverlay` rendering!
            let pt = hudCursorNorm
            let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned, layout: layout)
            if keyboardHasFocus && panel.contains(pt) {
                let keys = DesktopCornerKeyboardSpec.buildKeys(
                    rightAligned: keyboardRightAligned,
                    shifted: keyboardShifted,
                    layout: layout
                )
                if let hit = keys.first(where: { $0.normRect.contains(pt) }) {
                    executeCornerVirtualKey(hit)
                }
                return true
            }
            return false
        } else {
            let liveOvPt = computeOverlayNorm(forDesktopNorm: normCursor)
            let pill = DesktopCornerKeyboardSpec.miniToggleRectRight(layout: layout)
            if pill.contains(liveOvPt) {
                hudCursorNorm = liveOvPt
                toggleDesktopKeyboard()
                return true
            }
            return false
        }
    }

    func routeMouseClick(rightButton: Bool, atNormPoint: CGPoint? = nil) {
        guard !isDesktopInputBlockedByLock else { return }
        if let np = atNormPoint {
            normCursor = CGPoint(x: max(0.0, min(1.0, np.x)), y: max(0.0, min(1.0, np.y)))
            syncAuthoritativeKeyboardOverlayCoordinate(allowAcquiringFocus: true)
            let sz = activeLogicalSize
            for canvas in canvases.allObjects {
                canvas.updateCursorState(
                    normCursor: normCursor,
                    logicalSize: sz,
                    userTouching: userTouchingCursor || isKeyboardHoldingCursorFocus
                )
            }
        }
        if externalGlassesConnected && isKeyboardHoldingCursorFocus {
            if !rightButton { _ = handleHudOverlayClickIfHit() }
            return
        }
        // Intercept left-clicks on the Floating Desktop Corner Keyboard (or its visible corner launcher pill)!
        if !rightButton && handleHudOverlayClickIfHit() {
            return
        }
        if video.connected {
            UIImpactFeedbackGenerator(style: rightButton ? .medium : .light).impactOccurred()
            video.sendPointerOp(op: 1, arg: rightButton ? 2 : 1, normX: normCursor.x, normY: normCursor.y)
        } else if vnc.connected {
            vnc.click(buttonMask: rightButton ? 4 : 1, at: normCursor)
        } else if voice.connected {
            UIImpactFeedbackGenerator(style: rightButton ? .medium : .light).impactOccurred()
            voice.sendCommand(rightButton ? "MOUSE_CLICK:2" : "MOUSE_CLICK:1", haptic: false)
        }
    }

    func routeScroll(up: Bool) {
        guard !isDesktopInputBlockedByLock, !isKeyboardHoldingCursorFocus else { return }
        if video.connected {
            video.sendPointerOp(op: 2, arg: up ? 1 : 2, normX: normCursor.x, normY: normCursor.y)
        } else if vnc.connected {
            vnc.scroll(up: up)
        } else if voice.connected {
            voice.sendCommand(up ? "MOUSE_CLICK:4" : "MOUSE_CLICK:5", haptic: false)
        }
    }

    func routeMouseDragBegin() {
        guard !isDesktopInputBlockedByLock, !isKeyboardHoldingCursorFocus else { return }
        markUserCursorTouchActive()
        if video.connected {
            video.sendPointerOp(op: 3, arg: 1, normX: normCursor.x, normY: normCursor.y)
        } else if vnc.connected {
            vnc.setLeftDragActive(true)
        }
    }

    func routeMouseDragEnd() {
        if video.connected {
            video.sendPointerOp(op: 4, arg: 1, normX: normCursor.x, normY: normCursor.y)
        } else if vnc.connected {
            vnc.setLeftDragActive(false)
        }
    }

    func routePixelScroll(dyPx: Int16, dxPx: Int16) {
        guard !isDesktopInputBlockedByLock, !isKeyboardHoldingCursorFocus else { return }
        if video.connected {
            video.sendPixelScroll(dyPx: dyPx, dxPx: dxPx, normX: normCursor.x, normY: normCursor.y)
        } else {
            vncScrollAccumY += CGFloat(dyPx)
            while abs(vncScrollAccumY) >= 24.0 {
                let up = vncScrollAccumY > 0
                routeScroll(up: up)
                vncScrollAccumY -= up ? 24.0 : -24.0
            }
        }
    }

    @discardableResult
    func routeKeyText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        guard !isDesktopInputBlockedByLock else { return false }
        guard voice.connected || video.connected || vnc.connected else { return false }
        let chars = Array(text)
        var offset = 0
        while offset < chars.count {
            let end = min(offset + 96, chars.count)
            let chunk = String(chars[offset..<end])
            if voice.connected {
                voice.sendCommand("KEY_TEXT:" + chunk, haptic: false)
            } else if video.connected {
                video.sendKeyCommand("KEY_TEXT:" + chunk)
            } else if vnc.connected {
                vnc.sendText(chunk)
            }
            offset = end
        }
        return true
    }

    func routeKeySpecial(_ name: String, keysym: UInt32) {
        guard !isDesktopInputBlockedByLock else { return }
        if voice.connected {
            voice.sendCommand("KEY_SPECIAL:" + name, haptic: false)
        } else if video.connected {
            video.sendKeyCommand("KEY_SPECIAL:" + name)
        } else if vnc.connected {
            vnc.sendKeysym(keysym)
        }
    }

    func routeKeyVk(code: UInt16, shift: Bool, fallbackChar: String) {
        guard !isDesktopInputBlockedByLock else { return }
        let cmd = "KEY_VK:\(code):\(shift ? 1 : 0)"
        if video.connected {
            video.sendKeyCommand(cmd)
        } else if voice.connected {
            voice.sendCommand(cmd, haptic: false)
        } else if vnc.connected, let scalar = fallbackChar.unicodeScalars.first {
            vnc.sendKeysym(UInt32(scalar.value), withShift: false)
        }
    }

    func routeKeyCombo(_ combo: String) {
        guard !isDesktopInputBlockedByLock else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if video.connected {
            video.sendKeyCommand("KEY_COMBO:" + combo)
        } else if voice.connected {
            voice.sendCommand("KEY_COMBO:" + combo, haptic: false)
        } else if vnc.connected {
            vnc.sendCommandCombo(combo)
        }
    }

    var fallbackCandidateHosts: [String] {
        return lastKnownHosts
    }
}

private struct GlassesCornerFocusLayoutModifier: ViewModifier {
    @ObservedObject var hub: SharedVoiceDesktopHub

    func body(content: Content) -> some View {
        let animating = hub.isGlassesFocusTransitioning
        // Always wrap `content` in a single TimelineView (paused at t=1.0 when settled in Focus mode)
        // so toggling Corner <-> Focus NEVER changes structural SwiftUI view identity or recreates DesktopCanvasUIView!
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !animating)) { context in
            let _ = hub.glassesFocusAnimTick
            let t: CGFloat = animating
                ? hub.currentGlassesFocusProgress(at: context.date.timeIntervalSinceReferenceDate)
                : (hub.glassesCornerMode ? 0.0 : 1.0)
            let scale = 0.30 + 0.70 * t
            content
                .scaleEffect(scale, anchor: .topTrailing)
                .offset(x: -38.0 * (1.0 - t), y: 32.0 * (1.0 - t))
                .opacity(Double(0.94 + 0.06 * t))
        }
    }
}

struct ExternalGlassesDesktopView: View {
    @ObservedObject var hub: SharedVoiceDesktopHub
    @ObservedObject var voice: IOSDuplexAudioEngine
    @ObservedObject var video: IOSHardwareVideoEngine
    @ObservedObject var vnc: IOSBuiltinVncEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea(.all)
            DesktopCanvasRepresentable(
                hub: hub,
                fillFullScreen: true,
                showImage: !hub.isCanvasDecodeBlockedByLock,
                enableHIDInput: false
            )
            .scaleEffect(hub.desktopKeyboardVisible ? DesktopCornerKeyboardSpec.videoScale : 1,
                         anchor:hub.keyboardRightAligned ? .top : .bottom)
            .ignoresSafeArea(.all)
            .modifier(GlassesCornerFocusLayoutModifier(hub: hub))

            if (video.hasFirstFrame || vnc.hasFirstFrame) && !hub.isDesktopInputBlockedByLock {
                DesktopCornerKeyboardOverlay(hub: hub)
                    .ignoresSafeArea(.all)
            }

            if hub.isDesktopInputBlockedByLock || (!video.hasFirstFrame && !vnc.hasFirstFrame) {
                Color.black.ignoresSafeArea(.all)
                if hub.macReportedLocked {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            SpatialGlyph(kind: .padlockClosed, size: 22, color: .orange)
                            Text("工位 Mac 已锁屏 · 已暂停输入防误触")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.orange)
                        }
                        Text(!voice.feishuStatusMessage.isEmpty
                             ? voice.feishuStatusMessage
                             : (hub.isManualMacLockLatched(forEpoch: hub.currentLogicalSessionEpoch())
                                ? "已按手动锁屏保持锁定，请在手机端点击解锁后再操作"
                                : "正在自动验证解锁并等待全新桌面关键帧..."))
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.80))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if hub.awaitingUnlockedDesktopFrame {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles.tv")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.cyan)
                            Text("电脑已解锁 · 正在加载最新桌面画面...")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.cyan)
                        }
                        Text("收到解锁后首帧新画面后将自动恢复鼠标与键盘控制")
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if video.permissionNeeded {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "display")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.orange)
                            Text("请在 Mac 开启「系统屏幕录制」超清投屏权限")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.orange)
                        }
                        Text("在电脑端 ARMux 右上角菜单选择「开启录屏与系统录音权限」后即可同网/跨网高清直连")
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if !voice.feishuStatusMessage.isEmpty {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            SpatialGlyph(kind: .padlockClosed, size: 22, color: .orange)
                            Text("电脑锁屏解锁 / 投屏状态")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.orange)
                        }
                        Text(voice.feishuStatusMessage)
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.80))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if voice.connected && (!video.connected || video.connecting || video.decoderStalled) && video.hadSessionFrameOnce {
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.cyan)
                            Text("语音在线 · 桌面重连中")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundColor(.cyan)
                        }
                        Text("全双工语音保持在线，正在恢复高清桌面视频传输...")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.68))
                    }
                } else if video.connecting || vnc.connecting || voice.connecting {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            ArmuxBrandIcon(size: 30)
                            Text("ARMux 正在建立硬件极速投屏...")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        }
                        Text("连接成功后将自动以 100% 电脑原生视野铺满头显")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.65))
                    }
                } else if voice.connected || video.connected {
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            SpatialGlyph(kind: .padlockOpen, size: 23, color: Color(red: 0.43, green: 0.91, blue: 0.72))
                            Text("正在自动解锁工位 Mac 桌面...")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        }
                        Text("解锁完成后将立即呈现全屏桌面（若未填写开机密码请在手机端补充）")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.68))
                    }
                } else if !vnc.errorMessage.isEmpty {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.orange)
                            Text("暂未接通电脑桌面画面")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.orange)
                        }
                        Text(vnc.errorMessage)
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            ArmuxBrandIcon(size: 30)
                            Text("ARMux 独立双屏头显已就绪")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        }
                        Text("请在手机端点击「一键连接」· 开启揣兜模式后头显画面保持常亮")
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.68))
                    }
                }
            }

            if !hub.isDesktopInputBlockedByLock { CaptureIndicator() }

            if !hub.glassesToastText.isEmpty || video.axPermissionNeeded || (video.hasFirstFrame && video.decoderStalled) {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: !hub.glassesToastText.isEmpty
                              ? (hub.glassesToastText.contains("静音") ? "mic.slash" : "waveform")
                              : "exclamationmark.triangle")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(!hub.glassesToastText.isEmpty
                             ? hub.glassesToastText
                             : (video.axPermissionNeeded
                                ? "电脑未开启「辅助功能」权限，暂无法触控与语音唤醒"
                                : "桌面视频恢复关键帧中..."))
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(!hub.glassesToastText.isEmpty ? Color(red: 0.43, green: 0.91, blue: 0.72) : .orange)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.76)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                    .padding(.top, 20)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea(.all)
    }
}

final class PhoneHostingController<Content: View>: UIHostingController<Content> {
    override var prefersHomeIndicatorAutoHidden: Bool {
        return SharedVoiceDesktopHub.shared.hidePhoneSystemBars
    }

    override var prefersStatusBarHidden: Bool {
        return SharedVoiceDesktopHub.shared.hidePhoneSystemBars
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return SharedVoiceDesktopHub.shared.hidePhoneSystemBars ? .all : []
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }
}

final class ExternalDisplayWindowRegistry {
    static let shared = ExternalDisplayWindowRegistry()
    private var windowsBySessionId: [String: UIWindow] = [:]

    @discardableResult
    func attach(windowScene: UIWindowScene) -> UIWindow {
        let sid = windowScene.session.persistentIdentifier
        let extScreen = windowScene.screen
        extScreen.overscanCompensation = .none

        if let existing = windowsBySessionId[sid] {
            existing.frame = extScreen.bounds
            existing.isHidden = false
            DispatchQueue.main.async {
                SharedVoiceDesktopHub.shared.markExternalGlassesAttached(screen: extScreen)
            }
            return existing
        }

        let root = ExternalGlassesDesktopView(
            hub: SharedVoiceDesktopHub.shared,
            voice: SharedVoiceDesktopHub.shared.voice,
            video: SharedVoiceDesktopHub.shared.video,
            vnc: SharedVoiceDesktopHub.shared.vnc
        ).ignoresSafeArea(.all)
        let hostVC = UIHostingController(rootView: root)
        hostVC.view.backgroundColor = .black
        hostVC.additionalSafeAreaInsets = .zero
        hostVC.view.insetsLayoutMarginsFromSafeArea = false
        if #available(iOS 16.4, *) {
            hostVC.safeAreaRegions = []
        }

        let win = UIWindow(windowScene: windowScene)
        win.frame = extScreen.bounds
        win.backgroundColor = .black
        win.rootViewController = hostVC
        win.isHidden = false
        windowsBySessionId[sid] = win

        DispatchQueue.main.async {
            SharedVoiceDesktopHub.shared.markExternalGlassesAttached(screen: extScreen)
        }
        return win
    }

    func detach(session: UISceneSession) {
        let sid = session.persistentIdentifier
        if let win = windowsBySessionId.removeValue(forKey: sid) {
            win.isHidden = true
            win.rootViewController = nil
        }
        if windowsBySessionId.isEmpty {
            SharedVoiceDesktopHub.shared.scheduleGlassesUnplugCheck()
        }
    }

    func reconcileConnectedScenes() {
        for sc in UIApplication.shared.connectedScenes {
            guard let ws = sc as? UIWindowScene, sc.activationState != .unattached else { continue }
            let roleRaw = ws.session.role.rawValue
            let isExtRole = ws.session.role == .windowExternalDisplayNonInteractive ||
                            roleRaw == "UIWindowSceneSessionRoleExternalDisplay" ||
                            roleRaw.contains("ExternalDisplay")
            let isSecondaryScreen = (SharedVoiceDesktopHub.shared.phoneScreen != nil && ws.screen !== SharedVoiceDesktopHub.shared.phoneScreen)
            if isExtRole || isSecondaryScreen {
                _ = attach(windowScene: ws)
            }
        }
    }
}

@objc(PhoneSceneDelegate)
final class PhoneSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let winScene = scene as? UIWindowScene else { return }
        SharedVoiceDesktopHub.shared.phoneScreen = winScene.screen

        let hostVC = PhoneHostingController(rootView: PocketHUDVoiceRootView())
        hostVC.view.backgroundColor = .black
        SharedVoiceDesktopHub.shared.phoneHostingController = hostVC

        let win = UIWindow(windowScene: winScene)
        win.frame = winScene.screen.bounds
        win.backgroundColor = .black
        win.rootViewController = hostVC
        win.makeKeyAndVisible()
        self.window = win

        if let url = connectionOptions.urlContexts.first?.url {
            DispatchQueue.main.async {
                SharedVoiceDesktopHub.shared.incomingDeepLink = url.absoluteString
            }
        }
        DispatchQueue.main.async {
            ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        if let url = URLContexts.first?.url {
            DispatchQueue.main.async {
                SharedVoiceDesktopHub.shared.incomingDeepLink = url.absoluteString
            }
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        SharedVoiceDesktopHub.shared.setPhoneAppBackgrounded(false)
        SharedVoiceDesktopHub.shared.voice.onAppDidBecomeActive()
        ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        HoldDictation.shared.cancel()
        if EyeCapture.shared.phase != .requesting { EyeCapture.shared.foregroundLost() }
        // Restore phone screen brightness immediately when switching apps / pulling Control Center!
        SharedVoiceDesktopHub.shared.voice.restorePhoneScreenBrightnessOnly()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        SharedVoiceDesktopHub.shared.setPhoneAppBackgrounded(false)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        EyeCapture.shared.foregroundLost()
        SharedVoiceDesktopHub.shared.setPhoneAppBackgrounded(true)
        SharedVoiceDesktopHub.shared.voice.restorePhoneScreenBrightnessOnly()
    }
}

@objc(ExternalGlassesSceneDelegate)
final class ExternalGlassesSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let winScene = scene as? UIWindowScene else { return }
        self.window = ExternalDisplayWindowRegistry.shared.attach(windowScene: winScene)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
        let sess = scene.session
        DispatchQueue.main.async {
            ExternalDisplayWindowRegistry.shared.detach(session: sess)
        }
    }
}

@main
@objc(ExternalDisplayAppDelegate)
final class ExternalDisplayAppDelegate: UIResponder, UIApplicationDelegate {
    static func main() {
        _ = UIApplicationMain(
            CommandLine.argc,
            CommandLine.unsafeArgv,
            nil,
            NSStringFromClass(ExternalDisplayAppDelegate.self)
        )
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationCenter.default.addObserver(
            forName: UIScreen.didConnectNotification,
            object: nil,
            queue: .main
        ) { _ in
            ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
        }
        NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { _ in
            SharedVoiceDesktopHub.shared.scheduleGlassesUnplugCheck()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            SharedVoiceDesktopHub.shared.voice.restorePhoneScreenBrightness()
        }
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        SharedVoiceDesktopHub.shared.voice.restorePhoneScreenBrightness()
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let roleRaw = connectingSceneSession.role.rawValue
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive ||
           roleRaw == "UIWindowSceneSessionRoleExternalDisplay" ||
           roleRaw.contains("ExternalDisplay") {
            let cfg = UISceneConfiguration(name: "ExternalGlassesHUD", sessionRole: connectingSceneSession.role)
            cfg.delegateClass = ExternalGlassesSceneDelegate.self
            return cfg
        }
        let cfg = UISceneConfiguration(name: "DefaultPhoneConfiguration", sessionRole: connectingSceneSession.role)
        cfg.delegateClass = PhoneSceneDelegate.self
        return cfg
    }
}

// MARK: - Verified Speed-Probed SideStore OTA (`GitHub ⇄ Configured Verified Domestic Mirror` + Paired Mac HMAC Intranet Check, v1.7.4)

private final class BoundedRangeProbeDelegate: NSObject, URLSessionDataDelegate {
    struct ProbeResult {
        let ok: Bool
        let statusCode: Int
        let ttfbSec: Double
        let throughputBps: Double
        let totalObjectSize: Int64
    }

    private let expectedSize: Int64
    private let maxProbeBytes: Int
    private let allowHttpScheme: Bool
    private let onFinish: (ProbeResult) -> Void

    private let lock = NSLock()
    private let startTime: CFAbsoluteTime
    private var ttfbSec: Double = 0
    private var statusCode: Int = 0
    private var resolvedTotalSize: Int64 = 0
    private var receivedBytes: Int = 0
    private var headerPrefix = Data()
    private var satisfiedEarlyCancel = false
    private var rejected = false
    private var completed = false

    init(
        expectedSize: Int64,
        maxProbeBytes: Int = 65_536,
        allowHttpScheme: Bool = false,
        onFinish: @escaping (ProbeResult) -> Void
    ) {
        self.expectedSize = expectedSize
        self.maxProbeBytes = maxProbeBytes
        self.allowHttpScheme = allowHttpScheme
        self.onFinish = onFinish
        self.startTime = CFAbsoluteTimeGetCurrent()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextUrl = request.url, let scheme = nextUrl.scheme?.lowercased() else {
            completionHandler(nil)
            return
        }
        if scheme == "https" || (allowHttpScheme && scheme == "http") {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            rejected = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let code = http.statusCode
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/html") || contentType.contains("application/xhtml") {
            lock.lock()
            statusCode = code
            rejected = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        var totalLen: Int64 = 0
        if code == 206 {
            // Validate `Content-Range: bytes 0-<end>/<total>`
            let cr = (http.value(forHTTPHeaderField: "Content-Range") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard cr.lowercased().hasPrefix("bytes 0-"),
                  let slashIdx = cr.firstIndex(of: "/") else {
                lock.lock()
                statusCode = code
                rejected = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            let totalPart = String(cr[cr.index(after: slashIdx)...]).trimmingCharacters(in: .whitespaces)
            if totalPart != "*", let parsedTotal = Int64(totalPart) {
                totalLen = parsedTotal
            }
            if totalLen <= 400_000 || (expectedSize > 0 && totalLen != expectedSize) {
                lock.lock()
                statusCode = code
                rejected = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        } else if code == 200 {
            if let clStr = http.value(forHTTPHeaderField: "Content-Length"),
               let cl = Int64(clStr.trimmingCharacters(in: .whitespaces)) {
                totalLen = cl
                if cl <= 400_000 || (expectedSize > 0 && cl != expectedSize) {
                    lock.lock()
                    statusCode = code
                    rejected = true
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
            }
        } else {
            lock.lock()
            statusCode = code
            rejected = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        lock.lock()
        statusCode = code
        ttfbSec = max(0.001, now - startTime)
        resolvedTotalSize = totalLen
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var shouldCancelSuccess = false
        var shouldCancelReject = false
        lock.lock()
        if !rejected && !completed {
            if headerPrefix.count < 4 {
                let needed = min(4 - headerPrefix.count, data.count)
                headerPrefix.append(data.prefix(needed))
                if headerPrefix.count == 4 {
                    let magic = [UInt8](headerPrefix)
                    if magic != [0x50, 0x4B, 0x03, 0x04] {
                        rejected = true
                        shouldCancelReject = true
                    }
                }
            }
            receivedBytes += data.count
            if !rejected && receivedBytes >= maxProbeBytes {
                satisfiedEarlyCancel = true
                shouldCancelSuccess = true
            }
        }
        lock.unlock()

        if shouldCancelReject || shouldCancelSuccess {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        let wasRejected = rejected
        let wasEarlySatisfied = satisfiedEarlyCancel
        let rxBytes = receivedBytes
        let code = statusCode
        let magicOk = (headerPrefix.count == 4 && [UInt8](headerPrefix) == [0x50, 0x4B, 0x03, 0x04])
        let firstByteSec = ttfbSec
        let totalObj = resolvedTotalSize
        lock.unlock()

        session.finishTasksAndInvalidate()
        let elapsed = max(0.005, CFAbsoluteTimeGetCurrent() - startTime)
        let ok = !wasRejected && magicOk && rxBytes >= min(16_384, maxProbeBytes) && (error == nil || wasEarlySatisfied)
        let bps = ok ? (Double(rxBytes) / elapsed) : 0
        onFinish(ProbeResult(
            ok: ok,
            statusCode: code,
            ttfbSec: firstByteSec,
            throughputBps: bps,
            totalObjectSize: totalObj
        ))
    }
}

final class IOSGitHubUpdater: ObservableObject {
    struct ReleaseAssetSnapshot: Equatable {
        let version: String
        let buildNumber: Int
        let expectedSize: Int64
        let expectedSha256: String
        let officialIpaUrl: String
        let domesticMirrorIpaUrl: String
        let macIntranetIpaUrl: String
        let releasePageUrl: String
    }

    enum RouteSourceKind: String {
        case officialGitHub
        case verifiedDomesticMirror
        case pairedMacIntranet
    }

    private struct CachedRouteDecision {
        let version: String
        let sha256: String
        let kind: RouteSourceKind
        let url: String
        let officialBps: Double
        let mirrorBps: Double
        let decidedAt: CFAbsoluteTime
        let pairingEpoch: UInt64
        let updateEpoch: UInt64
    }

    static let fallbackVersion = "1.8.6"
    static let fallbackBuildNumber: Int = 10806900
    static let sideStoreDirectIpaAssetName = "com.pockethud.voice.ios.ipa"

    /// Official verified first-party CNB domestic release mirror (`https://cnb.cool/xinna2001/armux`),
    /// synced atomically by `publish-voice-release` with identical SHA-256 verification.
    /// Policy: Prefer Official GitHub whenever GitHub is healthy (`>= 100 KB/s`, `TTFB <= 2.8s`);
    /// automatically fall back to CNB Domestic Mirror when GitHub fails, times out, or stalls!
    static let configuredDomesticMirrorBaseUrl: String = "https://cnb.cool/xinna2001/armux/-/releases/download"
    static let configuredDomesticMirrorWebBaseUrl: String = "https://cnb.cool/xinna2001/armux/-"

    static func selectPreferredRouteKind(
        ghOk: Bool,
        ghBps: Double,
        ghTtfbSec: Double,
        canProbeMirror: Bool,
        mirrorOk: Bool,
        mirrorBps: Double,
        sizesConsistent: Bool,
        canProbeMac: Bool,
        macOk: Bool
    ) -> RouteSourceKind {
        let ghHealthy = ghOk && ghBps >= 100_000.0 && ghTtfbSec <= 2.8
        if ghHealthy {
            return .officialGitHub
        }
        if canProbeMirror && mirrorOk && sizesConsistent &&
            (!ghOk || mirrorBps > max(ghBps * 1.25, 100_000.0)) {
            return .verifiedDomesticMirror
        }
        if ghOk {
            return .officialGitHub
        }
        if canProbeMac && macOk {
            return .pairedMacIntranet
        }
        return .officialGitHub
    }

    static let currentVersion: String = {
        if let disp = Bundle.main.infoDictionary?["ARMuxDisplayVersion"] as? String,
           !disp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return disp.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return fallbackVersion
    }()

    static let currentBuildNumber: Int = {
        if let bStr = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           let parsed = Int(bStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            return parsed
        }
        return fallbackBuildNumber
    }()

    static let displayVersion: String = {
        return currentVersion
    }()

    static var defaultSourceStatusDescription: String {
        let mirrorBase = configuredDomesticMirrorBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        return mirrorBase.isEmpty
            ? "当前使用 GitHub 官方源（国内镜像未配置）"
            : "优先 GitHub 官方源（不通或过慢自动切 CNB 国内镜像）"
    }

    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var ipaDownloadUrl = ""
    @Published var releaseUrl = "https://github.com/xinna2001/armux/releases"
    @Published var manualCheckFeedback = ""
    @Published var isDownloadingUpdate = false
    @Published var downloadProgressText = ""
    @Published var sourceStatusText: String = IOSGitHubUpdater.defaultSourceStatusDescription

    private let updaterLock = NSLock()
    private var checkGeneration: UInt64 = 1
    private var updateEpoch: UInt64 = 1
    private var activeSnapshot: ReleaseAssetSnapshot? = nil
    private var httpsVerifiedVersion: String = ""
    private var httpsVerifiedSha256: String = ""
    private var httpsVerifiedSize: Int64 = 0
    private var cachedRouteDecision: CachedRouteDecision? = nil

    init() {
        SharedVoiceDesktopHub.shared.activeUpdater = self
    }

    func invalidatePairedMacCache() {
        updaterLock.lock()
        checkGeneration &+= 1
        updateEpoch &+= 1
        cachedRouteDecision = nil
        if let snap = activeSnapshot, !snap.macIntranetIpaUrl.isEmpty {
            activeSnapshot = ReleaseAssetSnapshot(
                version: snap.version,
                buildNumber: snap.buildNumber,
                expectedSize: snap.expectedSize,
                expectedSha256: snap.expectedSha256,
                officialIpaUrl: snap.officialIpaUrl,
                domesticMirrorIpaUrl: snap.domesticMirrorIpaUrl,
                macIntranetIpaUrl: "",
                releasePageUrl: snap.releasePageUrl
            )
        }
        updaterLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.isDownloadingUpdate = false
            self?.downloadProgressText = ""
            self?.sourceStatusText = Self.defaultSourceStatusDescription
        }
    }

    /// Strict semver comparator ranking `X.Y.Z > X.Y.Z-rcN > X.Y.Z-betaN > X.Y.Z-alphaN`!
    static func compareSemver(_ a: String, _ b: String) -> Int {
        func parseSemver(_ raw: String) -> (nums: [Int], stageRank: Int, stageNum: Int, suffix: String) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.lowercased().hasPrefix("voice-v") {
                s = String(s.dropFirst("voice-v".count))
            } else if s.lowercased().hasPrefix("oice-v") {
                s = String(s.dropFirst("oice-v".count))
            } else if s.lowercased().hasPrefix("v"), let second = s.dropFirst().first, second.isNumber {
                s = String(s.dropFirst())
            }
            let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let coreStr = String(parts.first ?? "")
            let nums = coreStr.split(separator: ".").map { Int($0) ?? 0 }
            guard parts.count == 2 else {
                return (nums, 4, 0, "")
            }
            let pre = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if pre.isEmpty {
                return (nums, 4, 0, "")
            }
            let digitsStr = String(pre.filter { $0.isASCII && $0.isNumber })
            let stageNum = Int(digitsStr) ?? 0
            if pre.hasPrefix("rc") {
                return (nums, 3, stageNum, pre)
            } else if pre.hasPrefix("beta") {
                return (nums, 2, stageNum, pre)
            } else if pre.hasPrefix("alpha") {
                return (nums, 1, stageNum, pre)
            }
            return (nums, 0, stageNum, pre)
        }

        let pa = parseSemver(a)
        let pb = parseSemver(b)
        let n = max(pa.nums.count, pb.nums.count)
        for i in 0..<n {
            let va = i < pa.nums.count ? pa.nums[i] : 0
            let vb = i < pb.nums.count ? pb.nums[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        if pa.stageRank != pb.stageRank {
            return pa.stageRank > pb.stageRank ? 1 : -1
        }
        if pa.stageNum != pb.stageNum {
            return pa.stageNum > pb.stageNum ? 1 : -1
        }
        if pa.suffix == pb.suffix { return 0 }
        return pa.suffix > pb.suffix ? 1 : -1
    }

    private static func isStrictStableTripleVersion(_ ver: String) -> Bool {
        let trimmed = ver.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rx = try? NSRegularExpression(pattern: #"^\d+\.\d+\.\d+$"#) else { return false }
        let ns = trimmed as NSString
        return rx.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Strictly extracts the 64-hex SHA-256 ONLY for `ARMux-Safe-<exactVersion>-ios-arm64.ipa`
    /// (NEVER falls back to a wildcard version that could scrape another release's digest!).
    private static func extractSha256FromText(_ text: String, exactVersion: String) -> String {
        let cleanVer = exactVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanVer.isEmpty else { return "" }
        let esc = NSRegularExpression.escapedPattern(for: cleanVer)
        let pat = "([0-9a-fA-F]{64})\\s+ARMux-Safe-\(esc)-ios-arm64\\.ipa(?![0-9A-Za-z._-])"
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let rx = try? NSRegularExpression(pattern: pat),
           let m = rx.firstMatch(in: text, options: [], range: full),
           m.numberOfRanges >= 2 {
            return ns.substring(with: m.range(at: 1)).lowercased()
        }
        return ""
    }

    private static func buildConfiguredDomesticMirrorIpaUrl(version: String) -> String {
        let base = configuredDomesticMirrorBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base.lowercased().hasPrefix("https://") else { return "" }
        let tag = "voice-v\(version)"
        // SideStore's `sidestore://install?url=...` derives expected `context.bundleIdentifier` from
        // `url.deletingPathExtension().lastPathComponent` when `Verify App Bundle IDs` is enabled (default ON).
        // Serving byte-identical `com.pockethud.voice.ios.ipa` makes SideStore verify & install seamlessly!
        let asset = "com.pockethud.voice.ios.ipa"
        if base.contains("{version}") || base.contains("{tag}") {
            return base
                .replacingOccurrences(of: "{version}", with: version)
                .replacingOccurrences(of: "{tag}", with: tag)
        }
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        return "\(trimmedBase)/\(tag)/\(asset)"
    }

    /// Collects strictly paired canonical Mac IPv4 endpoints + dynamic `voicePort + 1` (`1025...65535`) + `authHex`.
    /// On cold start (before an active runtime voice target is started), strictly uses `SavedMacProfile.port`
    /// (`1024...65534`), NEVER letting default `48020` clobber a persisted custom port!
    private static func collectPairedMacIntranetContext() -> (ips: [String], otaPort: UInt16, authHex: String, configGen: UInt64)? {
        let hub = SharedVoiceDesktopHub.shared
        let cfgGen = hub.currentConfigGeneration()
        let routeProf = IOSMacPasswordVault.loadRouteMetadataOnly()
        let activeSec = hub.voice.currentPairedSecret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let resolvedSecret = !activeSec.isEmpty ? activeSec : (routeProf.rememberEnabled ? routeProf.secret : "")
        let cleanSec = resolvedSecret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanSec.isEmpty else { return nil }

        let voicePort: UInt16
        if !activeSec.isEmpty && IOSVoiceCodeParser.isValidVoicePort(hub.voice.currentPairedVoicePort) {
            voicePort = hub.voice.currentPairedVoicePort
        } else if routeProf.rememberEnabled && routeProf.secret.uppercased() == cleanSec && IOSVoiceCodeParser.isValidVoicePort(routeProf.port) {
            voicePort = routeProf.port
        } else {
            voicePort = IOSVoiceCodeParser.savedPort(forSecret: cleanSec)
        }
        guard IOSVoiceCodeParser.isValidVoicePort(voicePort) else { return nil }
        let otaPortInt = Int(voicePort) + 1
        guard IOSVoiceCodeParser.isValidVideoOrOtaPort(otaPortInt) else { return nil }

        var rawCandidates: [String] = []
        if !hub.voice.activeHost.isEmpty {
            rawCandidates.append(hub.voice.activeHost)
        }
        rawCandidates.append(contentsOf: hub.fallbackCandidateHosts)
        if routeProf.rememberEnabled && routeProf.secret.uppercased() == cleanSec {
            rawCandidates.append(contentsOf: routeProf.candidateIps)
        }
        rawCandidates.append(contentsOf: IOSVoiceCodeParser.savedIps(forSecret: cleanSec))

        let canonicalIps = IOSVoiceCodeParser.sanitizeHostList(rawCandidates, maxCount: 6)
        guard !canonicalIps.isEmpty else { return nil }
        return (canonicalIps, UInt16(otaPortInt), IOSVoiceCodeParser.authHex(secret: cleanSec), cfgGen)
    }

    /// Lightweight HTTP/1.1 GET `/ota/latest.json` over `NWConnection` with strict header (`<= 8 KB`),
    /// body (`<= 32 KB`), status-200, `Content-Length`, no-redirect, no-chunked, and `1.8s` timeout bounds.
    private static func fetchMacIntranetJsonViaNWConnection(
        canonicalIp: String,
        otaPort: UInt16,
        timeoutSec: TimeInterval = 1.8,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        guard let ipv4 = IPv4Address(canonicalIp),
              let nwPort = NWEndpoint.Port(rawValue: otaPort) else {
            completion(nil)
            return
        }
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.connectionTimeout = 2
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        let conn = NWConnection(host: .ipv4(ipv4), port: nwPort, using: params)
        let q = DispatchQueue(label: "com.pockethud.voice.ota.macprobe", qos: .userInitiated, attributes: [], autoreleaseFrequency: .workItem)

        let finishLock = NSLock()
        var settled = false
        let finishOnce: ([String: Any]?) -> Void = { obj in
            finishLock.lock()
            if settled {
                finishLock.unlock()
                return
            }
            settled = true
            finishLock.unlock()
            conn.cancel()
            completion(obj)
        }

        q.asyncAfter(deadline: .now() + timeoutSec) {
            finishOnce(nil)
        }

        var rxBuf = Data()
        func receiveNextChunk() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, isComplete, err in
                if err != nil {
                    finishOnce(nil)
                    return
                }
                if let c = chunk, !c.isEmpty {
                    rxBuf.append(c)
                    if rxBuf.count > 32_768 {
                        finishOnce(nil)
                        return
                    }
                    if rxBuf.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) == nil && rxBuf.count > 8_192 {
                        finishOnce(nil)
                        return
                    }
                }
                if isComplete {
                    guard let sepRange = rxBuf.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])),
                          sepRange.lowerBound <= 8_192 else {
                        finishOnce(nil)
                        return
                    }
                    let hdrData = rxBuf.subdata(in: 0..<sepRange.lowerBound)
                    let bodyData = rxBuf.subdata(in: sepRange.upperBound..<rxBuf.count)
                    guard let hdrStr = String(data: hdrData, encoding: .utf8) ?? String(data: hdrData, encoding: .isoLatin1) else {
                        finishOnce(nil)
                        return
                    }
                    let lines = hdrStr.components(separatedBy: "\r\n")
                    guard let statusLine = lines.first else {
                        finishOnce(nil)
                        return
                    }
                    let statusParts = statusLine.split(separator: " ")
                    guard statusParts.count >= 2,
                          (statusParts[0] == "HTTP/1.1" || statusParts[0] == "HTTP/1.0"),
                          statusParts[1] == "200" else {
                        finishOnce(nil)
                        return
                    }
                    var expectedContentLen: Int? = nil
                    for line in lines.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if k == "transfer-encoding" && v.lowercased() != "identity" {
                            finishOnce(nil)
                            return
                        }
                        if k == "location" {
                            finishOnce(nil)
                            return
                        }
                        if k == "content-length" {
                            guard let parsedCl = Int(v), parsedCl > 2, parsedCl <= 24_576 else {
                                finishOnce(nil)
                                return
                            }
                            expectedContentLen = parsedCl
                        }
                    }
                    if let cl = expectedContentLen, bodyData.count != cl {
                        finishOnce(nil)
                        return
                    }
                    guard !bodyData.isEmpty,
                          let jsonObj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
                        finishOnce(nil)
                        return
                    }
                    finishOnce(jsonObj)
                    return
                }
                receiveNextChunk()
            }
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let reqText =
                    "GET /ota/latest.json HTTP/1.1\r\n" +
                    "Host: \(canonicalIp):\(otaPort)\r\n" +
                    "User-Agent: ARMux-iOS/\(Self.currentVersion)\r\n" +
                    "Accept: application/json\r\n" +
                    "Accept-Encoding: identity\r\n" +
                    "Connection: close\r\n\r\n"
                conn.send(content: Data(reqText.utf8), completion: .contentProcessed { sendErr in
                    if sendErr != nil {
                        finishOnce(nil)
                        return
                    }
                    receiveNextChunk()
                })
            case .failed, .cancelled:
                finishOnce(nil)
            default:
                break
            }
        }
        conn.start(queue: q)
    }

    private func applyDiscoveredCandidate(
        version rawVer: String,
        buildNumber: Int = 0,
        expectedSize: Int64 = 0,
        officialIpa: String,
        macIpa: String = "",
        htmlPage: String,
        sha256 rawSha: String,
        isAuthoritativeHttps: Bool,
        expectedCheckGen: UInt64,
        expectedConfigGen: UInt64,
        userInitiated: Bool
    ) {
        var ver = rawVer.trimmingCharacters(in: .whitespacesAndNewlines)
        if ver.lowercased().hasPrefix("voice-v") {
            ver = String(ver.dropFirst("voice-v".count))
        } else if ver.lowercased().hasPrefix("v"), let first = ver.dropFirst().first, first.isNumber {
            ver = String(ver.dropFirst())
        }
        guard Self.isStrictStableTripleVersion(ver) else { return }
        guard SharedVoiceDesktopHub.shared.currentConfigGeneration() == expectedConfigGen else { return }

        let cleanSha = rawSha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validSha = (cleanSha.count == 64 && cleanSha.allSatisfy({ $0.isHexDigit })) ? cleanSha : ""
        let resolvedOfficial = !officialIpa.isEmpty
            ? officialIpa
            : "https://github.com/xinna2001/armux/releases/download/voice-v\(ver)/\(Self.sideStoreDirectIpaAssetName)"
        let resolvedMirror = Self.buildConfiguredDomesticMirrorIpaUrl(version: ver)
        let resolvedPage = !htmlPage.isEmpty
            ? htmlPage
            : "https://github.com/xinna2001/armux/releases/tag/voice-v\(ver)"

        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  SharedVoiceDesktopHub.shared.currentConfigGeneration() == expectedConfigGen else { return }

            self.updaterLock.lock()
            guard self.checkGeneration == expectedCheckGen else {
                self.updaterLock.unlock()
                return
            }

            if isAuthoritativeHttps {
                if self.httpsVerifiedVersion.isEmpty || Self.compareSemver(ver, self.httpsVerifiedVersion) >= 0 {
                    self.httpsVerifiedVersion = ver
                    if !validSha.isEmpty { self.httpsVerifiedSha256 = validSha }
                    if expectedSize > 0 { self.httpsVerifiedSize = expectedSize }
                }
            }

            var acceptedMacIpa = macIpa
            if !acceptedMacIpa.isEmpty {
                // Cross-check Mac intranet manifest against HTTPS release digest/size when available!
                if self.httpsVerifiedVersion == ver {
                    if (!self.httpsVerifiedSha256.isEmpty && self.httpsVerifiedSha256 != validSha) ||
                       (self.httpsVerifiedSize > 0 && expectedSize > 0 && self.httpsVerifiedSize != expectedSize) {
                        acceptedMacIpa = ""
                        if !isAuthoritativeHttps {
                            self.updaterLock.unlock()
                            return
                        }
                    }
                } else if !self.httpsVerifiedVersion.isEmpty && Self.compareSemver(ver, self.httpsVerifiedVersion) < 0 {
                    // Mac has an older version than GitHub HTTPS; ignore older Mac OTA cleanly!
                    self.updaterLock.unlock()
                    return
                }
            }

            if let cur = self.activeSnapshot {
                let cmp = Self.compareSemver(ver, cur.version)
                if cmp < 0 {
                    self.updaterLock.unlock()
                    return
                }
                if cmp == 0 {
                    // Same version: merge metadata and cross-check any previously cached Mac intranet URL against HTTPS digest!
                    let mergedSha: String
                    var mergedMac = !acceptedMacIpa.isEmpty ? acceptedMacIpa : cur.macIntranetIpaUrl
                    if isAuthoritativeHttps && !validSha.isEmpty {
                        mergedSha = validSha
                        if !cur.expectedSha256.isEmpty && cur.expectedSha256 != validSha {
                            // Previously discovered Mac manifest digest conflicted with authoritative GitHub HTTPS digest!
                            mergedMac = ""
                        }
                    } else {
                        mergedSha = !cur.expectedSha256.isEmpty ? cur.expectedSha256 : validSha
                    }
                    let mergedSize = (isAuthoritativeHttps && expectedSize > 0)
                        ? expectedSize
                        : (cur.expectedSize > 0 ? cur.expectedSize : expectedSize)
                    let mergedBuild = cur.buildNumber > 0 ? cur.buildNumber : buildNumber
                    let updatedSnap = ReleaseAssetSnapshot(
                        version: ver,
                        buildNumber: mergedBuild,
                        expectedSize: mergedSize,
                        expectedSha256: mergedSha,
                        officialIpaUrl: !officialIpa.isEmpty ? officialIpa : cur.officialIpaUrl,
                        domesticMirrorIpaUrl: resolvedMirror,
                        macIntranetIpaUrl: mergedMac,
                        releasePageUrl: !htmlPage.isEmpty ? htmlPage : cur.releasePageUrl
                    )
                    self.activeSnapshot = updatedSnap
                    if updatedSnap != cur {
                        self.updateEpoch &+= 1
                        self.cachedRouteDecision = nil
                    }
                    self.updaterLock.unlock()

                    self.ipaDownloadUrl = updatedSnap.officialIpaUrl
                    self.releaseUrl = updatedSnap.releasePageUrl
                    self.updateSourceStatusDisplay(snapshot: updatedSnap)
                    if userInitiated {
                        let newer = Self.compareSemver(ver, Self.currentVersion) > 0
                        self.manualCheckFeedback = newer
                            ? "发现新版本 v\(ver)！点击标题旁胶囊即可用 SideStore 直接覆盖安装"
                            : "当前已是最新版本 v\(Self.currentVersion)"
                    }
                    return
                }
            }

            let nextSnap = ReleaseAssetSnapshot(
                version: ver,
                buildNumber: buildNumber,
                expectedSize: expectedSize,
                expectedSha256: validSha,
                officialIpaUrl: resolvedOfficial,
                domesticMirrorIpaUrl: resolvedMirror,
                macIntranetIpaUrl: acceptedMacIpa,
                releasePageUrl: resolvedPage
            )
            self.activeSnapshot = nextSnap
            self.updateEpoch &+= 1
            self.cachedRouteDecision = nil
            self.updaterLock.unlock()

            let newer = Self.compareSemver(ver, Self.currentVersion) > 0
            self.hasUpdate = newer
            self.latestVersion = ver
            self.ipaDownloadUrl = resolvedOfficial
            self.releaseUrl = resolvedPage
            self.updateSourceStatusDisplay(snapshot: nextSnap)
            if userInitiated {
                self.manualCheckFeedback = newer
                    ? "发现新版本 v\(ver)！点击标题旁胶囊即可用 SideStore 直接覆盖安装"
                    : "当前已是最新版本 v\(Self.currentVersion)"
            }
        }
    }

    private func updateSourceStatusDisplay(snapshot: ReleaseAssetSnapshot?) {
        let baseDesc = Self.defaultSourceStatusDescription
        if let snap = snapshot, !snap.macIntranetIpaUrl.isEmpty, Self.compareSemver(snap.version, Self.currentVersion) > 0 {
            sourceStatusText = "\(baseDesc) · 已校验配对 Mac 内网源"
        } else {
            sourceStatusText = baseDesc
        }
    }

    func check(safeEdition: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            manualCheckFeedback = "正在检查最新版本..."
        }
        let cfgGen = SharedVoiceDesktopHub.shared.currentConfigGeneration()
        updaterLock.lock()
        checkGeneration &+= 1
        updateEpoch &+= 1
        let myCheckGen = checkGeneration
        updaterLock.unlock()

        let stateLock = NSLock()
        var foundAny = false
        let markFound = {
            stateLock.lock()
            foundAny = true
            stateLock.unlock()
        }

        // Source 1: Paired Mac intranet auxiliary check via lightweight `NWConnection` HTTP/1.1 GET on dynamic `voicePort + 1` (`1...65534`),
        // strictly verifying `ARMuxOTA|<ver>|<build>|<size>|<sha256>` HMAC with paired `authHex`!
        if safeEdition, let macCtx = Self.collectPairedMacIntranetContext(), macCtx.configGen == cfgGen {
            for ip in macCtx.ips {
                Self.fetchMacIntranetJsonViaNWConnection(canonicalIp: ip, otaPort: macCtx.otaPort, timeoutSec: 1.8) { [weak self] obj in
                    guard let self = self,
                          let obj = obj,
                          SharedVoiceDesktopHub.shared.currentConfigGeneration() == cfgGen else { return }
                    let rawVer = ((obj["version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var cleanVer = rawVer
                    if cleanVer.lowercased().hasPrefix("voice-v") {
                        cleanVer = String(cleanVer.dropFirst("voice-v".count))
                    } else if cleanVer.lowercased().hasPrefix("v"), let c0 = cleanVer.dropFirst().first, c0.isNumber {
                        cleanVer = String(cleanVer.dropFirst())
                    }
                    guard Self.isStrictStableTripleVersion(cleanVer),
                          Self.compareSemver(cleanVer, Self.currentVersion) > 0 else {
                        return
                    }
                    let buildNum: Int = {
                        if let b = obj["build"] as? Int { return b }
                        if let n = obj["build"] as? NSNumber { return n.intValue }
                        if let s = obj["build"] as? String, let b = Int(s) { return b }
                        return 0
                    }()
                    let byteSize: Int64 = {
                        if let z = obj["size"] as? Int64 { return z }
                        if let z = obj["size"] as? Int { return Int64(z) }
                        if let n = obj["size"] as? NSNumber { return n.int64Value }
                        if let s = obj["size"] as? String, let z = Int64(s) { return z }
                        return 0
                    }()
                    let sha = ((obj["sha256"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let hmacHex = ((obj["hmac"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard buildNum > 0, byteSize > 400_000,
                          IOSVoiceCodeParser.verifyOtaManifestHmac(
                              authHex: macCtx.authHex,
                              version: cleanVer,
                              build: buildNum,
                              size: byteSize,
                              sha256Lower: sha,
                              providedHmacHex: hmacHex
                          ) else {
                        return
                    }
                    let expectedExactPath = "/ota/ARMux-Safe-\(cleanVer)-ios-arm64.ipa"
                    let expectedSideStorePath = "/ota/\(Self.sideStoreDirectIpaAssetName)"
                    let rawPath = ((obj["ipa_path"] as? String) ?? expectedExactPath).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawSideStorePath = ((obj["sidestore_ipa_path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let expectedFullUrl = "http://\(ip):\(macCtx.otaPort)\(expectedExactPath)"
                    let expectedSideStoreFullUrl = "http://\(ip):\(macCtx.otaPort)\(expectedSideStorePath)"
                    let macIpaUrl: String
                    if rawSideStorePath == expectedSideStorePath || rawSideStorePath == expectedSideStoreFullUrl {
                        macIpaUrl = expectedSideStoreFullUrl
                    } else if rawPath == expectedExactPath || rawPath == expectedFullUrl {
                        macIpaUrl = expectedFullUrl
                    } else {
                        // Reject any unexpected path or external redirect!
                        return
                    }

                    markFound()
                    self.applyDiscoveredCandidate(
                        version: cleanVer,
                        buildNumber: buildNum,
                        expectedSize: byteSize,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/voice-v\(cleanVer)/\(Self.sideStoreDirectIpaAssetName)",
                        macIpa: macIpaUrl,
                        htmlPage: "https://github.com/xinna2001/armux/releases/tag/voice-v\(cleanVer)",
                        sha256: sha,
                        isAuthoritativeHttps: false,
                        expectedCheckGen: myCheckGen,
                        expectedConfigGen: cfgGen,
                        userInitiated: userInitiated
                    )
                }
            }
        }

        // Source 2: Official GitHub Releases JSON API (strictly filters drafts & prereleases + anchored tag regex!)
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=15") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200,
                  let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
                self.fallbackCheckViaJsDelivrAndWeb(
                    safeEdition: safeEdition,
                    userInitiated: userInitiated,
                    expectedCheckGen: myCheckGen,
                    expectedConfigGen: cfgGen,
                    fallbackError: err?.localizedDescription ?? (code != 0 ? "HTTP \(code)" : "响应解析失败"),
                    hasAnyResult: { stateLock.lock(); defer { stateLock.unlock() }; return foundAny },
                    markFound: markFound
                )
                return
            }

            let tagPattern = safeEdition ? #"^voice-v(\d+\.\d+\.\d+)$"# : #"^v(\d+\.\d+\.\d+)$"#
            let tagRx = try? NSRegularExpression(pattern: tagPattern)

            for item in arr {
                if (item["draft"] as? Bool) == true || (item["prerelease"] as? Bool) == true { continue }
                let tag = ((item["tag_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let nsTag = tag as NSString
                guard let m = tagRx?.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: nsTag.length)),
                      m.numberOfRanges >= 2 else {
                    continue
                }
                let ver = nsTag.substring(with: m.range(at: 1))
                let expectedAssetName = "ARMux-Safe-\(ver)-ios-arm64.ipa"
                let preferredSideStoreAssetName = Self.sideStoreDirectIpaAssetName
                let htmlUrl = (item["html_url"] as? String) ?? "https://github.com/xinna2001/armux/releases/tag/\(tag)"
                let bodyText = (item["body"] as? String) ?? ""
                var sha = Self.extractSha256FromText(bodyText, exactVersion: ver)
                var foundIpa = ""
                var foundLegacyIpa = ""
                var foundSize: Int64 = 0

                if let assets = item["assets"] as? [[String: Any]] {
                    for asset in assets {
                        let aname = (asset["name"] as? String) ?? ""
                        if aname == preferredSideStoreAssetName || aname == expectedAssetName {
                            let dlUrl = (asset["browser_download_url"] as? String) ?? ""
                            if aname == preferredSideStoreAssetName {
                                foundIpa = dlUrl
                            } else if foundLegacyIpa.isEmpty {
                                foundLegacyIpa = dlUrl
                            }
                            if let sz = asset["size"] as? Int64 {
                                foundSize = sz
                            } else if let szNum = asset["size"] as? NSNumber {
                                foundSize = szNum.int64Value
                            }
                            if let dig = asset["digest"] as? String, dig.lowercased().hasPrefix("sha256:") {
                                let cand = String(dig.dropFirst("sha256:".count)).lowercased()
                                if cand.count == 64 && cand.allSatisfy({ $0.isHexDigit }) {
                                    sha = cand
                                }
                            }
                            if !foundIpa.isEmpty {
                                break
                            }
                        }
                    }
                }
                if foundIpa.isEmpty {
                    foundIpa = foundLegacyIpa
                }

                markFound()
                self.applyDiscoveredCandidate(
                    version: ver,
                    buildNumber: 0,
                    expectedSize: foundSize,
                    officialIpa: foundIpa,
                    htmlPage: htmlUrl,
                    sha256: sha,
                    isAuthoritativeHttps: true,
                    expectedCheckGen: myCheckGen,
                    expectedConfigGen: cfgGen,
                    userInitiated: userInitiated
                )
                return
            }

            self.fallbackCheckViaJsDelivrAndWeb(
                safeEdition: safeEdition,
                userInitiated: userInitiated,
                expectedCheckGen: myCheckGen,
                expectedConfigGen: cfgGen,
                fallbackError: "未找到正式发布标签",
                hasAnyResult: { stateLock.lock(); defer { stateLock.unlock() }; return foundAny },
                markFound: markFound
            )
        }.resume()
    }

    /// Source 3: Strict prerelease-filtered jsDelivr CDN (`^voice-v(\d+\.\d+\.\d+)$` / `^oice-v(\d+\.\d+\.\d+)$`)
    /// + GitHub Releases HTML (`voice-v(\d+\.\d+\.\d+)(?![0-9A-Za-z._-])`, exact-version SHA-256 only!).
    private func fallbackCheckViaJsDelivrAndWeb(
        safeEdition: Bool,
        userInitiated: Bool,
        expectedCheckGen: UInt64,
        expectedConfigGen: UInt64,
        fallbackError: String,
        hasAnyResult: @escaping () -> Bool,
        markFound: @escaping () -> Void
    ) {
        let fbGroup = DispatchGroup()

        if let cdnUrl = URL(string: "https://data.jsdelivr.com/v1/package/gh/xinna2001/armux") {
            fbGroup.enter()
            var cdnReq = URLRequest(url: cdnUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
            cdnReq.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: cdnReq) { [weak self] data, resp, _ in
                defer { fbGroup.leave() }
                guard let self = self,
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let d = data,
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let versions = obj["versions"] as? [String] else { return }
                let rxFull = try? NSRegularExpression(pattern: #"^voice-v(\d+\.\d+\.\d+)$"#)
                let rxStripped = try? NSRegularExpression(pattern: #"^oice-v(\d+\.\d+\.\d+)$"#)
                let rxPlain = try? NSRegularExpression(pattern: #"^(\d+\.\d+\.\d+)$"#)
                var bestVer = ""
                for entry in versions {
                    let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ns = trimmed as NSString
                    let fullRange = NSRange(location: 0, length: ns.length)
                    var extracted = ""
                    if safeEdition {
                        if let m = rxFull?.firstMatch(in: trimmed, options: [], range: fullRange), m.numberOfRanges >= 2 {
                            extracted = ns.substring(with: m.range(at: 1))
                        } else if let m2 = rxStripped?.firstMatch(in: trimmed, options: [], range: fullRange), m2.numberOfRanges >= 2 {
                            extracted = ns.substring(with: m2.range(at: 1))
                        }
                    } else if let m3 = rxPlain?.firstMatch(in: trimmed, options: [], range: fullRange), m3.numberOfRanges >= 2 {
                        extracted = ns.substring(with: m3.range(at: 1))
                    }
                    if !extracted.isEmpty && (bestVer.isEmpty || Self.compareSemver(extracted, bestVer) > 0) {
                        bestVer = extracted
                    }
                }
                if !bestVer.isEmpty {
                    let tag = safeEdition ? "voice-v\(bestVer)" : "v\(bestVer)"
                    markFound()
                    self.applyDiscoveredCandidate(
                        version: bestVer,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/\(tag)/\(Self.sideStoreDirectIpaAssetName)",
                        htmlPage: "https://github.com/xinna2001/armux/releases/tag/\(tag)",
                        sha256: "",
                        isAuthoritativeHttps: true,
                        expectedCheckGen: expectedCheckGen,
                        expectedConfigGen: expectedConfigGen,
                        userInitiated: userInitiated
                    )
                }
            }.resume()
        }

        if let webUrl = URL(string: "https://github.com/xinna2001/armux/releases") {
            fbGroup.enter()
            var webReq = URLRequest(url: webUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6.0)
            webReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: webReq) { [weak self] data, resp, _ in
                defer { fbGroup.leave() }
                guard let self = self,
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let d = data,
                      let html = String(data: d, encoding: .utf8),
                      let rx = try? NSRegularExpression(pattern: #"voice-v(\d+\.\d+\.\d+)(?![0-9A-Za-z._-])"#) else { return }
                let ns = html as NSString
                let matches = rx.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
                var bestVer = ""
                for m in matches where m.numberOfRanges >= 2 {
                    let v = ns.substring(with: m.range(at: 1))
                    if bestVer.isEmpty || Self.compareSemver(v, bestVer) > 0 {
                        bestVer = v
                    }
                }
                if !bestVer.isEmpty {
                    let tag = "voice-v\(bestVer)"
                    let sha = Self.extractSha256FromText(html, exactVersion: bestVer)
                    markFound()
                    self.applyDiscoveredCandidate(
                        version: bestVer,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/\(tag)/\(Self.sideStoreDirectIpaAssetName)",
                        htmlPage: "https://github.com/xinna2001/armux/releases/tag/\(tag)",
                        sha256: sha,
                        isAuthoritativeHttps: true,
                        expectedCheckGen: expectedCheckGen,
                        expectedConfigGen: expectedConfigGen,
                        userInitiated: userInitiated
                    )
                }
            }.resume()
        }

        fbGroup.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if !hasAnyResult() {
                self.fallbackCheckViaDomesticMirrorWeb(
                    safeEdition: safeEdition,
                    userInitiated: userInitiated,
                    expectedCheckGen: expectedCheckGen,
                    expectedConfigGen: expectedConfigGen,
                    fallbackError: fallbackError,
                    hasAnyResult: hasAnyResult,
                    markFound: markFound
                )
            }
        }
    }

    /// Source 4 (Pure Domestic Bare-Network Fallback): queried ONLY when GitHub API, jsDelivr, and GitHub HTML all fail.
    /// Strictly restricts to stable `voice-vX.Y.Z` tags (`(?![0-9A-Za-z._-])`, rejecting `-alpha/-beta/-rc`) on `cnb.cool/xinna2001/armux`.
    private func fallbackCheckViaDomesticMirrorWeb(
        safeEdition: Bool,
        userInitiated: Bool,
        expectedCheckGen: UInt64,
        expectedConfigGen: UInt64,
        fallbackError: String,
        hasAnyResult: @escaping () -> Bool,
        markFound: @escaping () -> Void
    ) {
        let webBase = Self.configuredDomesticMirrorWebBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard safeEdition,
              !webBase.isEmpty,
              webBase.lowercased().hasPrefix("https://"),
              let cnbUrl = URL(string: "\(webBase.hasSuffix("/") ? String(webBase.dropLast()) : webBase)/releases") else {
            if userInitiated && !hasAnyResult() {
                manualCheckFeedback = "检查受限（\(fallbackError)），可点下方打开版本发布页直接下载覆盖安装"
            }
            return
        }
        var req = URLRequest(url: cnbUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.5)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self = self else { return }
            if (resp as? HTTPURLResponse)?.statusCode == 200,
               let d = data,
               let html = String(data: d, encoding: .utf8),
               let rx = try? NSRegularExpression(pattern: #"voice-v(\d+\.\d+\.\d+)(?![0-9A-Za-z._-])"#) {
                let ns = html as NSString
                let matches = rx.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
                var bestVer = ""
                for m in matches where m.numberOfRanges >= 2 {
                    let v = ns.substring(with: m.range(at: 1))
                    if bestVer.isEmpty || Self.compareSemver(v, bestVer) > 0 {
                        bestVer = v
                    }
                }
                if !bestVer.isEmpty {
                    let tag = "voice-v\(bestVer)"
                    let sha = Self.extractSha256FromText(html, exactVersion: bestVer)
                    let trimmedWebBase = webBase.hasSuffix("/") ? String(webBase.dropLast()) : webBase
                    markFound()
                    self.applyDiscoveredCandidate(
                        version: bestVer,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/\(tag)/\(Self.sideStoreDirectIpaAssetName)",
                        htmlPage: "\(trimmedWebBase)/releases/tag/\(tag)",
                        sha256: sha,
                        isAuthoritativeHttps: true,
                        expectedCheckGen: expectedCheckGen,
                        expectedConfigGen: expectedConfigGen,
                        userInitiated: userInitiated
                    )
                    return
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if userInitiated && !hasAnyResult() {
                    self.manualCheckFeedback = "检查受限（\(fallbackError)），可点下方打开版本发布页直接下载覆盖安装"
                }
            }
        }.resume()
    }

    private func runBoundedRangeProbe(
        urlStr: String,
        expectedSize: Int64,
        allowHttpScheme: Bool = false,
        timeoutSec: TimeInterval = 3.2,
        completion: @escaping (BoundedRangeProbeDelegate.ProbeResult) -> Void
    ) {
        guard let u = URL(string: urlStr),
              let scheme = u.scheme?.lowercased(),
              (scheme == "https" || (allowHttpScheme && scheme == "http")) else {
            completion(.init(ok: false, statusCode: 0, ttfbSec: 0, throughputBps: 0, totalObjectSize: 0))
            return
        }
        let finishLock = NSLock()
        var done = false
        let finishOnce: (BoundedRangeProbeDelegate.ProbeResult) -> Void = { res in
            finishLock.lock()
            if done {
                finishLock.unlock()
                return
            }
            done = true
            finishLock.unlock()
            completion(res)
        }

        let delegate = BoundedRangeProbeDelegate(
            expectedSize: expectedSize,
            maxProbeBytes: 65_536,
            allowHttpScheme: allowHttpScheme,
            onFinish: finishOnce
        )
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSec
        cfg.timeoutIntervalForResource = timeoutSec + 0.4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
        req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: req)
        task.resume()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSec + 0.25) {
            task.cancel()
            session.invalidateAndCancel()
            finishOnce(.init(ok: false, statusCode: 0, ttfbSec: 0, throughputBps: 0, totalObjectSize: 0))
        }
    }

    private func fetchAuthenticSha256IfMissing(
        for snapshot: ReleaseAssetSnapshot,
        expectedPairingEpoch: UInt64,
        expectedUpdateEpoch: UInt64,
        completion: @escaping (ReleaseAssetSnapshot?, UInt64) -> Void
    ) {
        if snapshot.expectedSha256.count == 64 {
            completion(snapshot, expectedUpdateEpoch)
            return
        }
        let ver = snapshot.version
        let trimmedWebBase = Self.configuredDomesticMirrorWebBaseUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let trimmedDlBase = Self.configuredDomesticMirrorBaseUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)

        var candidateUrls: [URL] = []
        if let ghTagUrl = URL(string: "https://github.com/xinna2001/armux/releases/tag/voice-v\(ver)") {
            candidateUrls.append(ghTagUrl)
        }
        if !trimmedDlBase.isEmpty, trimmedDlBase.lowercased().hasPrefix("https://"),
           let cnbSumsUrl = URL(string: "\(trimmedDlBase)/voice-v\(ver)/SHA256SUMS.txt") {
            candidateUrls.append(cnbSumsUrl)
        }
        if !trimmedWebBase.isEmpty, trimmedWebBase.lowercased().hasPrefix("https://"),
           let cnbTagUrl = URL(string: "\(trimmedWebBase)/releases/tag/voice-v\(ver)") {
            candidateUrls.append(cnbTagUrl)
        }
        guard !candidateUrls.isEmpty else {
            completion(snapshot, expectedUpdateEpoch)
            return
        }

        func tryFetch(at idx: Int) {
            if idx >= candidateUrls.count {
                self.updaterLock.lock()
                let stillValid = (self.updateEpoch == expectedUpdateEpoch) && (self.activeSnapshot == snapshot)
                self.updaterLock.unlock()
                completion(stillValid ? snapshot : nil, expectedUpdateEpoch)
                return
            }
            var req = URLRequest(url: candidateUrls[idx], cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
                guard let self = self,
                      SharedVoiceDesktopHub.shared.currentConfigGeneration() == expectedPairingEpoch else {
                    completion(nil, expectedUpdateEpoch)
                    return
                }
                if (resp as? HTTPURLResponse)?.statusCode == 200,
                   let d = data,
                   let text = String(data: d, encoding: .utf8) {
                    let sha = Self.extractSha256FromText(text, exactVersion: ver)
                    if sha.count == 64 {
                        self.updaterLock.lock()
                        guard self.updateEpoch == expectedUpdateEpoch, self.activeSnapshot == snapshot else {
                            self.updaterLock.unlock()
                            completion(nil, expectedUpdateEpoch)
                            return
                        }
                        let enriched = ReleaseAssetSnapshot(
                            version: snapshot.version,
                            buildNumber: snapshot.buildNumber,
                            expectedSize: snapshot.expectedSize,
                            expectedSha256: sha,
                            officialIpaUrl: snapshot.officialIpaUrl,
                            domesticMirrorIpaUrl: snapshot.domesticMirrorIpaUrl,
                            macIntranetIpaUrl: snapshot.macIntranetIpaUrl,
                            releasePageUrl: snapshot.releasePageUrl
                        )
                        self.activeSnapshot = enriched
                        self.updateEpoch &+= 1
                        let nextUpdEpoch = self.updateEpoch
                        self.updaterLock.unlock()
                        completion(enriched, nextUpdEpoch)
                        return
                    }
                }
                tryFetch(at: idx + 1)
            }.resume()
        }

        tryFetch(at: 0)
    }

    func openOneTapUpdate() {
        guard !isDownloadingUpdate else { return }
        let probePairingEpoch = SharedVoiceDesktopHub.shared.currentConfigGeneration()
        updaterLock.lock()
        let snapOpt = activeSnapshot
        let cachedDec = cachedRouteDecision
        var probeUpdateEpoch = updateEpoch
        updaterLock.unlock()

        let ver = (snapOpt?.version ?? latestVersion).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ver.isEmpty else {
            if let u = URL(string: releaseUrl) { UIApplication.shared.open(u) }
            return
        }

        let baseSnapshot: ReleaseAssetSnapshot
        if let existingSnap = snapOpt {
            baseSnapshot = existingSnap
        } else {
            let synthesized = ReleaseAssetSnapshot(
                version: ver,
                buildNumber: 0,
                expectedSize: 0,
                expectedSha256: "",
                officialIpaUrl: !ipaDownloadUrl.isEmpty
                    ? ipaDownloadUrl
                    : "https://github.com/xinna2001/armux/releases/download/voice-v\(ver)/\(Self.sideStoreDirectIpaAssetName)",
                domesticMirrorIpaUrl: Self.buildConfiguredDomesticMirrorIpaUrl(version: ver),
                macIntranetIpaUrl: "",
                releasePageUrl: releaseUrl
            )
            updaterLock.lock()
            activeSnapshot = synthesized
            updateEpoch &+= 1
            probeUpdateEpoch = updateEpoch
            updaterLock.unlock()
            baseSnapshot = synthesized
        }

        // Reuse short-lived (45s) speed-probe route cache ONLY if bound to the exact same pairing epoch, update epoch, version & SHA-256!
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = cachedDec,
           cached.pairingEpoch == probePairingEpoch,
           cached.updateEpoch == probeUpdateEpoch,
           cached.version == baseSnapshot.version,
           cached.sha256 == baseSnapshot.expectedSha256,
           (now - cached.decidedAt) < 45.0 {
            handoffDirectUrlToSideStore(
                directIpaUrl: cached.url,
                kind: cached.kind,
                version: ver,
                expectedPairingEpoch: probePairingEpoch,
                expectedUpdateEpoch: probeUpdateEpoch,
                expectedSnapshot: baseSnapshot
            )
            return
        }

        // Fast path when neither domestic mirror nor verified Mac intranet source is configured/present:
        // hand off Official GitHub direct URL immediately to SideStore!
        if baseSnapshot.domesticMirrorIpaUrl.isEmpty && baseSnapshot.macIntranetIpaUrl.isEmpty {
            handoffDirectUrlToSideStore(
                directIpaUrl: baseSnapshot.officialIpaUrl,
                kind: .officialGitHub,
                version: ver,
                expectedPairingEpoch: probePairingEpoch,
                expectedUpdateEpoch: probeUpdateEpoch,
                expectedSnapshot: baseSnapshot
            )
            return
        }

        isDownloadingUpdate = true
        downloadProgressText = "正在对 v\(ver) 安装源执行 64KB 真实吞吐测速..."

        fetchAuthenticSha256IfMissing(
            for: baseSnapshot,
            expectedPairingEpoch: probePairingEpoch,
            expectedUpdateEpoch: probeUpdateEpoch
        ) { [weak self] lockedSnapshotOpt, activeProbeUpdateEpoch in
            guard let self = self else { return }
            guard let lockedSnapshot = lockedSnapshotOpt,
                  SharedVoiceDesktopHub.shared.currentConfigGeneration() == probePairingEpoch else {
                DispatchQueue.main.async { [weak self] in
                    self?.isDownloadingUpdate = false
                    self?.downloadProgressText = ""
                }
                return
            }
            self.updaterLock.lock()
            let stillValidBeforeProbe = (self.updateEpoch == activeProbeUpdateEpoch) && (self.activeSnapshot == lockedSnapshot)
            self.updaterLock.unlock()
            guard stillValidBeforeProbe else {
                DispatchQueue.main.async { [weak self] in
                    self?.isDownloadingUpdate = false
                    self?.downloadProgressText = ""
                }
                return
            }

            let canProbeMirror = !lockedSnapshot.domesticMirrorIpaUrl.isEmpty && (lockedSnapshot.expectedSha256.count == 64)
            let canProbeMac = !lockedSnapshot.macIntranetIpaUrl.isEmpty && (lockedSnapshot.expectedSha256.count == 64)

            if !canProbeMirror && !canProbeMac {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.isDownloadingUpdate = false
                    self.downloadProgressText = ""
                    self.handoffDirectUrlToSideStore(
                        directIpaUrl: lockedSnapshot.officialIpaUrl,
                        kind: .officialGitHub,
                        version: lockedSnapshot.version,
                        expectedPairingEpoch: probePairingEpoch,
                        expectedUpdateEpoch: activeProbeUpdateEpoch,
                        expectedSnapshot: lockedSnapshot
                    )
                }
                return
            }

            let probeGroup = DispatchGroup()
            let resLock = NSLock()
            var ghResult = BoundedRangeProbeDelegate.ProbeResult(ok: false, statusCode: 0, ttfbSec: 0, throughputBps: 0, totalObjectSize: 0)
            var mirrorResult = BoundedRangeProbeDelegate.ProbeResult(ok: false, statusCode: 0, ttfbSec: 0, throughputBps: 0, totalObjectSize: 0)
            var macResult = BoundedRangeProbeDelegate.ProbeResult(ok: false, statusCode: 0, ttfbSec: 0, throughputBps: 0, totalObjectSize: 0)

            probeGroup.enter()
            self.runBoundedRangeProbe(
                urlStr: lockedSnapshot.officialIpaUrl,
                expectedSize: lockedSnapshot.expectedSize,
                allowHttpScheme: false,
                timeoutSec: 3.2
            ) { res in
                resLock.lock()
                ghResult = res
                resLock.unlock()
                probeGroup.leave()
            }

            if canProbeMirror {
                probeGroup.enter()
                self.runBoundedRangeProbe(
                    urlStr: lockedSnapshot.domesticMirrorIpaUrl,
                    expectedSize: lockedSnapshot.expectedSize,
                    allowHttpScheme: false,
                    timeoutSec: 3.2
                ) { res in
                    resLock.lock()
                    mirrorResult = res
                    resLock.unlock()
                    probeGroup.leave()
                }
            }

            if canProbeMac {
                probeGroup.enter()
                self.runBoundedRangeProbe(
                    urlStr: lockedSnapshot.macIntranetIpaUrl,
                    expectedSize: lockedSnapshot.expectedSize,
                    allowHttpScheme: true,
                    timeoutSec: 1.5
                ) { res in
                    resLock.lock()
                    macResult = res
                    resLock.unlock()
                    probeGroup.leave()
                }
            }

            probeGroup.notify(queue: .main) { [weak self] in
                guard let self = self else { return }
                self.isDownloadingUpdate = false
                self.downloadProgressText = ""

                // Re-verify pairing epoch, update epoch, and target snapshot BEFORE caching or handing off to SideStore!
                guard SharedVoiceDesktopHub.shared.currentConfigGeneration() == probePairingEpoch else {
                    return
                }
                self.updaterLock.lock()
                let snapshotStillMatches = (self.updateEpoch == activeProbeUpdateEpoch) && (self.activeSnapshot == lockedSnapshot)
                self.updaterLock.unlock()
                guard snapshotStillMatches else {
                    return
                }

                // Ensure any size cross-check between Official and Mirror matches the exact same immutable byte object!
                let sizesConsistent = !(ghResult.ok && mirrorResult.ok &&
                                        ghResult.totalObjectSize > 0 && mirrorResult.totalObjectSize > 0 &&
                                        ghResult.totalObjectSize != mirrorResult.totalObjectSize)

                let chosenKind = Self.selectPreferredRouteKind(
                    ghOk: ghResult.ok,
                    ghBps: ghResult.throughputBps,
                    ghTtfbSec: ghResult.ttfbSec,
                    canProbeMirror: canProbeMirror,
                    mirrorOk: mirrorResult.ok,
                    mirrorBps: mirrorResult.throughputBps,
                    sizesConsistent: sizesConsistent,
                    canProbeMac: canProbeMac,
                    macOk: macResult.ok
                )
                let chosenUrl: String
                switch chosenKind {
                case .verifiedDomesticMirror:
                    chosenUrl = lockedSnapshot.domesticMirrorIpaUrl
                case .pairedMacIntranet:
                    chosenUrl = lockedSnapshot.macIntranetIpaUrl
                case .officialGitHub:
                    chosenUrl = lockedSnapshot.officialIpaUrl
                }

                if ghResult.ok || mirrorResult.ok || macResult.ok {
                    self.updaterLock.lock()
                    if SharedVoiceDesktopHub.shared.currentConfigGeneration() == probePairingEpoch &&
                       self.updateEpoch == activeProbeUpdateEpoch &&
                       self.activeSnapshot == lockedSnapshot {
                        self.cachedRouteDecision = CachedRouteDecision(
                            version: lockedSnapshot.version,
                            sha256: lockedSnapshot.expectedSha256,
                            kind: chosenKind,
                            url: chosenUrl,
                            officialBps: ghResult.throughputBps,
                            mirrorBps: mirrorResult.throughputBps,
                            decidedAt: CFAbsoluteTimeGetCurrent(),
                            pairingEpoch: probePairingEpoch,
                            updateEpoch: activeProbeUpdateEpoch
                        )
                    }
                    self.updaterLock.unlock()
                }

                self.handoffDirectUrlToSideStore(
                    directIpaUrl: chosenUrl,
                    kind: chosenKind,
                    version: lockedSnapshot.version,
                    expectedPairingEpoch: probePairingEpoch,
                    expectedUpdateEpoch: activeProbeUpdateEpoch,
                    expectedSnapshot: lockedSnapshot
                )
            }
        }
    }

    private func handoffDirectUrlToSideStore(
        directIpaUrl: String,
        kind: RouteSourceKind,
        version: String,
        expectedPairingEpoch: UInt64,
        expectedUpdateEpoch: UInt64,
        expectedSnapshot: ReleaseAssetSnapshot
    ) {
        // Final synchronous gate right before SideStore handoff: verify epochs, source, version, digest & exact URL!
        guard SharedVoiceDesktopHub.shared.currentConfigGeneration() == expectedPairingEpoch,
              Self.isStrictStableTripleVersion(version),
              expectedSnapshot.version == version,
              !directIpaUrl.isEmpty else {
            return
        }
        updaterLock.lock()
        let validState = (updateEpoch == expectedUpdateEpoch) && (activeSnapshot == expectedSnapshot)
        updaterLock.unlock()
        guard validState else { return }

        switch kind {
        case .officialGitHub:
            guard directIpaUrl == expectedSnapshot.officialIpaUrl,
                  directIpaUrl.lowercased().hasPrefix("https://") else { return }
        case .verifiedDomesticMirror:
            guard directIpaUrl == expectedSnapshot.domesticMirrorIpaUrl,
                  directIpaUrl.lowercased().hasPrefix("https://"),
                  expectedSnapshot.expectedSha256.count == 64 else { return }
        case .pairedMacIntranet:
            guard directIpaUrl == expectedSnapshot.macIntranetIpaUrl,
                  expectedSnapshot.expectedSha256.count == 64,
                  let macCtx = Self.collectPairedMacIntranetContext(),
                  macCtx.configGen == expectedPairingEpoch else { return }
        }

        let routeLabel: String
        switch kind {
        case .officialGitHub:
            routeLabel = "GitHub 官方直连源"
        case .verifiedDomesticMirror:
            routeLabel = "已验证国内镜像源"
        case .pairedMacIntranet:
            routeLabel = "已校验配对 Mac 内网源"
        }

        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "url", value: directIpaUrl)]
        if let encodedQuery = comps.percentEncodedQuery {
            if let sideProbe = URL(string: "sidestore://"),
               UIApplication.shared.canOpenURL(sideProbe),
               let sideInstall = URL(string: "sidestore://install?\(encodedQuery)") {
                manualCheckFeedback = "已优选\(routeLabel)移交 SideStore 安装 v\(version)（移交后下载网络由 SideStore 独立接管，请勿卸载旧版）"
                UIApplication.shared.open(sideInstall)
                return
            }
            if let altProbe = URL(string: "altstore://"),
               UIApplication.shared.canOpenURL(altProbe),
               let altInstall = URL(string: "altstore://install?\(encodedQuery)") {
                manualCheckFeedback = "已优选\(routeLabel)移交 AltStore 安装 v\(version)（请勿卸载旧版）"
                UIApplication.shared.open(altInstall)
                return
            }
        }
        manualCheckFeedback = "未检测到 SideStore，已为您打开版本发布页下载 v\(version)"
        let fallbackPage: String = {
            if kind == .verifiedDomesticMirror {
                let wb = Self.configuredDomesticMirrorWebBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                if wb.lowercased().hasPrefix("https://") {
                    let cleanWb = wb.hasSuffix("/") ? String(wb.dropLast()) : wb
                    return "\(cleanWb)/releases/tag/voice-v\(version)"
                }
            }
            return releaseUrl
        }()
        if let u = URL(string: fallbackPage) {
            UIApplication.shared.open(u)
        }
    }
}

// MARK: - Full-Duplex Intranet Voice Engine (:48020) — Parallel Happy-Eyeballs + Non-Blocking Bluetooth Audio

final class IOSDuplexAudioEngine: ObservableObject {
    private final class UplinkSendBudget {
        let limit: Int
        private let lock = NSLock()
        private var inFlight: Int = 0
        private var invalidated: Bool = false

        init(limit: Int = 12) {
            self.limit = limit
        }

        func tryAcquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !invalidated, inFlight < limit else { return false }
            inFlight += 1
            return true
        }

        func releaseOne() {
            lock.lock()
            if !invalidated && inFlight > 0 {
                inFlight -= 1
            }
            lock.unlock()
        }

        func invalidateAll() {
            lock.lock()
            invalidated = true
            inFlight = 0
            lock.unlock()
        }
    }

    private struct StandbyVoiceCandidate {
        let conn: NWConnection
        let host: String
    }

    @Published var connected = false {
        didSet {
            stateLock.lock()
            lockedConnected = connected
            stateLock.unlock()
        }
    }
    @Published var connecting = false {
        didSet {
            stateLock.lock()
            lockedConnecting = connecting
            stateLock.unlock()
        }
    }
    @Published var muted = false {
        didSet {
            stateLock.lock()
            lockedMuted = muted
            stateLock.unlock()
        }
    }
    @Published var statusMessage = ""
    @Published var activeHost = ""
    @Published var feishuStatusMessage = ""
    @Published var macVncUser = UserDefaults.standard.string(forKey: "saved_mac_user") ?? "bytedance"
    @Published var discoveredCodeUpdate = ""
    @Published var micPermissionDenied = false
    @Published var skydiveVoiceActive = false
    private var hasAuthoritativeSkydiveActive = false
    private var optimisticSkydiveExpireWorkItem: DispatchWorkItem?

    func updateRemoteSkydiveActive(_ active: Bool, epoch: UInt64) {
        guard SharedVoiceDesktopHub.shared.isEpochActive(epoch) else { return }
        optimisticSkydiveExpireWorkItem?.cancel()
        optimisticSkydiveExpireWorkItem = nil
        let eff = SharedVoiceDesktopHub.shared.isDesktopInputBlockedByLock ? false : active
        hasAuthoritativeSkydiveActive = eff
        if skydiveVoiceActive != eff {
            skydiveVoiceActive = eff
        }
    }

    private let stateLock = NSLock()
    private var lockedConnected = false
    private var lockedConnecting = false
    private var lockedMuted = false
    private var lockedAttemptId: UInt64 = 0
    private var lockedLogicalEpoch: UInt64 = 0
    private var lockedVoiceDesired = false
    private weak var lockedConnection: NWConnection?
    private var activeUplinkBudget: UplinkSendBudget?

    private var connection: NWConnection? {
        didSet {
            stateLock.lock()
            lockedConnection = connection
            stateLock.unlock()
        }
    }
    private var candidateConnections: [NWConnection] = []
    private var standbyReadyCandidates: [StandbyVoiceCandidate] = []
    private var handshakeInFlightConn: NWConnection?
    private var handshakeWatchdogWorkItem: DispatchWorkItem?
    private var connectWatchdogWorkItem: DispatchWorkItem?
    private var settledCandidates: Set<ObjectIdentifier> = []
    private var settledFailureCount: Int = 0
    private var totalCandidateCount: Int = 0

    private var voiceAttemptId: UInt64 = 0 {
        didSet {
            stateLock.lock()
            lockedAttemptId = voiceAttemptId
            stateLock.unlock()
        }
    }
    private var boundLogicalEpoch: UInt64 = 0 {
        didSet {
            stateLock.lock()
            lockedLogicalEpoch = boundLogicalEpoch
            stateLock.unlock()
        }
    }
    private var boundConfigGen: UInt64 = 0

    private let netQueue = DispatchQueue(
        label: "com.pockethud.voice.net",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )
    private let audioQueue = DispatchQueue(
        label: "com.pockethud.voice.audio",
        qos: .userInitiated,
        attributes: [],
        autoreleaseFrequency: .workItem
    )
    private var voiceRxBuf = Data()
    private var audioEngine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var audioObservers: [NSObjectProtocol] = []
    private var routeRecoveryWorkItem: DispatchWorkItem?
    private var interruptionRetryWorkItem: DispatchWorkItem?
    private var pendingReactivateSession = false
    private var isAudioInterrupted = false
    private var audioPlaybackReady = false
    private var speakerMutedForSilentSafety = false
    private var sessionEstablishedOnce = false
    private var engineConfigDirty = true
    private var initialAudioSetupDone = false
    private var installedRouteSignature: String = ""
    private var installedTapSampleRate: Double = 0
    private var installedTapChannels: AVAudioChannelCount = 0
    private var appliedCategoryMode: AVAudioSession.Mode? = nil
    private var appliedCategoryOptsRaw: UInt = 0
    private var lastPreferredInputUid: String = ""
    private var preferredInputRetryCount: Int = 0
    private var invalidInputRetryCount: Int = 0
    private var engineExceptionRetryCount: Int = 0
    private var silentSpeakerRecheckCount: Int = 0
    private var engineGeneration: UInt64 = 0
    private var inFlightDownlinkBuffers: Int = 0
    private var pendingStartupBuffers: [AVAudioPCMBuffer] = []
    private var upSeq: UInt32 = 0
    private var lastInboundRxTime: CFAbsoluteTime = 0
    private var lastPongTime: CFAbsoluteTime = 0
    private var pingTimer: Timer?
    private var savedBrightness: CGFloat?
    private let downFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    init() {
        installAudioObservers()
    }

    deinit {
        for obs in audioObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        audioObservers.removeAll()
    }

    var currentPairedSecret: String {
        return currentSecret
    }

    var currentPairedVoicePort: UInt16 {
        return savedVoicePort
    }

    var currentPairedHosts: [String] {
        return savedVoiceHosts
    }

    func isVoiceDesired(forEpoch epoch: UInt64) -> Bool {
        stateLock.lock()
        let ok = lockedVoiceDesired && (lockedLogicalEpoch == epoch)
        stateLock.unlock()
        return ok
    }

    private func recordInboundActivity(isPong: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        stateLock.lock()
        lastInboundRxTime = now
        if isPong {
            lastPongTime = now
        }
        stateLock.unlock()
    }

    private func currentLastPongTime() -> CFAbsoluteTime {
        stateLock.lock()
        let ts = lastPongTime
        stateLock.unlock()
        return ts
    }

    private func installAudioObservers() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        audioObservers.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] note in
                guard let self = self else { return }
                let reasonRaw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
                let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
                let deviceHotSwapped = (reason == .newDeviceAvailable || reason == .oldDeviceUnavailable)
                let forceCheck = (deviceHotSwapped || reason == .noSuitableRouteForCategory || reason == .routeConfigurationChange || reason == .wakeFromSleep)
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    if deviceHotSwapped {
                        // Gate `audioPlaybackReady = false` BEFORE pausing so incoming downlink packets during the 140ms hotplug settle NEVER call `play()`!
                        self.audioPlaybackReady = false
                        self.engineConfigDirty = true
                        self.playerNode.pause()
                        self.preferredInputRetryCount = 0
                        self.silentSpeakerRecheckCount = 0
                    } else if forceCheck {
                        self.audioPlaybackReady = false
                        self.engineConfigDirty = true
                    }
                    self.scheduleAudioRecoveryOnQueue(delay: 0.14, markConfigDirty: forceCheck, reactivateSession: deviceHotSwapped)
                }
            }
        )

        audioObservers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] note in
                guard let self = self else { return }
                let typeRaw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
                guard let intType = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    if intType == .began {
                        DispatchQueue.main.async { HoldDictation.shared.cancel() }
                        self.interruptionRetryWorkItem?.cancel()
                        self.interruptionRetryWorkItem = nil
                        self.isAudioInterrupted = true
                        self.audioPlaybackReady = false
                        self.engineConfigDirty = true
                        self.playerNode.pause()
                        if self.audioEngine.isRunning {
                            self.audioEngine.pause()
                        }
                    } else if intType == .ended {
                        self.attemptResumeFromInterruptionOnQueue(retriesRemaining: 3, initialDelay: 0.18)
                    }
                }
            }
        )

        audioObservers.append(
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { [weak self] _ in
                guard let self = self else { return }
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.interruptionRetryWorkItem?.cancel()
                    self.interruptionRetryWorkItem = nil
                    self.audioPlaybackReady = false
                    self.engineConfigDirty = true
                    self.audioEngine = AVAudioEngine()
                    self.playerNode = AVAudioPlayerNode()
                    self.appliedCategoryMode = nil
                    self.appliedCategoryOptsRaw = 0
                    self.installedRouteSignature = ""
                    self.preferredInputRetryCount = 0
                    self.engineExceptionRetryCount = 0
                    if self.isAudioInterrupted {
                        self.attemptResumeFromInterruptionOnQueue(retriesRemaining: 3, initialDelay: 0.25)
                    } else {
                        self.scheduleAudioRecoveryOnQueue(delay: 0.25, markConfigDirty: true, reactivateSession: true)
                    }
                }
            }
        )

        audioObservers.append(
            nc.addObserver(forName: Notification.Name.AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
                guard let self = self else { return }
                let srcId = (note.object as? AVAudioEngine).map(ObjectIdentifier.init)
                // Dispatch onto `audioQueue` BEFORE reading `self.audioEngine`!
                self.audioQueue.async { [weak self] in
                    guard let self = self, let srcId = srcId else { return }
                    if ObjectIdentifier(self.audioEngine) == srcId {
                        self.audioPlaybackReady = false
                        self.engineConfigDirty = true
                        self.scheduleAudioRecoveryOnQueue(delay: 0.12, markConfigDirty: true, reactivateSession: false)
                    }
                }
            }
        )
    }

    /// Called on `sceneDidBecomeActive`: NEVER blindly clears `isAudioInterrupted` if a phone/VoIP call is still holding audio;
    /// instead attempts `AVAudioSession.setActive(true)` on `audioQueue` with bounded retries in case `.ended` was missed!
    func onAppDidBecomeActive() {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            let snap = self.currentLockedSession()
            guard snap.connected else { return }
            if self.isAudioInterrupted {
                self.attemptResumeFromInterruptionOnQueue(retriesRemaining: 3, initialDelay: 0.12)
            } else if !self.audioEngine.isRunning || !self.audioPlaybackReady {
                self.scheduleAudioRecoveryOnQueue(delay: 0.10, markConfigDirty: true, reactivateSession: true)
            }
        }
    }

    /// Called immediately when `揣兜` (`phonePocketLocked`), `触控板` (`phoneManualBlackout`), or `externalGlassesConnected` changes
    /// so `.defaultToSpeaker` NEVER leaks audio in the office!
    func onSilentOrDisplayModeChanged() {
        let hub = SharedVoiceDesktopHub.shared
        let silentNow = (hub.phonePocketLocked || hub.phoneManualBlackout) && !hub.externalGlassesConnected
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            let snap = self.currentLockedSession()
            guard snap.connected, let conn = snap.conn else { return }
            self.silentSpeakerRecheckCount = 0
            if silentNow {
                let session = AVAudioSession.sharedInstance()
                if session.currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) {
                    self.audioPlaybackReady = false
                    self.playerNode.pause()
                }
            }
            self.reconcileAudioEngineOnQueue(conn: conn, attempt: snap.attempt, forceRebuild: false, reactivateSession: true)
        }
    }

    private func attemptResumeFromInterruptionOnQueue(retriesRemaining: Int, initialDelay: TimeInterval) {
        interruptionRetryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.interruptionRetryWorkItem = nil
            let snap = self.currentLockedSession()
            guard snap.connected, let conn = snap.conn else { return }
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setActive(true)
                self.isAudioInterrupted = false
                self.engineConfigDirty = true
                self.audioPlaybackReady = false
                self.reconcileAudioEngineOnQueue(conn: conn, attempt: snap.attempt, forceRebuild: true, reactivateSession: true)
            } catch {
                // Another phone/VoIP call still holds audio focus: keep `isAudioInterrupted = true` and retry boundedly.
                self.isAudioInterrupted = true
                self.audioPlaybackReady = false
                if retriesRemaining > 0 {
                    self.attemptResumeFromInterruptionOnQueue(retriesRemaining: retriesRemaining - 1, initialDelay: 0.65)
                }
            }
        }
        interruptionRetryWorkItem = work
        if initialDelay <= 0 {
            audioQueue.async(execute: work)
        } else {
            audioQueue.asyncAfter(deadline: .now() + initialDelay, execute: work)
        }
    }

    private func currentLockedSession() -> (connected: Bool, connecting: Bool, muted: Bool, attempt: UInt64, epoch: UInt64, conn: NWConnection?) {
        stateLock.lock()
        let snap = (lockedConnected, lockedConnecting, lockedMuted, lockedAttemptId, lockedLogicalEpoch, lockedConnection)
        stateLock.unlock()
        return snap
    }

    /// Smart 3-Tier Audio Routing + Actual `currentRoute.outputs` Verification:
    /// 1) Bluetooth Headset connected -> `.voiceChat` + `[.allowBluetooth]` + prefer `.bluetoothHFP` mic (zero speaker leak)
    /// 2) Bare USB-C AR Glasses attached (no BT earbuds) -> `.default` + `[.allowBluetooth]` (NO `.defaultToSpeaker`!)
    /// 3) Pocket-lock / Blackout Trackpad mode -> `.voiceChat` + `[.allowBluetooth]` + `overrideOutputAudioPort(.none)` + verify `.builtInSpeaker` is NOT active!
    /// 4) Normal standalone iPhone -> `.voiceChat` + `[.allowBluetooth, .defaultToSpeaker]`
    private func configureAudioSessionAndRoute(_ session: AVAudioSession, forceReactivate: Bool) throws -> (switched: Bool, routeSig: String, unsafeSpeakerActive: Bool) {
        let initialInputs = session.availableInputs ?? []
        let curOutTypes = session.currentRoute.outputs.map { $0.portType }
        let hasBtInput = initialInputs.contains(where: { $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE })
        let hasBtOutput = curOutTypes.contains(where: { $0 == .bluetoothHFP || $0 == .bluetoothLE || $0 == .bluetoothA2DP })
        let hasUsbOrHdmiOut = curOutTypes.contains(where: { $0 == .usbAudio || $0 == .HDMI || $0 == .displayPort })
        let hasUsbInput = initialInputs.contains(where: { $0.portType == .usbAudio })
        let hasWiredHeadset = curOutTypes.contains(where: { $0 == .headphones || $0 == .headsetMic })
        let hub = SharedVoiceDesktopHub.shared
        let glassesConnected = hub.externalGlassesConnected
        let silentPocketMode = (hub.phonePocketLocked || hub.phoneManualBlackout) && !glassesConnected

        let targetMode: AVAudioSession.Mode
        let targetOpts: AVAudioSession.CategoryOptions
        let forbidPhoneLoudspeaker: Bool
        if hasBtInput || hasBtOutput {
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth]
            forbidPhoneLoudspeaker = true
        } else if hasUsbOrHdmiOut || hasUsbInput || glassesConnected {
            targetMode = .default
            targetOpts = [.allowBluetooth]
            forbidPhoneLoudspeaker = false
        } else if hasWiredHeadset || silentPocketMode {
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth]
            forbidPhoneLoudspeaker = silentPocketMode
        } else {
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth, .defaultToSpeaker]
            forbidPhoneLoudspeaker = false
        }

        let needCategoryUpdate = forceReactivate || (appliedCategoryMode != targetMode) || (appliedCategoryOptsRaw != targetOpts.rawValue)
        if needCategoryUpdate {
            try session.setCategory(.playAndRecord, mode: targetMode, options: targetOpts)
            appliedCategoryMode = targetMode
            appliedCategoryOptsRaw = targetOpts.rawValue
        }
        if forceReactivate || needCategoryUpdate {
            try session.setActive(true)
        }
        if forbidPhoneLoudspeaker {
            try? session.overrideOutputAudioPort(.none)
        }

        let liveInputs = session.availableInputs ?? []
        let btIn = liveInputs.first(where: { $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE })
        let usbMicIn = liveInputs.first(where: { $0.portType == .usbAudio })

        var didSwitchRoute = false
        if let targetIn = btIn ?? usbMicIn {
            let alreadySelected = session.currentRoute.inputs.contains(where: { $0.uid == targetIn.uid })
            if alreadySelected {
                preferredInputRetryCount = 0
                lastPreferredInputUid = targetIn.uid
            } else {
                if lastPreferredInputUid != targetIn.uid {
                    lastPreferredInputUid = targetIn.uid
                    preferredInputRetryCount = 0
                }
                if preferredInputRetryCount < 2 {
                    preferredInputRetryCount += 1
                    do {
                        try session.setPreferredInput(targetIn)
                        didSwitchRoute = true
                    } catch {
                        // Do NOT report switched on error (prevents retry loop)
                    }
                }
            }
        } else {
            lastPreferredInputUid = ""
            preferredInputRetryCount = 0
            if session.preferredInput != nil {
                _ = try? session.setPreferredInput(nil)
            }
        }

        let postOutTypes = session.currentRoute.outputs.map { $0.portType }
        let unsafeSpeaker = silentPocketMode && postOutTypes.contains(.builtInSpeaker)
        let inSummary = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: ",")
        let outSummary = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: ",")
        let sig = "\(inSummary)->\(outSummary)|sr=\(Int(session.sampleRate))|silent=\(silentPocketMode ? 1 : 0)"
        return (didSwitchRoute, sig, unsafeSpeaker)
    }

    private func scheduleAudioRecovery(delay: TimeInterval = 0.14, markConfigDirty: Bool = false, reactivateSession: Bool = false) {
        audioQueue.async { [weak self] in
            self?.scheduleAudioRecoveryOnQueue(delay: delay, markConfigDirty: markConfigDirty, reactivateSession: reactivateSession)
        }
    }

    private func scheduleAudioRecoveryOnQueue(delay: TimeInterval = 0.14, markConfigDirty: Bool = false, reactivateSession: Bool = false) {
        if markConfigDirty {
            engineConfigDirty = true
            audioPlaybackReady = false
        }
        if reactivateSession {
            pendingReactivateSession = true
        }
        let snap = currentLockedSession()
        guard snap.connected, let conn = snap.conn else { return }

        routeRecoveryWorkItem?.cancel()
        let attempt = snap.attempt
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.routeRecoveryWorkItem = nil
            let reactivate = self.pendingReactivateSession
            self.pendingReactivateSession = false
            self.reconcileAudioEngineOnQueue(conn: conn, attempt: attempt, forceRebuild: false, reactivateSession: reactivate)
        }
        routeRecoveryWorkItem = work
        audioQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var currentSecret: String = ""
    private var voiceSessionDesired: Bool = false {
        didSet {
            stateLock.lock()
            lockedVoiceDesired = voiceSessionDesired
            stateLock.unlock()
        }
    }
    private var savedVoiceHosts: [String] = []
    private var savedVoicePort: UInt16 = 48020
    private var savedVoiceUser: String = "bytedance"
    private var savedVoicePass: String = ""
    private var activeAuthHex: String = ""
    private var activeSrvNonceHex: String = ""
    private var activeSrvEphPubHex: String = ""
    private var lastAutoUnlockSentTime: CFAbsoluteTime = 0
    @Published var macScreenLocked: Bool = false
    private var remoteAutoLockDisabled: Bool = false
    private var voiceReconnectWorkItem: DispatchWorkItem?
    private var closingDisconnectConn: NWConnection?
    private var closingDisconnectWorkItem: DispatchWorkItem?
    private var handshakeBgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var handshakeBgSafetyWorkItem: DispatchWorkItem?

    private func beginHandshakeBackgroundGuard() {
        let armOnMain = { [weak self] in
            guard let self = self else { return }
            self.handshakeBgSafetyWorkItem?.cancel()
            if self.handshakeBgTaskId == .invalid {
                self.handshakeBgTaskId = UIApplication.shared.beginBackgroundTask(withName: "ARMuxHandshakeGuard") { [weak self] in
                    self?.endHandshakeBackgroundGuard()
                }
            }
            let capWork = DispatchWorkItem { [weak self] in
                self?.endHandshakeBackgroundGuard()
            }
            self.handshakeBgSafetyWorkItem = capWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.5, execute: capWork)
        }
        if Thread.isMainThread {
            armOnMain()
        } else {
            DispatchQueue.main.async(execute: armOnMain)
        }
    }

    private func endHandshakeBackgroundGuard() {
        let endOnMain = { [weak self] in
            guard let self = self else { return }
            self.handshakeBgSafetyWorkItem?.cancel()
            self.handshakeBgSafetyWorkItem = nil
            if self.handshakeBgTaskId != .invalid {
                let tid = self.handshakeBgTaskId
                self.handshakeBgTaskId = .invalid
                UIApplication.shared.endBackgroundTask(tid)
            }
        }
        if Thread.isMainThread {
            endOnMain()
        } else {
            DispatchQueue.main.async(execute: endOnMain)
        }
    }

    func applyColdStartSavedEndpoint(hosts: [String], port: UInt16, macUser: String) {
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        if !cleanHosts.isEmpty {
            savedVoiceHosts = cleanHosts
        }
        if IOSVoiceCodeParser.isValidVoicePort(port) {
            savedVoicePort = port
        }
        let trimmedUser = macUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            macVncUser = trimmedUser
            savedVoiceUser = trimmedUser
        }
    }

    private func cancelDetachedClosingDisconnectConn() {
        closingDisconnectWorkItem?.cancel()
        closingDisconnectWorkItem = nil
        closingDisconnectConn?.cancel()
        closingDisconnectConn = nil
    }

    var hasEffectiveUnlockPassword: Bool {
        let mem = savedVoicePass.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mem.isEmpty { return true }
        return !IOSMacPasswordVault.load().password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func clearSensitiveTargetMemoryOnSwitch() {
        cancelDetachedClosingDisconnectConn()
        savedVoicePass = ""
        activeAuthHex = ""
        activeSrvNonceHex = ""
        activeSrvEphPubHex = ""
        remoteAutoLockDisabled = false
    }

    func clearRuntimePairingMemory() {
        cancelDetachedClosingDisconnectConn()
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        activeHost = ""
        currentSecret = ""
        savedVoiceHosts = []
        savedVoicePort = 48020
        savedVoiceUser = "bytedance"
        savedVoicePass = ""
        macVncUser = "bytedance"
        activeAuthHex = ""
        activeSrvNonceHex = ""
        activeSrvEphPubHex = ""
        discoveredCodeUpdate = ""
        statusMessage = ""
        feishuStatusMessage = ""
        macScreenLocked = false
        remoteAutoLockDisabled = false
    }

    func sendEndAndTeardownForPurge() {
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        endHandshakeBackgroundGuard()
        let activeConn = connection
        connection = nil
        if let conn = activeConn {
            let reasonBody = Array("END_REASON:PURGE".utf8)
            let endBody = Array("END_SESSION".utf8)
            var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(reasonBody.count)])
            frame.append(contentsOf: reasonBody)
            frame.append(contentsOf: [0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(endBody.count)])
            frame.append(contentsOf: endBody)
            conn.send(content: frame, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.18) {
                    conn.cancel()
                }
            })
        }
        disconnect(message: "")
    }

    func teardownForPurgeOnly() {
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        disconnect(message: "")
    }

    func stopUponLogicalSuperseded(message: String) {
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        disconnect(message: message)
    }

    /// Triggers X25519 ECDH encrypted unlock -> Mac 127.0.0.1:5900 ARD loopback unlock whenever Mac is locked!
    /// `force`: bypasses the 3.2s duplicate-send throttle (e.g. upon fresh socket handshake).
    /// `userInitiated`: ONLY true when the user explicitly taps the Unlock button in UI (clears `manualLockLatchedEpoch` & sends `USER_UNLOCK_INTENT`).
    func triggerEncryptedUnlock(overridePassword: String? = nil, force: Bool = false, userInitiated: Bool = false) {
        let ep = boundLogicalEpoch
        let cfgGen = boundConfigGen
        guard SharedVoiceDesktopHub.shared.isEpochActive(ep) else { return }
        if userInitiated {
            SharedVoiceDesktopHub.shared.clearManualMacLockLatch()
        } else if SharedVoiceDesktopHub.shared.isManualMacLockLatched(forEpoch: ep) {
            return
        }
        if let ov = overridePassword?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty {
            savedVoicePass = ov
            SharedVoiceDesktopHub.shared.onVoiceHandshakeSucceeded(
                host: activeHost.isEmpty ? (savedVoiceHosts.first ?? "") : activeHost,
                voicePort: savedVoicePort,
                macUser: savedVoiceUser,
                macPass: ov,
                logicalEpoch: ep,
                configGen: cfgGen
            )
        }
        let candidatePass = !savedVoicePass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? savedVoicePass.trimmingCharacters(in: .whitespacesAndNewlines)
            : IOSMacPasswordVault.load().password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidatePass.isEmpty else { return }

        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastAutoUnlockSentTime) < 3.2 {
            return
        }
        guard connected, !activeAuthHex.isEmpty, !activeSrvNonceHex.isEmpty, !activeSrvEphPubHex.isEmpty else {
            return
        }
        if userInitiated {
            sendCommand("USER_UNLOCK_INTENT", haptic: false)
        }
        if let sealedCmd = IOSVoiceCodeParser.sealUnlockEnvelope(
            authHex: activeAuthHex,
            srvNonceHex: activeSrvNonceHex,
            srvEphPubHex: activeSrvEphPubHex,
            macUser: savedVoiceUser.isEmpty ? macVncUser : savedVoiceUser,
            macPass: candidatePass
        ) {
            lastAutoUnlockSentTime = now
            feishuStatusMessage = "网络已恢复，正在通过本机 127.0.0.1:5900 自动解锁电脑..."
            sendCommand(sealedCmd, haptic: false)
        }
    }

    func connectAllInOne(rawInput: String, macUser: String, macPassword: String, rememberPassword: Bool = true) {
        guard let target = IOSVoiceCodeParser.parseTarget(rawInput), !target.hosts.isEmpty else {
            statusMessage = "请输入电脑端显示的连接码"
            return
        }
        cancelDetachedClosingDisconnectConn()
        beginHandshakeBackgroundGuard()
        let cleanCode = target.displayShortCode
        let cleanUser = macUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? macVncUser
            : macUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextSecret = target.secret.uppercased()
        let confirmedRoute = IOSMacPasswordVault.loadRouteMetadataOnly()
        let matchesConfirmedSecret = confirmedRoute.rememberEnabled &&
            !confirmedRoute.secret.isEmpty &&
            confirmedRoute.secret.uppercased() == nextSecret
        let secretChanged = (!currentSecret.isEmpty && currentSecret != nextSecret) ||
            (!confirmedRoute.secret.isEmpty && confirmedRoute.secret.uppercased() != nextSecret)

        let (myEpoch, myCfgGen) = SharedVoiceDesktopHub.shared.beginNewLogicalSession(bumpConfigGen: secretChanged)
        boundLogicalEpoch = myEpoch
        boundConfigGen = myCfgGen
        currentSecret = nextSecret
        remoteAutoLockDisabled = false

        let cachedForSec = matchesConfirmedSecret
            ? IOSVoiceCodeParser.sanitizeHostList(confirmedRoute.candidateIps + IOSVoiceCodeParser.savedIps(forSecret: currentSecret), maxCount: 6)
            : []
        let allHosts = IOSVoiceCodeParser.sanitizeHostList(target.hosts + cachedForSec, maxCount: 6)
        guard !allHosts.isEmpty else {
            statusMessage = "未解析到有效电脑地址"
            return
        }

        // Keep new target ephemeral in `PendingPairingCandidate` during connection; ONLY commit to `IOSMacPasswordVault`
        // AFTER peer authentication succeeds AND transactional Keychain+UserDefaults persistence succeeds!
        SharedVoiceDesktopHub.shared.stagePendingPairing(
            SharedVoiceDesktopHub.PendingPairingCandidate(
                displayShortCode: cleanCode,
                canonicalSpec: target.canonicalPairingSpec,
                secret: currentSecret,
                candidateIps: allHosts,
                port: target.port,
                macUser: cleanUser,
                macPassword: macPassword,
                rememberRequested: rememberPassword,
                logicalEpoch: myEpoch,
                configGen: myCfgGen
            )
        )
        macVncUser = cleanUser
        feishuStatusMessage = ""
        micPermissionDenied = false
        sessionEstablishedOnce = false
        voiceSessionDesired = true
        savedVoiceHosts = allHosts
        savedVoicePort = target.port
        savedVoiceUser = cleanUser
        savedVoicePass = macPassword
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil

        let capturedSec = currentSecret
        // Parallel 1-packet UDP LAN discovery bound to `(myEpoch, myCfgGen)` so cleared/switched/unconfirmed targets NEVER write back stale IPs!
        IOSVoiceCodeParser.discoverMacViaUdpBroadcast(secret: capturedSec, port: target.port) { [weak self] foundIp in
            guard let self = self,
                  let ip = foundIp,
                  self.voiceSessionDesired,
                  self.boundLogicalEpoch == myEpoch,
                  self.boundConfigGen == myCfgGen,
                  SharedVoiceDesktopHub.shared.currentConfigGeneration() == myCfgGen,
                  SharedVoiceDesktopHub.shared.isEpochActive(myEpoch),
                  self.currentSecret == capturedSec else {
                return
            }
            self.savedVoiceHosts = IOSVoiceCodeParser.sanitizeHostList([ip] + self.savedVoiceHosts, maxCount: 6)
            SharedVoiceDesktopHub.shared.updateDiscoveredMacIps([ip], logicalEpoch: myEpoch, configGen: myCfgGen)
            var nextShort: String? = nil
            if let ipTok = IOSVoiceCodeParser.encodeIpv4(ip) {
                let codeUpd = "\(ipTok)-\(capturedSec)"
                nextShort = codeUpd
                self.discoveredCodeUpdate = codeUpd
            }
            SharedVoiceDesktopHub.shared.updatePendingPairingDiscoveredIps(
                secret: capturedSec,
                ips: [ip],
                latestShortCode: nextShort,
                logicalEpoch: myEpoch,
                configGen: myCfgGen
            )
            let curConfirmed = IOSMacPasswordVault.loadRouteMetadataOnly()
            if curConfirmed.rememberEnabled && curConfirmed.secret.uppercased() == capturedSec {
                IOSVoiceCodeParser.mergeSavedIps(secret: capturedSec, ips: [ip])
                IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: capturedSec, ips: [ip], latestShortCode: nextShort)
            }
            if !self.connected && !self.connecting {
                self.raceCandidates(
                    hosts: self.savedVoiceHosts,
                    port: self.savedVoicePort,
                    secret: capturedSec,
                    macUser: self.savedVoiceUser,
                    macPass: self.savedVoicePass,
                    logicalEpoch: myEpoch,
                    configGen: myCfgGen
                )
            }
        }

        if AVAudioSession.sharedInstance().recordPermission == .granted {
            SharedVoiceDesktopHub.shared.startDesktopStreams(
                hosts: allHosts,
                voicePort: target.port,
                secret: capturedSec,
                username: cleanUser,
                password: macPassword,
                logicalEpoch: myEpoch
            )
            raceCandidates(
                hosts: allHosts,
                port: target.port,
                secret: capturedSec,
                macUser: cleanUser,
                macPass: macPassword,
                logicalEpoch: myEpoch,
                configGen: myCfgGen
            )
            return
        }

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self,
                      self.voiceSessionDesired,
                      self.boundLogicalEpoch == myEpoch,
                      self.boundConfigGen == myCfgGen,
                      SharedVoiceDesktopHub.shared.currentConfigGeneration() == myCfgGen,
                      SharedVoiceDesktopHub.shared.isEpochActive(myEpoch) else {
                    return
                }
                SharedVoiceDesktopHub.shared.startDesktopStreams(
                    hosts: allHosts,
                    voicePort: target.port,
                    secret: capturedSec,
                    username: cleanUser,
                    password: macPassword,
                    logicalEpoch: myEpoch
                )
                if !granted {
                    self.micPermissionDenied = true
                    self.voiceSessionDesired = false
                    self.statusMessage = "未开启麦克风（桌面投屏已继续连接，点此提示可前往系统设置开启）"
                    return
                }
                self.raceCandidates(
                    hosts: allHosts,
                    port: target.port,
                    secret: capturedSec,
                    macUser: cleanUser,
                    macPass: macPassword,
                    logicalEpoch: myEpoch,
                    configGen: myCfgGen
                )
            }
        }
    }

    private func raceCandidates(
        hosts: [String],
        port: UInt16,
        secret: String,
        macUser: String,
        macPass: String,
        logicalEpoch: UInt64,
        configGen: UInt64
    ) {
        let cleanHosts = IOSVoiceCodeParser.sanitizeHostList(hosts, maxCount: 6)
        guard !cleanHosts.isEmpty,
              IOSVoiceCodeParser.isValidVoicePort(port),
              boundLogicalEpoch == logicalEpoch,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
              SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen else {
            return
        }

        teardownActiveVoiceConnectionOnly()
        beginHandshakeBackgroundGuard()
        voiceAttemptId &+= 1
        let attempt = voiceAttemptId
        settledCandidates.removeAll()
        standbyReadyCandidates.removeAll()
        handshakeInFlightConn = nil
        settledFailureCount = 0
        totalCandidateCount = cleanHosts.count
        connecting = true
        statusMessage = ""
        let authHex = IOSVoiceCodeParser.authHex(secret: secret)
        netQueue.async { [weak self] in
            self?.voiceRxBuf.removeAll(keepingCapacity: true)
        }

        let timeoutSec = 3.8 + Double(max(0, cleanHosts.count - 1)) * 0.15
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.voiceAttemptId == attempt,
                  self.boundLogicalEpoch == logicalEpoch,
                  self.connecting,
                  !self.connected else {
                return
            }
            if !SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) {
                self.teardownActiveVoiceConnectionOnly()
                self.connecting = false
                return
            }
            if SharedVoiceDesktopHub.shared.video.connected || self.sessionEstablishedOnce {
                self.teardownActiveVoiceConnectionOnly()
                self.connecting = false
                self.scheduleVoiceReconnectIfNeeded(delay: 0.55, logicalEpoch: logicalEpoch, configGen: configGen)
            } else {
                SharedVoiceDesktopHub.shared.markLogicalSessionUserStopped()
                SharedVoiceDesktopHub.shared.stopAllDesktopStreams()
                self.voiceSessionDesired = false
                self.disconnect(message: "无法连接电脑：不同 Wi-Fi 下请确认手机已开启飞连 VPN")
            }
        }
        connectWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: watchdog)

        for (idx, host) in cleanHosts.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self,
                      self.voiceAttemptId == attempt,
                      self.boundLogicalEpoch == logicalEpoch,
                      self.connecting,
                      !self.connected,
                      SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) else {
                    return
                }
                let tcpOpts = NWProtocolTCP.Options()
                tcpOpts.noDelay = true
                tcpOpts.connectionTimeout = 3
                tcpOpts.enableKeepalive = true
                tcpOpts.keepaliveIdle = 5
                tcpOpts.keepaliveInterval = 2
                tcpOpts.keepaliveCount = 3
                let params = NWParameters(tls: nil, tcp: tcpOpts)
                guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
                self.candidateConnections.append(conn)

                conn.stateUpdateHandler = { [weak self] state in
                    DispatchQueue.main.async {
                        guard let self = self,
                              self.voiceAttemptId == attempt,
                              self.boundLogicalEpoch == logicalEpoch else { return }
                        switch state {
                        case .ready:
                            self.handleVoiceCandidateReady(
                                conn: conn,
                                host: host,
                                attempt: attempt,
                                logicalEpoch: logicalEpoch,
                                configGen: configGen,
                                authHex: authHex,
                                macUser: macUser,
                                macPass: macPass
                            )
                        case .failed:
                            if self.connection === conn {
                                self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                            } else {
                                self.settleVoiceCandidateFailure(
                                    conn: conn,
                                    attempt: attempt,
                                    logicalEpoch: logicalEpoch,
                                    configGen: configGen,
                                    authHex: authHex,
                                    macUser: macUser,
                                    macPass: macPass,
                                    unauthorized: false
                                )
                            }
                        case .cancelled:
                            if self.connection === conn {
                                self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                            } else if !self.connected {
                                self.settleVoiceCandidateFailure(
                                    conn: conn,
                                    attempt: attempt,
                                    logicalEpoch: logicalEpoch,
                                    configGen: configGen,
                                    authHex: authHex,
                                    macUser: macUser,
                                    macPass: macPass,
                                    unauthorized: false
                                )
                            }
                        default:
                            break
                        }
                    }
                }
                conn.start(queue: self.netQueue)
            }
        }
    }

    private func handleVoiceCandidateReady(
        conn: NWConnection,
        host: String,
        attempt: UInt64,
        logicalEpoch: UInt64,
        configGen: UInt64,
        authHex: String,
        macUser: String,
        macPass: String
    ) {
        guard voiceSessionDesired, !connected, connecting,
              voiceAttemptId == attempt, boundLogicalEpoch == logicalEpoch,
              !settledCandidates.contains(ObjectIdentifier(conn)) else {
            return
        }
        if handshakeInFlightConn == nil {
            startSingleFlightVoiceHandshake(
                conn: conn,
                host: host,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                configGen: configGen,
                authHex: authHex,
                macUser: macUser,
                macPass: macPass
            )
        } else if !standbyReadyCandidates.contains(where: { $0.conn === conn }) {
            standbyReadyCandidates.append(StandbyVoiceCandidate(conn: conn, host: host))
        }
    }

    private func startSingleFlightVoiceHandshake(
        conn: NWConnection,
        host: String,
        attempt: UInt64,
        logicalEpoch: UInt64,
        configGen: UInt64,
        authHex: String,
        macUser: String,
        macPass: String
    ) {
        handshakeInFlightConn = conn
        handshakeWatchdogWorkItem?.cancel()
        let hsWatchdog = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.voiceAttemptId == attempt,
                  self.boundLogicalEpoch == logicalEpoch,
                  self.handshakeInFlightConn === conn,
                  !self.connected else {
                return
            }
            self.settleVoiceCandidateFailure(
                conn: conn,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                configGen: configGen,
                authHex: authHex,
                macUser: macUser,
                macPass: macPass,
                unauthorized: false
            )
        }
        handshakeWatchdogWorkItem = hsWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: hsWatchdog)
        performHandshake(
            conn: conn,
            attempt: attempt,
            logicalEpoch: logicalEpoch,
            configGen: configGen,
            host: host,
            authHex: authHex,
            macUser: macUser,
            macPass: macPass
        )
    }

    private func settleVoiceCandidateFailure(
        conn: NWConnection,
        attempt: UInt64,
        logicalEpoch: UInt64,
        configGen: UInt64,
        authHex: String,
        macUser: String,
        macPass: String,
        unauthorized: Bool
    ) {
        guard voiceAttemptId == attempt, boundLogicalEpoch == logicalEpoch else { return }
        if connected {
            if connection !== conn { conn.cancel() }
            return
        }
        let oid = ObjectIdentifier(conn)
        guard !settledCandidates.contains(oid) else { return }
        settledCandidates.insert(oid)
        standbyReadyCandidates.removeAll(where: { $0.conn === conn })
        conn.cancel()

        if unauthorized {
            connectWatchdogWorkItem?.cancel()
            connectWatchdogWorkItem = nil
            handshakeWatchdogWorkItem?.cancel()
            handshakeWatchdogWorkItem = nil
            SharedVoiceDesktopHub.shared.markLogicalSessionUserStopped()
            SharedVoiceDesktopHub.shared.stopAllDesktopStreams()
            voiceSessionDesired = false
            disconnect(message: "密钥校验未通过，请核对连接码")
            return
        }

        settledFailureCount += 1

        if handshakeInFlightConn === conn {
            handshakeInFlightConn = nil
            handshakeWatchdogWorkItem?.cancel()
            handshakeWatchdogWorkItem = nil
            while !standbyReadyCandidates.isEmpty {
                let nextItem = standbyReadyCandidates.removeFirst()
                if !settledCandidates.contains(ObjectIdentifier(nextItem.conn)) {
                    startSingleFlightVoiceHandshake(
                        conn: nextItem.conn,
                        host: nextItem.host,
                        attempt: attempt,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen,
                        authHex: authHex,
                        macUser: macUser,
                        macPass: macPass
                    )
                    return
                }
            }
        }

        if handshakeInFlightConn == nil && standbyReadyCandidates.isEmpty && settledFailureCount >= totalCandidateCount {
            connectWatchdogWorkItem?.cancel()
            connectWatchdogWorkItem = nil
            teardownActiveVoiceConnectionOnly()
            connecting = false
            if voiceSessionDesired &&
               SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch) &&
               (SharedVoiceDesktopHub.shared.video.connected || sessionEstablishedOnce) {
                scheduleVoiceReconnectIfNeeded(delay: 0.75, logicalEpoch: logicalEpoch, configGen: configGen)
            } else {
                SharedVoiceDesktopHub.shared.markLogicalSessionUserStopped()
                SharedVoiceDesktopHub.shared.stopAllDesktopStreams()
                voiceSessionDesired = false
                disconnect(message: "连接失败：请确认已开飞连 VPN 且连接码一致")
            }
        }
    }

    private func performHandshake(
        conn: NWConnection,
        attempt: UInt64,
        logicalEpoch: UInt64,
        configGen: UInt64,
        host: String,
        authHex: String,
        macUser: String,
        macPass: String
    ) {
        let hello = Data("HELLO PHV2\n".utf8)
        conn.send(content: hello, completion: .contentProcessed { [weak self] err in
            if err != nil {
                DispatchQueue.main.async {
                    self?.settleVoiceCandidateFailure(
                        conn: conn,
                        attempt: attempt,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen,
                        authHex: authHex,
                        macUser: macUser,
                        macPass: macPass,
                        unauthorized: false
                    )
                }
                return
            }
            self?.readVoiceHandshakeLine(
                conn: conn,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                configGen: configGen,
                host: host,
                authHex: authHex,
                awaitingChallenge: true,
                srvNonceHex: "",
                srvEphPubHex: "",
                macUser: macUser,
                macPass: macPass,
                lineBuf: Data()
            )
        })
    }

    /// Challenge-response PHV2 + X25519 ECDH handshake ("CHALLENGE <nonce> <pub>" -> "AUTH2 <hmac>" -> "OK PHV1 ... NONCE=... PUB=...")!
    private func readVoiceHandshakeLine(
        conn: NWConnection,
        attempt: UInt64,
        logicalEpoch: UInt64,
        configGen: UInt64,
        host: String,
        authHex: String,
        awaitingChallenge: Bool,
        srvNonceHex: String,
        srvEphPubHex: String,
        macUser: String,
        macPass: String,
        lineBuf: Data
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] chunk, _, isComplete, rxErr in
            guard let self = self else { return }
            if rxErr != nil || ((chunk == nil || chunk!.isEmpty) && isComplete) {
                DispatchQueue.main.async {
                    self.settleVoiceCandidateFailure(
                        conn: conn,
                        attempt: attempt,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen,
                        authHex: authHex,
                        macUser: macUser,
                        macPass: macPass,
                        unauthorized: false
                    )
                }
                return
            }
            var accum = lineBuf
            if let c = chunk, !c.isEmpty {
                accum.append(c)
            }
            if let nlIdx = accum.firstIndex(of: 0x0A) {
                let lineData = accum.subdata(in: 0..<nlIdx)
                let remainder = (nlIdx + 1 < accum.count) ? accum.subdata(in: (nlIdx + 1)..<accum.count) : Data()
                let resp = (String(data: lineData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                if awaitingChallenge, resp.hasPrefix("CHALLENGE ") {
                    let tokens = resp.dropFirst("CHALLENGE ".count).split(separator: " ").map(String.init)
                    guard let challNonce = tokens.first, challNonce.count == 32 else {
                        DispatchQueue.main.async {
                            self.settleVoiceCandidateFailure(
                                conn: conn,
                                attempt: attempt,
                                logicalEpoch: logicalEpoch,
                                configGen: configGen,
                                authHex: authHex,
                                macUser: macUser,
                                macPass: macPass,
                                unauthorized: false
                            )
                        }
                        return
                    }
                    let challPub = tokens.count >= 2 ? tokens[1] : ""
                    let hmacHex = IOSVoiceCodeParser.computeAuth2HmacHex(authHex: authHex, srvNonceHex: challNonce)
                    let auth2 = Data("AUTH2 \(hmacHex)\n".utf8)
                    conn.send(content: auth2, completion: .contentProcessed { [weak self] sendErr in
                        if sendErr != nil {
                            DispatchQueue.main.async {
                                self?.settleVoiceCandidateFailure(
                                    conn: conn,
                                    attempt: attempt,
                                    logicalEpoch: logicalEpoch,
                                    configGen: configGen,
                                    authHex: authHex,
                                    macUser: macUser,
                                    macPass: macPass,
                                    unauthorized: false
                                )
                            }
                            return
                        }
                        self?.readVoiceHandshakeLine(
                            conn: conn,
                            attempt: attempt,
                            logicalEpoch: logicalEpoch,
                            configGen: configGen,
                            host: host,
                            authHex: authHex,
                            awaitingChallenge: false,
                            srvNonceHex: challNonce,
                            srvEphPubHex: challPub,
                            macUser: macUser,
                            macPass: macPass,
                            lineBuf: remainder
                        )
                    })
                    return
                }

                guard resp.hasPrefix("OK PHV1") else {
                    let isUnauth = resp.lowercased().contains("unauthorized")
                    DispatchQueue.main.async {
                        self.settleVoiceCandidateFailure(
                            conn: conn,
                            attempt: attempt,
                            logicalEpoch: logicalEpoch,
                            configGen: configGen,
                            authHex: authHex,
                            macUser: macUser,
                            macPass: macPass,
                            unauthorized: isUnauth
                        )
                    }
                    return
                }

                var effectiveNonce = srvNonceHex
                var effectivePub = srvEphPubHex
                var srvMacHex = ""
                var handshakeUser = ""
                for tok in resp.split(separator: " ") {
                    if tok.hasPrefix("NONCE="), tok.count >= 38 {
                        effectiveNonce = String(tok.dropFirst(6).prefix(32))
                    } else if tok.hasPrefix("PUB="), tok.count >= 68 {
                        effectivePub = String(tok.dropFirst(4).prefix(64))
                    } else if tok.hasPrefix("SMAC="), tok.count >= 69 {
                        srvMacHex = String(tok.dropFirst(5).prefix(64))
                    } else if tok.hasPrefix("USER="), tok.count > 5 {
                        handshakeUser = String(tok.dropFirst(5))
                    }
                }
                guard IOSVoiceCodeParser.verifyServerPubMac(
                    authHex: authHex,
                    srvNonceHex: effectiveNonce,
                    srvEphPubHex: effectivePub,
                    srvMacHex: srvMacHex
                ) else {
                    DispatchQueue.main.async {
                        self.settleVoiceCandidateFailure(
                            conn: conn,
                            attempt: attempt,
                            logicalEpoch: logicalEpoch,
                            configGen: configGen,
                            authHex: authHex,
                            macUser: macUser,
                            macPass: macPass,
                            unauthorized: false
                        )
                    }
                    return
                }
                let capturedRemainder = remainder

                DispatchQueue.main.async { [weak self] in
                    let oid = ObjectIdentifier(conn)
                    guard let self = self,
                          self.voiceSessionDesired,
                          self.connecting,
                          !self.connected,
                          self.voiceAttemptId == attempt,
                          self.boundLogicalEpoch == logicalEpoch,
                          self.boundConfigGen == configGen,
                          SharedVoiceDesktopHub.shared.currentLogicalSessionEpoch() == logicalEpoch,
                          SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
                          SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen,
                          self.handshakeInFlightConn === conn,
                          !self.settledCandidates.contains(oid) else {
                        conn.cancel()
                        return
                    }
                    self.settledCandidates.insert(oid)
                    self.connectWatchdogWorkItem?.cancel()
                    self.connectWatchdogWorkItem = nil
                    self.handshakeWatchdogWorkItem?.cancel()
                    self.handshakeWatchdogWorkItem = nil
                    self.handshakeInFlightConn = nil
                    self.standbyReadyCandidates.removeAll()
                    for other in self.candidateConnections where other !== conn {
                        self.settledCandidates.insert(ObjectIdentifier(other))
                        other.cancel()
                    }
                    self.candidateConnections.removeAll()

                    let connBudget = UplinkSendBudget(limit: 12)
                    self.stateLock.lock()
                    self.activeUplinkBudget?.invalidateAll()
                    self.activeUplinkBudget = connBudget
                    self.stateLock.unlock()

                    self.connection = conn
                    self.connecting = false
                    self.connected = true
                    self.sessionEstablishedOnce = true
                    self.activeHost = host
                    self.activeAuthHex = authHex
                    self.activeSrvNonceHex = effectiveNonce
                    self.activeSrvEphPubHex = effectivePub
                    let resolvedUser = !handshakeUser.isEmpty ? handshakeUser : macUser
                    self.macVncUser = resolvedUser
                    self.savedVoiceUser = resolvedUser
                    SharedVoiceDesktopHub.shared.confirmPendingPairingIfAuthenticated(
                        verifiedHost: host,
                        resolvedMacUser: resolvedUser,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen
                    )
                    IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: self.currentSecret, ips: [host], macUser: resolvedUser)
                    self.statusMessage = ""
                    self.recordInboundActivity(isPong: true)

                    let sessToken = SharedVoiceDesktopHub.shared.currentLogicalSessionToken()
                    if IOSVoiceCodeParser.isValidSessionTokenHex(sessToken) {
                        self.sendCommand("CLIENT_SESS:\(sessToken)", haptic: false)
                    }
                    self.triggerEncryptedUnlock(overridePassword: macPass, force: true, userInitiated: false)
                    if self.muted {
                        self.sendCommand("MUTE_AI_NOW", haptic: false)
                    }

                    SharedVoiceDesktopHub.shared.onVoiceHandshakeSucceeded(
                        host: host,
                        voicePort: self.savedVoicePort,
                        macUser: resolvedUser,
                        macPass: macPass,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen
                    )
                    SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()

                    self.pingTimer?.invalidate()
                    self.pingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                        guard let self = self,
                              self.connected,
                              self.voiceAttemptId == attempt,
                              self.boundLogicalEpoch == logicalEpoch,
                              let activeConn = self.connection,
                              activeConn === conn else { return }
                        if CFAbsoluteTimeGetCurrent() - self.currentLastPongTime() > 9.5 {
                            self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                            return
                        }
                        let ping = Data([0x50, 0x48, 0x56, 0x31, 0x04, 0x00, 0x00, 0x00])
                        activeConn.send(content: ping, completion: .contentProcessed { [weak self] sendErr in
                            if sendErr != nil {
                                DispatchQueue.main.async {
                                    self?.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                                }
                            }
                        })
                    }
                    self.startAudioSessionInBackground(conn: conn, attempt: attempt)
                    self.netQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.voiceRxBuf = capturedRemainder
                        self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                    }
                }
                return
            }
            if accum.count > 256 || isComplete {
                DispatchQueue.main.async {
                    self.settleVoiceCandidateFailure(
                        conn: conn,
                        attempt: attempt,
                        logicalEpoch: logicalEpoch,
                        configGen: configGen,
                        authHex: authHex,
                        macUser: macUser,
                        macPass: macPass,
                        unauthorized: false
                    )
                }
                return
            }
            self.readVoiceHandshakeLine(
                conn: conn,
                attempt: attempt,
                logicalEpoch: logicalEpoch,
                configGen: configGen,
                host: host,
                authHex: authHex,
                awaitingChallenge: awaitingChallenge,
                srvNonceHex: srvNonceHex,
                srvEphPubHex: srvEphPubHex,
                macUser: macUser,
                macPass: macPass,
                lineBuf: accum
            )
        }
    }

    func dimPhoneScreenBrightness() {
        let phoneScr = SharedVoiceDesktopHub.shared.phoneScreen ?? UIScreen.main
        let cur = phoneScr.brightness
        if savedBrightness == nil {
            savedBrightness = cur > 0.03 ? cur : 0.55
        }
        phoneScr.brightness = 0.01
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func restorePhoneScreenBrightnessOnly() {
        let phoneScr = SharedVoiceDesktopHub.shared.phoneScreen ?? UIScreen.main
        if let orig = savedBrightness {
            phoneScr.brightness = orig
            savedBrightness = nil
        }
    }

    func restorePhoneScreenBrightness() {
        restorePhoneScreenBrightnessOnly()
        let hub = SharedVoiceDesktopHub.shared
        if !hub.isAnySessionActive && !hub.externalGlassesConnected {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func startAudioSessionInBackground(conn: NWConnection, attempt: UInt64) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.initialAudioSetupDone = false
            self.audioPlaybackReady = false
            self.preferredInputRetryCount = 0
            self.invalidInputRetryCount = 0
            self.engineExceptionRetryCount = 0
            self.silentSpeakerRecheckCount = 0
            if self.isAudioInterrupted {
                // Attempt bounded reactivation first rather than blindly clearing `isAudioInterrupted` if a call is still active!
                self.attemptResumeFromInterruptionOnQueue(retriesRemaining: 2, initialDelay: 0.0)
            } else {
                self.reconcileAudioEngineOnQueue(conn: conn, attempt: attempt, forceRebuild: true, reactivateSession: true)
            }
        }
    }

    private func reconcileAudioEngineOnQueue(
        conn: NWConnection,
        attempt: UInt64,
        forceRebuild: Bool,
        reactivateSession: Bool
    ) {
        let snap = currentLockedSession()
        guard snap.connected, snap.attempt == attempt, snap.conn === conn, !isAudioInterrupted else { return }

        stateLock.lock()
        let budgetOpt = activeUplinkBudget
        stateLock.unlock()

        do {
            let session = AVAudioSession.sharedInstance()
            let (switchedRoute, routeSig, unsafeSpeaker) = try configureAudioSessionAndRoute(
                session,
                forceReactivate: forceRebuild || reactivateSession
            )
            speakerMutedForSilentSafety = unsafeSpeaker
            if switchedRoute {
                audioPlaybackReady = false
                scheduleAudioRecoveryOnQueue(delay: 0.22, markConfigDirty: true, reactivateSession: false)
                return
            }

            let snapAfter = currentLockedSession()
            guard snapAfter.connected, snapAfter.attempt == attempt, snapAfter.conn === conn, !isAudioInterrupted else { return }

            let curTapFormat = audioEngine.inputNode.outputFormat(forBus: 0)
            let curHwInFormat = audioEngine.inputNode.inputFormat(forBus: 0)
            let curValidInput = curTapFormat.sampleRate > 0 &&
                curTapFormat.channelCount > 0 &&
                curHwInFormat.sampleRate > 0 &&
                curHwInFormat.channelCount > 0 &&
                abs(curTapFormat.sampleRate - curHwInFormat.sampleRate) < 1.0

            let routeChanged = (routeSig != installedRouteSignature)
            let formatChanged = (abs(curTapFormat.sampleRate - installedTapSampleRate) > 0.5) ||
                                (curTapFormat.channelCount != installedTapChannels)
            let needsRebuild = forceRebuild || engineConfigDirty || routeChanged || !audioEngine.isRunning || formatChanged

            if !needsRebuild {
                audioEngine.mainMixerNode.outputVolume = 1.0
                if unsafeSpeaker {
                    playerNode.volume = 0.0
                    playerNode.pause()
                    audioPlaybackReady = false
                    if silentSpeakerRecheckCount < 3 {
                        silentSpeakerRecheckCount += 1
                        scheduleAudioRecoveryOnQueue(delay: 0.25, markConfigDirty: false, reactivateSession: true)
                    }
                    return
                }
                silentSpeakerRecheckCount = 0
                playerNode.volume = 1.0
                let objcEx = ObjCExceptionCatcher.catchException {
                    if self.audioEngine.isRunning && !self.playerNode.isPlaying {
                        self.playerNode.play()
                    }
                }
                if objcEx != nil {
                    handleAudioEngineExceptionOnQueue()
                    return
                }
                audioPlaybackReady = true
                flushPendingStartupBuffersOnQueue()
                return
            }

            if !curValidInput && invalidInputRetryCount < 2 {
                invalidInputRetryCount += 1
                scheduleAudioRecoveryOnQueue(delay: 0.22, markConfigDirty: true, reactivateSession: true)
                return
            }

            // Safely tear down old engine before constructing fresh instance
            _ = ObjCExceptionCatcher.catchException {
                self.audioEngine.inputNode.removeTap(onBus: 0)
                if self.audioEngine.isRunning {
                    self.audioEngine.stop()
                }
                self.playerNode.stop()
            }

            let newEngine = AVAudioEngine()
            let newPlayer = AVAudioPlayerNode()
            engineGeneration &+= 1
            inFlightDownlinkBuffers = 0
            audioPlaybackReady = false

            // CRITICAL: Re-verify hardware `sampleRate > 0 && channelCount > 0` on the NEWLY CREATED `AVAudioEngine` BEFORE `installTap`!
            var newTapSampleRate: Double = 0
            var newTapChannels: AVAudioChannelCount = 0
            var swiftStartError: Error?
            let objcExceptionMsg = ObjCExceptionCatcher.catchException {
                newEngine.attach(newPlayer)
                newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: self.downFormat)
                newPlayer.volume = unsafeSpeaker ? 0.0 : 1.0
                newEngine.mainMixerNode.outputVolume = 1.0

                let newInputNode = newEngine.inputNode
                let freshTapFormat = newInputNode.outputFormat(forBus: 0)
                let freshHwFormat = newInputNode.inputFormat(forBus: 0)
                let freshValidInput = freshTapFormat.sampleRate > 0 &&
                    freshTapFormat.channelCount > 0 &&
                    freshHwFormat.sampleRate > 0 &&
                    freshHwFormat.channelCount > 0 &&
                    abs(freshTapFormat.sampleRate - freshHwFormat.sampleRate) < 1.0

                if freshValidInput {
                    var carry: [Int16] = []
                    carry.reserveCapacity(640)
                    var pos = 0.0
                    var micGeneration = -1
                    let mic = HoldDictation.shared.mic
                    let fallbackSr = freshTapFormat.sampleRate

                    newInputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                        guard let self = self else { return }
                        let cur = self.currentLockedSession()
                        guard cur.connected, cur.attempt == attempt, cur.conn === conn,
                              buffer.format.channelCount > 0, buffer.format.sampleRate > 0 else { return }
                        if EyeAudioTap.shared.isActive {
                            EyeAudioTap.shared.pushMicBuffer(buffer)
                        }
                        let gate = mic.consume(buffer, muted:cur.muted)
                        if micGeneration != gate.generation || !gate.send {
                            micGeneration = gate.generation
                            carry.removeAll(keepingCapacity:true)
                            pos = 0
                        }
                        guard gate.send else { return }
                        let n = Int(buffer.frameLength)
                        guard n > 0 else { return }
                        let liveSr = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : fallbackSr
                        let ratio = (liveSr > 0 ? liveSr : 48000.0) / 16000.0
                        let chCount = Int(buffer.format.channelCount)
                        let interleaved = buffer.format.isInterleaved

                        if let fData = buffer.floatChannelData {
                            let ch0 = fData[0]
                            let step = interleaved ? max(1, chCount) : 1
                            while Int(pos) < n {
                                let i0 = Int(pos)
                                let avg: Double
                                if ratio >= 2.5 && (i0 + 2) < n {
                                    avg = (Double(ch0[i0 * step]) + Double(ch0[(i0 + 1) * step]) + Double(ch0[(i0 + 2) * step])) / 3.0
                                } else {
                                    avg = Double(ch0[i0 * step])
                                }
                                let raw = avg * 1.35
                                let s = max(-1.0, min(1.0, raw.isFinite ? raw : 0.0))
                                carry.append(Int16(s * 32767.0))
                                pos += ratio
                                if carry.count == 320 {
                                    self.sendAudioUpFrame(conn: conn, attempt: attempt, budget: budgetOpt, samples: carry)
                                    carry.removeAll(keepingCapacity: true)
                                }
                            }
                        } else if let iData = buffer.int16ChannelData {
                            let ch0 = iData[0]
                            let step = interleaved ? max(1, chCount) : 1
                            while Int(pos) < n {
                                let raw = Double(ch0[Int(pos) * step]) * 1.35
                                let s = max(-32767.0, min(32767.0, raw))
                                carry.append(Int16(s))
                                pos += ratio
                                if carry.count == 320 {
                                    self.sendAudioUpFrame(conn: conn, attempt: attempt, budget: budgetOpt, samples: carry)
                                    carry.removeAll(keepingCapacity: true)
                                }
                            }
                        } else {
                            return
                        }
                        pos -= Double(n)
                        if pos < 0.0 { pos = 0.0 }
                    }
                    newTapSampleRate = freshTapFormat.sampleRate
                    newTapChannels = freshTapFormat.channelCount
                }

                newEngine.prepare()
                do {
                    try newEngine.start()
                    if !unsafeSpeaker {
                        newPlayer.play()
                    }
                } catch {
                    swiftStartError = error
                }
            }

            if let exMsg = objcExceptionMsg {
                _ = exMsg
                _ = ObjCExceptionCatcher.catchException {
                    newEngine.inputNode.removeTap(onBus: 0)
                    if newEngine.isRunning { newEngine.stop() }
                    newPlayer.stop()
                }
                handleAudioEngineExceptionOnQueue()
                return
            }
            if let startErr = swiftStartError {
                _ = ObjCExceptionCatcher.catchException {
                    newEngine.inputNode.removeTap(onBus: 0)
                    if newEngine.isRunning { newEngine.stop() }
                    newPlayer.stop()
                }
                throw startErr
            }

            audioEngine = newEngine
            playerNode = newPlayer
            engineExceptionRetryCount = 0
            if newTapSampleRate > 0 {
                invalidInputRetryCount = 0
                installedTapSampleRate = newTapSampleRate
                installedTapChannels = newTapChannels
            } else {
                installedTapSampleRate = 0
                installedTapChannels = 0
                scheduleAudioRecoveryOnQueue(delay: 1.5, markConfigDirty: true, reactivateSession: false)
            }

            installedRouteSignature = routeSig
            engineConfigDirty = false
            initialAudioSetupDone = true

            if unsafeSpeaker {
                audioPlaybackReady = false
                if silentSpeakerRecheckCount < 3 {
                    silentSpeakerRecheckCount += 1
                    scheduleAudioRecoveryOnQueue(delay: 0.25, markConfigDirty: false, reactivateSession: true)
                }
            } else {
                silentSpeakerRecheckCount = 0
                audioPlaybackReady = true
                flushPendingStartupBuffersOnQueue()
                endHandshakeBackgroundGuard()
            }
        } catch {
            audioPlaybackReady = false
            engineConfigDirty = true
            scheduleAudioRecoveryOnQueue(delay: 0.35, markConfigDirty: true, reactivateSession: true)
            DispatchQueue.main.async { [weak self] in
                self?.statusMessage = "音频路由提示: \(error.localizedDescription)"
            }
        }
    }

    private func handleAudioEngineExceptionOnQueue() {
        // Discard broken engine completely and schedule bounded clean rebuild on `audioQueue`!
        audioEngine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        audioPlaybackReady = false
        engineConfigDirty = true
        installedRouteSignature = ""
        installedTapSampleRate = 0
        installedTapChannels = 0
        engineGeneration &+= 1
        inFlightDownlinkBuffers = 0

        if engineExceptionRetryCount < 5 {
            engineExceptionRetryCount += 1
            let backoff = min(2.0, 0.30 * Double(engineExceptionRetryCount))
            scheduleAudioRecoveryOnQueue(delay: backoff, markConfigDirty: true, reactivateSession: true)
        }
    }

    private func scheduleDownlinkBufferOnQueue(_ pcmBuf: AVAudioPCMBuffer) {
        // Strictly gate `playerNode.play()` so an incoming packet during the 140ms hotplug pause NEVER prematurely unpauses onto speaker!
        guard audioPlaybackReady,
              !engineConfigDirty,
              !isAudioInterrupted,
              !speakerMutedForSilentSafety,
              audioEngine.isRunning else {
            return
        }
        if !playerNode.isPlaying {
            let ex = ObjCExceptionCatcher.catchException {
                self.playerNode.play()
            }
            if ex != nil {
                handleAudioEngineExceptionOnQueue()
                return
            }
        }
        guard inFlightDownlinkBuffers < 10 else { return }
        inFlightDownlinkBuffers += 1
        let gen = engineGeneration
        playerNode.scheduleBuffer(pcmBuf) { [weak self] in
            self?.audioQueue.async {
                guard let self = self, self.engineGeneration == gen else { return }
                if self.inFlightDownlinkBuffers > 0 {
                    self.inFlightDownlinkBuffers -= 1
                }
            }
        }
    }

    private func flushPendingStartupBuffersOnQueue() {
        guard audioPlaybackReady,
              !engineConfigDirty,
              !isAudioInterrupted,
              !speakerMutedForSilentSafety,
              audioEngine.isRunning,
              !pendingStartupBuffers.isEmpty else {
            return
        }
        let queued = pendingStartupBuffers
        pendingStartupBuffers.removeAll(keepingCapacity: true)
        for buf in queued {
            scheduleDownlinkBufferOnQueue(buf)
        }
    }

    private func sendAudioUpFrame(conn: NWConnection, attempt: UInt64, budget: UplinkSendBudget?, samples: [Int16]) {
        if let b = budget, !b.tryAcquire() {
            // Bounded per-connection uplink backpressure (`<= 12` in-flight packets): drop excess realtime frame rather than bloating TCP buffer!
            return
        }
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
        let settleLock = NSLock()
        var released = false
        let releaseOnce = {
            settleLock.lock()
            let shouldRel = !released
            released = true
            settleLock.unlock()
            if shouldRel {
                budget?.releaseOne()
            }
        }
        conn.send(content: pkt, completion: .contentProcessed { [weak self] sendErr in
            releaseOnce()
            if sendErr != nil {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    let cur = self.currentLockedSession()
                    if cur.attempt == attempt && cur.conn === conn {
                        self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: cur.epoch)
                    }
                }
            }
        })
    }

    private func drainAndReceiveVoiceStream(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64) {
        let snap = currentLockedSession()
        guard snap.connected, snap.attempt == attempt, snap.epoch == logicalEpoch, snap.conn === conn else { return }

        while voiceRxBuf.count >= 8 {
            let base = voiceRxBuf.startIndex
            guard voiceRxBuf[base] == 0x50,
                  voiceRxBuf[base + 1] == 0x48,
                  voiceRxBuf[base + 2] == 0x56,
                  voiceRxBuf[base + 3] == 0x31 else {
                voiceRxBuf.removeAll(keepingCapacity: false)
                DispatchQueue.main.async { [weak self] in
                    self?.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                }
                return
            }
            let ftype = voiceRxBuf[base + 4]
            let flen = (Int(voiceRxBuf[base + 6]) << 8) | Int(voiceRxBuf[base + 7])
            let totalNeeded = 8 + flen
            guard voiceRxBuf.count >= totalNeeded else {
                break
            }
            recordInboundActivity(isPong: ftype == 0x05)
            if flen == 0 {
                voiceRxBuf.removeFirst(8)
            } else {
                let payload = voiceRxBuf.subdata(in: (base + 8)..<(base + totalNeeded))
                voiceRxBuf.removeFirst(totalNeeded)
                if voiceRxBuf.isEmpty {
                    voiceRxBuf.removeAll(keepingCapacity: true)
                } else if voiceRxBuf.startIndex > 32768 {
                    voiceRxBuf = Data(voiceRxBuf)
                }
                if ftype == 0x02 && payload.count > 12 {
                    enqueueDownlinkPcm(payload, attempt: attempt, logicalEpoch: logicalEpoch)
                } else if ftype == 0x06, let meta = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    let cfgGenSnap = boundConfigGen
                    DispatchQueue.main.async { [weak self] in
                        self?.handleMetaMessage(meta, attempt: attempt, logicalEpoch: logicalEpoch, configGen: cfgGenSnap)
                    }
                }
            }
        }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] chunk, _, isComplete, err in
            guard let self = self else { return }
            let cur = self.currentLockedSession()
            guard cur.connected, cur.attempt == attempt, cur.epoch == logicalEpoch, cur.conn === conn else { return }
            if err != nil {
                DispatchQueue.main.async {
                    self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                }
                return
            }
            if let c = chunk, !c.isEmpty {
                self.voiceRxBuf.append(c)
                self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                return
            }
            if isComplete {
                DispatchQueue.main.async {
                    self.handleVoiceSocketLost(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
                }
                return
            }
            self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt, logicalEpoch: logicalEpoch)
        }
    }

    private func handleVoiceSocketLost(conn: NWConnection, attempt: UInt64, logicalEpoch: UInt64) {
        guard voiceAttemptId == attempt,
              boundLogicalEpoch == logicalEpoch,
              (connection === conn || connecting) else {
            return
        }
        disconnect(message: voiceSessionDesired ? "" : "语音连接已断开")
    }

    private func handleMetaMessage(_ meta: String, attempt: UInt64, logicalEpoch: UInt64, configGen: UInt64) {
        // Strictly ignore late `META` (`SUPERSEDED`, `VNC_USER`, `MAC_LOCK_STATE`, `FEISHU_STATE`) from older epochs or attempts!
        guard voiceAttemptId == attempt,
              boundLogicalEpoch == logicalEpoch,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
              SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen else {
            return
        }

        if meta.hasPrefix("DICT:") || meta.hasPrefix("DICT_REASON:") {
            HoldDictation.shared.handle(meta)
        } else if meta == "SKYDIVE_ACTIVE:1" {
            updateRemoteSkydiveActive(true, epoch: logicalEpoch)
        } else if meta == "SKYDIVE_ACTIVE:0" {
            updateRemoteSkydiveActive(false, epoch: logicalEpoch)
        } else if meta == "SKYDIVE_STATE:MISSING" {
            skydiveVoiceActive = false
            SharedVoiceDesktopHub.shared.showGlassesToast("未检测到电脑端有语音 AI 助手（Skydive 等产品）")
        } else if meta == "SUPERSEDED" {
            SharedVoiceDesktopHub.shared.onLogicalSessionSuperseded(
                epoch: logicalEpoch,
                message: "已在另一台手机接管语音，本机已自动释放"
            )
        } else if meta.hasPrefix("VNC_USER:") {
            let rawRest = String(meta.dropFirst("VNC_USER:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let ipsRange = rawRest.range(of: "|IPS:") {
                let u = String(rawRest[..<ipsRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !u.isEmpty {
                    macVncUser = u
                    savedVoiceUser = u
                }
                let ipsRaw = String(rawRest[ipsRange.upperBound...])
                let discovered = IOSVoiceCodeParser.sanitizeHostList(
                    ipsRaw.split(separator: ",").map { String($0) },
                    maxCount: 6
                )
                if !discovered.isEmpty {
                    IOSVoiceCodeParser.mergeSavedIps(secret: currentSecret, ips: discovered)
                    savedVoiceHosts = IOSVoiceCodeParser.sanitizeHostList(discovered + savedVoiceHosts, maxCount: 6)
                    SharedVoiceDesktopHub.shared.updateDiscoveredMacIps(discovered, logicalEpoch: logicalEpoch, configGen: configGen)
                    IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: currentSecret, ips: discovered, macUser: u)
                }
            } else if !rawRest.isEmpty {
                macVncUser = rawRest
                savedVoiceUser = rawRest
            }
        } else if meta.hasPrefix("LOCK_SEQ:") {
            let parts = meta.dropFirst("LOCK_SEQ:".count).split(separator: ":")
            if parts.count >= 2, let seq = UInt64(parts[0]) {
                let st = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if st == "LOCKED" {
                    macScreenLocked = true
                    SharedVoiceDesktopHub.shared.onVoiceReportedMacLockState(true, lockSeq: seq, epoch: logicalEpoch)
                } else if st == "UNLOCKED" {
                    macScreenLocked = false
                    feishuStatusMessage = ""
                    SharedVoiceDesktopHub.shared.onVoiceReportedMacLockState(false, lockSeq: seq, epoch: logicalEpoch)
                }
            }
        } else if meta.hasPrefix("MAC_LOCK_STATE:") || meta.hasPrefix("LOCK_STATE:") {
            let prefixLen = meta.hasPrefix("MAC_LOCK_STATE:") ? "MAC_LOCK_STATE:".count : "LOCK_STATE:".count
            let st = String(meta.dropFirst(prefixLen)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            switch st {
            case "LOCKED":
                macScreenLocked = true
                SharedVoiceDesktopHub.shared.onVoiceReportedMacLockState(true, lockSeq: 0, epoch: logicalEpoch)
            case "UNLOCKED":
                macScreenLocked = false
                feishuStatusMessage = ""
                SharedVoiceDesktopHub.shared.onVoiceReportedMacLockState(false, lockSeq: 0, epoch: logicalEpoch)
            case "DISABLED":
                remoteAutoLockDisabled = true
            case "PENDING":
                break
            default:
                break
            }
        } else if meta.hasPrefix("FEISHU_STATE:") {
            let rest = String(meta.dropFirst("FEISHU_STATE:".count))
            let rawMsg: String
            if let colon = rest.firstIndex(of: ":") {
                rawMsg = String(rest[rest.index(after: colon)...])
            } else {
                rawMsg = rest
            }
            feishuStatusMessage = Self.stripLeadingStatusSymbols(rawMsg)
        }
    }

    private static func stripLeadingStatusSymbols(_ input: String) -> String {
        var scalars = input.unicodeScalars
        while let first = scalars.first {
            let v = first.value
            let isWhitespace = CharacterSet.whitespacesAndNewlines.contains(first)
            let isLeadingEmojiOrPictograph =
                v == 0x26A0 || v == 0xFE0F || v == 0x2705 ||
                (v >= 0x2600 && v <= 0x27BF) ||
                (v >= 0x1F300 && v <= 0x1FAFF)
            if isWhitespace || isLeadingEmojiOrPictograph {
                scalars.removeFirst()
            } else {
                break
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private func enqueueDownlinkPcm(_ phud: Data, attempt: UInt64, logicalEpoch: UInt64) {
        let bytes = [UInt8](phud)
        guard bytes.count > 12,
              bytes[0] == 0x50, bytes[1] == 0x48, bytes[2] == 0x55, bytes[3] == 0x44 else { return }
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
        if EyeAudioTap.shared.isActive {
            EyeAudioTap.shared.pushDownlink24k(UnsafeBufferPointer(start: dst, count: sampleCount))
        }
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            let cur = self.currentLockedSession()
            guard cur.connected, cur.attempt == attempt, cur.epoch == logicalEpoch else { return }
            if !self.audioPlaybackReady || self.engineConfigDirty || self.isAudioInterrupted || self.speakerMutedForSilentSafety || !self.audioEngine.isRunning {
                if self.pendingStartupBuffers.count >= 6 {
                    self.pendingStartupBuffers.removeFirst()
                }
                self.pendingStartupBuffers.append(pcmBuf)
                if self.initialAudioSetupDone && !self.isAudioInterrupted && !self.speakerMutedForSilentSafety && self.routeRecoveryWorkItem == nil {
                    self.scheduleAudioRecoveryOnQueue(delay: 0.12, markConfigDirty: true, reactivateSession: false)
                }
                return
            }
            self.scheduleDownlinkBufferOnQueue(pcmBuf)
        }
    }

    func sendCommand(_ name: String, haptic: Bool = true) {
        guard connected, let conn = connection else { return }
        if name == "LOCK_MAC_NOW" {
            SharedVoiceDesktopHub.shared.endVoiceAndCaptureGestures()
            SharedVoiceDesktopHub.shared.latchManualMacLockForCurrentEpoch()
        }
        if haptic { UIImpactFeedbackGenerator(style: .heavy).impactOccurred() }
        let body = Array(name.utf8)
        guard body.count <= 1024 else { return }
        var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)])
        frame.append(contentsOf: body)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    func wakeAiEnsuringUnmuted() {
        HoldDictation.shared.cancel()
        let ep = boundLogicalEpoch
        guard SharedVoiceDesktopHub.shared.isEpochActive(ep),
              !SharedVoiceDesktopHub.shared.isDesktopInputBlockedByLock else { return }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        if muted {
            muted = false
            sendCommand("UNMUTE_STANDBY", haptic: false)
        }
        hasAuthoritativeSkydiveActive = false
        skydiveVoiceActive = true
        optimisticSkydiveExpireWorkItem?.cancel()
        let expireWork = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.boundLogicalEpoch == ep,
                  !self.hasAuthoritativeSkydiveActive else { return }
            self.skydiveVoiceActive = false
        }
        optimisticSkydiveExpireWorkItem = expireWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: expireWork)
        SharedVoiceDesktopHub.shared.video.sendWakeAi()
        sendCommand("WAKE_OPTION", haptic: false)
    }

    func interruptAndDismissSkydive() {
        HoldDictation.shared.cancel()
        let ep = boundLogicalEpoch
        guard SharedVoiceDesktopHub.shared.isEpochActive(ep),
              !SharedVoiceDesktopHub.shared.isDesktopInputBlockedByLock else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        optimisticSkydiveExpireWorkItem?.cancel()
        optimisticSkydiveExpireWorkItem = nil
        hasAuthoritativeSkydiveActive = false
        skydiveVoiceActive = false
        SharedVoiceDesktopHub.shared.video.sendStopAi()
        sendCommand("STOP_SKYDIVE", haptic: false)
    }

    func blindMuteAndInterrupt() {
        HoldDictation.shared.cancel()
        let ep = boundLogicalEpoch
        guard SharedVoiceDesktopHub.shared.isEpochActive(ep) else { return }
        muted = true
        optimisticSkydiveExpireWorkItem?.cancel()
        optimisticSkydiveExpireWorkItem = nil
        hasAuthoritativeSkydiveActive = false
        skydiveVoiceActive = false
        sendCommand("MUTE_AI_NOW", haptic: false)
        guard !SharedVoiceDesktopHub.shared.isDesktopInputBlockedByLock else { return }
        SharedVoiceDesktopHub.shared.video.sendStopAi()
        sendCommand("STOP_SKYDIVE", haptic: false)
    }

    private static func formatDisconnectStatusPrompt(
        explicitReason: String,
        contextPrefix: String,
        wasConnected: Bool,
        autoLockDisabled: Bool,
        confirmedLocked: Bool
    ) -> String {
        if !explicitReason.isEmpty {
            return explicitReason
        }
        let pfx = contextPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wasConnected {
            return pfx.isEmpty ? "已取消连接" : "\(pfx) · 已取消连接"
        }
        if confirmedLocked {
            return pfx.isEmpty ? "已断开 · Mac 已确认锁屏" : "\(pfx) · Mac 已确认锁屏"
        }
        if autoLockDisabled {
            return pfx.isEmpty ? "已断开" : "\(pfx) · 已断开"
        }
        return pfx.isEmpty ? "已断开 · 已请求 Mac 锁屏" : "\(pfx) · 已断开，已请求 Mac 锁屏"
    }

    private func awaitPostDisconnectLockAck(
        conn: NWConnection,
        disconnectEpoch: UInt64,
        disconnectCfgGen: UInt64,
        contextPrefix: String
    ) {
        cancelDetachedClosingDisconnectConn()
        closingDisconnectConn = conn
        let closeWork = DispatchWorkItem { [weak self] in
            guard let self = self, self.closingDisconnectConn === conn else { return }
            self.closingDisconnectWorkItem = nil
            self.closingDisconnectConn = nil
            conn.cancel()
        }
        closingDisconnectWorkItem = closeWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: closeWork)

        var rxAccum = Data()
        func readClosingFrames() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, err in
                guard let self = self else {
                    conn.cancel()
                    return
                }
                if let c = chunk, !c.isEmpty {
                    rxAccum.append(c)
                    while rxAccum.count >= 8 {
                        let base = rxAccum.startIndex
                        guard rxAccum[base] == 0x50,
                              rxAccum[base + 1] == 0x48,
                              rxAccum[base + 2] == 0x56,
                              rxAccum[base + 3] == 0x31 else {
                            DispatchQueue.main.async { [weak self] in
                                if self?.closingDisconnectConn === conn {
                                    self?.cancelDetachedClosingDisconnectConn()
                                } else {
                                    conn.cancel()
                                }
                            }
                            return
                        }
                        let ftype = rxAccum[base + 4]
                        let flen = (Int(rxAccum[base + 6]) << 8) | Int(rxAccum[base + 7])
                        guard rxAccum.count >= 8 + flen else { break }
                        let payload = flen > 0 ? rxAccum.subdata(in: (base + 8)..<(base + 8 + flen)) : Data()
                        rxAccum.removeFirst(8 + flen)
                        if ftype == 0x06,
                           let meta = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           (meta.hasPrefix("LOCK_STATE:") || meta.hasPrefix("MAC_LOCK_STATE:")) {
                            let pLen = meta.hasPrefix("MAC_LOCK_STATE:") ? "MAC_LOCK_STATE:".count : "LOCK_STATE:".count
                            let stateToken = String(meta.dropFirst(pLen)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                            if stateToken == "LOCKED" || stateToken == "DISABLED" {
                                let isConfirmedLocked = (stateToken == "LOCKED")
                                let isDisabled = (stateToken == "DISABLED")
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else {
                                        conn.cancel()
                                        return
                                    }
                                    if SharedVoiceDesktopHub.shared.currentLogicalSessionEpoch() == disconnectEpoch &&
                                       SharedVoiceDesktopHub.shared.currentConfigGeneration() == disconnectCfgGen &&
                                       !self.connected && !self.connecting {
                                        self.statusMessage = Self.formatDisconnectStatusPrompt(
                                            explicitReason: "",
                                            contextPrefix: contextPrefix,
                                            wasConnected: true,
                                            autoLockDisabled: isDisabled,
                                            confirmedLocked: isConfirmedLocked
                                        )
                                    }
                                    if self.closingDisconnectConn === conn {
                                        self.cancelDetachedClosingDisconnectConn()
                                    } else {
                                        conn.cancel()
                                    }
                                }
                                return
                            }
                        }
                    }
                }
                if err != nil || isComplete {
                    DispatchQueue.main.async { [weak self] in
                        if self?.closingDisconnectConn === conn {
                            self?.cancelDetachedClosingDisconnectConn()
                        } else {
                            conn.cancel()
                        }
                    }
                    return
                }
                readClosingFrames()
            }
        }
        readClosingFrames()
    }

    func userDisconnect(reason: String = "", contextPrefix: String = "", reasonCode: String = "USER_BTN") {
        let wasConnected = connected || SharedVoiceDesktopHub.shared.video.connected || SharedVoiceDesktopHub.shared.vnc.connected || sessionEstablishedOnce
        let autoLockOff = remoteAutoLockDisabled
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        endHandshakeBackgroundGuard()
        SharedVoiceDesktopHub.shared.markLogicalSessionUserStopped()
        let disconnectEpoch = SharedVoiceDesktopHub.shared.currentLogicalSessionEpoch()
        let disconnectCfgGen = SharedVoiceDesktopHub.shared.currentConfigGeneration()
        SharedVoiceDesktopHub.shared.stopAllDesktopStreams(explicitEnd: true, reasonCode: reasonCode)
        let activeConn = connection
        connection = nil
        let initialMsg = Self.formatDisconnectStatusPrompt(
            explicitReason: reason,
            contextPrefix: contextPrefix,
            wasConnected: wasConnected,
            autoLockDisabled: autoLockOff,
            confirmedLocked: false
        )
        disconnect(message: initialMsg)
        if let conn = activeConn {
            let cleanCode = String(reasonCode.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
            let reasonCmd = Array("END_REASON:\(cleanCode.isEmpty ? "USER_BTN" : cleanCode)".utf8)
            let body = Array("END_SESSION".utf8)
            var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(reasonCmd.count)])
            frame.append(contentsOf: reasonCmd)
            frame.append(contentsOf: [0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(body.count)])
            frame.append(contentsOf: body)
            conn.send(content: frame, completion: .contentProcessed { [weak self] sendErr in
                guard let self = self else {
                    conn.cancel()
                    return
                }
                if sendErr != nil || !reason.isEmpty {
                    conn.cancel()
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self,
                          SharedVoiceDesktopHub.shared.currentLogicalSessionEpoch() == disconnectEpoch,
                          SharedVoiceDesktopHub.shared.currentConfigGeneration() == disconnectCfgGen,
                          !self.connected,
                          !self.connecting else {
                        conn.cancel()
                        return
                    }
                    self.awaitPostDisconnectLockAck(
                        conn: conn,
                        disconnectEpoch: disconnectEpoch,
                        disconnectCfgGen: disconnectCfgGen,
                        contextPrefix: contextPrefix
                    )
                }
            })
        }
    }

    private func teardownActiveVoiceConnectionOnly() {
        HoldDictation.shared.cancel()
        pingTimer?.invalidate()
        pingTimer = nil
        connectWatchdogWorkItem?.cancel()
        connectWatchdogWorkItem = nil
        handshakeWatchdogWorkItem?.cancel()
        handshakeWatchdogWorkItem = nil
        handshakeInFlightConn = nil
        standbyReadyCandidates.removeAll()
        stateLock.lock()
        activeUplinkBudget?.invalidateAll()
        activeUplinkBudget = nil
        stateLock.unlock()
        for cand in candidateConnections {
            settledCandidates.insert(ObjectIdentifier(cand))
            cand.cancel()
        }
        candidateConnections.removeAll()
        connection?.cancel()
        connection = nil
    }

    private func scheduleVoiceReconnectIfNeeded(delay: TimeInterval = 0.85, logicalEpoch: UInt64, configGen: UInt64) {
        guard voiceSessionDesired,
              !savedVoiceHosts.isEmpty,
              boundLogicalEpoch == logicalEpoch,
              SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
              SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen else {
            return
        }
        voiceReconnectWorkItem?.cancel()
        let capturedSec = currentSecret
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.voiceSessionDesired,
                  self.boundLogicalEpoch == logicalEpoch,
                  SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
                  SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen,
                  !self.connected,
                  !self.connecting,
                  !self.savedVoiceHosts.isEmpty else {
                return
            }
            IOSVoiceCodeParser.discoverMacViaUdpBroadcast(secret: capturedSec, port: self.savedVoicePort) { [weak self] foundIp in
                guard let self = self,
                      let ip = foundIp,
                      self.voiceSessionDesired,
                      self.boundLogicalEpoch == logicalEpoch,
                      SharedVoiceDesktopHub.shared.isEpochActive(logicalEpoch),
                      SharedVoiceDesktopHub.shared.currentConfigGeneration() == configGen,
                      self.currentSecret == capturedSec else {
                    return
                }
                self.savedVoiceHosts = IOSVoiceCodeParser.sanitizeHostList([ip] + self.savedVoiceHosts, maxCount: 6)
                SharedVoiceDesktopHub.shared.updateDiscoveredMacIps([ip], logicalEpoch: logicalEpoch, configGen: configGen)
                SharedVoiceDesktopHub.shared.updatePendingPairingDiscoveredIps(
                    secret: capturedSec,
                    ips: [ip],
                    latestShortCode: nil,
                    logicalEpoch: logicalEpoch,
                    configGen: configGen
                )
                let curConfirmed = IOSMacPasswordVault.loadRouteMetadataOnly()
                if curConfirmed.rememberEnabled && curConfirmed.secret.uppercased() == capturedSec {
                    IOSVoiceCodeParser.mergeSavedIps(secret: capturedSec, ips: [ip])
                }
            }
            self.raceCandidates(
                hosts: self.savedVoiceHosts,
                port: self.savedVoicePort,
                secret: capturedSec,
                macUser: self.savedVoiceUser,
                macPass: self.savedVoicePass,
                logicalEpoch: logicalEpoch,
                configGen: configGen
            )
        }
        voiceReconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func disconnect(message: String = "") {
        let ep = boundLogicalEpoch
        let cfgGen = boundConfigGen
        voiceAttemptId &+= 1
        teardownActiveVoiceConnectionOnly()
        connecting = false
        connected = false
        // Preserve `skydiveVoiceActive` across a transient `:48020` voice reconnect if `:48021` video (`0x1B`) is still connected!
        if !voiceSessionDesired || !SharedVoiceDesktopHub.shared.video.connected {
            optimisticSkydiveExpireWorkItem?.cancel()
            optimisticSkydiveExpireWorkItem = nil
            hasAuthoritativeSkydiveActive = false
            skydiveVoiceActive = false
        }
        activeSrvNonceHex = ""
        activeSrvEphPubHex = ""
        if !voiceSessionDesired {
            endHandshakeBackgroundGuard()
            macScreenLocked = false
            SharedVoiceDesktopHub.shared.clearVoiceLockChannelOnDisconnect()
        } else {
            SharedVoiceDesktopHub.shared.clearVoiceLockChannelOnDisconnect()
        }
        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()
        statusMessage = message
        if voiceSessionDesired && SharedVoiceDesktopHub.shared.isEpochActive(ep) {
            scheduleVoiceReconnectIfNeeded(delay: 0.9, logicalEpoch: ep, configGen: cfgGen)
            return
        }
        voiceSessionDesired = false
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.routeRecoveryWorkItem?.cancel()
            self.routeRecoveryWorkItem = nil
            self.interruptionRetryWorkItem?.cancel()
            self.interruptionRetryWorkItem = nil
            self.pendingReactivateSession = false
            self.pendingStartupBuffers.removeAll(keepingCapacity: false)
            self.engineGeneration &+= 1
            self.inFlightDownlinkBuffers = 0
            self.initialAudioSetupDone = false
            self.audioPlaybackReady = false
            self.speakerMutedForSilentSafety = false
            self.engineConfigDirty = true
            self.installedRouteSignature = ""
            self.appliedCategoryMode = nil
            self.appliedCategoryOptsRaw = 0
            self.preferredInputRetryCount = 0
            self.engineExceptionRetryCount = 0
            self.silentSpeakerRecheckCount = 0
            _ = ObjCExceptionCatcher.catchException {
                self.playerNode.stop()
                self.audioEngine.inputNode.removeTap(onBus: 0)
                if self.audioEngine.isRunning { self.audioEngine.stop() }
            }
            let snap = self.currentLockedSession()
            if !snap.connected && !snap.connecting {
                self.isAudioInterrupted = false
                let session = AVAudioSession.sharedInstance()
                try? session.setPreferredInput(nil)
                try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        }
    }
}

// MARK: - Converged ARMux Brand Mark + 1.75pt Optical Spatial Vector Glyphs + Phone Main UI

/// Converged ARMux Brand Mark: Interlocked Silver-White `A` Arch + Cyan-Sapphire Over-Under Wing
struct ArmuxBrandIcon: View {
    var size: CGFloat = 24

    var body: some View {
        Canvas { ctx, canvasSize in
            let s = min(canvasSize.width, canvasSize.height)
            let wingStroke = max(1.65, s * 0.092)
            let archStroke = max(1.85, s * 0.106)
            let gapStroke = max(2.7, s * 0.155)

            // Exact De Casteljau split at t = 0.50 for seamless C-infinity under-left / over-right interlock!
            let p0 = CGPoint(x: s * 0.07, y: s * 0.66)
            let c1 = CGPoint(x: s * 0.32, y: s * 0.62)
            let c2 = CGPoint(x: s * 0.64, y: s * 0.44)
            let p3 = CGPoint(x: s * 0.93, y: s * 0.28)
            let m01 = CGPoint(x: (p0.x + c1.x) * 0.5, y: (p0.y + c1.y) * 0.5)
            let m12 = CGPoint(x: (c1.x + c2.x) * 0.5, y: (c1.y + c2.y) * 0.5)
            let m23 = CGPoint(x: (c2.x + p3.x) * 0.5, y: (c2.y + p3.y) * 0.5)
            let m012 = CGPoint(x: (m01.x + m12.x) * 0.5, y: (m01.y + m12.y) * 0.5)
            let m123 = CGPoint(x: (m12.x + m23.x) * 0.5, y: (m12.y + m23.y) * 0.5)
            let mid = CGPoint(x: (m012.x + m123.x) * 0.5, y: (m012.y + m123.y) * 0.5)

            // 1. Under-pass Sapphire-Cyan Wing (passes BEHIND the Left Leg of the Silver-White A)
            var wingUnder = Path()
            wingUnder.move(to: CGPoint(x: s * 0.23, y: s * 0.44))
            wingUnder.addQuadCurve(to: p0, control: CGPoint(x: s * 0.04, y: s * 0.55))
            wingUnder.addCurve(to: mid, control1: m01, control2: m012)
            ctx.stroke(
                wingUnder,
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.01, green: 0.52, blue: 0.78),
                        Color(red: 0.13, green: 0.83, blue: 0.93)
                    ]),
                    startPoint: p0,
                    endPoint: mid
                ),
                style: StrokeStyle(lineWidth: wingStroke, lineCap: .round, lineJoin: .round)
            )

            // 2. Architectural Silver-White `A` Arch (passes OVER the Left Wing)
            var arch = Path()
            arch.move(to: CGPoint(x: s * 0.20, y: s * 0.85))
            arch.addLine(to: CGPoint(x: s * 0.46, y: s * 0.18))
            arch.addQuadCurve(
                to: CGPoint(x: s * 0.54, y: s * 0.18),
                control: CGPoint(x: s * 0.50, y: s * 0.09)
            )
            arch.addLine(to: CGPoint(x: s * 0.80, y: s * 0.85))

            ctx.stroke(
                arch,
                with: .color(Color.black.opacity(0.76)),
                style: StrokeStyle(lineWidth: gapStroke, lineCap: .round, lineJoin: .round)
            )
            ctx.stroke(
                arch,
                with: .linearGradient(
                    Gradient(colors: [
                        Color.white,
                        Color(red: 0.79, green: 0.84, blue: 0.90)
                    ]),
                    startPoint: CGPoint(x: s * 0.50, y: s * 0.10),
                    endPoint: CGPoint(x: s * 0.50, y: s * 0.86)
                ),
                style: StrokeStyle(lineWidth: archStroke, lineCap: .round, lineJoin: .round)
            )

            // 3. Over-pass Cyan-Mint-Sapphire Wing (passes OVER the Right Leg of the A)
            var wingOverGap = Path()
            wingOverGap.move(to: mid)
            wingOverGap.addCurve(to: p3, control1: m123, control2: m23)
            ctx.stroke(
                wingOverGap,
                with: .color(Color.black.opacity(0.72)),
                style: StrokeStyle(lineWidth: gapStroke * 0.94, lineCap: .round, lineJoin: .round)
            )

            var wingOver = Path()
            wingOver.move(to: mid)
            wingOver.addCurve(to: p3, control1: m123, control2: m23)
            ctx.stroke(
                wingOver,
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.13, green: 0.83, blue: 0.93),
                        Color(red: 0.22, green: 0.74, blue: 0.97),
                        Color(red: 0.43, green: 0.91, blue: 0.72)
                    ]),
                    startPoint: mid,
                    endPoint: p3
                ),
                style: StrokeStyle(lineWidth: wingStroke * 1.03, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
    }
}

/// Custom 1.75pt Optical Stroke Spatial Line Glyphs (Zero Emojis!)
struct SpatialGlyph: View {
    enum Kind: Equatable {
        case mic(muted: Bool)
        case wakeAi
        case interruptStop
        case waveformSpeak
        case cameraCapture
        case cornerPip
        case focusExpand
        case keyboard
        case padlockClosed
        case padlockOpen
        case pocketEclipse
        case gear
    }

    let kind: Kind
    var size: CGFloat = 18
    var color: Color = Color(red: 0.82, green: 0.86, blue: 0.91)

    var body: some View {
        Canvas { ctx, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let s = min(w, h)
            let scale = s / 18.0
            let stroke175 = 1.75 * scale

            switch kind {
            case .mic(let muted):
                let capRect = CGRect(x: 6.1 * scale, y: 2.0 * scale, width: 5.8 * scale, height: 8.8 * scale)
                let capPath = Path(roundedRect: capRect, cornerRadius: 2.9 * scale)
                ctx.stroke(capPath, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                var cradle = Path()
                cradle.addArc(
                    center: CGPoint(x: 9.0 * scale, y: 7.5 * scale),
                    radius: 5.2 * scale,
                    startAngle: .degrees(0),
                    endAngle: .degrees(180),
                    clockwise: false
                )
                cradle.move(to: CGPoint(x: 9.0 * scale, y: 12.7 * scale))
                cradle.addLine(to: CGPoint(x: 9.0 * scale, y: 15.6 * scale))
                cradle.move(to: CGPoint(x: 6.4 * scale, y: 15.6 * scale))
                cradle.addLine(to: CGPoint(x: 11.6 * scale, y: 15.6 * scale))
                ctx.stroke(cradle, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                if muted {
                    var slash = Path()
                    slash.move(to: CGPoint(x: 3.1 * scale, y: 3.1 * scale))
                    slash.addLine(to: CGPoint(x: 14.9 * scale, y: 14.9 * scale))
                    ctx.stroke(slash, with: .color(Color.black.opacity(0.85)), style: StrokeStyle(lineWidth: 3.1 * scale, lineCap: .round))
                    ctx.stroke(
                        slash,
                        with: .color(Color(red: 0.97, green: 0.44, blue: 0.44)),
                        style: StrokeStyle(lineWidth: stroke175, lineCap: .round)
                    )
                }

            case .wakeAi:
                // 4-point optical star + sweeping brand wing arc (1.8pt stroke)
                let sw = 1.8 * scale
                let cx = 8.4 * scale
                let cy = 7.7 * scale
                let rOuter = 5.4 * scale
                let ctrl = 1.25 * scale
                var star = Path()
                star.move(to: CGPoint(x: cx, y: cy - rOuter))
                star.addQuadCurve(to: CGPoint(x: cx + rOuter, y: cy), control: CGPoint(x: cx + ctrl, y: cy - ctrl))
                star.addQuadCurve(to: CGPoint(x: cx, y: cy + rOuter), control: CGPoint(x: cx + ctrl, y: cy + ctrl))
                star.addQuadCurve(to: CGPoint(x: cx - rOuter, y: cy), control: CGPoint(x: cx - ctrl, y: cy + ctrl))
                star.addQuadCurve(to: CGPoint(x: cx, y: cy - rOuter), control: CGPoint(x: cx - ctrl, y: cy - ctrl))
                star.closeSubpath()
                ctx.fill(star, with: .color(color.opacity(0.16)))
                ctx.stroke(star, with: .color(color), style: StrokeStyle(lineWidth: sw, lineCap: .round, lineJoin: .round))

                var wing = Path()
                wing.move(to: CGPoint(x: 2.3 * scale, y: 14.3 * scale))
                wing.addCurve(
                    to: CGPoint(x: 16.2 * scale, y: 6.2 * scale),
                    control1: CGPoint(x: 6.8 * scale, y: 15.2 * scale),
                    control2: CGPoint(x: 12.6 * scale, y: 11.4 * scale)
                )
                ctx.stroke(
                    wing,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.22, green: 0.74, blue: 0.97),
                            Color(red: 0.43, green: 0.91, blue: 0.72)
                        ]),
                        startPoint: CGPoint(x: 2.3 * scale, y: 14.3 * scale),
                        endPoint: CGPoint(x: 16.2 * scale, y: 6.2 * scale)
                    ),
                    style: StrokeStyle(lineWidth: sw, lineCap: .round)
                )

            case .interruptStop:
                // Clean rounded square (rx: 2.2, NO outer gray circle!)
                let sq = CGRect(x: 3.6 * scale, y: 3.6 * scale, width: 10.8 * scale, height: 10.8 * scale)
                let sqPath = Path(roundedRect: sq, cornerRadius: 2.2 * scale)
                ctx.fill(sqPath, with: .color(color.opacity(0.14)))
                ctx.stroke(sqPath, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

            case .waveformSpeak:
                var bars = Path()
                let specs: [(CGFloat, CGFloat, CGFloat)] = [
                    (3.4, 7.1, 10.9),
                    (6.2, 4.7, 13.3),
                    (9.0, 2.8, 15.2),
                    (11.8, 5.1, 12.9),
                    (14.6, 7.1, 10.9)
                ]
                for (bx, y0, y1) in specs {
                    bars.move(to: CGPoint(x: bx * scale, y: y0 * scale))
                    bars.addLine(to: CGPoint(x: bx * scale, y: y1 * scale))
                }
                ctx.stroke(bars, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round))

            case .cameraCapture:
                let body = CGRect(x: 2.3 * scale, y: 5.2 * scale, width: 13.4 * scale, height: 9.6 * scale)
                ctx.stroke(Path(roundedRect: body, cornerRadius: 2.1 * scale), with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))
                var topArch = Path()
                topArch.move(to: CGPoint(x: 6.1 * scale, y: 5.2 * scale))
                topArch.addLine(to: CGPoint(x: 7.2 * scale, y: 3.3 * scale))
                topArch.addLine(to: CGPoint(x: 10.8 * scale, y: 3.3 * scale))
                topArch.addLine(to: CGPoint(x: 11.9 * scale, y: 5.2 * scale))
                ctx.stroke(topArch, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))
                let lens = CGRect(x: 6.6 * scale, y: 7.6 * scale, width: 4.8 * scale, height: 4.8 * scale)
                ctx.stroke(Path(ellipseIn: lens), with: .color(color), style: StrokeStyle(lineWidth: 1.55 * scale))

            case .cornerPip:
                let outer = CGRect(x: 2.2 * scale, y: 3.6 * scale, width: 13.6 * scale, height: 10.8 * scale)
                ctx.stroke(Path(roundedRect: outer, cornerRadius: 2.1 * scale), with: .color(color.opacity(0.62)), style: StrokeStyle(lineWidth: 1.5 * scale))
                let pip = CGRect(x: 9.2 * scale, y: 5.1 * scale, width: 5.2 * scale, height: 3.8 * scale)
                let pipPath = Path(roundedRect: pip, cornerRadius: 1.0 * scale)
                ctx.fill(pipPath, with: .color(color.opacity(0.24)))
                ctx.stroke(pipPath, with: .color(color), style: StrokeStyle(lineWidth: 1.55 * scale))

            case .focusExpand:
                var br = Path()
                let d: CGFloat = 3.6 * scale
                let m: CGFloat = 2.6 * scale
                let mx: CGFloat = 15.4 * scale
                br.move(to: CGPoint(x: m, y: m + d)); br.addLine(to: CGPoint(x: m, y: m)); br.addLine(to: CGPoint(x: m + d, y: m))
                br.move(to: CGPoint(x: mx - d, y: m)); br.addLine(to: CGPoint(x: mx, y: m)); br.addLine(to: CGPoint(x: mx, y: m + d))
                br.move(to: CGPoint(x: m, y: mx - d)); br.addLine(to: CGPoint(x: m, y: mx)); br.addLine(to: CGPoint(x: m + d, y: mx))
                br.move(to: CGPoint(x: mx - d, y: mx)); br.addLine(to: CGPoint(x: mx, y: mx)); br.addLine(to: CGPoint(x: mx, y: mx - d))
                ctx.stroke(br, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

            case .keyboard:
                let kb = CGRect(x: 1.8 * scale, y: 3.9 * scale, width: 14.4 * scale, height: 10.2 * scale)
                let kbPath = Path(roundedRect: kb, cornerRadius: 2.3 * scale)
                ctx.stroke(kbPath, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                let dotR = 0.78 * scale
                for rowY in [6.8 * scale, 9.1 * scale] {
                    for colX in [4.7 * scale, 7.5 * scale, 10.5 * scale, 13.3 * scale] {
                        let dot = Path(ellipseIn: CGRect(x: colX - dotR, y: rowY - dotR, width: dotR * 2, height: dotR * 2))
                        ctx.fill(dot, with: .color(color))
                    }
                }
                var spc = Path()
                spc.move(to: CGPoint(x: 5.8 * scale, y: 11.7 * scale))
                spc.addLine(to: CGPoint(x: 12.2 * scale, y: 11.7 * scale))
                ctx.stroke(spc, with: .color(color), style: StrokeStyle(lineWidth: 1.45 * scale, lineCap: .round))

            case .padlockClosed:
                let bodyRect = CGRect(x: 3.8 * scale, y: 8.0 * scale, width: 10.4 * scale, height: 7.6 * scale)
                let bodyPath = Path(roundedRect: bodyRect, cornerRadius: 2.2 * scale)
                ctx.stroke(bodyPath, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                var shackle = Path()
                shackle.move(to: CGPoint(x: 6.0 * scale, y: 8.0 * scale))
                shackle.addLine(to: CGPoint(x: 6.0 * scale, y: 5.5 * scale))
                shackle.addArc(
                    center: CGPoint(x: 9.0 * scale, y: 5.5 * scale),
                    radius: 3.0 * scale,
                    startAngle: .degrees(180),
                    endAngle: .degrees(0),
                    clockwise: false
                )
                shackle.addLine(to: CGPoint(x: 12.0 * scale, y: 8.0 * scale))
                ctx.stroke(shackle, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                var keyhole = Path()
                keyhole.move(to: CGPoint(x: 9.0 * scale, y: 11.0 * scale))
                keyhole.addLine(to: CGPoint(x: 9.0 * scale, y: 12.7 * scale))
                ctx.stroke(keyhole, with: .color(color), style: StrokeStyle(lineWidth: 1.6 * scale, lineCap: .round))

            case .padlockOpen:
                let bodyRect = CGRect(x: 3.8 * scale, y: 8.2 * scale, width: 10.4 * scale, height: 7.4 * scale)
                let bodyPath = Path(roundedRect: bodyRect, cornerRadius: 2.2 * scale)
                ctx.stroke(bodyPath, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                var shackle = Path()
                shackle.move(to: CGPoint(x: 6.0 * scale, y: 8.2 * scale))
                shackle.addLine(to: CGPoint(x: 6.0 * scale, y: 5.1 * scale))
                shackle.addArc(
                    center: CGPoint(x: 9.0 * scale, y: 5.1 * scale),
                    radius: 3.0 * scale,
                    startAngle: .degrees(180),
                    endAngle: .degrees(-18),
                    clockwise: false
                )
                ctx.stroke(shackle, with: .color(color), style: StrokeStyle(lineWidth: stroke175, lineCap: .round, lineJoin: .round))

                var keyhole = Path()
                keyhole.move(to: CGPoint(x: 9.0 * scale, y: 11.1 * scale))
                keyhole.addLine(to: CGPoint(x: 9.0 * scale, y: 12.8 * scale))
                ctx.stroke(keyhole, with: .color(color), style: StrokeStyle(lineWidth: 1.6 * scale, lineCap: .round))

            case .pocketEclipse:
                var halo = Path()
                halo.addArc(
                    center: CGPoint(x: 9.0 * scale, y: 9.0 * scale),
                    radius: 7.2 * scale,
                    startAngle: .degrees(-135),
                    endAngle: .degrees(135),
                    clockwise: true
                )
                ctx.stroke(halo, with: .color(color.opacity(0.65)), style: StrokeStyle(lineWidth: 1.4 * scale, lineCap: .round))

                let lockBody = CGRect(x: 5.8 * scale, y: 8.8 * scale, width: 6.4 * scale, height: 4.8 * scale)
                ctx.stroke(Path(roundedRect: lockBody, cornerRadius: 1.4 * scale), with: .color(color), style: StrokeStyle(lineWidth: 1.5 * scale))
                var sh = Path()
                sh.move(to: CGPoint(x: 7.2 * scale, y: 8.8 * scale))
                sh.addLine(to: CGPoint(x: 7.2 * scale, y: 7.1 * scale))
                sh.addArc(center: CGPoint(x: 9.0 * scale, y: 7.1 * scale), radius: 1.8 * scale, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
                sh.addLine(to: CGPoint(x: 10.8 * scale, y: 8.8 * scale))
                ctx.stroke(sh, with: .color(color), style: StrokeStyle(lineWidth: 1.5 * scale, lineCap: .round))

            case .gear:
                let c = CGPoint(x: 9.0 * scale, y: 9.0 * scale)
                let innerR = 2.45 * scale
                let midR = 5.15 * scale
                let toothOut = 6.95 * scale
                var ring = Path()
                ring.addEllipse(in: CGRect(x: c.x - midR, y: c.y - midR, width: midR * 2, height: midR * 2))
                for i in 0..<8 {
                    let ang = Double(i) * (.pi / 4.0)
                    let x0 = c.x + CGFloat(Darwin.cos(ang)) * midR
                    let y0 = c.y + CGFloat(Darwin.sin(ang)) * midR
                    let x1 = c.x + CGFloat(Darwin.cos(ang)) * toothOut
                    let y1 = c.y + CGFloat(Darwin.sin(ang)) * toothOut
                    ring.move(to: CGPoint(x: x0, y: y0))
                    ring.addLine(to: CGPoint(x: x1, y: y1))
                }
                ctx.stroke(ring, with: .color(color), style: StrokeStyle(lineWidth: 1.65 * scale, lineCap: .round))
                let hubCircle = Path(ellipseIn: CGRect(x: c.x - innerR, y: c.y - innerR, width: innerR * 2, height: innerR * 2))
                ctx.stroke(hubCircle, with: .color(color), style: StrokeStyle(lineWidth: 1.55 * scale))
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
    }
}

private struct SpatialHeroDockButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.05, green: 0.65, blue: 0.91).opacity(configuration.isPressed ? 0.34 : 0.16),
                                Color(red: 0.06, green: 0.73, blue: 0.51).opacity(configuration.isPressed ? 0.34 : 0.16)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .stroke(
                        Color(red: 0.28, green: 0.84, blue: 0.88).opacity(configuration.isPressed ? 0.52 : 0.22),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: Color(red: 0.06, green: 0.73, blue: 0.65).opacity(configuration.isPressed ? 0.28 : 0.10),
                radius: configuration.isPressed ? 10 : 6
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
    }
}

private struct SpatialCornerBracketsShape: Shape {
    var length: CGFloat = 18
    var radius: CGFloat = 8

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let l = min(length, min(rect.width, rect.height) * 0.25)
        let r = min(radius, l * 0.5)
        // Top-Left
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))
        // Top-Right
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))
        // Bottom-Left
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.maxY), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.maxY))
        // Bottom-Right
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - r), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - l))
        return p
    }
}

struct PocketHUDVoiceRootView: View {
    private struct PendingDeepLinkPrompt: Identifiable {
        let id = UUID()
        let rawLink: String
        let canonicalSpec: String
        let displayCode: String
        let port: UInt16
        let secret: String
    }

    @ObservedObject private var hub = SharedVoiceDesktopHub.shared
    @ObservedObject private var voice = SharedVoiceDesktopHub.shared.voice
    @ObservedObject private var video = SharedVoiceDesktopHub.shared.video
    @ObservedObject private var vnc = SharedVoiceDesktopHub.shared.vnc
    @ObservedObject private var eye = EyeCapture.shared
    @ObservedObject private var speech = HoldDictation.shared
    @StateObject private var updater = IOSGitHubUpdater()

    @State private var codeText: String = UserDefaults.standard.string(forKey: "saved_voice_code") ?? ""
    @State private var pendingTargetSpec: String = ""
    @State private var rememberedSecret: String = ""
    @State private var macPassText: String = ""
    @State private var rememberMacPass: Bool = true
    @State private var loadedVaultOnce = false
    @State private var showUserEditor = false
    @State private var manualBlackoutPad = false
    @State private var dismissStatusCard = false
    @State private var showScreenPermHint = false
    @State private var pocketLocked = false
    @State private var wakePressing = false
    @State private var glidePos: CGPoint?
    @State private var pendingDeepLinkPrompt: PendingDeepLinkPrompt? = nil

    private var effectiveTargetInputSpec: String {
        let trimmedSpec = pendingTargetSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSpec.isEmpty,
           IOSVoiceCodeParser.displayShortCode(trimmedSpec) == IOSVoiceCodeParser.displayShortCode(codeText) {
            return trimmedSpec
        }
        return codeText
    }

    private var isWorkspaceActive: Bool {
        voice.connected || video.connected || vnc.connected
    }

    private var hasDesktopFrame: Bool {
        (video.hasFirstFrame || vnc.hasFirstFrame) && !hub.isDesktopInputBlockedByLock
    }

    private var useBlackoutTrackpad: Bool {
        hub.externalGlassesConnected || manualBlackoutPad
    }

    private var resolutionTierLabel: String {
        let encW = Int(max(video.encodedSize.width, video.encodedSize.height).rounded())
        if encW >= 3200 { return "3.5K" }
        if encW >= 2800 { return "3K" }
        if encW >= 2200 { return "2.5K" }
        return "1080p"
    }

    /// Top-Left Live Tier + FPS Capsule:
    /// - Shows live resolution tier (`3.5K` / `3K` / `2.5K` / `1080p`) + real rendered FPS (or `60fps` on healthy static desktop heartbeat).
    /// - Uses amber dot when downshifted to `1080p` under weak network, green dot at native high tier.
    /// - If `:48021` disconnects/stalls while `:48020` voice stays connected, explicitly reports `"语音在线 · 桌面重连中"`!
    private var dualChannelStatusSpec: (dotColor: Color, text: String, tappableScreenHint: Bool) {
        let greenColor = Color(red: 0.204, green: 0.827, blue: 0.600) // #34D399
        let amberColor = Color(red: 0.984, green: 0.749, blue: 0.141) // #FBBF24
        let cyanColor = Color(red: 0.220, green: 0.741, blue: 0.973)  // #38BDF8

        if video.connected && video.hasFirstFrame && !video.decoderStalled {
            let dot = video.congestionDownshifted ? amberColor : greenColor
            let tierText: String
            if hub.measuredRenderFps > 0 {
                tierText = "\(resolutionTierLabel) · \(hub.measuredRenderFps)fps"
            } else if video.isIdleHeartbeatFresh {
                tierText = "\(resolutionTierLabel) · 静止"
            } else {
                tierText = "\(resolutionTierLabel) · 就绪"
            }
            let lbl = (!voice.connected && voice.connecting) ? "\(tierText) · 语音重连中" : tierText
            return (dot, lbl, false)
        }

        if vnc.connected && vnc.hasFirstFrame {
            let lbl = voice.connected ? "语音在线 · 兼容画面（待开录屏）" : "兼容画面（待开 Mac 录屏）"
            return (amberColor, lbl, true)
        }

        if voice.connected {
            if video.permissionNeeded {
                return (amberColor, "语音在线 · 待开 Mac 录屏", true)
            }
            if video.hadSessionFrameOnce || video.connecting || video.decoderStalled || !video.connected {
                return (amberColor, "语音在线 · 桌面重连中", false)
            }
            return (cyanColor, "语音触控在线 · 等待画面", false)
        }

        return (Color(red: 0.580, green: 0.639, blue: 0.722), "正在连接桌面", false)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !isWorkspaceActive {
                VStack(spacing: 13) {
                    HStack(alignment: .center, spacing: 8) {
                        ArmuxBrandIcon(size: 24)
                        Text("ARMux")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundColor(.white)
                        if updater.hasUpdate {
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                updater.openOneTapUpdate()
                            }) {
                                HStack(spacing: 4.5) {
                                    if updater.isDownloadingUpdate {
                                        ProgressView()
                                            .tint(Color(red: 0.49, green: 0.83, blue: 0.99))
                                            .scaleEffect(0.62)
                                            .frame(width: 11, height: 11)
                                        Text("优选源移交中…")
                                            .font(.system(size: 11, weight: .semibold))
                                    } else {
                                        Text("\(IOSGitHubUpdater.displayVersion) → \(updater.latestVersion)")
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        Image(systemName: "arrow.up")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                }
                                .foregroundColor(Color(red: 0.49, green: 0.83, blue: 0.99))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.14))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.42), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(updater.isDownloadingUpdate)
                        } else {
                            Text("v\(IOSGitHubUpdater.displayVersion)")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundColor(Color.white.opacity(0.45))
                        }
                        Spacer()
                        Button(action: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            showUserEditor.toggle()
                        }) {
                            ZStack {
                                Circle()
                                    .fill(Color.white.opacity(showUserEditor ? 0.11 : 0.045))
                                Circle()
                                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
                                SpatialGlyph(
                                    kind: .gear,
                                    size: 15.5,
                                    color: showUserEditor ? Color(red: 0.43, green: 0.91, blue: 0.72) : Color(red: 0.82, green: 0.86, blue: 0.91)
                                )
                            }
                            .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                    }

                    TextField("连接码", text: $codeText)
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                        .cornerRadius(12)
                        .foregroundColor(.white)
                        .onChange(of: codeText) { newVal in
                            if let target = IOSVoiceCodeParser.parseTarget(newVal, includeCachedIps: false) {
                                if newVal.lowercased().hasPrefix("phudvoice://") {
                                    pendingTargetSpec = target.canonicalPairingSpec
                                    if target.displayShortCode != newVal {
                                        codeText = target.displayShortCode
                                    }
                                } else if pendingTargetSpec.isEmpty ||
                                          IOSVoiceCodeParser.displayShortCode(pendingTargetSpec) != target.displayShortCode {
                                    pendingTargetSpec = target.canonicalPairingSpec
                                }
                                if !rememberedSecret.isEmpty && target.secret.uppercased() != rememberedSecret.uppercased() {
                                    macPassText = ""
                                    rememberedSecret = ""
                                    hub.resetRuntimeTargetOnSecretSwitch()
                                }
                            } else if !newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                pendingTargetSpec = ""
                            } else {
                                pendingTargetSpec = ""
                            }
                        }

                    if showUserEditor {
                        Button(action: { updater.check(safeEdition: true, userInitiated: true) }) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("检查更新 (当前 v\(IOSGitHubUpdater.displayVersion))")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundColor(.cyan)
                        }
                        .buttonStyle(.plain)

                        Text(updater.sourceStatusText)
                            .font(.system(size: 11))
                            .foregroundColor(Color.white.opacity(0.55))
                            .multilineTextAlignment(.center)

                        if !updater.manualCheckFeedback.isEmpty {
                            Text(updater.manualCheckFeedback)
                                .font(.system(size: 11.5))
                                .foregroundColor(.cyan.opacity(0.9))
                                .multilineTextAlignment(.center)
                            Button(action: {
                                if let u = URL(string: updater.releaseUrl) {
                                    UIApplication.shared.open(u)
                                }
                            }) {
                                HStack(spacing: 5) {
                                    Image(systemName: "globe")
                                        .font(.system(size: 11, weight: .medium))
                                    Text("打开 GitHub Releases 发布页")
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundColor(.white.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    SecureField("电脑开机密码（未锁屏可留空）", text: $macPassText)
                        .font(.system(size: 14.5, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                        .cornerRadius(12)
                        .foregroundColor(.white)

                    HStack(spacing: 8) {
                        Button(action: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            rememberMacPass.toggle()
                            if !rememberMacPass {
                                hub.purgeSavedRecordsAndResetRuntime(disconnectIfNeeded: false)
                                rememberedSecret = ""
                            } else {
                                let curSaved = IOSMacPasswordVault.loadRouteMetadataOnly()
                                if let target = IOSVoiceCodeParser.parseTarget(effectiveTargetInputSpec),
                                   curSaved.rememberEnabled,
                                   !curSaved.secret.isEmpty,
                                   curSaved.secret.uppercased() == target.secret.uppercased(),
                                   curSaved.shortCode == target.displayShortCode {
                                    if IOSMacPasswordVault.savePairing(
                                        shortCode: target.displayShortCode,
                                        secret: target.secret,
                                        ips: target.hosts,
                                        port: target.port,
                                        macUser: voice.macVncUser,
                                        password: macPassText,
                                        remember: true
                                    ) {
                                        rememberedSecret = target.secret
                                    }
                                }
                            }
                        }) {
                            HStack(spacing: 5) {
                                Image(systemName: rememberMacPass ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 13))
                                Text("记住连接码与密码")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(rememberMacPass ? Color(red: 0.43, green: 0.91, blue: 0.72) : Color.white.opacity(0.55))
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if !codeText.isEmpty || !macPassText.isEmpty || !rememberedSecret.isEmpty {
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                codeText = ""
                                pendingTargetSpec = ""
                                macPassText = ""
                                rememberedSecret = ""
                                rememberMacPass = false
                                hub.purgeSavedRecordsAndResetRuntime(disconnectIfNeeded: true)
                            }) {
                                Text("清除记录")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.orange.opacity(0.9))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)

                    Button(action: {
                        if voice.connecting || video.connecting || vnc.connecting {
                            voice.userDisconnect(reasonCode: "CANCEL_CONNECT")
                        } else {
                            dismissStatusCard = false
                            showScreenPermHint = false
                            let fullInput = effectiveTargetInputSpec
                            if let target = IOSVoiceCodeParser.parseTarget(fullInput, includeCachedIps: false) {
                                pendingTargetSpec = target.canonicalPairingSpec
                                if target.displayShortCode != codeText {
                                    codeText = target.displayShortCode
                                }
                            }
                            voice.connectAllInOne(
                                rawInput: fullInput,
                                macUser: voice.macVncUser,
                                macPassword: macPassText,
                                rememberPassword: rememberMacPass
                            )
                        }
                    }) {
                        Text((voice.connecting || video.connecting || vnc.connecting) ? "取消连接" : "一键连接")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color(red: 0.06, green: 0.68, blue: 0.48))
                            .cornerRadius(14)
                    }

                    let msg = !vnc.errorMessage.isEmpty ? vnc.errorMessage : voice.statusMessage
                    if !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                    if voice.micPermissionDenied {
                        Button(action: {
                            if let u = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(u)
                            }
                        }) {
                            HStack(spacing: 5) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("前往系统设置开启麦克风权限")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.cyan)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .background(Color(red: 0.05, green: 0.10, blue: 0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.09), lineWidth: 1)
                )
                .cornerRadius(22)
                .padding(.horizontal, 18)
            } else {
                // Active Full-Screen Hardware H.264 / VNC Desktop OR Spatial Obsidian Pure-Black OLED Trackpad
                ZStack {
                    DesktopCanvasRepresentable(
                        hub: hub,
                        fillFullScreen: false,
                        showImage: !useBlackoutTrackpad && !hub.isCanvasDecodeBlockedByLock,
                        enableHIDInput: !hub.isDesktopInputBlockedByLock
                    )
                    .ignoresSafeArea()

                    TrackpadGestureOverlayRepresentable(
                        isBlackoutMode: useBlackoutTrackpad,
                        hasDesktopFrame: hasDesktopFrame,
                        onGlidePointChanged: { pt in
                            glidePos = pt
                        }
                    )
                    .ignoresSafeArea()

                    if useBlackoutTrackpad {
                        SpatialCornerBracketsShape(length: 18, radius: 8)
                            .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.18), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .padding(.horizontal, 18)
                            .padding(.top, 58)
                            .padding(.bottom, 82)
                            .allowsHitTesting(false)

                        VStack(spacing: 8) {
                            Text("SPATIAL OLED TRACKPAD")
                                .font(.system(size: 12.5, weight: .semibold))
                                .tracking(1.6)
                                .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.24))
                            Text(hub.externalGlassesConnected
                                 ? "眼镜投屏在线 · 手机全屏纯黑防误触触控板\n单指移鼠/双击 · 双指悬停滚轮/缩放 · 三指轻点切小窗/聚焦"
                                 : "纯黑无背光触控板 · 单指移鼠/双击 · 双指悬停滚轮/缩放\n轻点左键 · 双指点/长按右键 · 连点按住拖拽")
                                .font(.system(size: 11.5))
                                .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.19))
                                .multilineTextAlignment(.center)
                                .lineSpacing(3)
                        }
                        .allowsHitTesting(false)
                    } else if hasDesktopFrame {
                        DesktopCornerKeyboardOverlay(hub: hub)
                            .ignoresSafeArea()
                    } else if (voice.connected || video.connected) && !vnc.connecting {
                        Color.black
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                        SpatialCornerBracketsShape(length: 18, radius: 8)
                            .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.18), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .padding(.horizontal, 18)
                            .padding(.top, 58)
                            .padding(.bottom, 82)
                            .allowsHitTesting(false)

                        if !dismissStatusCard || hub.isDesktopInputBlockedByLock {
                            VStack(spacing: 12) {
                                let isLockedNow = voice.macScreenLocked || hub.macReportedLocked
                                let manualLatched = hub.isManualMacLockLatched(forEpoch: hub.currentLogicalSessionEpoch())
                                let macLockedNoPass = isLockedNow && (!voice.hasEffectiveUnlockPassword || manualLatched)
                                let awaitingUnlockFrame = !isLockedNow && hub.awaitingUnlockedDesktopFrame
                                let videoReconnectingWhileVoiceUp = !isLockedNow && !awaitingUnlockFrame && voice.connected && (!video.connected || video.connecting || video.decoderStalled) && video.hadSessionFrameOnce
                                HStack(spacing: 7) {
                                    if isLockedNow {
                                        SpatialGlyph(kind: .padlockClosed, size: 16, color: .orange)
                                    } else if awaitingUnlockFrame {
                                        Image(systemName: "sparkles.tv")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(.cyan)
                                    } else if video.permissionNeeded {
                                        Image(systemName: "display")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(.orange)
                                    } else if videoReconnectingWhileVoiceUp {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundColor(.cyan)
                                    } else {
                                        Circle()
                                            .fill(Color(red: 0.204, green: 0.827, blue: 0.600))
                                            .frame(width: 8, height: 8)
                                    }
                                    Text(isLockedNow
                                         ? (manualLatched ? "工位 Mac 已手动锁屏（输入已暂停）" : (macLockedNoPass ? "电脑当前处于锁屏态（输入已暂停）" : "工位 Mac 锁屏保护中 · 正在自动安全解锁"))
                                         : (awaitingUnlockFrame
                                            ? "电脑已解锁 · 正在加载最新桌面首帧..."
                                            : (video.permissionNeeded
                                               ? "待开启 Mac 超清投屏权限"
                                               : (videoReconnectingWhileVoiceUp ? "语音在线 · 桌面重连中" : "全双工 AI 语音与纯黑触控已接通"))))
                                        .font(.system(size: 15.5, weight: .bold))
                                        .foregroundColor((video.permissionNeeded || isLockedNow) ? .orange : Color(red: 0.43, green: 0.91, blue: 0.72))
                                }
                                Text(!voice.feishuStatusMessage.isEmpty
                                     ? voice.feishuStatusMessage
                                     : (isLockedNow
                                        ? (manualLatched
                                           ? "已遮蔽旧桌面画面并暂停指针/键盘/AI 指令；点击下方「解锁」即可恢复"
                                           : (macLockedNoPass
                                              ? "输入电脑开机密码即可走本机 127.0.0.1:5900 解锁并保持电脑纯黑防窥"
                                              : "已自动遮蔽锁屏前旧画面并暂停桌面输入，验证解锁并收到新画面后自动恢复"))
                                        : (awaitingUnlockFrame
                                           ? "正在等待解锁后的全新关键帧到达，到位后立即恢复触控与 AI 控制"
                                           : (video.permissionNeeded
                                              ? "请在 Mac 端 ARMux 点右上角菜单 ->「开启录屏与系统录音权限」，授权后即可直连原生桌面"
                                              : (videoReconnectingWhileVoiceUp
                                                 ? "全双工语音保持在线，正在重连高清桌面传输通道...\n本页黑色背景仍可作为远程触控板使用"
                                                 : "正在等待工位 Mac 桌面画面首帧...")))))
                                    .font(.system(size: 12))
                                    .foregroundColor(Color(red: 0.78, green: 0.83, blue: 0.89))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                                if macLockedNoPass || voice.feishuStatusMessage.contains("密码") || voice.feishuStatusMessage.contains("锁屏") {
                                    HStack(spacing: 8) {
                                        SecureField("输入电脑开机密码", text: $macPassText)
                                            .font(.system(size: 13.5, design: .monospaced))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 9)
                                            .background(Color.black.opacity(0.55))
                                            .cornerRadius(10)
                                            .foregroundColor(.white)
                                        Button(action: {
                                            guard !macPassText.isEmpty else { return }
                                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                            if voice.connected {
                                                if rememberMacPass {
                                                    _ = IOSMacPasswordVault.saveOrClear(password: macPassText, remember: true)
                                                }
                                                voice.triggerEncryptedUnlock(overridePassword: macPassText, force: true, userInitiated: true)
                                            } else if !hub.isAnySessionActive {
                                                voice.connectAllInOne(rawInput: effectiveTargetInputSpec, macUser: voice.macVncUser, macPassword: macPassText, rememberPassword: rememberMacPass)
                                            } else {
                                                let ep = hub.currentLogicalSessionEpoch()
                                                let cands = !voice.activeHost.isEmpty ? [voice.activeHost] : hub.fallbackCandidateHosts
                                                vnc.start(hosts: cands, username: voice.macVncUser, password: macPassText, logicalEpoch: ep)
                                            }
                                        }) {
                                            HStack(spacing: 4) {
                                                Image(systemName: "key")
                                                    .font(.system(size: 11.5, weight: .semibold))
                                                Text("解锁")
                                                    .font(.system(size: 13, weight: .bold))
                                            }
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 9)
                                            .background(Color(red: 0.06, green: 0.68, blue: 0.48))
                                            .cornerRadius(10)
                                        }
                                    }
                                }
                                Button(action: {
                                    dismissStatusCard = true
                                    manualBlackoutPad = true
                                    hub.cancelAllTrackpadInteractions(endActiveDrag: true)
                                    hub.phoneManualBlackout = true
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "viewfinder")
                                            .font(.system(size: 12, weight: .semibold))
                                        Text("收起提示 · 纯黑全屏触控")
                                            .font(.system(size: 13, weight: .semibold))
                                    }
                                    .foregroundColor(Color(red: 0.82, green: 0.86, blue: 0.91))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .background(Color.white.opacity(0.06))
                                    .cornerRadius(12)
                                }
                            }
                            .padding(18)
                            .background(Color(red: 0.05, green: 0.10, blue: 0.14).opacity(0.94))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
                            )
                            .cornerRadius(18)
                            .padding(.horizontal, 24)
                        } else {
                            VStack(spacing: 8) {
                                Text("SPATIAL OLED TRACKPAD")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .tracking(1.6)
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.24))
                                Text("纯黑无背光 · 单指移鼠 · 双指滚轮\n轻点左键 · 双指点/长按右键")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.19))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(3)
                            }
                            .allowsHitTesting(false)
                        }
                    } else {
                        Text("正在极速解锁并加载 Mac 桌面画面...")
                            .font(.system(size: 14))
                            .foregroundColor(.gray)
                            .allowsHitTesting(false)
                    }

                    // Real-time fingertip cyan-emerald micro-glow ripple while gliding on pure black pad
                    if let gp = glidePos, (useBlackoutTrackpad || !hasDesktopFrame) {
                        ZStack {
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [
                                            Color(red: 0.18, green: 0.83, blue: 0.75).opacity(0.28),
                                            Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.07),
                                            Color.clear
                                        ],
                                        center: .center,
                                        startRadius: 2,
                                        endRadius: 22
                                    )
                                )
                                .overlay(
                                    Circle()
                                        .stroke(Color(red: 0.37, green: 0.92, blue: 0.83).opacity(0.36), lineWidth: 1)
                                )
                                .frame(width: 44, height: 44)
                            Circle()
                                .fill(Color(red: 0.37, green: 0.92, blue: 0.83))
                                .shadow(color: Color(red: 0.37, green: 0.92, blue: 0.83).opacity(0.85), radius: 5)
                                .frame(width: 8, height: 8)
                        }
                        .position(gp)
                        .allowsHitTesting(false)
                    }
                }
                .allowsHitTesting(!pocketLocked)

                // Top Spatial Bar + Bottom Frosted Obsidian Spatial Dock (Hidden while Pocket-Locked)
                if !pocketLocked {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            let statusSpec = dualChannelStatusSpec
                            Button(action: {
                                if statusSpec.tappableScreenHint {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    showScreenPermHint.toggle()
                                }
                            }) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(statusSpec.dotColor)
                                        .shadow(color: statusSpec.dotColor.opacity(0.65), radius: 3)
                                        .frame(width: 6.5, height: 6.5)
                                    Text(statusSpec.text)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(Color(red: 0.84, green: 0.88, blue: 0.92))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.06, green: 0.09, blue: 0.13).opacity(0.84))
                                )
                                .overlay(
                                    Capsule()
                                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .allowsHitTesting(statusSpec.tappableScreenHint)

                            Spacer(minLength: 4)

                            if hub.desktopZoomScale > 1.03 {
                                topMiniPill(icon: "magnifyingglass", label: String(format: "%.1fx 重置", hub.desktopZoomScale), danger: false) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    hub.setDesktopZoom(scale: 1.0)
                                }
                            }

                            if hub.externalGlassesConnected && (eye.attached || eye.phase != .idle) {
                                if eye.running {
                                    Button(action: {
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        hub.dismissCapturePopoverIfNeeded()
                                        eye.stop()
                                    }) {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(Color(red: 0.97, green: 0.35, blue: 0.35))
                                                .frame(width: 6.5, height: 6.5)
                                            if eye.phase == .recording {
                                                Text(eye.since, style: .timer)
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .fixedSize()
                                            }
                                            Text("停止")
                                                .font(.system(size: 11, weight: .semibold))
                                        }
                                        .foregroundColor(Color(red: 1.0, green: 0.72, blue: 0.72))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(Color(red: 0.28, green: 0.08, blue: 0.10).opacity(0.92)))
                                        .overlay(Capsule().stroke(Color(red: 0.97, green: 0.44, blue: 0.44).opacity(0.55), lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Button(action: {
                                        guard eye.phase == .idle, speech.mode == .idle else { return }
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        hub.toggleCapturePopover()
                                    }) {
                                        HStack(spacing: 4.5) {
                                            SpatialGlyph(
                                                kind: .cameraCapture,
                                                size: 12.5,
                                                color: hub.capturePopoverPresented
                                                    ? Color(red: 0.43, green: 0.91, blue: 0.72)
                                                    : Color(red: 0.78, green: 0.84, blue: 0.90)
                                            )
                                            Text(eye.phase == .saving ? "保存中" : (eye.phase == .photo ? "拍摄中" : "拍摄"))
                                                .font(.system(size: 11, weight: .medium))
                                                .lineLimit(1)
                                        }
                                        .foregroundColor(
                                            hub.capturePopoverPresented
                                                ? Color(red: 0.43, green: 0.91, blue: 0.72)
                                                : Color(red: 0.78, green: 0.84, blue: 0.90)
                                        )
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            Capsule().fill(
                                                hub.capturePopoverPresented
                                                    ? Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.16)
                                                    : Color(red: 0.06, green: 0.09, blue: 0.13).opacity(0.84)
                                            )
                                        )
                                        .overlay(
                                            Capsule().stroke(
                                                hub.capturePopoverPresented
                                                    ? Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.42)
                                                    : Color.white.opacity(0.10),
                                                lineWidth: 1
                                            )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(eye.phase != .idle || speech.mode != .idle)
                                }
                            }

                            if hub.externalGlassesConnected {
                                Button(action: {
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    hub.toggleGlassesCornerFocusMode()
                                }) {
                                    HStack(spacing: 4.5) {
                                        SpatialGlyph(
                                            kind: hub.glassesCornerMode ? .focusExpand : .cornerPip,
                                            size: 12.5,
                                            color: hub.glassesCornerMode
                                                ? Color(red: 0.43, green: 0.91, blue: 0.72)
                                                : Color(red: 0.78, green: 0.84, blue: 0.90)
                                        )
                                        Text(hub.glassesCornerMode ? "聚焦" : "小窗")
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundColor(
                                        hub.glassesCornerMode
                                            ? Color(red: 0.43, green: 0.91, blue: 0.72)
                                            : Color(red: 0.78, green: 0.84, blue: 0.90)
                                    )
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(
                                            hub.glassesCornerMode
                                                ? Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.16)
                                                : Color(red: 0.06, green: 0.09, blue: 0.13).opacity(0.84)
                                        )
                                    )
                                    .overlay(
                                        Capsule().stroke(
                                            hub.glassesCornerMode
                                                ? Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.42)
                                                : Color.white.opacity(0.10),
                                            lineWidth: 1
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                            } else {
                                topMiniPill(
                                    icon: useBlackoutTrackpad ? "display" : "viewfinder",
                                    label: useBlackoutTrackpad ? "看画面" : "触控板",
                                    danger: false
                                ) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    hub.cancelAllTrackpadInteractions(endActiveDrag: true)
                                    manualBlackoutPad.toggle()
                                    hub.phoneManualBlackout = manualBlackoutPad
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }
                            }

                            topMiniPill(icon: "xmark", label: "断开", danger: true) {
                                manualBlackoutPad = false
                                pocketLocked = false
                                showScreenPermHint = false
                                hub.dismissCapturePopoverIfNeeded()
                                hub.setGlassesCornerMode(false, animated: false)
                                hub.closeFloatingKeyboardAndReleaseFocus()
                                hub.setDesktopZoom(scale: 1.0)
                                hub.phoneManualBlackout = false
                                hub.phonePocketLocked = false
                                glidePos = nil
                                voice.userDisconnect(reasonCode: "USER_BTN")
                                hub.reapplyPhonePowerAndBrightnessPolicy()
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)

                        if hub.capturePopoverPresented && hub.externalGlassesConnected && !eye.running {
                            HStack {
                                Spacer()
                                VStack(spacing: 6) {
                                    HStack(spacing: 6) {
                                        captureModeCell(.scenePhoto)
                                        captureModeCell(.mrPhoto)
                                    }
                                    HStack(spacing: 6) {
                                        captureModeCell(.sceneVideo)
                                        captureModeCell(.mrVideo)
                                    }
                                }
                                .padding(8)
                                .frame(width: 184)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color(red: 0.05, green: 0.09, blue: 0.13).opacity(0.95))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                                )
                                .shadow(color: Color.black.opacity(0.65), radius: 12, x: 0, y: 6)
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                        }

                        if !hub.glassesToastText.isEmpty {
                            Text(hub.glassesToastText)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.black.opacity(0.80)))
                                .overlay(Capsule().stroke(Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.24), lineWidth: 1))
                                .padding(.top, 6)
                                .allowsHitTesting(false)
                        }

                        if showScreenPermHint && (video.permissionNeeded || (vnc.hasFirstFrame && !video.hasFirstFrame)) {
                            Button(action: {
                                showScreenPermHint = false
                            }) {
                                HStack(spacing: 5) {
                                    Image(systemName: "display")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("请在 Mac 端 ARMux 菜单开启或重置「系统屏幕录制」权限，授权后自动切换超清硬件投屏")
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .foregroundColor(Color(red: 0.984, green: 0.749, blue: 0.141))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(Color.black.opacity(0.82)))
                                .overlay(Capsule().stroke(Color(red: 0.984, green: 0.749, blue: 0.141).opacity(0.28), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                        }

                        if video.axPermissionNeeded || !voice.statusMessage.isEmpty {
                            Button(action: {
                                if voice.micPermissionDenied, let u = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(u)
                                }
                            }) {
                                HStack(spacing: 5) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(video.axPermissionNeeded
                                         ? "电脑未开启「辅助功能」权限，暂无法触控与唤醒语音"
                                         : voice.statusMessage)
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                                .foregroundColor(.orange)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.black.opacity(0.78)))
                                .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 6)
                            .allowsHitTesting(voice.micPermissionDenied)
                        }

                        Spacer()

                        // Unified 5-Tile Frosted Obsidian Spatial Dock (Zero floating trackpad buttons -> Zero mistouches!)
                        let silverFg = Color(red: 0.82, green: 0.86, blue: 0.91)
                        let mutedSlate = Color(red: 0.580, green: 0.639, blue: 0.722)
                        let litMint = Color(red: 0.431, green: 0.906, blue: 0.718)
                        let litMintBg = Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.13)
                        let idleTileBg = Color.white.opacity(0.025)
                        let aiActive = voice.skydiveVoiceActive
                        let holdActive = speech.mode != .idle

                        HStack(spacing: 6) {
                            dockTileButton(
                                glyph: .mic(muted: voice.muted),
                                label: voice.muted ? "静音" : "开麦",
                                fg: voice.muted ? mutedSlate : litMint,
                                bg: voice.muted ? idleTileBg : litMintBg,
                                border: Color.clear
                            ) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                hub.dismissCapturePopoverIfNeeded()
                                HoldDictation.shared.cancel()
                                voice.muted.toggle()
                                if voice.muted {
                                    voice.sendCommand("MUTE_AI_NOW", haptic: false)
                                } else {
                                    voice.sendCommand("UNMUTE_STANDBY", haptic: false)
                                }
                            }

                            // Tile 2: Smart merged [唤醒 AI] <-> [打断] (long-press always force-sends interrupt)
                            if aiActive {
                                dockTileButton(
                                    glyph: .interruptStop,
                                    label: "打断",
                                    fg: Color(red: 1.0, green: 0.76, blue: 0.62),
                                    bg: Color(red: 0.96, green: 0.42, blue: 0.30).opacity(0.18),
                                    border: Color(red: 0.98, green: 0.52, blue: 0.38).opacity(0.38)
                                ) {
                                    hub.dismissCapturePopoverIfNeeded()
                                    voice.interruptAndDismissSkydive()
                                }
                            } else {
                                VStack(spacing: 2.5) {
                                    SpatialGlyph(
                                        kind: .wakeAi,
                                        size: 18,
                                        color: Color(red: 0.93, green: 0.98, blue: 0.97)
                                    )
                                    Text("唤醒 AI")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundColor(Color(red: 0.93, green: 0.98, blue: 0.97))
                                .frame(minWidth: 68, maxWidth: .infinity)
                                .frame(height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [
                                                    Color(red: 0.05, green: 0.65, blue: 0.91).opacity(wakePressing ? 0.34 : 0.16),
                                                    Color(red: 0.06, green: 0.73, blue: 0.51).opacity(wakePressing ? 0.34 : 0.16)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(
                                            Color(red: 0.28, green: 0.84, blue: 0.88).opacity(wakePressing ? 0.52 : 0.22),
                                            lineWidth: 1
                                        )
                                )
                                .shadow(
                                    color: Color(red: 0.06, green: 0.73, blue: 0.65).opacity(wakePressing ? 0.28 : 0.10),
                                    radius: wakePressing ? 10 : 6
                                )
                                .scaleEffect(wakePressing ? 0.97 : 1.0)
                                .contentShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(.isButton)
                                .onTapGesture {
                                    hub.dismissCapturePopoverIfNeeded()
                                    voice.wakeAiEnsuringUnmuted()
                                }
                                .onLongPressGesture(minimumDuration: 0.48, maximumDistance: 28, pressing: { isPressing in
                                    wakePressing = isPressing
                                }) {
                                    hub.dismissCapturePopoverIfNeeded()
                                    voice.interruptAndDismissSkydive()
                                }
                            }

                            // Tile 3 (Center): [按住说话] (real UIKit HoldDictationControl press-and-hold; draft menu if unsent recovery exists)
                            if !speech.recovery.isEmpty && speech.mode == .idle {
                                Menu {
                                    Button("插入当前输入框") { speech.begin(recover: true) }
                                    Button("丢弃草稿", role: .destructive) { speech.discard() }
                                } label: {
                                    VStack(spacing: 2.5) {
                                        SpatialGlyph(kind: .waveformSpeak, size: 17.5, color: litMint)
                                        Text("草稿")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundColor(litMint)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 46)
                                    .background(
                                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                                            .fill(litMintBg)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                                            .stroke(litMint.opacity(0.32), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            } else {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(
                                            holdActive
                                                ? litMint.opacity(0.28)
                                                : Color(red: 0.06, green: 0.72, blue: 0.56).opacity(0.09)
                                        )
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(
                                            holdActive ? litMint.opacity(0.62) : litMint.opacity(0.20),
                                            lineWidth: 1
                                        )
                                    VStack(spacing: 2.5) {
                                        SpatialGlyph(
                                            kind: .waveformSpeak,
                                            size: 17.5,
                                            color: holdActive ? Color.white : litMint
                                        )
                                        Text(speech.label)
                                            .font(.system(size: 10.5, weight: holdActive ? .semibold : .medium))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                    }
                                    .foregroundColor(holdActive ? Color.white : litMint)
                                    .padding(.horizontal, 4)
                                    .allowsHitTesting(false)

                                    HoldDictationControl()
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                            }

                            dockTileButton(
                                glyph: .keyboard,
                                label: hub.desktopKeyboardVisible ? "收键盘" : "键盘",
                                fg: hub.desktopKeyboardVisible ? litMint : silverFg,
                                bg: hub.desktopKeyboardVisible ? litMintBg : idleTileBg,
                                border: Color.clear
                            ) {
                                hub.dismissCapturePopoverIfNeeded()
                                if hub.externalGlassesConnected && hub.glassesCornerMode && !hub.desktopKeyboardVisible {
                                    hub.setGlassesCornerMode(false, animated: true)
                                }
                                if !hub.externalGlassesConnected && manualBlackoutPad {
                                    manualBlackoutPad = false
                                    hub.phoneManualBlackout = false
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }
                                hub.toggleDesktopKeyboard()
                            }

                            // Fixed Bottom-Right Pocket Lock Target (64x46 — matches unlock target 1:1!)
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                glidePos = nil
                                hub.cancelAllTrackpadInteractions(endActiveDrag: true)
                                hub.closeFloatingKeyboardAndReleaseFocus()
                                hub.endVoiceAndCaptureGestures()
                                pocketLocked = true
                                hub.phonePocketLocked = true
                                hub.reapplyPhonePowerAndBrightnessPolicy()
                            }) {
                                VStack(spacing: 2.5) {
                                    SpatialGlyph(
                                        kind: .padlockClosed,
                                        size: 17,
                                        color: Color(red: 0.85, green: 0.87, blue: 0.91)
                                    )
                                    Text("揣兜")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .lineLimit(1)
                                }
                                .foregroundColor(silverFg)
                                .frame(width: 64, height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(idleTileBg)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.06, green: 0.10, blue: 0.14).opacity(0.90),
                                            Color(red: 0.03, green: 0.05, blue: 0.08).opacity(0.95)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.10),
                                            Color.white.opacity(0.04)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 1
                                )
                        )
                        .shadow(color: Color.black.opacity(0.7), radius: 14, x: 0, y: 8)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                }
            }

            if pocketLocked {
                ZStack {
                    PocketLockAbsorberRepresentable()
                        .ignoresSafeArea()

                    Circle()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                        .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.16))
                        .frame(width: 196, height: 196)
                        .contentShape(Circle())
                        .overlay(
                            VStack(spacing: 7) {
                                SpatialGlyph(
                                    kind: .pocketEclipse,
                                    size: 26,
                                    color: Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.34)
                                )
                                Text("揣兜防误触已锁定")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.26))
                                Text("双击唤醒 AI · 三击打断静音 · 点右下角解锁")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.18))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                            }
                            .padding(14)
                        )
                        .allowsHitTesting(false)

                    // Bottom-Right EXACT SAME SPOT Unlock Pill (identical 64x46 + 8/7 + 12/8 insets as Pocket Lock!)
                    VStack(spacing: 0) {
                        Spacer()
                        HStack(spacing: 6) {
                            Spacer()
                            Button(action: {
                                unlockPocketMode()
                            }) {
                                VStack(spacing: 2.5) {
                                    SpatialGlyph(
                                        kind: .padlockOpen,
                                        size: 17,
                                        color: Color(red: 0.431, green: 0.906, blue: 0.718).opacity(0.80)
                                    )
                                    Text("解锁")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundColor(Color(red: 0.431, green: 0.906, blue: 0.718).opacity(0.80))
                                .frame(width: 64, height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(Color(red: 0.07, green: 0.10, blue: 0.14).opacity(0.56))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(Color(red: 0.20, green: 0.83, blue: 0.60).opacity(0.26), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .alert(item: $pendingDeepLinkPrompt) { prompt in
            Alert(
                title: Text("确认外部连接请求"),
                message: Text("外部链接请求连接新目标（\(prompt.displayCode)，端口 \(prompt.port)）。为保护您的电脑密码安全，已清空旧密码，不会自动发送旧凭据。"),
                primaryButton: .default(Text("填入新连接码")) {
                    hub.resetRuntimeTargetOnSecretSwitch(reasonCode: "DEEP_LINK_SWITCH")
                    macPassText = ""
                    rememberedSecret = ""
                    pendingTargetSpec = prompt.canonicalSpec
                    codeText = prompt.displayCode
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .onAppear {
            eye.monitor(hub.externalGlassesConnected)
            hub.activeUpdater = updater
            if !loadedVaultOnce {
                loadedVaultOnce = true
                let prof = IOSMacPasswordVault.loadProfile()
                rememberMacPass = prof.rememberEnabled
                macPassText = prof.rememberEnabled ? prof.macPassword : ""
                if prof.rememberEnabled && !prof.shortCode.isEmpty && !prof.secret.isEmpty {
                    let disp = IOSVoiceCodeParser.displayShortCode(prof.shortCode)
                    pendingTargetSpec = IOSVoiceCodeParser.canonicalPairingSpec(
                        hosts: prof.candidateIps,
                        port: prof.port,
                        secret: prof.secret,
                        fallbackDisplayCode: disp
                    )
                    codeText = disp
                    rememberedSecret = prof.secret
                    hub.confirmedPairingSecret = prof.secret
                    voice.applyColdStartSavedEndpoint(hosts: prof.candidateIps, port: prof.port, macUser: prof.macUser)
                } else if !prof.rememberEnabled {
                    codeText = ""
                    pendingTargetSpec = ""
                } else if let target = IOSVoiceCodeParser.parseTarget(codeText) {
                    pendingTargetSpec = target.canonicalPairingSpec
                    codeText = target.displayShortCode
                    rememberedSecret = target.secret
                }
                if !prof.macUser.isEmpty {
                    voice.macVncUser = prof.macUser
                }
            }
            if !codeText.isEmpty {
                let cleaned = IOSVoiceCodeParser.displayShortCode(codeText)
                if cleaned != codeText {
                    codeText = cleaned
                }
            }
            updater.check(safeEdition: true)
            ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
            if !hub.incomingDeepLink.isEmpty {
                let link = hub.incomingDeepLink
                hub.incomingDeepLink = ""
                handleIncomingExternalDeepLink(link)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            updater.check(safeEdition: true)
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            hub.dismissCapturePopoverIfNeeded()
            speech.cancel(clearDraft: false)
        }
        .onChange(of: hub.confirmedPairingSecret) { confirmedSec in
            if !confirmedSec.isEmpty {
                rememberedSecret = confirmedSec
            }
        }
        .onChange(of: video.hasFirstFrame) { hasVideo in
            if hasVideo && showScreenPermHint {
                showScreenPermHint = false
            }
        }
        .onChange(of: voice.discoveredCodeUpdate) { updated in
            guard !updated.isEmpty, updated != codeText else { return }
            if let parsed = IOSVoiceCodeParser.parse(updated, includeCachedIps: false),
               !rememberedSecret.isEmpty,
               parsed.secret.uppercased() == rememberedSecret.uppercased() {
                let curPort = IOSVoiceCodeParser.parseTarget(effectiveTargetInputSpec, includeCachedIps: false)?.port ?? voice.currentPairedVoicePort
                let curHosts = IOSVoiceCodeParser.sanitizeHostList(parsed.hosts + voice.currentPairedHosts, maxCount: 6)
                pendingTargetSpec = IOSVoiceCodeParser.canonicalPairingSpec(
                    hosts: curHosts,
                    port: curPort,
                    secret: parsed.secret,
                    fallbackDisplayCode: updated
                )
                codeText = updated
                if rememberMacPass {
                    let curSaved = IOSMacPasswordVault.loadRouteMetadataOnly()
                    if curSaved.rememberEnabled && curSaved.secret.uppercased() == rememberedSecret.uppercased() {
                        UserDefaults.standard.set(updated, forKey: "saved_voice_code")
                    }
                }
            }
        }
        .onChange(of: hub.externalGlassesConnected) { extConnected in
            eye.monitor(extConnected)
            if !extConnected {
                hub.dismissCapturePopoverIfNeeded()
                hub.setGlassesCornerMode(false, animated: false)
            }
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: video.connected) { _ in
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: vnc.connected) { _ in
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: isWorkspaceActive) { active in
            if !active {
                pocketLocked = false
                wakePressing = false
                manualBlackoutPad = false
                showScreenPermHint = false
                hub.dismissCapturePopoverIfNeeded()
                hub.setGlassesCornerMode(false, animated: false)
                hub.endVoiceAndCaptureGestures()
                hub.closeFloatingKeyboardAndReleaseFocus()
                hub.setDesktopZoom(scale: 1.0)
                hub.phonePocketLocked = false
                hub.phoneManualBlackout = false
                glidePos = nil
            }
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: hub.incomingDeepLink) { link in
            guard !link.isEmpty else { return }
            hub.incomingDeepLink = ""
            handleIncomingExternalDeepLink(link)
        }
    }

    private func handleIncomingExternalDeepLink(_ rawLink: String) {
        guard let target = IOSVoiceCodeParser.parseTarget(rawLink, includeCachedIps: false),
              !target.hosts.isEmpty else {
            return
        }
        let cleaned = target.displayShortCode
        let savedRoute = IOSMacPasswordVault.loadRouteMetadataOnly()
        let trustedIps = Set(
            savedRoute.candidateIps +
            (savedRoute.secret.isEmpty ? [] : IOSVoiceCodeParser.savedIps(forSecret: savedRoute.secret))
        )
        let matchesSavedTrustedProfile =
            savedRoute.rememberEnabled &&
            !savedRoute.secret.isEmpty &&
            target.secret.uppercased() == savedRoute.secret.uppercased() &&
            target.port == savedRoute.port &&
            target.hosts.allSatisfy({ trustedIps.contains($0) })

        if matchesSavedTrustedProfile {
            pendingTargetSpec = target.canonicalPairingSpec
            codeText = cleaned
            rememberedSecret = target.secret
            voice.connectAllInOne(
                rawInput: target.canonicalPairingSpec,
                macUser: voice.macVncUser,
                macPassword: macPassText,
                rememberPassword: rememberMacPass
            )
        } else {
            // Target IP/port or secret differs from saved profile: NEVER auto-connect or reuse saved Mac password!
            macPassText = ""
            voice.clearSensitiveTargetMemoryOnSwitch()
            pendingDeepLinkPrompt = PendingDeepLinkPrompt(
                rawLink: rawLink,
                canonicalSpec: target.canonicalPairingSpec,
                displayCode: cleaned,
                port: target.port,
                secret: target.secret
            )
        }
    }

    private func unlockPocketMode() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        hub.cancelAllTrackpadInteractions(endActiveDrag: true)
        pocketLocked = false
        hub.phonePocketLocked = false
        hub.reapplyPhonePowerAndBrightnessPolicy()
    }

    private func captureModeCell(_ mode: EyeCapture.CaptureMode) -> some View {
        let isRecMode = mode.isRecording
        return Button(action: {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            hub.dismissCapturePopoverIfNeeded()
            eye.trigger(mode)
        }) {
            Text(mode.shortTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(
                    isRecMode
                        ? Color(red: 0.43, green: 0.91, blue: 0.72)
                        : Color(red: 0.90, green: 0.94, blue: 0.98)
                )
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            isRecMode
                                ? Color(red: 0.06, green: 0.72, blue: 0.54).opacity(0.14)
                                : Color.white.opacity(0.055)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(
                            isRecMode
                                ? Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.28)
                                : Color.white.opacity(0.10),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func topMiniPill(icon: String, label: String, danger: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(danger ? Color(red: 0.99, green: 0.65, blue: 0.65) : Color(red: 0.72, green: 0.78, blue: 0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color(red: 0.06, green: 0.09, blue: 0.13).opacity(0.84))
            )
            .overlay(
                Capsule()
                    .stroke(
                        danger
                            ? Color(red: 0.97, green: 0.44, blue: 0.44).opacity(0.24)
                            : Color.white.opacity(0.10),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func dockTileButton(
        glyph: SpatialGlyph.Kind,
        label: String,
        fg: Color,
        bg: Color,
        border: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2.5) {
                SpatialGlyph(kind: glyph, size: 17.5, color: fg)
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundColor(fg)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(bg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .stroke(border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
