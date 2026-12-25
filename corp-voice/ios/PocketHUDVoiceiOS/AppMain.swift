import AVFoundation
import CoreGraphics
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

// MARK: - PocketHUD-Voice iOS v1.7.2 All-in-One (60fps Hardware H.264 + Keychain Pairing Persistence + Multi-Touch Trackpad)

enum IOSVoiceCodeParser {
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
                let secret = String(parts[1])
                var hosts: [String] = []
                if let ip = decodeIpv4(String(parts[0])) { hosts.append(ip) }
                if let ipsStr = comps.queryItems?.first(where: { $0.name == "ips" })?.value {
                    for h in ipsStr.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !h.isEmpty && !hosts.contains(h) {
                        hosts.append(h)
                    }
                }
                let p: UInt16
                if let pStr = comps.queryItems?.first(where: { $0.name == "port" })?.value {
                    guard let parsedPort = UInt16(pStr), parsedPort > 0, parsedPort < 65535 else { return nil }
                    p = parsedPort
                } else {
                    p = 48020
                }
                if !hosts.isEmpty {
                    return (Array(hosts.prefix(6)), p, secret)
                }
            }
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
            if left.count == 7, let ip = decodeIpv4(left.uppercased()) {
                var hosts = [ip]
                for extra in savedIps(forSecret: right) where !hosts.contains(extra) {
                    hosts.append(extra)
                }
                return (Array(hosts.prefix(6)), cachedPort, right)
            }
            if left.contains(":") {
                let hp = left.split(separator: ":")
                if hp.count == 2,
                   hp[0].split(separator: ".").compactMap({ UInt8($0) }).count == 4,
                   let explicitPort = UInt16(hp[1]), explicitPort > 0, explicitPort < 65535 {
                    var hosts = [String(hp[0])]
                    for extra in savedIps(forSecret: right) where !hosts.contains(extra) {
                        hosts.append(extra)
                    }
                    return (Array(hosts.prefix(6)), explicitPort, right)
                }
                return nil
            }
            let octets = left.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 {
                var hosts = [left]
                for extra in savedIps(forSecret: right) where !hosts.contains(extra) {
                    hosts.append(extra)
                }
                return (Array(hosts.prefix(6)), cachedPort, right)
            }
        }
        return nil
    }

    static func cleanShortCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("phudvoice://") {
            guard let parsed = parse(trimmed),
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
        if parse(trimmed) != nil {
            return trimmed.replacingOccurrences(of: " ", with: "").uppercased()
        }
        return trimmed
    }

    static func savedPort(forSecret secret: String) -> UInt16 {
        let key = "saved_mac_port_\(secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())"
        let v = UserDefaults.standard.integer(forKey: key)
        return (v > 0 && v < 65535) ? UInt16(v) : 48020
    }

    static func savePort(secret: String, port: UInt16) {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty, port > 0, port < UInt16.max else { return }
        UserDefaults.standard.set(Int(port), forKey: "saved_mac_port_\(sec)")
    }

    static func savedIps(forSecret secret: String) -> [String] {
        let key = "saved_mac_ips_\(secret.uppercased())"
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func mergeSavedIps(secret: String, ips: [String]) {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !sec.isEmpty else { return }
        let key = "saved_mac_ips_\(sec)"
        var cur = UserDefaults.standard.stringArray(forKey: key) ?? []
        for ip in ips {
            let clean = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != "127.0.0.1" && !cur.contains(clean) {
                cur.append(clean)
            }
        }
        if cur.count > 6 {
            cur = Array(cur.suffix(6))
        }
        UserDefaults.standard.set(cur, forKey: key)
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
            let foundIp: String? = inet_ntop(AF_INET, &sinAddr, &ipStrBuf, socklen_t(INET_ADDRSTRLEN)) != nil
                ? String(cString: ipStrBuf)
                : nil
            DispatchQueue.main.async {
                completion((foundIp?.isEmpty == false && foundIp != "127.0.0.1") ? foundIp : nil)
            }
        }
    }
}

/// Hardware-backed iOS Keychain Pairing + Password Vault (`WhenUnlockedThisDeviceOnly`).
/// Persists Connection Code + Candidate LAN/Feilian IPs + Port + Mac Password across app updates AND reinstalls (same Team/Access Group),
/// and never writes plaintext password into UserDefaults!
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

    private static let legacyService = "com.pockethud.voice.ios.macpass"
    private static let legacyAccount = "default_mac_unlock"
    private static let profileService = "com.pockethud.voice.ios.pairing_v2"
    private static let profileAccount = "active_mac_profile"
    private static let rememberKey = "remember_mac_pass_v1"
    private static let legacyPlainKey = "saved_mac_pass"

    private static func readKeychainData(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status == errSecSuccess) ? (item as? Data) : nil
    }

    @discardableResult
    private static func writeKeychainData(service: String, account: String, data: Data) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private static func deleteKeychainItem(service: String, account: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
    }

    static func loadProfile() -> SavedMacProfile {
        let ud = UserDefaults.standard
        let legacyPlain = ud.string(forKey: legacyPlainKey) ?? ""
        if ud.object(forKey: legacyPlainKey) != nil {
            ud.removeObject(forKey: legacyPlainKey)
        }

        if let data = readKeychainData(service: profileService, account: profileAccount),
           var prof = try? JSONDecoder().decode(SavedMacProfile.self, from: data) {
            if !legacyPlain.isEmpty && prof.macPassword.isEmpty && prof.rememberEnabled {
                prof.macPassword = legacyPlain
                if let enc = try? JSONEncoder().encode(prof) {
                    _ = writeKeychainData(service: profileService, account: profileAccount, data: enc)
                }
            }
            if prof.rememberEnabled {
                if !prof.shortCode.isEmpty && (ud.string(forKey: "saved_voice_code") ?? "").isEmpty {
                    ud.set(prof.shortCode, forKey: "saved_voice_code")
                }
                if !prof.secret.isEmpty {
                    if !prof.candidateIps.isEmpty {
                        IOSVoiceCodeParser.mergeSavedIps(secret: prof.secret, ips: prof.candidateIps)
                    }
                    if prof.port > 0 && prof.port < 65535 {
                        IOSVoiceCodeParser.savePort(secret: prof.secret, port: prof.port)
                    }
                }
                if !prof.macUser.isEmpty && (ud.string(forKey: "saved_mac_user") ?? "").isEmpty {
                    ud.set(prof.macUser, forKey: "saved_mac_user")
                }
            } else {
                prof.shortCode = ""
                prof.secret = ""
                prof.candidateIps = []
                prof.macPassword = ""
            }
            return prof
        }

        // One-time migration from v1.7.0/v1.7.1 UserDefaults + legacy Keychain (works even if UserDefaults was wiped on reinstall!)
        let explicitRememberObj = ud.object(forKey: rememberKey) as? Bool
        let legacyKcPass: String = {
            guard let d = readKeychainData(service: legacyService, account: legacyAccount),
                  let s = String(data: d, encoding: .utf8) else { return "" }
            return s
        }()
        let migratedPass = !legacyPlain.isEmpty ? legacyPlain : legacyKcPass
        let udCode = IOSVoiceCodeParser.cleanShortCode(ud.string(forKey: "saved_voice_code") ?? "")
        let parsedUd = IOSVoiceCodeParser.parse(udCode)
        let sec = parsedUd?.secret ?? ""
        let ips = parsedUd?.hosts ?? (sec.isEmpty ? [] : IOSVoiceCodeParser.savedIps(forSecret: sec))
        let port = parsedUd?.port ?? 48020
        let udUser = ud.string(forKey: "saved_mac_user") ?? ""

        let remember: Bool
        if let exp = explicitRememberObj {
            remember = exp || !udCode.isEmpty
        } else {
            // Fresh install OR reinstalled after uninstall: default ON so code & password persist naturally!
            remember = true
        }

        let prof = SavedMacProfile(
            rememberEnabled: remember,
            shortCode: remember ? (parsedUd != nil ? udCode : "") : "",
            secret: remember ? sec : "",
            candidateIps: remember ? ips : [],
            port: port,
            macUser: remember ? udUser : "",
            macPassword: (remember && explicitRememberObj != false) ? migratedPass : ""
        )
        if (!prof.shortCode.isEmpty || !prof.macPassword.isEmpty),
           let enc = try? JSONEncoder().encode(prof),
           writeKeychainData(service: profileService, account: profileAccount, data: enc) {
            deleteKeychainItem(service: legacyService, account: legacyAccount)
        }
        return prof
    }

    static func load() -> (password: String, remember: Bool) {
        let p = loadProfile()
        return (p.rememberEnabled ? p.macPassword : "", p.rememberEnabled)
    }

    static func savePairing(
        shortCode: String,
        secret: String,
        ips: [String],
        port: UInt16,
        macUser: String,
        password: String,
        remember: Bool
    ) {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: legacyPlainKey)
        ud.set(remember, forKey: rememberKey)

        if !remember {
            clearSavedPreferencesOnly()
            let disabledProf = SavedMacProfile(
                rememberEnabled: false,
                shortCode: "",
                secret: "",
                candidateIps: [],
                port: 48020,
                macUser: "",
                macPassword: ""
            )
            if let enc = try? JSONEncoder().encode(disabledProf) {
                _ = writeKeychainData(service: profileService, account: profileAccount, data: enc)
            }
            deleteKeychainItem(service: legacyService, account: legacyAccount)
            return
        }

        let cleanSec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var mergedIps: [String] = []
        for ip in ips {
            let c = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty && c != "127.0.0.1" && !mergedIps.contains(c) {
                mergedIps.append(c)
            }
        }
        if !cleanSec.isEmpty {
            for cached in IOSVoiceCodeParser.savedIps(forSecret: cleanSec) where !mergedIps.contains(cached) {
                mergedIps.append(cached)
            }
        }
        mergedIps = Array(mergedIps.prefix(6))
        let validPort = (port > 0 && port < 65535) ? port : 48020
        let cleanUser = macUser.trimmingCharacters(in: .whitespacesAndNewlines)

        let prof = SavedMacProfile(
            rememberEnabled: true,
            shortCode: shortCode,
            secret: cleanSec,
            candidateIps: mergedIps,
            port: validPort,
            macUser: cleanUser,
            macPassword: password
        )
        if let enc = try? JSONEncoder().encode(prof),
           writeKeychainData(service: profileService, account: profileAccount, data: enc) {
            deleteKeychainItem(service: legacyService, account: legacyAccount)
        }
        if !shortCode.isEmpty {
            ud.set(shortCode, forKey: "saved_voice_code")
        }
        if !cleanUser.isEmpty {
            ud.set(cleanUser, forKey: "saved_mac_user")
        }
        if !cleanSec.isEmpty {
            IOSVoiceCodeParser.mergeSavedIps(secret: cleanSec, ips: mergedIps)
            IOSVoiceCodeParser.savePort(secret: cleanSec, port: validPort)
        }
    }

    static func saveOrClear(password: String, remember: Bool) {
        let cur = loadProfile()
        savePairing(
            shortCode: cur.shortCode,
            secret: cur.secret,
            ips: cur.candidateIps,
            port: cur.port,
            macUser: cur.macUser,
            password: password,
            remember: remember
        )
    }

    static func updateDiscoveredRouteIfRemembered(secret: String, ips: [String], latestShortCode: String? = nil, macUser: String? = nil) {
        let cleanSec = secret.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanSec.isEmpty else { return }
        var cur = loadProfile()
        guard cur.rememberEnabled, cur.secret.uppercased() == cleanSec else { return }
        for ip in ips {
            let c = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty && c != "127.0.0.1" && !cur.candidateIps.contains(c) {
                cur.candidateIps.insert(c, at: 0)
            }
        }
        cur.candidateIps = Array(cur.candidateIps.prefix(6))
        if let sc = latestShortCode, !sc.isEmpty {
            cur.shortCode = sc
            UserDefaults.standard.set(sc, forKey: "saved_voice_code")
        }
        if let mu = macUser?.trimmingCharacters(in: .whitespacesAndNewlines), !mu.isEmpty {
            cur.macUser = mu
            UserDefaults.standard.set(mu, forKey: "saved_mac_user")
        }
        if let enc = try? JSONEncoder().encode(cur) {
            _ = writeKeychainData(service: profileService, account: profileAccount, data: enc)
        }
    }

    private static func clearSavedPreferencesOnly() {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: legacyPlainKey)
        ud.removeObject(forKey: "saved_voice_code")
        ud.removeObject(forKey: "saved_mac_user")
        for k in ud.dictionaryRepresentation().keys {
            if k.hasPrefix("saved_mac_ips_") || k.hasPrefix("saved_mac_port_") {
                ud.removeObject(forKey: k)
            }
        }
    }

    static func clear() {
        clearSavedPreferencesOnly()
        UserDefaults.standard.set(false, forKey: rememberKey)
        deleteKeychainItem(service: profileService, account: profileAccount)
        deleteKeychainItem(service: legacyService, account: legacyAccount)
    }
}

// MARK: - Zero-Copy 60fps AVSampleBufferDisplayLayer + Dynamic Cursor Handoff Canvas

final class DesktopCanvasUIView: UIView {
    private let imageLayer = CALayer()
    private let videoLayer = AVSampleBufferDisplayLayer()
    private let remoteCursorLayer = CAShapeLayer()
    private let cursorLayer = CALayer()
    private let videoRenderQueue = DispatchQueue(label: "com.pockethud.voice.canvas.render", qos: .userInteractive)
    private let renderStateLock = NSLock()
    private var boxedSampleRenderer: AnyObject?
    private var offMainRenderAllowed: Bool = false
    private var primedForOffMain: Bool = false
    private var mainBootstrapPending: Bool = false
    private var phoneBackgroundPaused: Bool = false
    private var renderEpoch: UInt64 = 0

    var onNeedVideoKeyframe: (() -> Void)?
    var onDecoderFailedNeedKeyframe: (() -> Void)?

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
                let canOffMain = showImage && hasVideoFrame && !phoneBackgroundPaused
                offMainRenderAllowed = canOffMain
                primedForOffMain = canOffMain
                mainBootstrapPending = false
                if !showImage {
                    renderEpoch &+= 1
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
                    if let cachedKf = SharedVoiceDesktopHub.shared.video.currentCachedKeyframe() {
                        enqueueVideoSampleBuffer(
                            cachedKf,
                            isKeyframe: true,
                            logicalSize: SharedVoiceDesktopHub.shared.activeLogicalSize,
                            normCursor: SharedVoiceDesktopHub.shared.normCursor,
                            userTouching: SharedVoiceDesktopHub.shared.userTouchingCursor
                        )
                    }
                    onNeedVideoKeyframe?()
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
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.isOpaque = true
        videoLayer.isHidden = true
        if #available(iOS 17.0, *) {
            boxedSampleRenderer = videoLayer.sampleBufferRenderer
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
    }

    override func layoutSubviews() {
        let wasEmpty = (videoLayer.frame.width <= 1 || videoLayer.frame.height <= 1)
        super.layoutSubviews()
        updateLayerFrames()
        if wasEmpty && bounds.width > 1 && bounds.height > 1 && hasVideoFrame && showImage {
            if let cachedKf = SharedVoiceDesktopHub.shared.video.currentCachedKeyframe() {
                enqueueVideoSampleBuffer(
                    cachedKf,
                    isKeyframe: true,
                    logicalSize: logicalSize,
                    normCursor: normCursor,
                    userTouching: userTouchingCursor
                )
            }
            onNeedVideoKeyframe?()
        }
    }

    func setPhoneBackgroundSuspended(_ suspended: Bool) {
        renderStateLock.lock()
        phoneBackgroundPaused = suspended
        let canOffMain = showImage && hasVideoFrame && !suspended
        offMainRenderAllowed = canOffMain
        if suspended {
            primedForOffMain = false
            renderEpoch &+= 1
        }
        renderStateLock.unlock()
        if !suspended && showImage && hasVideoFrame {
            flushVideoLayerAndRenderer(removeImage: false)
            if let cachedKf = SharedVoiceDesktopHub.shared.video.currentCachedKeyframe() {
                enqueueVideoSampleBuffer(
                    cachedKf,
                    isKeyframe: true,
                    logicalSize: logicalSize,
                    normCursor: normCursor,
                    userTouching: userTouchingCursor
                )
            }
            onNeedVideoKeyframe?()
        }
    }

    /// Per-canvas main-thread initializer: ensures newly attached AR glasses or toggled canvases NEVER stay behind `offMainRenderAllowed == false`!
    func activateForExistingVideoStream(
        logicalSize: CGSize,
        normCursor: CGPoint,
        userTouching: Bool,
        cachedKeyframe: CMSampleBuffer?
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.logicalSize = logicalSize
        self.normCursor = normCursor
        self.userTouchingCursor = userTouching
        self.hasVideoFrame = true
        applyGeometryNoTransaction()
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()

        renderStateLock.lock()
        let canOffMain = showImage && !phoneBackgroundPaused
        primedForOffMain = canOffMain
        offMainRenderAllowed = canOffMain
        mainBootstrapPending = false
        renderStateLock.unlock()

        if let kf = cachedKeyframe, showImage, !phoneBackgroundPaused {
            if #available(iOS 17.0, *) {
                enqueueVideoSampleOffMain(kf, isKeyframe: true)
            } else {
                if videoLayer.status == .failed { videoLayer.flush() }
                videoLayer.enqueue(kf)
            }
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
            if removeImage {
                videoLayer.flushAndRemoveImage()
            } else {
                videoLayer.flush()
            }
        }
    }

    @available(iOS 17.0, *)
    func enqueueVideoSampleOffMain(_ sbuf: CMSampleBuffer, isKeyframe: Bool) {
        guard let renderer = boxedSampleRenderer as? AVSampleBufferVideoRenderer else { return }
        renderStateLock.lock()
        let allowed = offMainRenderAllowed
        let epoch = renderEpoch
        var needMainBootstrap = false
        if !allowed && !primedForOffMain && !mainBootstrapPending && !phoneBackgroundPaused {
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
                let sampleToUse = isKeyframe ? sbuf : (hub.video.currentCachedKeyframe() ?? sbuf)
                let useKf = isKeyframe || (hub.video.currentCachedKeyframe() != nil)
                self.enqueueVideoSampleBuffer(
                    sampleToUse,
                    isKeyframe: useKf,
                    logicalSize: hub.activeLogicalSize,
                    normCursor: hub.normCursor,
                    userTouching: hub.userTouchingCursor
                )
                if !isKeyframe {
                    self.onNeedVideoKeyframe?()
                }
            }
            return
        }
        guard allowed else { return }

        videoRenderQueue.async { [weak self] in
            guard let self = self else { return }
            self.renderStateLock.lock()
            let stillAllowed = self.offMainRenderAllowed && (self.renderEpoch == epoch)
            self.renderStateLock.unlock()
            guard stillAllowed else { return }

            if renderer.status == .failed {
                renderer.flush()
                if !isKeyframe {
                    DispatchQueue.main.async { [weak self] in
                        self?.onDecoderFailedNeedKeyframe?()
                    }
                    return
                }
            }
            renderer.enqueue(sbuf)
        }
    }

    func enqueueVideoSampleBuffer(
        _ sbuf: CMSampleBuffer,
        isKeyframe: Bool = false,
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
        if sizeChanged || becameVisible || videoLayer.frame != bounds || imageLayer.frame.isEmpty {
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
        renderStateLock.unlock()

        guard showImage && !phoneBackgroundPaused else { return }
        if #available(iOS 17.0, *) {
            enqueueVideoSampleOffMain(sbuf, isKeyframe: isKeyframe)
            return
        }
        if videoLayer.status == .failed {
            videoLayer.flush()
            if !isKeyframe {
                onDecoderFailedNeedKeyframe?()
                return
            }
        }
        videoLayer.enqueue(sbuf)
    }

    func renderVncFrame(
        _ cgImg: CGImage,
        logicalSize: CGSize,
        normCursor: CGPoint,
        userTouching: Bool
    ) {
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
        renderEpoch &+= 1
        renderStateLock.unlock()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hasVideoFrame = false
        flushVideoLayerAndRenderer(removeImage: true)
        updateLayerVisibilityNoTransaction()
        CATransaction.commit()
    }

    func clearVncFrame() {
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
            videoLayer.videoGravity = .resize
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
    private var didFireLongPressRightClick = false
    private var potentialDoubleTapDrag = false
    private var isLeftDragActive = false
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

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func cancelTimers() {
        longPressTimer?.invalidate()
        longPressTimer = nil
        doubleTapDragTimer?.invalidate()
        doubleTapDragTimer = nil
    }

    private func liveTouches(from touches: Set<UITouch>, event: UIEvent?) -> [UITouch] {
        if let all = event?.allTouches {
            let inView = all.filter { ($0.view === self || $0.view == nil) && $0.phase != .ended && $0.phase != .cancelled }
            if !inView.isEmpty { return Array(inView) }
        }
        return touches.filter { $0.phase != .ended && $0.phase != .cancelled }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = liveTouches(from: touches, event: event)
        activeTouchesCount = active.count
        maxSimultaneousTouches = max(maxSimultaneousTouches, activeTouchesCount)
        let now = CFAbsoluteTimeGetCurrent()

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

        if activeTouchesCount >= 2 {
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

        if isLeftDragActive {
            isLeftDragActive = false
            potentialDoubleTapDrag = false
            SharedVoiceDesktopHub.shared.routeMouseDragEnd()
            maxSimultaneousTouches = 0
            return
        }

        if maxSimultaneousTouches == 2 {
            if twoFingerMode == .undecided && (now - twoFingerDownTime) < 0.28 {
                didFireLongPressRightClick = true
                SharedVoiceDesktopHub.shared.routeMouseClick(rightButton: true)
            } else if twoFingerMode == .scroll && abs(lastScrollVelocityY) > 380 && (now - lastScrollMoveTime) < 0.08 {
                let flickStep = Int16(clamping: Int((lastScrollVelocityY * 0.048).rounded()))
                if flickStep != 0 {
                    for i in 1...5 {
                        let decayed = Int16(Double(flickStep) * pow(0.68, Double(i)))
                        if decayed == 0 { break }
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.026) {
                            SharedVoiceDesktopHub.shared.routePixelScroll(dyPx: decayed, dxPx: 0)
                        }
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
                    // On direct desktop screen view, check if user tapped directly on a Floating Corner Keyboard key or desktop pixel!
                    if bounds.width > 1 && bounds.height > 1 {
                        let viewNorm = CGPoint(x: loc.x / bounds.width, y: loc.y / bounds.height)
                        if SharedVoiceDesktopHub.shared.handleHudOverlayClickIfHit(atNorm: viewNorm) {
                            maxSimultaneousTouches = 0
                            return
                        }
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
        activeTouchesCount = 0
        maxSimultaneousTouches = 0
        potentialDoubleTapDrag = false
        twoFingerMode = .undecided
        lastSinglePos = nil
        onGlidePointChanged?(nil)
        if isLeftDragActive {
            isLeftDragActive = false
            SharedVoiceDesktopHub.shared.routeMouseDragEnd()
        }
        SharedVoiceDesktopHub.shared.onFingerGestureEnded()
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
    @ObservedObject var hub: SharedVoiceDesktopHub
    @ObservedObject var video: IOSHardwareVideoEngine
    @ObservedObject var vnc: IOSBuiltinVncEngine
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
                SharedVoiceDesktopHub.shared.showGlassesToast("🔇 已打断并静音")
            } else if blindTapCount == 2 {
                let work = DispatchWorkItem {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    SharedVoiceDesktopHub.shared.voice.wakeAiEnsuringUnmuted()
                    SharedVoiceDesktopHub.shared.showGlassesToast("🎙️ 已发送唤醒指令")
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
    @Published var permissionNeeded = false
    @Published var axPermissionNeeded = false
    @Published var logicalSize = CGSize(width: 1440, height: 900)
    @Published var encodedSize = CGSize(width: 1920, height: 1080)

    private let videoSessionLock = NSLock()
    private var lockedConnected = false
    private var lockedAttempt: UInt64 = 0
    private weak var lockedConn: NWConnection?

    private var connection: NWConnection? {
        didSet {
            videoSessionLock.lock()
            lockedConn = connection
            videoSessionLock.unlock()
        }
    }
    private var candidateConnections: [NWConnection] = []
    private var attemptId: UInt64 = 0 {
        didSet {
            videoSessionLock.lock()
            lockedAttempt = attemptId
            videoSessionLock.unlock()
        }
    }

    private func isCurrentActiveVideoConn(_ conn: NWConnection, attempt: UInt64) -> Bool {
        videoSessionLock.lock()
        let ok = lockedConnected && (lockedAttempt == attempt) && (lockedConn === conn)
        videoSessionLock.unlock()
        return ok
    }
    private var failedCount: Int = 0
    private var sessionDesired = false
    private var savedHosts: [String] = []
    private var savedPort: UInt16 = 48021
    private var savedAuthHex: String = ""
    private var reconnectWorkItem: DispatchWorkItem?

    private let rxQueue = DispatchQueue(label: "com.pockethud.voice.video.rx", qos: .userInteractive)
    private let decoderLock = NSLock()
    private var currentFormatDesc: CMFormatDescription?
    private var latestKeyframeSample: CMSampleBuffer?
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

    func start(hosts: [String], port: UInt16, secret: String) {
        let cleanHosts = hosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanHosts.isEmpty else { return }

        stop()
        sessionDesired = true
        savedHosts = cleanHosts
        savedPort = port
        savedAuthHex = IOSVoiceCodeParser.authHex(secret: secret)
        beginConnectAttempt()
    }

    func addDiscoveredHosts(_ extraHosts: [String]) {
        guard sessionDesired else { return }
        var addedNew = false
        for raw in extraHosts {
            let h = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !h.isEmpty && !savedHosts.contains(h) {
                savedHosts.append(h)
                addedNew = true
            }
        }
        if addedNew && !connected && !connecting {
            beginConnectAttempt()
        }
    }

    private func beginConnectAttempt() {
        guard sessionDesired, !savedHosts.isEmpty else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        cancelActiveConnectionsOnly()

        attemptId &+= 1
        let myAttempt = attemptId
        failedCount = 0
        connecting = true
        connected = false

        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()
        rxQueue.async { [weak self] in
            self?.rxStreamBuf.removeAll(keepingCapacity: true)
        }

        let hostsSnap = savedHosts
        let portSnap = savedPort
        let authSnap = savedAuthHex

        for (idx, host) in hostsSnap.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self,
                      self.sessionDesired,
                      self.attemptId == myAttempt,
                      self.connecting,
                      !self.connected else {
                    return
                }
                let tcpOpts = NWProtocolTCP.Options()
                tcpOpts.noDelay = true
                tcpOpts.connectionTimeout = 4
                let params = NWParameters(tls: nil, tcp: tcpOpts)
                guard let nwPort = NWEndpoint.Port(rawValue: portSnap) else { return }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
                self.candidateConnections.append(conn)

                conn.stateUpdateHandler = { [weak self] state in
                    DispatchQueue.main.async {
                        guard let self = self, self.attemptId == myAttempt else { return }
                        switch state {
                        case .ready:
                            if !self.connected {
                                self.performHandshake(conn: conn, attempt: myAttempt, authHex: authSnap)
                            }
                        case .failed:
                            if self.connection === conn {
                                self.handleStreamDisconnected(attempt: myAttempt)
                            } else if !self.connected {
                                self.failedCount += 1
                                if self.failedCount >= hostsSnap.count {
                                    self.connecting = false
                                    self.scheduleRetryIfNeeded(attempt: myAttempt)
                                }
                            }
                        case .cancelled:
                            break
                        default:
                            break
                        }
                    }
                }
                conn.start(queue: self.rxQueue)
            }
        }
    }

    private func performHandshake(conn: NWConnection, attempt: UInt64, authHex: String) {
        let hello = Data("HELLO PHDV2\n".utf8)
        conn.send(content: hello, completion: .contentProcessed { [weak self] err in
            if err != nil {
                conn.cancel()
                return
            }
            self?.readHandshakeLine(conn: conn, attempt: attempt, authHex: authHex, awaitingChallenge: true, lineBuf: Data())
        })
    }

    /// Challenge-response PHDV2 handshake ("CHALLENGE <nonce>" -> "AUTH2 <hmac>" -> "OK PHDV1") while preserving coalesced binary PHDV bytes!
    private func readHandshakeLine(conn: NWConnection, attempt: UInt64, authHex: String, awaitingChallenge: Bool, lineBuf: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, rxErr in
            guard let self = self else { return }
            if rxErr != nil || ((chunk == nil || chunk!.isEmpty) && isComplete) {
                conn.cancel()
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
                            conn.cancel()
                            return
                        }
                        self?.readHandshakeLine(conn: conn, attempt: attempt, authHex: authHex, awaitingChallenge: false, lineBuf: remainder)
                    })
                    return
                }
                guard resp.hasPrefix("OK PHDV1") else {
                    conn.cancel()
                    return
                }
                let capturedRemainder = remainder
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.sessionDesired, self.attemptId == attempt else {
                        conn.cancel()
                        return
                    }
                    if self.connected {
                        if self.connection !== conn { conn.cancel() }
                        return
                    }
                    for other in self.candidateConnections where other !== conn {
                        other.cancel()
                    }
                    self.candidateConnections.removeAll()
                    self.connection = conn
                    self.connecting = false
                    self.connected = true

                    self.sendTouchActive(SharedVoiceDesktopHub.shared.userTouchingCursor)
                    self.requestImmediateKeyframe()
                    self.rxQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.rxStreamBuf = capturedRemainder
                        self.drainAndReceiveVideoStream(conn: conn, attempt: attempt)
                    }
                }
                return
            }
            if accum.count > 256 || isComplete {
                conn.cancel()
                return
            }
            self.readHandshakeLine(conn: conn, attempt: attempt, authHex: authHex, awaitingChallenge: awaitingChallenge, lineBuf: accum)
        }
    }

    private func drainAndReceiveVideoStream(conn: NWConnection, attempt: UInt64) {
        guard isCurrentActiveVideoConn(conn, attempt: attempt) else { return }

        while rxStreamBuf.count >= 10 {
            let base = rxStreamBuf.startIndex
            guard rxStreamBuf[base] == 0x50,
                  rxStreamBuf[base + 1] == 0x48,
                  rxStreamBuf[base + 2] == 0x44,
                  rxStreamBuf[base + 3] == 0x56 else {
                rxStreamBuf.removeAll(keepingCapacity: false)
                DispatchQueue.main.async { [weak self] in
                    self?.handleStreamDisconnected(attempt: attempt)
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
                    self?.handleStreamDisconnected(attempt: attempt)
                }
                return
            }
            let totalNeeded = 10 + plen
            guard rxStreamBuf.count >= totalNeeded else {
                break
            }
            if plen == 0 {
                rxStreamBuf.removeFirst(10)
                if ptype == 0x04 {
                    DispatchQueue.main.async { [weak self] in
                        self?.permissionNeeded = true
                        SharedVoiceDesktopHub.shared.onVideoPermissionNeeded()
                    }
                } else if ptype == 0x05 {
                    let scNeed = (pflags & 0x01) != 0
                    let axNeed = (pflags & 0x02) != 0
                    let macLocked = (pflags & 0x04) != 0
                    DispatchQueue.main.async { [weak self] in
                        self?.permissionNeeded = scNeed
                        self?.axPermissionNeeded = axNeed
                        SharedVoiceDesktopHub.shared.onVideoReportedMacLockState(macLocked)
                        if scNeed {
                            SharedVoiceDesktopHub.shared.onVideoPermissionNeeded()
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
                processDownstreamPacket(type: ptype, flags: pflags, payload: payload)
            }
        }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, err in
            guard let self = self, self.isCurrentActiveVideoConn(conn, attempt: attempt) else { return }
            if err != nil {
                DispatchQueue.main.async {
                    self.handleStreamDisconnected(attempt: attempt)
                }
                return
            }
            if let c = chunk, !c.isEmpty {
                self.rxStreamBuf.append(c)
                self.drainAndReceiveVideoStream(conn: conn, attempt: attempt)
                return
            }
            if isComplete {
                DispatchQueue.main.async {
                    self.handleStreamDisconnected(attempt: attempt)
                }
                return
            }
            self.drainAndReceiveVideoStream(conn: conn, attempt: attempt)
        }
    }

    private func processDownstreamPacket(type: UInt8, flags: UInt8, payload: Data) {
        switch type {
        case 0x02: // VIDEO_CONFIG
            handleVideoConfigPayload(payload)
        case 0x01: // VIDEO_AU
            handleVideoAuPayload(payload, isKeyframe: (flags & 0x01) != 0)
        case 0x03: // CURSOR_SYNC (4 bytes: normX_u16_be + normY_u16_be)
            guard payload.count >= 4 else { return }
            let bytes = [UInt8](payload)
            let ux = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            let uy = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            let nx = CGFloat(ux) / 65535.0
            let ny = CGFloat(uy) / 65535.0
            DispatchQueue.main.async {
                SharedVoiceDesktopHub.shared.onServerNormalizedCursor(normX: nx, normY: ny)
            }
        case 0x04: // PERM_NEEDED
            DispatchQueue.main.async { [weak self] in
                self?.permissionNeeded = true
                SharedVoiceDesktopHub.shared.onVideoPermissionNeeded()
            }
        default:
            break
        }
    }

    private func handleVideoConfigPayload(_ payload: Data) {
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
        currentFormatDesc = desc
        decoderLock.unlock()

        let newEnc = CGSize(width: CGFloat(max(2, encW)), height: CGFloat(max(2, encH)))
        let newLog = CGSize(width: CGFloat(max(2, logW)), height: CGFloat(max(2, logH)))
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.encodedSize != newEnc { self.encodedSize = newEnc }
            if self.logicalSize != newLog {
                self.logicalSize = newLog
                SharedVoiceDesktopHub.shared.onVideoLogicalSizeChanged(newLog)
            }
            if self.permissionNeeded { self.permissionNeeded = false }
        }
    }

    func currentCachedKeyframe() -> CMSampleBuffer? {
        decoderLock.lock()
        let kf = latestKeyframeSample
        decoderLock.unlock()
        return kf
    }

    func onCanvasDecoderFailedNeedKeyframe() {
        decoderLock.lock()
        waitingForKeyframe = true
        decoderLock.unlock()
        requestImmediateKeyframe()
    }

    private func handleVideoAuPayload(_ payload: Data, isKeyframe: Bool) {
        let auLen = payload.count
        guard auLen > 4 else { return }

        decoderLock.lock()
        let fmtDesc = currentFormatDesc
        if isKeyframe {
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
        if isKeyframe {
            latestKeyframeSample = sbuf
        }
        let firstRxFrame = !rxDeliveredFirstFrame
        if firstRxFrame {
            rxDeliveredFirstFrame = true
        }
        decoderLock.unlock()

        // iOS 17+ zero-main-thread fast path: steady-state 60fps frames enqueue directly onto AVSampleBufferVideoRenderer
        // without contending with 120Hz DragGesture finger tracking on DispatchQueue.main!
        if !firstRxFrame, #available(iOS 17.0, *) {
            SharedVoiceDesktopHub.shared.fastDeliverHardwareVideoSampleOffMain(sbuf, isKeyframe: isKeyframe)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.connected else { return }
            if self.permissionNeeded { self.permissionNeeded = false }
            let firstNow = !self.hasFirstFrame
            if firstNow {
                self.hasFirstFrame = true
            }
            SharedVoiceDesktopHub.shared.deliverHardwareVideoSampleBuffer(
                sbuf,
                isKeyframe: isKeyframe,
                logicalSize: self.logicalSize,
                isFirstFrame: firstNow
            )
        }
    }

    func requestImmediateKeyframe() {
        guard let conn = connection else { return }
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

    func sendTouchActive(_ active: Bool) {
        guard let conn = connection else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x11, 0x00, 0x00, 0x00, 0x00, 0x01, active ? 1 : 0])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendPointerOp(op: UInt8, arg: UInt8, normX: CGFloat, normY: CGFloat) {
        guard let conn = connection else { return }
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
        moveLock.unlock()
        if let pm = pending {
            let mPkt = Self.encodePointerOpPacket(op: 0, arg: 0, normX: pm.0, normY: pm.1)
            conn.send(content: mPkt, completion: .contentProcessed { _ in })
        }
        let pkt = Self.encodePointerOpPacket(op: op, arg: arg, normX: cx, normY: cy)
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func sendMovePacket(conn: NWConnection, normX: CGFloat, normY: CGFloat) {
        let pkt = Self.encodePointerOpPacket(op: 0, arg: 0, normX: normX, normY: normY)
        conn.send(content: pkt, completion: .contentProcessed { [weak self] _ in
            guard let self = self else { return }
            self.moveLock.lock()
            if let next = self.pendingMoveNorm {
                self.pendingMoveNorm = nil
                self.moveLock.unlock()
                if let activeConn = self.connection, activeConn === conn {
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

    func sendPixelScroll(dyPx: Int16, dxPx: Int16) {
        guard let conn = connection else { return }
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
        guard let conn = connection else { return }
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

    private func handleStreamDisconnected(attempt: UInt64) {
        guard attemptId == attempt else { return }
        cancelActiveConnectionsOnly()
        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
        waitingForKeyframe = true
        rxDeliveredFirstFrame = false
        trailingKeyframeWorkItem?.cancel()
        trailingKeyframeWorkItem = nil
        decoderLock.unlock()
        connected = false
        connecting = false
        hasFirstFrame = false
        SharedVoiceDesktopHub.shared.onHardwareVideoStopped()
        scheduleRetryIfNeeded(attempt: attempt)
    }

    private func scheduleRetryIfNeeded(attempt: UInt64) {
        guard sessionDesired, attemptId == attempt else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.sessionDesired,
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
        for c in candidateConnections {
            c.cancel()
        }
        candidateConnections.removeAll()
        connection?.cancel()
        connection = nil
        moveLock.lock()
        moveInFlight = false
        pendingMoveNorm = nil
        moveLock.unlock()
    }

    func sendWakeAi() {
        guard let conn = connection else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendStopAi() {
        guard let conn = connection else { return }
        let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x15, 0x00, 0x00, 0x00, 0x00, 0x00])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    func sendEndSessionAndStop() {
        sessionDesired = false
        attemptId &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let activeConn = connection
        connection = nil
        for c in candidateConnections where c !== activeConn {
            c.cancel()
        }
        candidateConnections.removeAll()
        connected = false
        connecting = false
        hasFirstFrame = false
        permissionNeeded = false
        axPermissionNeeded = false
        SharedVoiceDesktopHub.shared.onHardwareVideoStopped()

        if let conn = activeConn {
            let pkt = Data([0x50, 0x48, 0x44, 0x56, 0x13, 0x00, 0x00, 0x00, 0x00, 0x00])
            conn.send(content: pkt, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.16) {
                    conn.cancel()
                }
            })
        }
    }

    func stop() {
        sessionDesired = false
        attemptId &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        cancelActiveConnectionsOnly()
        decoderLock.lock()
        currentFormatDesc = nil
        latestKeyframeSample = nil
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
        permissionNeeded = false
        axPermissionNeeded = false
        SharedVoiceDesktopHub.shared.onHardwareVideoStopped()
    }
}

// MARK: - Built-in C11 Apple ARD Type-30 VNC Engine Wrapper (Auto 16-bit Turbo Unlock & Fallback + PointerPos -232)

final class IOSBuiltinVncEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var hasFirstFrame = false
    @Published var fbSize = CGSize(width: 1280, height: 800)
    @Published var errorMessage = ""

    private(set) var cursorPos = CGPoint(x: 640, y: 400)
    private(set) var latestDesktopImage: CGImage?

    private var rfbPtr: OpaquePointer?
    private let ptrLock = NSLock()
    private var running = false
    private var connectAttemptId: UInt64 = 0

    private let frameLock = NSLock()
    private var pendingImage: CGImage?
    private var pendingLogicalSize = CGSize(width: 1280, height: 800)
    private var framePushScheduled = false

    private let inputQueue = DispatchQueue(label: "com.pockethud.voice.vnc.input", qos: .userInteractive)
    private let pointerLock = NSLock()
    private var pendingPointerXY: (UInt16, UInt16)?
    private var pointerDrainScheduled = false

    func start(host: String, username: String, password: String) {
        start(hosts: [host], username: username, password: password)
    }

    func start(hosts: [String], username: String, password: String) {
        stop()
        let cleanHosts = hosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanHosts.isEmpty else { return }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "bytedance"
            : username.trimmingCharacters(in: .whitespacesAndNewlines)
        // Automatically use 16-bit RGB555 turbo pixel format for fastest initial lock-screen unlock & VNC fallback!
        let use16Bit: Int32 = 1

        connecting = true
        connected = false
        hasFirstFrame = false
        errorMessage = ""

        ptrLock.lock()
        connectAttemptId &+= 1
        let myAttempt = connectAttemptId
        running = true
        ptrLock.unlock()

        // Happy-Eyeballs parallel race across candidate hosts (120ms stagger, 2200ms connect timeout)
        let raceLock = NSLock()
        var won = false
        var finishedCount = 0
        var lastErr = ""

        for (idx, hCandidate) in cleanHosts.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                self.ptrLock.lock()
                let stillActive = self.running && (self.connectAttemptId == myAttempt)
                self.ptrLock.unlock()
                if !stillActive { return }

                raceLock.lock()
                let alreadyWon = won
                raceLock.unlock()
                if alreadyWon { return }

                guard let cli = phud_rfb_create() else { return }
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
                    if takeWinner && self.running && self.connectAttemptId == myAttempt {
                        self.rfbPtr = cli
                        self.ptrLock.unlock()
                        self.runStreamLoop(cli: cli, attemptId: myAttempt)
                    } else {
                        self.ptrLock.unlock()
                        phud_rfb_destroy(cli)
                    }
                } else {
                    let msg = String(cString: errBuf)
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
                            let match = self.running && (self.connectAttemptId == myAttempt)
                            self.ptrLock.unlock()
                            if match {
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

    private func runStreamLoop(cli: OpaquePointer, attemptId: UInt64) {
        var w: Int32 = 1280
        var h: Int32 = 800
        _ = phud_rfb_get_dimensions(cli, &w, &h)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.fbSize = CGSize(width: CGFloat(w), height: CGFloat(h))
            self.cursorPos = CGPoint(x: CGFloat(w) * 0.5, y: CGFloat(h) * 0.5)
            self.connecting = false
            self.connected = true
            // If 60fps VideoToolbox stream already arrived while ARD was completing loginwindow unlock, release :5900!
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
            ptrLock.lock()
            let isRun = running && (rfbPtr == cli) && (connectAttemptId == attemptId)
            ptrLock.unlock()
            if !isRun { break }

            let stepRc = phud_rfb_step(cli)
            if stepRc < 0 { break }
            if stepRc > 0 {
                var sawPixelUpdate = (stepRc == 1)
                let burstDeadline = CFAbsoluteTimeGetCurrent() + 0.006
                var coalesced = 0
                while coalesced < 4 && CFAbsoluteTimeGetCurrent() < burstDeadline && phud_rfb_has_pending_data(cli) == 1 {
                    let nextRc = phud_rfb_step(cli)
                    if nextRc < 0 { break }
                    if nextRc == 1 { sawPixelUpdate = true }
                    coalesced += 1
                }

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
                            fbSize: CGSize(width: curLw, height: curLh)
                        )
                    }
                }

                if sawPixelUpdate {
                    var sw: Int32 = 0
                    var sh: Int32 = 0
                    let minNeed = phud_rfb_copy_bgra_scaled(cli, nil, 0, 0, 1920, &sw, &sh)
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
                            _ = phud_rfb_copy_bgra_scaled(cli, ptr, cap, stride, 1920, &sw, &sh)
                            if let cgImg = ctx.makeImage() {
                                scheduleFramePush(
                                    cgImg,
                                    logicalSize: CGSize(width: CGFloat(lw), height: CGFloat(lh))
                                )
                            }
                        }
                    }
                }
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let match = self.running && (self.connectAttemptId == attemptId)
            self.ptrLock.unlock()
            if match {
                self.connected = false
                self.connecting = false
                self.hasFirstFrame = false
                SharedVoiceDesktopHub.shared.onVncStopped()
            }
        }
    }

    private func scheduleFramePush(_ cgImg: CGImage, logicalSize: CGSize) {
        frameLock.lock()
        pendingImage = cgImg
        pendingLogicalSize = logicalSize
        let needSchedule = !framePushScheduled
        framePushScheduled = true
        frameLock.unlock()

        if needSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingFrameOnMain()
            }
        }
    }

    private func flushPendingFrameOnMain() {
        frameLock.lock()
        let img = pendingImage
        let sz = pendingLogicalSize
        pendingImage = nil
        framePushScheduled = false
        frameLock.unlock()

        guard let cgImg = img, connected else { return }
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

    func stop() {
        ptrLock.lock()
        running = false
        connectAttemptId &+= 1
        let old = rfbPtr
        rfbPtr = nil
        ptrLock.unlock()

        frameLock.lock()
        pendingImage = nil
        framePushScheduled = false
        frameLock.unlock()

        pointerLock.lock()
        pendingPointerXY = nil
        pointerDrainScheduled = false
        pointerLock.unlock()

        if let p = old {
            phud_rfb_close(p)
            DispatchQueue.global(qos: .utility).async {
                phud_rfb_destroy(p)
            }
        }
        connected = false
        connecting = false
        hasFirstFrame = false
        latestDesktopImage = nil
        SharedVoiceDesktopHub.shared.onVncStopped()
    }

    func syncCursorFromNormalized(_ normPoint: CGPoint) {
        let nx = max(0, min(fbSize.width - 1, normPoint.x * fbSize.width))
        let ny = max(0, min(fbSize.height - 1, normPoint.y * fbSize.height))
        cursorPos = CGPoint(x: nx, y: ny)
    }

    func moveNormalized(nx: CGFloat, ny: CGFloat) {
        guard connected else { return }
        let px = max(0, min(fbSize.width - 1, nx * fbSize.width))
        let py = max(0, min(fbSize.height - 1, ny * fbSize.height))
        cursorPos = CGPoint(x: px, y: py)
        enqueueCoalescedPointer(ux: UInt16(px), uy: UInt16(py))
    }

    private func enqueueCoalescedPointer(ux: UInt16, uy: UInt16) {
        pointerLock.lock()
        pendingPointerXY = (ux, uy)
        let needDrain = !pointerDrainScheduled
        pointerDrainScheduled = true
        pointerLock.unlock()

        if needDrain {
            inputQueue.async { [weak self] in
                self?.drainPointerOnInputQueue()
            }
        }
    }

    private func drainPointerOnInputQueue() {
        while true {
            pointerLock.lock()
            guard let xy = pendingPointerXY else {
                pointerDrainScheduled = false
                pointerLock.unlock()
                return
            }
            pendingPointerXY = nil
            pointerLock.unlock()

            ptrLock.lock()
            let p = rfbPtr
            ptrLock.unlock()
            if let cli = p {
                _ = phud_rfb_send_pointer(cli, 0, xy.0, xy.1)
            }
        }
    }

    func click(buttonMask: UInt8 = 1, at normPoint: CGPoint? = nil) {
        guard connected else { return }
        if let np = normPoint {
            syncCursorFromNormalized(np)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let ux = UInt16(cursorPos.x)
        let uy = UInt16(cursorPos.y)
        inputQueue.async { [weak self] in
            guard let self = self else { return }
            self.drainPointerOnInputQueue()
            self.ptrLock.lock()
            let p = self.rfbPtr
            self.ptrLock.unlock()
            if let cli = p {
                _ = phud_rfb_send_pointer(cli, buttonMask, ux, uy)
                usleep(8_000)
                _ = phud_rfb_send_pointer(cli, 0, ux, uy)
                _ = phud_rfb_request_update(cli, 1)
            }
        }
    }

    func scroll(up: Bool) {
        click(buttonMask: up ? 8 : 16)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        inputQueue.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let p = self.rfbPtr
            self.ptrLock.unlock()
            if let cli = p {
                text.withCString { cStr in
                    _ = phud_rfb_send_ascii_text(cli, cStr)
                }
                _ = phud_rfb_request_update(cli, 1)
            }
        }
    }

    func sendKeysym(_ keysym: UInt32, withShift: Bool = false) {
        inputQueue.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let p = self.rfbPtr
            self.ptrLock.unlock()
            if let cli = p {
                if withShift { _ = phud_rfb_send_key(cli, 1, 0xFFE1) }
                _ = phud_rfb_send_key(cli, 1, keysym)
                usleep(10_000)
                _ = phud_rfb_send_key(cli, 0, keysym)
                if withShift { _ = phud_rfb_send_key(cli, 0, 0xFFE1) }
                _ = phud_rfb_request_update(cli, 1)
            }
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
        guard let spec = map[combo] else { return }
        inputQueue.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let p = self.rfbPtr
            self.ptrLock.unlock()
            if let cli = p {
                _ = phud_rfb_send_key(cli, 1, spec.mod)
                if spec.shift { _ = phud_rfb_send_key(cli, 1, 0xFFE1) }
                _ = phud_rfb_send_key(cli, 1, spec.key)
                usleep(12_000)
                _ = phud_rfb_send_key(cli, 0, spec.key)
                if spec.shift { _ = phud_rfb_send_key(cli, 0, 0xFFE1) }
                _ = phud_rfb_send_key(cli, 0, spec.mod)
                _ = phud_rfb_request_update(cli, 1)
            }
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
    let label: String
    let normRect: CGRect
    let isAccent: Bool
    let isDanger: Bool
    let action: Action
}

enum DesktopCornerKeyboardSpec {
    static let miniToggleRectRight = CGRect(x: 0.938, y: 0.932, width: 0.050, height: 0.054)

    static func panelNormRect(rightAligned: Bool) -> CGRect {
        let w: CGFloat = 0.54
        let h: CGFloat = 0.42
        let x: CGFloat = rightAligned ? (0.988 - w) : 0.012
        let y: CGFloat = 0.982 - h
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func buildKeys(rightAligned: Bool, shifted: Bool) -> [CornerVirtualKey] {
        let box = panelNormRect(rightAligned: rightAligned)
        let padX: CGFloat = 0.006
        let padY: CGFloat = 0.008
        let inner = box.insetBy(dx: padX, dy: padY)
        let rows: [[(id: String, lbl: String, wt: CGFloat, accent: Bool, danger: Bool, act: CornerVirtualKey.Action)]] = [
            [
                ("ime", "🌐中/英", 1.35, true, false, .combo("CTRL_SPACE")),
                ("cmdc", "⌘C", 1.0, false, false, .combo("CMD_C")),
                ("cmdv", "⌘V", 1.0, false, false, .combo("CMD_V")),
                ("cmdz", "⌘Z", 1.0, false, false, .combo("CMD_Z")),
                ("cmda", "⌘A", 1.0, false, false, .combo("CMD_A")),
                ("cmdw", "⌘W", 1.0, false, false, .combo("CMD_W")),
                ("ctrlc", "^C", 0.95, false, false, .combo("CTRL_C")),
                ("esc", "Esc", 1.0, false, false, .special(name: "ESC", keysym: 0xFF1B)),
                ("flip", rightAligned ? "↙左角" : "↘右角", 1.15, false, false, .switchCorner),
                ("close", "✕收起", 1.15, false, true, .closeKeyboard)
            ],
            [
                ("grv", shifted ? "~" : "`", 0.9, false, false, .vk(code: 50, normalChar: "`", shiftedChar: "~")),
                ("1", shifted ? "!" : "1", 1.0, false, false, .vk(code: 18, normalChar: "1", shiftedChar: "!")),
                ("2", shifted ? "@" : "2", 1.0, false, false, .vk(code: 19, normalChar: "2", shiftedChar: "@")),
                ("3", shifted ? "#" : "3", 1.0, false, false, .vk(code: 20, normalChar: "3", shiftedChar: "#")),
                ("4", shifted ? "$" : "4", 1.0, false, false, .vk(code: 21, normalChar: "4", shiftedChar: "$")),
                ("5", shifted ? "%" : "5", 1.0, false, false, .vk(code: 23, normalChar: "5", shiftedChar: "%")),
                ("6", shifted ? "^" : "6", 1.0, false, false, .vk(code: 22, normalChar: "6", shiftedChar: "^")),
                ("7", shifted ? "&" : "7", 1.0, false, false, .vk(code: 26, normalChar: "7", shiftedChar: "&")),
                ("8", shifted ? "*" : "8", 1.0, false, false, .vk(code: 28, normalChar: "8", shiftedChar: "*")),
                ("9", shifted ? "(" : "9", 1.0, false, false, .vk(code: 25, normalChar: "9", shiftedChar: "(")),
                ("0", shifted ? ")" : "0", 1.0, false, false, .vk(code: 29, normalChar: "0", shiftedChar: ")")),
                ("min", shifted ? "_" : "-", 0.95, false, false, .vk(code: 27, normalChar: "-", shiftedChar: "_")),
                ("eql", shifted ? "+" : "=", 0.95, false, false, .vk(code: 24, normalChar: "=", shiftedChar: "+")),
                ("bksp", "⌫", 1.45, false, false, .special(name: "BACKSPACE", keysym: 0xFF08))
            ],
            [
                ("tab", "Tab", 1.35, false, false, .special(name: "TAB", keysym: 0xFF09)),
                ("q", shifted ? "Q" : "q", 1.0, false, false, .vk(code: 12, normalChar: "q", shiftedChar: "Q")),
                ("w", shifted ? "W" : "w", 1.0, false, false, .vk(code: 13, normalChar: "w", shiftedChar: "W")),
                ("e", shifted ? "E" : "e", 1.0, false, false, .vk(code: 14, normalChar: "e", shiftedChar: "E")),
                ("r", shifted ? "R" : "r", 1.0, false, false, .vk(code: 15, normalChar: "r", shiftedChar: "R")),
                ("t", shifted ? "T" : "t", 1.0, false, false, .vk(code: 17, normalChar: "t", shiftedChar: "T")),
                ("y", shifted ? "Y" : "y", 1.0, false, false, .vk(code: 16, normalChar: "y", shiftedChar: "Y")),
                ("u", shifted ? "U" : "u", 1.0, false, false, .vk(code: 32, normalChar: "u", shiftedChar: "U")),
                ("i", shifted ? "I" : "i", 1.0, false, false, .vk(code: 34, normalChar: "i", shiftedChar: "I")),
                ("o", shifted ? "O" : "o", 1.0, false, false, .vk(code: 31, normalChar: "o", shiftedChar: "O")),
                ("p", shifted ? "P" : "p", 1.0, false, false, .vk(code: 35, normalChar: "p", shiftedChar: "P")),
                ("lb", shifted ? "{" : "[", 0.95, false, false, .vk(code: 33, normalChar: "[", shiftedChar: "{")),
                ("rb", shifted ? "}" : "]", 0.95, false, false, .vk(code: 30, normalChar: "]", shiftedChar: "}")),
                ("bs", shifted ? "|" : "\\", 0.95, false, false, .vk(code: 42, normalChar: "\\", shiftedChar: "|"))
            ],
            [
                ("shf", shifted ? "⇧大写" : "⇧", 1.45, shifted, false, .toggleShift),
                ("a", shifted ? "A" : "a", 1.0, false, false, .vk(code: 0, normalChar: "a", shiftedChar: "A")),
                ("s", shifted ? "S" : "s", 1.0, false, false, .vk(code: 1, normalChar: "s", shiftedChar: "S")),
                ("d", shifted ? "D" : "d", 1.0, false, false, .vk(code: 2, normalChar: "d", shiftedChar: "D")),
                ("f", shifted ? "F" : "f", 1.0, false, false, .vk(code: 3, normalChar: "f", shiftedChar: "F")),
                ("g", shifted ? "G" : "g", 1.0, false, false, .vk(code: 5, normalChar: "g", shiftedChar: "G")),
                ("h", shifted ? "H" : "h", 1.0, false, false, .vk(code: 4, normalChar: "h", shiftedChar: "H")),
                ("j", shifted ? "J" : "j", 1.0, false, false, .vk(code: 38, normalChar: "j", shiftedChar: "J")),
                ("k", shifted ? "K" : "k", 1.0, false, false, .vk(code: 40, normalChar: "k", shiftedChar: "K")),
                ("l", shifted ? "L" : "l", 1.0, false, false, .vk(code: 37, normalChar: "l", shiftedChar: "L")),
                ("sc", shifted ? ":" : ";", 0.95, false, false, .vk(code: 41, normalChar: ";", shiftedChar: ":")),
                ("qt", shifted ? "\"" : "'", 0.95, false, false, .vk(code: 39, normalChar: "'", shiftedChar: "\"")),
                ("ret", "⏎回车", 1.85, true, false, .special(name: "RETURN", keysym: 0xFF0D))
            ],
            [
                ("z", shifted ? "Z" : "z", 1.0, false, false, .vk(code: 6, normalChar: "z", shiftedChar: "Z")),
                ("x", shifted ? "X" : "x", 1.0, false, false, .vk(code: 7, normalChar: "x", shiftedChar: "X")),
                ("c", shifted ? "C" : "c", 1.0, false, false, .vk(code: 8, normalChar: "c", shiftedChar: "C")),
                ("v", shifted ? "V" : "v", 1.0, false, false, .vk(code: 9, normalChar: "v", shiftedChar: "V")),
                ("b", shifted ? "B" : "b", 1.0, false, false, .vk(code: 11, normalChar: "b", shiftedChar: "B")),
                ("n", shifted ? "N" : "n", 1.0, false, false, .vk(code: 45, normalChar: "n", shiftedChar: "N")),
                ("m", shifted ? "M" : "m", 1.0, false, false, .vk(code: 46, normalChar: "m", shiftedChar: "M")),
                ("cm", shifted ? "<" : ",", 0.95, false, false, .vk(code: 43, normalChar: ",", shiftedChar: "<")),
                ("dt", shifted ? ">" : ".", 0.95, false, false, .vk(code: 47, normalChar: ".", shiftedChar: ">")),
                ("sl", shifted ? "?" : "/", 0.95, false, false, .vk(code: 44, normalChar: "/", shiftedChar: "?")),
                ("spc", "空格", 2.35, false, false, .special(name: "SPACE", keysym: 0x0020)),
                ("lft", "←", 0.9, false, false, .special(name: "LEFT", keysym: 0xFF51)),
                ("up", "↑", 0.9, false, false, .special(name: "UP", keysym: 0xFF52)),
                ("dn", "↓", 0.9, false, false, .special(name: "DOWN", keysym: 0xFF54)),
                ("rgt", "→", 0.9, false, false, .special(name: "RIGHT", keysym: 0xFF53))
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
            let cur = hub.hudCursorNorm

            if hub.desktopKeyboardVisible {
                let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: hub.keyboardRightAligned)
                let keys = DesktopCornerKeyboardSpec.buildKeys(rightAligned: hub.keyboardRightAligned, shifted: hub.keyboardShifted)

                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(red: 0.04, green: 0.08, blue: 0.11).opacity(0.86))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.38), lineWidth: 1.2)
                        )
                        .shadow(color: Color.black.opacity(0.65), radius: 12, x: 0, y: 6)
                        .frame(width: panel.width * W, height: panel.height * H)
                        .position(x: panel.midX * W, y: panel.midY * H)

                    ForEach(keys) { key in
                        let hovered = key.normRect.contains(cur)
                        let kw = max(8.0, key.normRect.width * W - 3.0)
                        let kh = max(8.0, key.normRect.height * H - 3.0)
                        Button(action: {
                            hub.executeCornerVirtualKey(key)
                        }) {
                            Text(key.label)
                                .font(.system(size: min(14.5, max(9.5, kh * 0.34)), weight: hovered || key.isAccent ? .bold : .semibold, design: .rounded))
                                .lineLimit(1)
                                .minimumScaleFactor(0.55)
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
                                            (key.isDanger ? Color(red: 0.65, green: 0.16, blue: 0.16).opacity(0.50) :
                                             (key.isAccent ? Color(red: 0.06, green: 0.56, blue: 0.68).opacity(0.45) : Color.white.opacity(0.11)))
                                        )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(hovered ? Color.white : Color.white.opacity(0.14), lineWidth: hovered ? 1.5 : 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                        .position(x: key.normRect.midX * W, y: key.normRect.midY * H)
                    }

                    // Crisp glowing cursor dot when cursor glides inside the floating keyboard!
                    if panel.contains(cur) {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 9, height: 9)
                            .shadow(color: Color.cyan, radius: 4)
                            .position(x: cur.x * W, y: cur.y * H)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                // Subtle corner keyboard launcher pill in bottom-right of desktop (can be clicked by cursor OR toggled via phone ⌨️ button!)
                let pill = DesktopCornerKeyboardSpec.miniToggleRectRight
                let hovered = pill.contains(cur)
                Button(action: {
                    hub.toggleDesktopKeyboard()
                }) {
                    Text("⌨️")
                        .font(.system(size: min(16, max(11, pill.height * H * 0.48))))
                        .frame(width: max(26, pill.width * W), height: max(24, pill.height * H))
                        .background(
                            Capsule()
                                .fill(hovered ? Color(red: 0.20, green: 0.80, blue: 0.72).opacity(0.85) : Color.black.opacity(0.48))
                        )
                        .overlay(
                            Capsule()
                                .stroke(hovered ? Color.white : Color.white.opacity(0.18), lineWidth: 1)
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
    static let shared = SharedVoiceDesktopHub()

    let voice = IOSDuplexAudioEngine()
    let video = IOSHardwareVideoEngine()
    let vnc = IOSBuiltinVncEngine()
    @Published var externalGlassesConnected: Bool = (UIScreen.screens.count > 1)
    @Published var externalResolutionLabel: String = ""
    let glassesFillFullScreen: Bool = true
    @Published var desktopZoomScale: CGFloat = 1.0
    @Published var desktopKeyboardVisible: Bool = false
    @Published var keyboardRightAligned: Bool = true
    @Published var keyboardShifted: Bool = false
    @Published var hudCursorNorm: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @Published var phonePocketLocked: Bool = false
    @Published var phoneManualBlackout: Bool = false
    @Published var hidePhoneSystemBars: Bool = false
    @Published var incomingDeepLink: String = ""
    @Published var userTouchingCursor: Bool = false
    @Published var glassesToastText: String = ""

    private struct WeakCanvasRef {
        weak var view: DesktopCanvasUIView?
    }

    private(set) var normCursor = CGPoint(x: 0.5, y: 0.5)
    private let canvases = NSHashTable<DesktopCanvasUIView>.weakObjects()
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
    private var pendingUnplugWorkItem: DispatchWorkItem?

    private init() {}

    var isAnySessionActive: Bool {
        voice.connected || video.connected || vnc.connected || voice.connecting || video.connecting || vnc.connecting
    }

    var shouldDimPhoneScreen: Bool {
        (voice.connected || video.connected || vnc.connected) && (externalGlassesConnected || phonePocketLocked || phoneManualBlackout)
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

    private func syncOffMainCanvasSnapshot() {
        let current = canvases.allObjects
        canvasSnapLock.lock()
        offMainCanvasRefs = current.map { WeakCanvasRef(view: $0) }
        canvasSnapLock.unlock()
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

    func registerCanvas(_ view: DesktopCanvasUIView) {
        let isNew = !canvases.contains(view)
        if isNew {
            view.onNeedVideoKeyframe = { [weak self] in
                self?.video.requestImmediateKeyframe()
            }
            view.onDecoderFailedNeedKeyframe = { [weak self] in
                self?.video.onCanvasDecoderFailedNeedKeyframe()
            }
            canvases.add(view)
            syncOffMainCanvasSnapshot()
        }
        if video.hasFirstFrame {
            view.activateForExistingVideoStream(
                logicalSize: video.logicalSize,
                normCursor: normCursor,
                userTouching: userTouchingCursor,
                cachedKeyframe: video.currentCachedKeyframe()
            )
            if isNew && view.showImage {
                video.requestImmediateKeyframe()
            }
        } else if let img = vnc.latestDesktopImage {
            view.renderVncFrame(img, logicalSize: vnc.fbSize, normCursor: normCursor, userTouching: userTouchingCursor)
        }
    }

    func onVideoLogicalSizeChanged(_ newSize: CGSize) {
        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: newSize, userTouching: userTouchingCursor)
        }
    }

    private func scheduleDelayedVncFallback(hosts: [String], username: String, password: String) {
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        guard !password.isEmpty, !hosts.isEmpty else { return }
        // Give Mac's local 127.0.0.1:5900 unlock worker 1.45s exclusive access so phone VNC NEVER collides with lock-screen password entry!
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingVncFallbackWorkItem = nil
            guard !self.video.hasFirstFrame, !self.vnc.connected, !self.vnc.connecting, self.isAnySessionActive else { return }
            self.vnc.start(hosts: hosts, username: username, password: password)
        }
        pendingVncFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: work)
    }

    func startDesktopStreams(hosts: [String], voicePort: UInt16, secret: String, username: String, password: String) {
        lastKnownHosts = hosts
        lastMacUser = username
        lastMacPassword = password
        vnc.errorMessage = ""
        touchReleaseWorkItem?.cancel()
        touchReleaseWorkItem = nil
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        userTouchingCursor = false

        video.start(hosts: hosts, port: voicePort &+ 1, secret: secret)
        if !password.isEmpty {
            scheduleDelayedVncFallback(hosts: hosts, username: username, password: password)
        }
    }

    func onVoiceHandshakeSucceeded(host: String, voicePort: UInt16, macUser: String, macPass: String) {
        if !lastKnownHosts.contains(host) {
            lastKnownHosts.insert(host, at: 0)
        }
        lastMacUser = macUser
        lastMacPassword = macPass
        video.addDiscoveredHosts([host])
        if !macPass.isEmpty && !video.hasFirstFrame && !vnc.connected && !vnc.connecting {
            scheduleDelayedVncFallback(hosts: [host], username: macUser, password: macPass)
        }
    }

    func updateDiscoveredMacIps(_ ips: [String]) {
        for ip in ips where !ip.isEmpty && !lastKnownHosts.contains(ip) {
            lastKnownHosts.append(ip)
        }
        video.addDiscoveredHosts(ips)
    }

    func stopAllDesktopStreams(explicitEnd: Bool = false) {
        touchReleaseWorkItem?.cancel()
        touchReleaseWorkItem = nil
        pendingVncFallbackWorkItem?.cancel()
        pendingVncFallbackWorkItem = nil
        userTouchingCursor = false
        if explicitEnd {
            video.sendEndSessionAndStop()
        } else {
            video.stop()
        }
        vnc.stop()
    }

    @available(iOS 17.0, *)
    func fastDeliverHardwareVideoSampleOffMain(_ sbuf: CMSampleBuffer, isKeyframe: Bool) {
        canvasSnapLock.lock()
        let refs = offMainCanvasRefs
        canvasSnapLock.unlock()
        for ref in refs {
            ref.view?.enqueueVideoSampleOffMain(sbuf, isKeyframe: isKeyframe)
        }
    }

    func deliverHardwareVideoSampleBuffer(_ sbuf: CMSampleBuffer, isKeyframe: Bool, logicalSize: CGSize, isFirstFrame: Bool) {
        if isFirstFrame {
            pendingVncFallbackWorkItem?.cancel()
            pendingVncFallbackWorkItem = nil
            syncOffMainCanvasSnapshot()
            vnc.errorMessage = ""
            if vnc.connected || vnc.connecting {
                vnc.stop()
            }
        }
        for canvas in canvases.allObjects {
            canvas.enqueueVideoSampleBuffer(
                sbuf,
                isKeyframe: isKeyframe,
                logicalSize: logicalSize,
                normCursor: normCursor,
                userTouching: userTouchingCursor
            )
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
        if !backgrounded && video.connected {
            video.requestImmediateKeyframe()
        }
    }

    func onHardwareVideoStopped() {
        for canvas in canvases.allObjects {
            canvas.clearVideoFrame()
        }
    }

    func onVideoPermissionNeeded() {
        if !lastMacPassword.isEmpty && !vnc.connected && !vnc.connecting && !lastKnownHosts.isEmpty {
            vnc.start(hosts: lastKnownHosts, username: lastMacUser, password: lastMacPassword)
        }
    }

    @Published var macReportedLocked: Bool = false

    func onVideoReportedMacLockState(_ locked: Bool) {
        if macReportedLocked != locked {
            macReportedLocked = locked
        }
        if locked {
            if voice.connected {
                voice.triggerEncryptedUnlock()
            } else if !lastMacPassword.isEmpty && !vnc.connected && !vnc.connecting && !lastKnownHosts.isEmpty {
                scheduleDelayedVncFallback(hosts: lastKnownHosts, username: lastMacUser, password: lastMacPassword)
            }
        }
    }

    func deliverVncFrame(_ cgImg: CGImage, logicalSize: CGSize) {
        guard !video.hasFirstFrame else { return }
        for canvas in canvases.allObjects {
            canvas.renderVncFrame(
                cgImg,
                logicalSize: logicalSize,
                normCursor: normCursor,
                userTouching: userTouchingCursor
            )
        }
    }

    func onVncStopped() {
        for canvas in canvases.allObjects {
            canvas.clearVncFrame()
        }
    }

    func onServerNormalizedCursor(normX: CGFloat, normY: CGFloat) {
        guard !userTouchingCursor else { return }
        normCursor = CGPoint(x: max(0.0, min(1.0, normX)), y: max(0.0, min(1.0, normY)))
        vnc.syncCursorFromNormalized(normCursor)
        let sz = activeLogicalSize
        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: false)
        }
    }

    func onVncServerCursor(x: CGFloat, y: CGFloat, fbSize: CGSize) {
        guard !video.hasFirstFrame, !userTouchingCursor else { return }
        let nx = max(0.0, min(1.0, x / max(1.0, fbSize.width)))
        let ny = max(0.0, min(1.0, y / max(1.0, fbSize.height)))
        normCursor = CGPoint(x: nx, y: ny)
        vnc.syncCursorFromNormalized(normCursor)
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
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.userTouchingCursor else { return }
            self.userTouchingCursor = false
            self.video.sendTouchActive(false)
            let sz = self.activeLogicalSize
            for canvas in self.canvases.allObjects {
                canvas.updateCursorState(normCursor: self.normCursor, logicalSize: sz, userTouching: false)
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
        if isAnySessionActive || externalGlassesConnected {
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if shouldDimPhoneScreen {
            voice.dimPhoneScreenBrightness()
        } else {
            voice.restorePhoneScreenBrightnessOnly()
        }
        let hideBars = (voice.connected || video.connected || vnc.connected) && (phonePocketLocked || externalGlassesConnected || phoneManualBlackout)
        setPhoneSystemBarsHidden(hideBars)
    }

    func markExternalGlassesAttached(screen: UIScreen) {
        pendingUnplugWorkItem?.cancel()
        pendingUnplugWorkItem = nil
        screen.overscanCompensation = .none
        let nw = Int(screen.nativeBounds.width.rounded())
        let nh = Int(screen.nativeBounds.height.rounded())
        externalResolutionLabel = (nw > 0 && nh > 0) ? "\(nw)×\(nh)" : ""
        if !externalGlassesConnected {
            externalGlassesConnected = true
        }
        video.requestImmediateKeyframe()
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func scheduleGlassesUnplugCheck() {
        pendingUnplugWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let stillHasExternalScene = UIApplication.shared.connectedScenes.contains { sc in
                guard let ws = sc as? UIWindowScene, sc.activationState != .unattached else { return false }
                let r = ws.session.role.rawValue
                return ws.session.role == .windowExternalDisplayNonInteractive ||
                       r.contains("ExternalDisplay") ||
                       (self.phoneScreen != nil && ws.screen !== self.phoneScreen)
            }
            if !stillHasExternalScene && UIScreen.screens.count <= 1 {
                self.handleGlassesUnplugged()
            }
        }
        pendingUnplugWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    func handleGlassesUnplugged() {
        externalGlassesConnected = false
        externalResolutionLabel = ""
        if voice.connected || video.connected || vnc.connected {
            phonePocketLocked = false
            phoneManualBlackout = false
            stopAllDesktopStreams()
            voice.userDisconnect(reason: "检测到头显拔出，已自动断开并把电脑重新锁屏")
        }
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func routePointerDelta(rawDx: CGFloat, rawDy: CGFloat, surfaceWidth: CGFloat) {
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

        let nx = max(0.0, min(1.0, normCursor.x + dx / fw))
        let ny = max(0.0, min(1.0, normCursor.y + dy / fh))
        normCursor = CGPoint(x: nx, y: ny)
        hudCursorNorm = normCursor
        for canvas in canvases.allObjects {
            canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: true)
        }

        // While hovering over the open Floating Desktop Corner Keyboard, keep Mac window underneath undisturbed!
        if desktopKeyboardVisible && DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned).contains(normCursor) {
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
        let clamped = max(1.0, min(3.5, scale))
        if abs(desktopZoomScale - clamped) > 0.004 {
            desktopZoomScale = clamped
        }
        for canvas in canvases.allObjects {
            canvas.setViewportZoom(scale: clamped)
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
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        desktopKeyboardVisible.toggle()
        if !desktopKeyboardVisible {
            keyboardShifted = false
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
        case .closeKeyboard:
            desktopKeyboardVisible = false
            keyboardShifted = false
        }
    }

    @discardableResult
    func handleHudOverlayClickIfHit(atNorm pt: CGPoint) -> Bool {
        guard video.hasFirstFrame || vnc.hasFirstFrame else { return false }
        if desktopKeyboardVisible {
            let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: keyboardRightAligned)
            if panel.contains(pt) {
                let keys = DesktopCornerKeyboardSpec.buildKeys(rightAligned: keyboardRightAligned, shifted: keyboardShifted)
                if let hit = keys.first(where: { $0.normRect.contains(pt) }) {
                    executeCornerVirtualKey(hit)
                }
                return true
            }
            return false
        } else {
            if DesktopCornerKeyboardSpec.miniToggleRectRight.contains(pt) {
                toggleDesktopKeyboard()
                return true
            }
            return false
        }
    }

    func routeMouseClick(rightButton: Bool, atNormPoint: CGPoint? = nil) {
        if let np = atNormPoint {
            normCursor = CGPoint(x: max(0.0, min(1.0, np.x)), y: max(0.0, min(1.0, np.y)))
            hudCursorNorm = normCursor
            let sz = activeLogicalSize
            for canvas in canvases.allObjects {
                canvas.updateCursorState(normCursor: normCursor, logicalSize: sz, userTouching: userTouchingCursor)
            }
        }
        // Intercept left-clicks on the Floating Desktop Corner Keyboard (or its corner launcher pill)!
        if !rightButton && handleHudOverlayClickIfHit(atNorm: normCursor) {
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
        if video.connected {
            video.sendPointerOp(op: 2, arg: up ? 1 : 2, normX: normCursor.x, normY: normCursor.y)
        } else if vnc.connected {
            vnc.scroll(up: up)
        } else if voice.connected {
            voice.sendCommand(up ? "MOUSE_CLICK:4" : "MOUSE_CLICK:5", haptic: false)
        }
    }

    func routeMouseDragBegin() {
        markUserCursorTouchActive()
        if video.connected {
            video.sendPointerOp(op: 3, arg: 1, normX: normCursor.x, normY: normCursor.y)
        }
    }

    func routeMouseDragEnd() {
        if video.connected {
            video.sendPointerOp(op: 4, arg: 1, normX: normCursor.x, normY: normCursor.y)
        }
    }

    func routePixelScroll(dyPx: Int16, dxPx: Int16) {
        if video.connected {
            video.sendPixelScroll(dyPx: dyPx, dxPx: dxPx)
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
        if voice.connected {
            voice.sendCommand("KEY_SPECIAL:" + name, haptic: false)
        } else if video.connected {
            video.sendKeyCommand("KEY_SPECIAL:" + name)
        } else if vnc.connected {
            vnc.sendKeysym(keysym)
        }
    }

    func routeKeyVk(code: UInt16, shift: Bool, fallbackChar: String) {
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

struct ExternalGlassesDesktopView: View {
    @ObservedObject var hub: SharedVoiceDesktopHub
    @ObservedObject var voice: IOSDuplexAudioEngine
    @ObservedObject var video: IOSHardwareVideoEngine
    @ObservedObject var vnc: IOSBuiltinVncEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea(.all)
            // Keep DesktopCanvasRepresentable permanently mounted at 100% full screen so Frame 1 IDR NEVER races SwiftUI view mounting!
            DesktopCanvasRepresentable(
                hub: hub,
                video: video,
                vnc: vnc,
                fillFullScreen: true,
                showImage: true,
                enableHIDInput: false
            )
            .ignoresSafeArea(.all)

            if video.hasFirstFrame || vnc.hasFirstFrame {
                DesktopCornerKeyboardOverlay(hub: hub)
                    .ignoresSafeArea(.all)
            }

            if !video.hasFirstFrame && !vnc.hasFirstFrame {
                if video.permissionNeeded {
                    VStack(spacing: 10) {
                        Text("🖥️ 请在 Mac 开启「系统屏幕录制」60 帧投屏权限")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.orange)
                        Text("在电脑端 ARMux 右上角 ⚙️ 选择「开启录屏与系统录音权限」后即可同网/跨网 60 帧直连")
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if !voice.feishuStatusMessage.isEmpty {
                    VStack(spacing: 10) {
                        Text("🔐 电脑锁屏解锁 / 投屏状态")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.orange)
                        Text(voice.feishuStatusMessage)
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.80))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else if video.connecting || vnc.connecting || voice.connecting {
                    VStack(spacing: 12) {
                        Text("🕶️ ARMux 正在建立 60 帧硬件极速投屏...")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        Text("连接成功后将自动以 100% 电脑原生视野铺满头显")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.65))
                    }
                } else if voice.connected || video.connected {
                    VStack(spacing: 12) {
                        Text("🔐 正在自动解锁工位 Mac 桌面...")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        Text("解锁完成后将立即呈现 60 帧全屏桌面（若未填写开机密码请在手机端补充）")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.68))
                    }
                } else if !vnc.errorMessage.isEmpty {
                    VStack(spacing: 10) {
                        Text("⚠️ 暂未接通电脑桌面画面")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.orange)
                        Text(vnc.errorMessage)
                            .font(.system(size: 16))
                            .foregroundColor(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 48)
                    }
                } else {
                    VStack(spacing: 12) {
                        Text("🕶️ ARMux 独立双屏头显已就绪")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                        Text("请在手机端点击「一键连接」· 开启揣兜模式后头显画面保持常亮")
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.68))
                    }
                }
            }

            if !hub.glassesToastText.isEmpty || video.axPermissionNeeded {
                VStack {
                    Text(!hub.glassesToastText.isEmpty ? hub.glassesToastText : "⚠️ 电脑未开启「辅助功能」权限，暂无法触控与语音唤醒")
                        .font(.system(size: 15, weight: .semibold))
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
        // Show on external AR glasses WITHOUT stealing key-window touch responder from phone screen!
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
        ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        SharedVoiceDesktopHub.shared.setPhoneAppBackgrounded(false)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        SharedVoiceDesktopHub.shared.setPhoneAppBackgrounded(true)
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
        return true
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

// MARK: - GitHub Release Version Checker (v1.7.0)

final class IOSGitHubUpdater: ObservableObject {
    static let currentVersion: String = {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v
        }
        return "1.7.2"
    }()
    static let displayVersion: String = {
        return currentVersion
    }()
    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var ipaDownloadUrl = ""
    @Published var releaseUrl = "https://github.com/xinna2001/armux/releases"
    @Published var manualCheckFeedback = ""

    private static func compareSemver(_ a: String, _ b: String) -> Int {
        let baseA = String(a.replacingOccurrences(of: "v", with: "").split(separator: "-").first ?? "")
        let baseB = String(b.replacingOccurrences(of: "v", with: "").split(separator: "-").first ?? "")
        let pa = baseA.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let pb = baseB.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    func check(safeEdition: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            manualCheckFeedback = "正在检查 GitHub 最新版本..."
        }
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=30") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 || data == nil {
                // Fallback against GitHub anonymous API 403 rate-limit: resolve latest tag via HTML releases redirect/page!
                self?.fallbackCheckViaReleasesWebPage(userInitiated: userInitiated, fallbackError: err?.localizedDescription ?? "HTTP \(code)")
                return
            }
            guard let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
                self?.fallbackCheckViaReleasesWebPage(userInitiated: userInitiated, fallbackError: "响应解析失败")
                return
            }
            for item in arr {
                if (item["draft"] as? Bool) == true || (item["prerelease"] as? Bool) == true { continue }
                let tag = (item["tag_name"] as? String) ?? ""
                var ver = ""
                if safeEdition && tag.hasPrefix("voice-v") {
                    ver = String(tag.dropFirst("voice-v".count))
                } else if !safeEdition && tag.hasPrefix("v"), let first = tag.dropFirst().first, first.isNumber {
                    ver = String(tag.dropFirst())
                }
                if ver.isEmpty { continue }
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
                    if userInitiated {
                        self?.manualCheckFeedback = newer
                            ? "发现新版本 v\(ver)！点击上方横幅用 SideStore 直接覆盖安装（免卸载）"
                            : "✅ 当前已是最新版本 v\(Self.currentVersion)"
                    }
                }
                break
            }
        }.resume()
    }

    private func fallbackCheckViaReleasesWebPage(userInitiated: Bool, fallbackError: String) {
        guard let webUrl = URL(string: "https://github.com/xinna2001/armux/releases") else { return }
        var req = URLRequest(url: webUrl, timeoutInterval: 6.5)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            if let d = data, let html = String(data: d, encoding: .utf8),
               let r = html.range(of: #"voice-v(\d+\.\d+\.\d+)"#, options: .regularExpression) {
                let tag = String(html[r])
                let ver = String(tag.dropFirst("voice-v".count))
                let newer = Self.compareSemver(ver, Self.currentVersion) > 0
                let ipa = "https://github.com/xinna2001/armux/releases/download/\(tag)/ARMux-Safe-\(ver)-ios-arm64.ipa"
                let page = "https://github.com/xinna2001/armux/releases/tag/\(tag)"
                DispatchQueue.main.async {
                    self?.hasUpdate = newer
                    self?.latestVersion = ver
                    self?.ipaDownloadUrl = ipa
                    self?.releaseUrl = page
                    if userInitiated {
                        self?.manualCheckFeedback = newer
                            ? "发现新版本 v\(ver)！点击上方横幅用 SideStore 直接覆盖安装（免卸载）"
                            : "✅ 当前已是最新版本 v\(Self.currentVersion)"
                    }
                }
                return
            }
            if userInitiated {
                DispatchQueue.main.async {
                    self?.manualCheckFeedback = "GitHub 接口受限（\(fallbackError)），可点下方打开 GitHub 发布页直接下载覆盖安装"
                }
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

// MARK: - Full-Duplex Intranet Voice Engine (:48020) — Parallel Happy-Eyeballs + Non-Blocking Bluetooth Audio

final class IOSDuplexAudioEngine: ObservableObject {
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

    private let stateLock = NSLock()
    private var lockedConnected = false
    private var lockedConnecting = false
    private var lockedMuted = false
    private var lockedAttemptId: UInt64 = 0
    private weak var lockedConnection: NWConnection?

    private var connection: NWConnection? {
        didSet {
            stateLock.lock()
            lockedConnection = connection
            stateLock.unlock()
        }
    }
    private var candidateConnections: [NWConnection] = []
    private var voiceAttemptId: UInt64 = 0 {
        didSet {
            stateLock.lock()
            lockedAttemptId = voiceAttemptId
            stateLock.unlock()
        }
    }
    private var voiceFailedCount: Int = 0
    private let netQueue = DispatchQueue(label: "com.pockethud.voice.net", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.pockethud.voice.audio", qos: .userInitiated)
    private var voiceRxBuf = Data()
    private var audioEngine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var audioObservers: [NSObjectProtocol] = []
    private var routeRecoveryWorkItem: DispatchWorkItem?
    private var pendingReactivateSession = false
    private var isAudioInterrupted = false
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
                if deviceHotSwapped {
                    // Immediately pause playback when taking off Bluetooth earbuds / unplugging AR glasses so sound never blares out of phone speaker!
                    self.audioQueue.async { [weak self] in
                        self?.playerNode.pause()
                        self?.preferredInputRetryCount = 0
                    }
                }
                let forceCheck = (deviceHotSwapped || reason == .noSuitableRouteForCategory || reason == .routeConfigurationChange || reason == .wakeFromSleep)
                self.scheduleAudioRecovery(delay: 0.14, markConfigDirty: forceCheck, reactivateSession: deviceHotSwapped)
            }
        )

        audioObservers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] note in
                guard let self = self else { return }
                let typeRaw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
                guard let intType = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if intType == .began {
                    self.audioQueue.async { [weak self] in
                        self?.isAudioInterrupted = true
                        self?.playerNode.pause()
                        self?.engineConfigDirty = true
                    }
                } else if intType == .ended {
                    self.audioQueue.async { [weak self] in
                        self?.isAudioInterrupted = false
                    }
                    self.scheduleAudioRecovery(delay: 0.18, markConfigDirty: true, reactivateSession: true)
                }
            }
        )

        audioObservers.append(
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { [weak self] _ in
                guard let self = self else { return }
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    // Recreate AVAudioEngine & AVAudioPlayerNode cleanly after media daemon reset
                    self.audioEngine = AVAudioEngine()
                    self.playerNode = AVAudioPlayerNode()
                    self.appliedCategoryMode = nil
                    self.appliedCategoryOptsRaw = 0
                    self.installedRouteSignature = ""
                    self.preferredInputRetryCount = 0
                }
                self.scheduleAudioRecovery(delay: 0.25, markConfigDirty: true, reactivateSession: true)
            }
        )

        audioObservers.append(
            nc.addObserver(forName: Notification.Name.AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
                guard let self = self else { return }
                if let src = note.object as? AVAudioEngine, src === self.audioEngine {
                    self.scheduleAudioRecovery(delay: 0.12, markConfigDirty: true)
                }
            }
        )
    }

    private func currentLockedSession() -> (connected: Bool, connecting: Bool, muted: Bool, attempt: UInt64, conn: NWConnection?) {
        stateLock.lock()
        let snap = (lockedConnected, lockedConnecting, lockedMuted, lockedAttemptId, lockedConnection)
        stateLock.unlock()
        return snap
    }

    /// Smart 3-Tier Audio Routing:
    /// 1) Bluetooth Headset connected -> .voiceChat + [.allowBluetooth] + prefer .bluetoothHFP mic (zero speaker leak)
    /// 2) Bare USB-C AR Glasses attached (no BT earbuds) -> .default + [.allowBluetooth] (NO .defaultToSpeaker!) so audio outputs to AR glasses .usbAudio temple speakers while mic uses .usbAudio or .builtInMic
    /// 3) Standalone iPhone (neither BT earbuds nor AR glasses) -> .voiceChat + [.allowBluetooth, .defaultToSpeaker]
    private func configureAudioSessionAndRoute(_ session: AVAudioSession, forceReactivate: Bool) throws -> (switched: Bool, routeSig: String) {
        let initialInputs = session.availableInputs ?? []
        let curOutTypes = session.currentRoute.outputs.map { $0.portType }
        let hasBtInput = initialInputs.contains(where: { $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE })
        let hasBtOutput = curOutTypes.contains(where: { $0 == .bluetoothHFP || $0 == .bluetoothLE || $0 == .bluetoothA2DP })
        let hasUsbOrHdmiOut = curOutTypes.contains(where: { $0 == .usbAudio || $0 == .HDMI || $0 == .displayPort })
        let hasUsbInput = initialInputs.contains(where: { $0.portType == .usbAudio })
        let hasWiredHeadset = curOutTypes.contains(where: { $0 == .headphones || $0 == .headsetMic })
        let glassesConnected = SharedVoiceDesktopHub.shared.externalGlassesConnected
        let silentPocketMode = SharedVoiceDesktopHub.shared.phonePocketLocked || SharedVoiceDesktopHub.shared.phoneManualBlackout

        let targetMode: AVAudioSession.Mode
        let targetOpts: AVAudioSession.CategoryOptions
        if hasBtInput || hasBtOutput {
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth]
        } else if hasUsbOrHdmiOut || hasUsbInput || glassesConnected {
            // Preserve .usbAudio / .HDMI stereo output on XREAL/Rokid/VITURE/RayNeo AR glasses temples without .defaultToSpeaker hijacking to iPhone speaker!
            targetMode = .default
            targetOpts = [.allowBluetooth]
        } else if hasWiredHeadset || silentPocketMode {
            // Never blare out of phone loudspeaker when user took off earbuds while phone is pocket-locked or in pure-black office mode!
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth]
        } else {
            targetMode = .voiceChat
            targetOpts = [.allowBluetooth, .defaultToSpeaker]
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
                        // Do NOT report switched on error (prevents infinite 240ms retry loop!)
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

        let inSummary = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: ",")
        let outSummary = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: ",")
        let sig = "\(inSummary)->\(outSummary)|sr=\(Int(session.sampleRate))"
        return (didSwitchRoute, sig)
    }

    private func scheduleAudioRecovery(delay: TimeInterval = 0.14, markConfigDirty: Bool = false, reactivateSession: Bool = false) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if markConfigDirty {
                self.engineConfigDirty = true
            }
            if reactivateSession {
                self.pendingReactivateSession = true
            }
            let snap = self.currentLockedSession()
            guard snap.connected, let conn = snap.conn else { return }

            self.routeRecoveryWorkItem?.cancel()
            let attempt = snap.attempt
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.routeRecoveryWorkItem = nil
                let reactivate = self.pendingReactivateSession
                self.pendingReactivateSession = false
                self.reconcileAudioEngineOnQueue(conn: conn, attempt: attempt, forceRebuild: false, reactivateSession: reactivate)
            }
            self.routeRecoveryWorkItem = work
            self.audioQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private var currentSecret: String = ""
    private var voiceSessionDesired: Bool = false
    private var savedVoiceHosts: [String] = []
    private var savedVoicePort: UInt16 = 48020
    private var savedVoiceUser: String = "bytedance"
    private var savedVoicePass: String = ""
    private var activeAuthHex: String = ""
    private var activeSrvNonceHex: String = ""
    private var activeSrvEphPubHex: String = ""
    private var lastAutoUnlockSentTime: CFAbsoluteTime = 0
    @Published var macScreenLocked: Bool = false
    private var voiceReconnectWorkItem: DispatchWorkItem?

    var hasEffectiveUnlockPassword: Bool {
        let mem = savedVoicePass.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mem.isEmpty { return true }
        return !IOSMacPasswordVault.load().password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Triggers X25519 ECDH encrypted unlock -> Mac 127.0.0.1:5900 ARD loopback unlock whenever Mac is locked (initial connect, network reconnect, or mid-session re-lock)!
    func triggerEncryptedUnlock(overridePassword: String? = nil, force: Bool = false) {
        if let ov = overridePassword?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty {
            savedVoicePass = ov
            SharedVoiceDesktopHub.shared.onVoiceHandshakeSucceeded(
                host: activeHost.isEmpty ? (savedVoiceHosts.first ?? "") : activeHost,
                voicePort: savedVoicePort,
                macUser: savedVoiceUser,
                macPass: ov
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
        if let sealedCmd = IOSVoiceCodeParser.sealUnlockEnvelope(
            authHex: activeAuthHex,
            srvNonceHex: activeSrvNonceHex,
            srvEphPubHex: activeSrvEphPubHex,
            macUser: savedVoiceUser.isEmpty ? macVncUser : savedVoiceUser,
            macPass: candidatePass
        ) {
            lastAutoUnlockSentTime = now
            feishuStatusMessage = "🔐 网络已恢复，正在通过本机 127.0.0.1:5900 自动解锁电脑..."
            sendCommand(sealedCmd, haptic: false)
        }
    }

    func connectAllInOne(rawInput: String, macUser: String, macPassword: String, rememberPassword: Bool = true) {
        guard let parsed = IOSVoiceCodeParser.parse(rawInput), !parsed.hosts.isEmpty else {
            statusMessage = "请输入电脑端显示的连接码"
            return
        }
        let cleanCode = IOSVoiceCodeParser.cleanShortCode(rawInput)
        let cleanUser = macUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? macVncUser : macUser.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSecret = parsed.secret.uppercased()

        var allHosts = parsed.hosts
        for cachedIp in IOSVoiceCodeParser.savedIps(forSecret: currentSecret) where !allHosts.contains(cachedIp) {
            allHosts.append(cachedIp)
        }
        allHosts = Array(allHosts.prefix(6))

        IOSMacPasswordVault.savePairing(
            shortCode: cleanCode,
            secret: currentSecret,
            ips: allHosts,
            port: parsed.port,
            macUser: cleanUser,
            password: macPassword,
            remember: rememberPassword
        )
        macVncUser = cleanUser
        feishuStatusMessage = ""
        micPermissionDenied = false
        sessionEstablishedOnce = false
        voiceSessionDesired = true
        savedVoiceHosts = allHosts
        savedVoicePort = parsed.port
        savedVoiceUser = cleanUser
        savedVoicePass = macPassword
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil

        // Parallel 1-packet UDP LAN discovery in case Mac's DHCP IP changed overnight!
        IOSVoiceCodeParser.discoverMacViaUdpBroadcast(secret: currentSecret, port: parsed.port) { [weak self] foundIp in
            guard let self = self, let ip = foundIp, self.voiceSessionDesired else { return }
            IOSVoiceCodeParser.mergeSavedIps(secret: self.currentSecret, ips: [ip])
            if !self.savedVoiceHosts.contains(ip) {
                self.savedVoiceHosts.insert(ip, at: 0)
            }
            SharedVoiceDesktopHub.shared.updateDiscoveredMacIps([ip])
            var nextShort: String? = nil
            if let ipTok = IOSVoiceCodeParser.encodeIpv4(ip) {
                let codeUpd = "\(ipTok)-\(self.currentSecret)"
                nextShort = codeUpd
                self.discoveredCodeUpdate = codeUpd
            }
            IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: self.currentSecret, ips: [ip], latestShortCode: nextShort)
            if !self.connected && !self.connecting {
                self.raceCandidates(hosts: self.savedVoiceHosts, port: self.savedVoicePort, secret: self.currentSecret, macUser: self.savedVoiceUser, macPass: self.savedVoicePass)
            }
        }

        // Fast-path: if mic permission is already granted, start video & voice streams IMMEDIATELY!
        if AVAudioSession.sharedInstance().recordPermission == .granted {
            SharedVoiceDesktopHub.shared.startDesktopStreams(
                hosts: allHosts,
                voicePort: parsed.port,
                secret: parsed.secret,
                username: cleanUser,
                password: macPassword
            )
            raceCandidates(hosts: allHosts, port: parsed.port, secret: parsed.secret, macUser: cleanUser, macPass: macPassword)
            return
        }

        // First-launch: finish system Microphone authorization; guard voiceSessionDesired so cancelling during prompt aborts cleanly!
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self, self.voiceSessionDesired else { return }
                SharedVoiceDesktopHub.shared.startDesktopStreams(
                    hosts: allHosts,
                    voicePort: parsed.port,
                    secret: parsed.secret,
                    username: cleanUser,
                    password: macPassword
                )
                if !granted {
                    self.micPermissionDenied = true
                    self.voiceSessionDesired = false
                    self.statusMessage = "⚠️ 未开启麦克风（桌面投屏已继续连接，点此提示可前往系统设置开启）"
                    return
                }
                self.raceCandidates(hosts: allHosts, port: parsed.port, secret: parsed.secret, macUser: cleanUser, macPass: macPassword)
            }
        }
    }

    private func raceCandidates(hosts: [String], port: UInt16, secret: String, macUser: String, macPass: String) {
        teardownActiveVoiceConnectionOnly()
        voiceAttemptId &+= 1
        let attempt = voiceAttemptId
        voiceFailedCount = 0
        connecting = true
        statusMessage = ""
        let authHex = IOSVoiceCodeParser.authHex(secret: secret)
        netQueue.async { [weak self] in
            self?.voiceRxBuf.removeAll(keepingCapacity: true)
        }

        // Hard 3.8s watchdog so NWConnection .waiting(NWError) never leaves candidates wedged; if video connected or roaming mid-session, keep reconnecting!
        let timeoutSec = 3.8 + Double(max(0, hosts.count - 1)) * 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
            guard let self = self, self.voiceAttemptId == attempt, self.connecting, !self.connected else { return }
            if SharedVoiceDesktopHub.shared.video.connected || self.sessionEstablishedOnce {
                self.teardownActiveVoiceConnectionOnly()
                self.connecting = false
                self.scheduleVoiceReconnectIfNeeded(delay: 0.55)
            } else {
                SharedVoiceDesktopHub.shared.stopAllDesktopStreams()
                self.voiceSessionDesired = false
                self.disconnect(message: "无法连接电脑：不同 Wi-Fi 下请确认手机已开启飞连 VPN")
            }
        }

        for (idx, host) in hosts.enumerated() {
            let delay = Double(idx) * 0.12
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.voiceAttemptId == attempt, self.connecting, !self.connected else { return }
                let tcpOpts = NWProtocolTCP.Options()
                tcpOpts.noDelay = true
                tcpOpts.connectionTimeout = 3
                let params = NWParameters(tls: nil, tcp: tcpOpts)
                let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
                self.candidateConnections.append(conn)

                conn.stateUpdateHandler = { [weak self] state in
                    DispatchQueue.main.async {
                        guard let self = self, self.voiceAttemptId == attempt else { return }
                        switch state {
                        case .ready:
                            if !self.connected {
                                self.performHandshake(conn: conn, attempt: attempt, host: host, authHex: authHex, macUser: macUser, macPass: macPass)
                            }
                        case .failed:
                            if self.connection === conn {
                                self.handleVoiceSocketLost(conn: conn, attempt: attempt)
                            } else if !self.connected {
                                self.voiceFailedCount += 1
                                if self.voiceFailedCount >= hosts.count {
                                    self.teardownActiveVoiceConnectionOnly()
                                    self.connecting = false
                                    if self.voiceSessionDesired && (SharedVoiceDesktopHub.shared.video.connected || self.sessionEstablishedOnce) {
                                        self.scheduleVoiceReconnectIfNeeded(delay: 0.75)
                                    } else {
                                        self.voiceSessionDesired = false
                                        self.disconnect(message: "连接失败：请确认已开飞连 VPN 且连接码一致")
                                    }
                                }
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

    private func performHandshake(conn: NWConnection, attempt: UInt64, host: String, authHex: String, macUser: String, macPass: String) {
        let hello = Data("HELLO PHV2\n".utf8)
        conn.send(content: hello, completion: .contentProcessed { [weak self] err in
            if err != nil {
                conn.cancel()
                return
            }
            self?.readVoiceHandshakeLine(
                conn: conn,
                attempt: attempt,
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
                conn.cancel()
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
                        conn.cancel()
                        return
                    }
                    let challPub = tokens.count >= 2 ? tokens[1] : ""
                    let hmacHex = IOSVoiceCodeParser.computeAuth2HmacHex(authHex: authHex, srvNonceHex: challNonce)
                    let auth2 = Data("AUTH2 \(hmacHex)\n".utf8)
                    conn.send(content: auth2, completion: .contentProcessed { [weak self] sendErr in
                        if sendErr != nil {
                            conn.cancel()
                            return
                        }
                        self?.readVoiceHandshakeLine(
                            conn: conn,
                            attempt: attempt,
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
                    conn.cancel()
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.voiceAttemptId == attempt, !self.connected else { return }
                        if resp.contains("unauthorized") {
                            self.voiceSessionDesired = false
                            self.disconnect(message: "密钥校验未通过，请核对连接码")
                        }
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
                    conn.cancel()
                    return
                }
                let capturedRemainder = remainder

                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.voiceSessionDesired, self.voiceAttemptId == attempt else {
                        conn.cancel()
                        return
                    }
                    if self.connected {
                        if self.connection !== conn { conn.cancel() }
                        return
                    }
                    for other in self.candidateConnections where other !== conn {
                        other.cancel()
                    }
                    self.candidateConnections.removeAll()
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
                    IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: self.currentSecret, ips: [host], macUser: resolvedUser)
                    self.statusMessage = ""
                    self.recordInboundActivity(isPong: true)

                    // Auto-unlock locked Mac via X25519 ECDH forward-secret encrypted envelope -> Mac 127.0.0.1:5900 loopback!
                    self.triggerEncryptedUnlock(overridePassword: macPass, force: true)
                    if self.muted {
                        self.sendCommand("MUTE_AI_NOW", haptic: false)
                    }

                    SharedVoiceDesktopHub.shared.onVoiceHandshakeSucceeded(
                        host: host,
                        voicePort: self.savedVoicePort,
                        macUser: resolvedUser,
                        macPass: macPass
                    )
                    SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()

                    self.pingTimer?.invalidate()
                    self.pingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                        guard let self = self, self.connected, self.voiceAttemptId == attempt, let activeConn = self.connection, activeConn === conn else { return }
                        if CFAbsoluteTimeGetCurrent() - self.currentLastPongTime() > 9.5 {
                            self.handleVoiceSocketLost(conn: conn, attempt: attempt)
                            return
                        }
                        let ping = Data([0x50, 0x48, 0x56, 0x31, 0x04, 0x00, 0x00, 0x00])
                        activeConn.send(content: ping, completion: .contentProcessed { [weak self] sendErr in
                            if sendErr != nil {
                                DispatchQueue.main.async {
                                    self?.handleVoiceSocketLost(conn: conn, attempt: attempt)
                                }
                            }
                        })
                    }
                    self.startAudioSessionInBackground(conn: conn, attempt: attempt)
                    self.netQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.voiceRxBuf = capturedRemainder
                        self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt)
                    }
                }
                return
            }
            if accum.count > 256 || isComplete {
                conn.cancel()
                return
            }
            self.readVoiceHandshakeLine(
                conn: conn,
                attempt: attempt,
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
            self.preferredInputRetryCount = 0
            self.invalidInputRetryCount = 0
            self.reconcileAudioEngineOnQueue(conn: conn, attempt: attempt, forceRebuild: true, reactivateSession: true)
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

        do {
            let session = AVAudioSession.sharedInstance()
            let (switchedRoute, routeSig) = try configureAudioSessionAndRoute(session, forceReactivate: forceRebuild || reactivateSession)
            if switchedRoute {
                // Allow Bluetooth A2DP -> HFP SCO or USB-C AR glasses route ~220ms to settle before attaching tap!
                scheduleAudioRecovery(delay: 0.22, markConfigDirty: true, reactivateSession: false)
                return
            }

            let snapAfter = currentLockedSession()
            guard snapAfter.connected, snapAfter.attempt == attempt, snapAfter.conn === conn, !isAudioInterrupted else { return }

            let probeNode = audioEngine.inputNode
            let tapFormat = probeNode.outputFormat(forBus: 0)
            let hwInFormat = probeNode.inputFormat(forBus: 0)
            let validInputFormat = tapFormat.sampleRate > 0 &&
                tapFormat.channelCount > 0 &&
                hwInFormat.sampleRate > 0 &&
                hwInFormat.channelCount > 0 &&
                abs(tapFormat.sampleRate - hwInFormat.sampleRate) < 1.0

            let routeChanged = (routeSig != installedRouteSignature)
            let formatChanged = (abs(tapFormat.sampleRate - installedTapSampleRate) > 0.5) ||
                                (tapFormat.channelCount != installedTapChannels)
            let needsRebuild = forceRebuild || engineConfigDirty || routeChanged || !audioEngine.isRunning || formatChanged

            if !needsRebuild {
                playerNode.volume = 1.0
                audioEngine.mainMixerNode.outputVolume = 1.0
                if audioEngine.isRunning && !playerNode.isPlaying {
                    playerNode.play()
                }
                flushPendingStartupBuffersOnQueue()
                return
            }

            if !validInputFormat && invalidInputRetryCount < 2 {
                invalidInputRetryCount += 1
                scheduleAudioRecovery(delay: 0.22, markConfigDirty: true, reactivateSession: true)
                return
            }

            probeNode.removeTap(onBus: 0)
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            playerNode.stop()
            // Instantiate a fresh AVAudioEngine + AVAudioPlayerNode on route rebuilds so stale AUHAL formats never throw ObjC exceptions!
            audioEngine = AVAudioEngine()
            playerNode = AVAudioPlayerNode()
            engineGeneration &+= 1
            inFlightDownlinkBuffers = 0

            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: downFormat)
            playerNode.volume = 1.0
            audioEngine.mainMixerNode.outputVolume = 1.0

            if validInputFormat {
                let inputNode = audioEngine.inputNode
                invalidInputRetryCount = 0
                var carry: [Int16] = []
                carry.reserveCapacity(640)
                var pos = 0.0

                let fallbackSr = tapFormat.sampleRate > 0 ? tapFormat.sampleRate : 48000.0
                // Pass nil format so AVFAudio automatically matches live hardware bus format across BT HFP / USB-C AR glasses / BuiltInMic!
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                    guard let self = self else { return }
                    let cur = self.currentLockedSession()
                    guard cur.connected, !cur.muted, cur.attempt == attempt,
                          buffer.format.channelCount > 0 else { return }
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
                                self.sendAudioUpFrame(conn: conn, attempt: attempt, samples: carry)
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
                                self.sendAudioUpFrame(conn: conn, attempt: attempt, samples: carry)
                                carry.removeAll(keepingCapacity: true)
                            }
                        }
                    } else {
                        return
                    }
                    pos -= Double(n)
                    if pos < 0.0 { pos = 0.0 }
                }
                installedTapSampleRate = tapFormat.sampleRate
                installedTapChannels = tapFormat.channelCount
            } else {
                // Downlink-only listen fallback: keep Douyin / system audio playing even if mic hardware is still negotiating, and re-check mic later
                installedTapSampleRate = 0
                installedTapChannels = 0
                scheduleAudioRecovery(delay: 1.5, markConfigDirty: true, reactivateSession: false)
            }

            installedRouteSignature = routeSig
            engineConfigDirty = false
            initialAudioSetupDone = true

            audioEngine.prepare()
            try audioEngine.start()
            playerNode.play()
            flushPendingStartupBuffersOnQueue()
        } catch {
            engineConfigDirty = true
            scheduleAudioRecovery(delay: 0.35, markConfigDirty: true, reactivateSession: true)
            DispatchQueue.main.async { [weak self] in
                self?.statusMessage = "音频路由提示: \(error.localizedDescription)"
            }
        }
    }

    private func scheduleDownlinkBufferOnQueue(_ pcmBuf: AVAudioPCMBuffer) {
        guard audioEngine.isRunning else { return }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        // Bound downlink playback queue to <= 10 frames (~200ms) so TCP jitter bursts never accumulate lag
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
        guard audioEngine.isRunning, !pendingStartupBuffers.isEmpty else { return }
        let queued = pendingStartupBuffers
        pendingStartupBuffers.removeAll(keepingCapacity: true)
        for buf in queued {
            scheduleDownlinkBufferOnQueue(buf)
        }
    }

    private func sendAudioUpFrame(conn: NWConnection, attempt: UInt64, samples: [Int16]) {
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
        conn.send(content: pkt, completion: .contentProcessed { [weak self] sendErr in
            if sendErr != nil {
                DispatchQueue.main.async {
                    self?.handleVoiceSocketLost(conn: conn, attempt: attempt)
                }
            }
        })
    }

    private func drainAndReceiveVoiceStream(conn: NWConnection, attempt: UInt64) {
        let snap = currentLockedSession()
        guard snap.connected, snap.attempt == attempt, snap.conn === conn else { return }

        while voiceRxBuf.count >= 8 {
            let base = voiceRxBuf.startIndex
            guard voiceRxBuf[base] == 0x50,
                  voiceRxBuf[base + 1] == 0x48,
                  voiceRxBuf[base + 2] == 0x56,
                  voiceRxBuf[base + 3] == 0x31 else {
                voiceRxBuf.removeAll(keepingCapacity: false)
                DispatchQueue.main.async { [weak self] in
                    self?.handleVoiceSocketLost(conn: conn, attempt: attempt)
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
                    enqueueDownlinkPcm(payload)
                } else if ftype == 0x06, let meta = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    DispatchQueue.main.async { [weak self] in
                        self?.handleMetaMessage(meta)
                    }
                }
            }
        }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] chunk, _, isComplete, err in
            guard let self = self else { return }
            let cur = self.currentLockedSession()
            guard cur.connected, cur.attempt == attempt, cur.conn === conn else { return }
            if err != nil {
                DispatchQueue.main.async {
                    self.handleVoiceSocketLost(conn: conn, attempt: attempt)
                }
                return
            }
            if let c = chunk, !c.isEmpty {
                self.voiceRxBuf.append(c)
                self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt)
                return
            }
            // CRITICAL: EOF (isComplete == true with empty data) MUST trigger disconnect & reconnect!
            if isComplete {
                DispatchQueue.main.async {
                    self.handleVoiceSocketLost(conn: conn, attempt: attempt)
                }
                return
            }
            self.drainAndReceiveVoiceStream(conn: conn, attempt: attempt)
        }
    }

    private func handleVoiceSocketLost(conn: NWConnection, attempt: UInt64) {
        guard voiceAttemptId == attempt, connection === conn || connecting else { return }
        disconnect(message: voiceSessionDesired ? "" : "语音连接已断开")
    }

    private func handleMetaMessage(_ meta: String) {
        if meta == "SUPERSEDED" {
            voiceSessionDesired = false
            voiceReconnectWorkItem?.cancel()
            voiceReconnectWorkItem = nil
            SharedVoiceDesktopHub.shared.stopAllDesktopStreams()
            disconnect(message: "已在另一台手机接管语音，本机已自动释放")
        } else if meta.hasPrefix("VNC_USER:") {
            let rawRest = String(meta.dropFirst("VNC_USER:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let ipsRange = rawRest.range(of: "|IPS:") {
                let u = String(rawRest[..<ipsRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !u.isEmpty {
                    macVncUser = u
                    savedVoiceUser = u
                }
                let ipsRaw = String(rawRest[ipsRange.upperBound...])
                let discovered = ipsRaw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !discovered.isEmpty {
                    IOSVoiceCodeParser.mergeSavedIps(secret: currentSecret, ips: discovered)
                    for ip in discovered where !savedVoiceHosts.contains(ip) {
                        savedVoiceHosts.append(ip)
                    }
                    SharedVoiceDesktopHub.shared.updateDiscoveredMacIps(discovered)
                    IOSMacPasswordVault.updateDiscoveredRouteIfRemembered(secret: currentSecret, ips: discovered, macUser: u)
                }
            } else if !rawRest.isEmpty {
                macVncUser = rawRest
                savedVoiceUser = rawRest
            }
        } else if meta.hasPrefix("MAC_LOCK_STATE:") {
            let st = String(meta.dropFirst("MAC_LOCK_STATE:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let isLocked = (st == "LOCKED")
            macScreenLocked = isLocked
            SharedVoiceDesktopHub.shared.macReportedLocked = isLocked
            if isLocked {
                triggerEncryptedUnlock(force: false)
            } else {
                feishuStatusMessage = ""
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
        audioQueue.async { [weak self] in
            guard let self = self, self.currentLockedSession().connected else { return }
            if !self.audioEngine.isRunning {
                // Keep a short 120ms pre-roll buffer while Bluetooth HFP / route change finishes activating, and auto-recover!
                if self.pendingStartupBuffers.count >= 6 {
                    self.pendingStartupBuffers.removeFirst()
                }
                self.pendingStartupBuffers.append(pcmBuf)
                if self.initialAudioSetupDone && self.routeRecoveryWorkItem == nil {
                    self.scheduleAudioRecovery(delay: 0.12, markConfigDirty: true)
                }
                return
            }
            self.scheduleDownlinkBufferOnQueue(pcmBuf)
        }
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

    func wakeAiEnsuringUnmuted() {
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        if muted {
            muted = false
            sendCommand("UNMUTE_STANDBY", haptic: false)
        }
        SharedVoiceDesktopHub.shared.video.sendWakeAi()
        sendCommand("WAKE_OPTION", haptic: false)
    }

    func interruptAndDismissSkydive() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        SharedVoiceDesktopHub.shared.video.sendStopAi()
        sendCommand("STOP_SKYDIVE", haptic: false)
    }

    func blindMuteAndInterrupt() {
        muted = true
        SharedVoiceDesktopHub.shared.video.sendStopAi()
        sendCommand("MUTE_AI_NOW", haptic: false)
        sendCommand("STOP_SKYDIVE", haptic: false)
    }

    func userDisconnect(reason: String = "") {
        voiceSessionDesired = false
        sessionEstablishedOnce = false
        voiceReconnectWorkItem?.cancel()
        voiceReconnectWorkItem = nil
        SharedVoiceDesktopHub.shared.stopAllDesktopStreams(explicitEnd: true)
        let activeConn = connection
        connection = nil
        if let conn = activeConn {
            let body = Array("END_SESSION".utf8)
            var frame = Data([0x50, 0x48, 0x56, 0x31, 0x03, 0x00, 0x00, UInt8(body.count)])
            frame.append(contentsOf: body)
            conn.send(content: frame, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.18) {
                    conn.cancel()
                }
            })
        }
        disconnect(message: reason)
    }

    private func teardownActiveVoiceConnectionOnly() {
        pingTimer?.invalidate()
        pingTimer = nil
        for cand in candidateConnections {
            cand.cancel()
        }
        candidateConnections.removeAll()
        connection?.cancel()
        connection = nil
    }

    private func scheduleVoiceReconnectIfNeeded(delay: TimeInterval = 0.85) {
        guard voiceSessionDesired, !savedVoiceHosts.isEmpty else { return }
        voiceReconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.voiceSessionDesired,
                  !self.connected,
                  !self.connecting,
                  !self.savedVoiceHosts.isEmpty else { return }
            IOSVoiceCodeParser.discoverMacViaUdpBroadcast(secret: self.currentSecret, port: self.savedVoicePort) { [weak self] foundIp in
                guard let self = self, let ip = foundIp, self.voiceSessionDesired else { return }
                IOSVoiceCodeParser.mergeSavedIps(secret: self.currentSecret, ips: [ip])
                if !self.savedVoiceHosts.contains(ip) {
                    self.savedVoiceHosts.insert(ip, at: 0)
                }
                SharedVoiceDesktopHub.shared.updateDiscoveredMacIps([ip])
            }
            self.raceCandidates(
                hosts: self.savedVoiceHosts,
                port: self.savedVoicePort,
                secret: self.currentSecret,
                macUser: self.savedVoiceUser,
                macPass: self.savedVoicePass
            )
        }
        voiceReconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func disconnect(message: String = "") {
        voiceAttemptId &+= 1
        teardownActiveVoiceConnectionOnly()
        connecting = false
        connected = false
        activeSrvNonceHex = ""
        activeSrvEphPubHex = ""
        if !voiceSessionDesired {
            macScreenLocked = false
            SharedVoiceDesktopHub.shared.macReportedLocked = false
        }
        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()
        statusMessage = message
        if voiceSessionDesired {
            scheduleVoiceReconnectIfNeeded(delay: 0.9)
            return
        }
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.routeRecoveryWorkItem?.cancel()
            self.routeRecoveryWorkItem = nil
            self.pendingReactivateSession = false
            self.pendingStartupBuffers.removeAll(keepingCapacity: false)
            self.engineGeneration &+= 1
            self.inFlightDownlinkBuffers = 0
            self.initialAudioSetupDone = false
            self.engineConfigDirty = true
            self.installedRouteSignature = ""
            self.appliedCategoryMode = nil
            self.appliedCategoryOptsRaw = 0
            self.preferredInputRetryCount = 0
            self.playerNode.stop()
            self.audioEngine.inputNode.removeTap(onBus: 0)
            if self.audioEngine.isRunning { self.audioEngine.stop() }
            let snap = self.currentLockedSession()
            if !snap.connected && !snap.connecting {
                let session = AVAudioSession.sharedInstance()
                try? session.setPreferredInput(nil)
                try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        }
    }
}

// MARK: - Phone Main UI (Setup Card + Spatial Obsidian Glass Pure-Black OLED Trackpad & Same-Spot Pocket Lock)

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
    @ObservedObject private var hub = SharedVoiceDesktopHub.shared
    @ObservedObject private var voice = SharedVoiceDesktopHub.shared.voice
    @ObservedObject private var video = SharedVoiceDesktopHub.shared.video
    @ObservedObject private var vnc = SharedVoiceDesktopHub.shared.vnc
    @StateObject private var updater = IOSGitHubUpdater()

    @State private var codeText: String = UserDefaults.standard.string(forKey: "saved_voice_code") ?? ""
    @State private var rememberedSecret: String = ""
    @State private var macPassText: String = ""
    @State private var rememberMacPass: Bool = true
    @State private var loadedVaultOnce = false
    @State private var showUserEditor = false
    @State private var manualBlackoutPad = false
    @State private var dismissStatusCard = false
    @State private var pocketLocked = false
    @State private var glidePos: CGPoint?

    private var isWorkspaceActive: Bool {
        voice.connected || video.connected || vnc.connected
    }

    private var hasDesktopFrame: Bool {
        video.hasFirstFrame || vnc.hasFirstFrame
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
                            updater.openOneTapUpdate()
                        }) {
                            Text("⬆️ 发现新版本 v\(updater.latestVersion) · 点击用 SideStore 覆盖更新（免卸载）")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Color.cyan.opacity(0.86))
                                .cornerRadius(10)
                        }
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("🕶️ ARMux")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundColor(.white)
                        Text("v\(IOSGitHubUpdater.displayVersion)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.45))
                        Spacer()
                        Button(action: { showUserEditor.toggle() }) {
                            Text("⚙️")
                                .font(.system(size: 19))
                        }
                    }

                    TextField("连接码", text: $codeText)
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .cornerRadius(12)
                        .foregroundColor(.white)
                        .onChange(of: codeText) { newVal in
                            if let parsed = IOSVoiceCodeParser.parse(newVal) {
                                let condensed = IOSVoiceCodeParser.cleanShortCode(newVal)
                                if condensed != newVal && newVal.lowercased().hasPrefix("phudvoice://") {
                                    codeText = condensed
                                }
                                if !rememberedSecret.isEmpty && parsed.secret.uppercased() != rememberedSecret.uppercased() {
                                    macPassText = ""
                                }
                            }
                        }

                    if showUserEditor {
                        Button(action: { updater.check(safeEdition: true, userInitiated: true) }) {
                            Text("🔄 检查 GitHub 更新 (当前 v\(IOSGitHubUpdater.displayVersion))")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.cyan)
                        }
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
                                Text("🌐 打开 GitHub Releases 发布页")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.white.opacity(0.75))
                            }
                        }
                    }

                    SecureField("电脑开机密码（未锁屏可留空）", text: $macPassText)
                        .font(.system(size: 14.5, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .padding(13)
                        .background(Color.black.opacity(0.5))
                        .cornerRadius(12)
                        .foregroundColor(.white)

                    HStack(spacing: 8) {
                        Button(action: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            rememberMacPass.toggle()
                            if let parsed = IOSVoiceCodeParser.parse(codeText) {
                                IOSMacPasswordVault.savePairing(
                                    shortCode: IOSVoiceCodeParser.cleanShortCode(codeText),
                                    secret: parsed.secret,
                                    ips: parsed.hosts,
                                    port: parsed.port,
                                    macUser: voice.macVncUser,
                                    password: macPassText,
                                    remember: rememberMacPass
                                )
                            } else {
                                IOSMacPasswordVault.saveOrClear(password: macPassText, remember: rememberMacPass)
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

                        if !codeText.isEmpty || !macPassText.isEmpty {
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                codeText = ""
                                macPassText = ""
                                rememberedSecret = ""
                                voice.statusMessage = ""
                                vnc.errorMessage = ""
                                IOSMacPasswordVault.clear()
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
                            voice.userDisconnect()
                        } else {
                            dismissStatusCard = false
                            let rawInput = codeText
                            voice.connectAllInOne(
                                rawInput: rawInput,
                                macUser: voice.macVncUser,
                                macPassword: macPassText,
                                rememberPassword: rememberMacPass
                            )
                            let cleaned = IOSVoiceCodeParser.cleanShortCode(rawInput)
                            if cleaned != codeText { codeText = cleaned }
                            if let parsed = IOSVoiceCodeParser.parse(cleaned) {
                                rememberedSecret = parsed.secret
                            }
                        }
                    }) {
                        Text((voice.connecting || video.connecting || vnc.connecting) ? "取消连接" : "一键连接")
                            .font(.system(size: 16, weight: .bold))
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
                    if voice.micPermissionDenied {
                        Button(action: {
                            if let u = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(u)
                            }
                        }) {
                            Text("⚙️ 前往系统设置开启麦克风权限")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.cyan)
                        }
                    }
                }
                .padding(22)
                .background(Color(red: 0.05, green: 0.13, blue: 0.16))
                .cornerRadius(22)
                .padding(.horizontal, 18)
            } else {
                // Active Full-Screen 60fps Hardware H.264 / VNC Desktop OR Spatial Obsidian Pure-Black OLED Trackpad
                ZStack {
                    // Underlying UIView handles zero-copy 60fps AVSampleBufferDisplayLayer + VNC CALayer + Dynamic Cursor Handoff + HID Air-Pointer!
                    // CRITICAL FIX [C1]: showImage depends ONLY on !useBlackoutTrackpad so Frame 1 IDR NEVER races SwiftUI's hasDesktopFrame update!
                    DesktopCanvasRepresentable(
                        hub: hub,
                        video: video,
                        vnc: vnc,
                        fillFullScreen: false,
                        showImage: !useBlackoutTrackpad,
                        enableHIDInput: true
                    )
                    .ignoresSafeArea()

                    // Native UIKit Multi-Touch Trackpad: 1-finger move/tap, double-tap-hold drag, 2-finger smooth scroll + flick, 2-finger / long-press right-click!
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
                                 ? "眼镜 60 帧满屏桌面 · 手机盲操触控板\n单指移鼠/双击 · 双指滚轮/捏合缩放 · 点 ⌨️ 桌面悬浮键盘"
                                 : "纯黑无背光触控板 · 单指移鼠/双击 · 双指滚轮/捏合缩放\n轻点左键 · 双指点/长按右键 · 连点按住拖拽")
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
                        SpatialCornerBracketsShape(length: 18, radius: 8)
                            .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.18), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .padding(.horizontal, 18)
                            .padding(.top, 58)
                            .padding(.bottom, 82)
                            .allowsHitTesting(false)

                        if !dismissStatusCard {
                            VStack(spacing: 12) {
                                let macLockedNoPass = (voice.macScreenLocked || hub.macReportedLocked) && !voice.hasEffectiveUnlockPassword
                                Text(macLockedNoPass
                                     ? "🔒 网络重连后电脑已安全自动锁屏"
                                     : (video.permissionNeeded ? "🖥️ 待开启 Mac 60 帧极速投屏权限" : "🟢 全双工 AI 语音与纯黑触控已接通"))
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundColor((video.permissionNeeded || macLockedNoPass) ? .orange : Color(red: 0.43, green: 0.91, blue: 0.72))
                                Text(!voice.feishuStatusMessage.isEmpty
                                     ? voice.feishuStatusMessage
                                     : (macLockedNoPass
                                        ? "输入电脑开机密码即可走本机 127.0.0.1:5900 秒速解锁并继续保持电脑纯黑防窥"
                                        : (video.permissionNeeded
                                           ? "请在 Mac 端 ARMux 点右上角 ⚙️ ->「开启录屏与系统录音权限」，授权后即可直连 60 帧原生桌面"
                                           : "正在自动解锁工位 Mac 桌面或等待画面首帧...\n本页黑色背景已作为远程多指触控板实时生效")))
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
                                            IOSMacPasswordVault.saveOrClear(password: macPassText, remember: rememberMacPass)
                                            if voice.connected {
                                                voice.triggerEncryptedUnlock(overridePassword: macPassText, force: true)
                                            } else if !hub.isAnySessionActive {
                                                voice.connectAllInOne(rawInput: codeText, macUser: voice.macVncUser, macPassword: macPassText, rememberPassword: rememberMacPass)
                                            } else {
                                                let cands = !voice.activeHost.isEmpty ? [voice.activeHost] : hub.fallbackCandidateHosts
                                                vnc.start(hosts: cands, username: voice.macVncUser, password: macPassText)
                                            }
                                        }) {
                                            Text("🔑 解锁")
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 9)
                                                .background(Color.green.opacity(0.88))
                                                .cornerRadius(10)
                                        }
                                    }
                                }
                                Button(action: {
                                    dismissStatusCard = true
                                    manualBlackoutPad = true
                                    hub.phoneManualBlackout = true
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }) {
                                    Text("🕹️ 收起提示 · 纯黑全屏触控")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(Color(red: 0.78, green: 0.83, blue: 0.89))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                        .background(Color.white.opacity(0.08))
                                        .cornerRadius(12)
                                }
                            }
                            .padding(18)
                            .background(Color(red: 0.05, green: 0.11, blue: 0.15).opacity(0.92))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.28), lineWidth: 1)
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
                            Spacer(minLength: 4)

                            if hub.desktopZoomScale > 1.03 {
                                topMiniPill(String(format: "🔍 %.1fx 重置", hub.desktopZoomScale), danger: false) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    hub.setDesktopZoom(scale: 1.0)
                                }
                            }

                            if !hub.externalGlassesConnected {
                                topMiniPill(useBlackoutTrackpad ? "🖥️ 看画面" : "🕹️ 触控板", danger: false) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    manualBlackoutPad.toggle()
                                    hub.phoneManualBlackout = manualBlackoutPad
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }
                            }

                            topMiniPill("✕ 断开", danger: true) {
                                manualBlackoutPad = false
                                pocketLocked = false
                                hub.desktopKeyboardVisible = false
                                hub.setDesktopZoom(scale: 1.0)
                                hub.phoneManualBlackout = false
                                hub.phonePocketLocked = false
                                glidePos = nil
                                voice.userDisconnect()
                                hub.reapplyPhonePowerAndBrightnessPolicy()
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)

                        if video.axPermissionNeeded || !voice.statusMessage.isEmpty {
                            Button(action: {
                                if voice.micPermissionDenied, let u = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(u)
                                }
                            }) {
                                Text(video.axPermissionNeeded
                                     ? "⚠️ 电脑未开启「辅助功能」权限，暂无法触控与唤醒语音"
                                     : voice.statusMessage)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(.orange)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(Color.black.opacity(0.78)))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 6)
                            .allowsHitTesting(voice.micPermissionDenied)
                        }

                        Spacer()

                        // Frosted Obsidian Spatial Dock (5 spacious buttons; rightmost 🔒 揣兜 is fixed 64x46)
                        HStack(spacing: 6) {
                            dockTileButton(
                                icon: voice.muted ? "🔇" : "🎙️",
                                label: voice.muted ? "静音" : "开麦",
                                fg: voice.muted ? Color(red: 0.58, green: 0.64, blue: 0.72) : Color(red: 0.43, green: 0.91, blue: 0.72),
                                bg: voice.muted ? Color.white.opacity(0.04) : Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.13),
                                border: voice.muted ? Color.white.opacity(0.08) : Color(red: 0.20, green: 0.83, blue: 0.60).opacity(0.30)
                            ) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                voice.muted.toggle()
                                if voice.muted {
                                    voice.sendCommand("MUTE_AI_NOW", haptic: false)
                                } else {
                                    voice.sendCommand("UNMUTE_STANDBY", haptic: false)
                                }
                            }

                            Button(action: {
                                voice.wakeAiEnsuringUnmuted()
                            }) {
                                VStack(spacing: 2) {
                                    Text("⌥")
                                        .font(.system(size: 14.5, weight: .bold))
                                    Text("唤醒 AI")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundColor(Color(red: 0.94, green: 0.99, blue: 0.98))
                                .frame(minWidth: 78, maxWidth: .infinity)
                                .frame(height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [
                                                    Color(red: 0.05, green: 0.65, blue: 0.91).opacity(0.36),
                                                    Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.36)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.50), lineWidth: 1)
                                )
                                .shadow(color: Color(red: 0.05, green: 0.65, blue: 0.91).opacity(0.20), radius: 8)
                            }
                            .buttonStyle(.plain)

                            dockTileButton(
                                icon: "⏹",
                                label: "打断",
                                fg: Color(red: 0.80, green: 0.84, blue: 0.88),
                                bg: Color.white.opacity(0.04),
                                border: Color.white.opacity(0.07)
                            ) {
                                voice.interruptAndDismissSkydive()
                            }

                            dockTileButton(
                                icon: "⌨️",
                                label: hub.desktopKeyboardVisible ? "收键盘" : "键盘",
                                fg: hub.desktopKeyboardVisible ? Color(red: 0.43, green: 0.91, blue: 0.72) : Color(red: 0.80, green: 0.84, blue: 0.88),
                                bg: hub.desktopKeyboardVisible ? Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.18) : Color.white.opacity(0.04),
                                border: hub.desktopKeyboardVisible ? Color(red: 0.20, green: 0.83, blue: 0.60).opacity(0.36) : Color.white.opacity(0.07)
                            ) {
                                hub.toggleDesktopKeyboard()
                            }

                            // Fixed Bottom-Right Pocket Lock Target (64x46 — matches 🔓 解锁 1:1!)
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                glidePos = nil
                                pocketLocked = true
                                hub.phonePocketLocked = true
                                hub.reapplyPhonePowerAndBrightnessPolicy()
                            }) {
                                VStack(spacing: 2) {
                                    Text("🔒")
                                        .font(.system(size: 13.5))
                                    Text("揣兜")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundColor(Color(red: 0.99, green: 0.90, blue: 0.54))
                                .frame(width: 64, height: 46)
                                .background(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .fill(Color(red: 0.96, green: 0.62, blue: 0.04).opacity(0.13))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                                        .stroke(Color(red: 0.98, green: 0.75, blue: 0.14).opacity(0.44), lineWidth: 1.2)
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
                                            Color(red: 0.07, green: 0.12, blue: 0.15).opacity(0.88),
                                            Color(red: 0.04, green: 0.06, blue: 0.09).opacity(0.94)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.white.opacity(0.09), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.7), radius: 14, x: 0, y: 8)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                }
            }

            if pocketLocked {
                ZStack {
                    // Pure #000000 OLED absorber: blocks all stray pocket finger touches while STILL allowing external Bluetooth HID ring/air-mouse!
                    PocketLockAbsorberRepresentable()
                        .ignoresSafeArea()

                    Circle()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                        .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.18))
                        .frame(width: 184, height: 184)
                        .contentShape(Circle())
                        .overlay(
                            VStack(spacing: 6) {
                                Text("🌑")
                                    .font(.system(size: 20))
                                    .opacity(0.34)
                                Text("揣兜防误触已锁定")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.24))
                                Text(hub.externalGlassesConnected
                                     ? "手机触屏已锁 · 蓝牙指环/飞鼠仍可操控\n全屏任意位置：双击唤醒 AI · 三击打断静音"
                                     : "触控板已冻结不乱动鼠标\n全屏任意位置：双击唤醒 AI · 三击打断静音")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.17))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                            }
                            .padding(14)
                        )
                        .allowsHitTesting(false)

                    // Bottom-Right EXACT SAME SPOT Unlock Pill (identical 64x46 + 8/7 + 12/8 insets as 🔒 揣兜!)
                    VStack(spacing: 0) {
                        Spacer()
                        HStack(spacing: 6) {
                            Spacer()
                            Button(action: {
                                unlockPocketMode()
                            }) {
                                VStack(spacing: 2) {
                                    Text("🔓")
                                        .font(.system(size: 13.5))
                                    Text("解锁")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72).opacity(0.76))
                                .frame(width: 64, height: 46)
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
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if !loadedVaultOnce {
                loadedVaultOnce = true
                let prof = IOSMacPasswordVault.loadProfile()
                rememberMacPass = prof.rememberEnabled
                macPassText = prof.rememberEnabled ? prof.macPassword : ""
                if !prof.shortCode.isEmpty {
                    codeText = prof.shortCode
                    rememberedSecret = prof.secret
                } else if !prof.rememberEnabled {
                    codeText = ""
                } else if let parsed = IOSVoiceCodeParser.parse(codeText) {
                    rememberedSecret = parsed.secret
                }
                if !prof.macUser.isEmpty {
                    voice.macVncUser = prof.macUser
                }
            }
            if !codeText.isEmpty {
                let cleaned = IOSVoiceCodeParser.cleanShortCode(codeText)
                if cleaned != codeText {
                    codeText = cleaned
                }
            }
            updater.check(safeEdition: true)
            ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
            if !hub.incomingDeepLink.isEmpty {
                let link = hub.incomingDeepLink
                hub.incomingDeepLink = ""
                let cleaned = IOSVoiceCodeParser.cleanShortCode(link)
                if let parsed = IOSVoiceCodeParser.parse(link), !rememberedSecret.isEmpty, parsed.secret.uppercased() != rememberedSecret.uppercased() {
                    macPassText = ""
                }
                codeText = cleaned
                voice.connectAllInOne(
                    rawInput: link,
                    macUser: voice.macVncUser,
                    macPassword: macPassText,
                    rememberPassword: rememberMacPass
                )
            }
        }
        .onChange(of: voice.discoveredCodeUpdate) { updated in
            if !updated.isEmpty && updated != codeText {
                codeText = updated
                if rememberMacPass {
                    UserDefaults.standard.set(updated, forKey: "saved_voice_code")
                }
            }
        }
        .onChange(of: hub.externalGlassesConnected) { _ in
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
                manualBlackoutPad = false
                hub.desktopKeyboardVisible = false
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
            if let parsed = IOSVoiceCodeParser.parse(link), !rememberedSecret.isEmpty, parsed.secret.uppercased() != rememberedSecret.uppercased() {
                macPassText = ""
            }
            codeText = IOSVoiceCodeParser.cleanShortCode(link)
            voice.connectAllInOne(
                rawInput: link,
                macUser: voice.macVncUser,
                macPassword: macPassText,
                rememberPassword: rememberMacPass
            )
        }
    }

    private func unlockPocketMode() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pocketLocked = false
        hub.phonePocketLocked = false
        hub.reapplyPhonePowerAndBrightnessPolicy()
    }

    private func topMiniPill(_ label: String, danger: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(danger ? Color(red: 0.99, green: 0.65, blue: 0.65) : Color(red: 0.58, green: 0.64, blue: 0.72))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(red: 0.08, green: 0.12, blue: 0.16).opacity(0.80))
                )
                .overlay(
                    Capsule()
                        .stroke(
                            danger
                                ? Color(red: 0.97, green: 0.44, blue: 0.44).opacity(0.24)
                                : Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.18),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func dockTileButton(
        icon: String,
        label: String,
        fg: Color,
        bg: Color,
        border: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(icon)
                    .font(.system(size: 13.5))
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
