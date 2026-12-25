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

// MARK: - PocketHUD-Voice iOS v1.7.3 All-in-One (60fps Hardware H.264 + Instant 127.0.0.1 SideStore OTA + Spatial Obsidian HUD)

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
        videoLayer.preventsDisplaySleepDuringVideoPlayback = true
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

        syncContentsScale()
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
    }

    override func layoutSubviews() {
        let wasEmpty = (videoLayer.frame.width <= 1 || videoLayer.frame.height <= 1)
        super.layoutSubviews()
        syncContentsScale()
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

        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] chunk, _, isComplete, err in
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
    let symbolName: String?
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
                ("flip", rightAligned ? "arrow.down.left" : "arrow.down.right", rightAligned ? "左角" : "右角", 1.15, false, false, .switchCorner),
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
            let cur = hub.hudCursorNorm

            if hub.desktopKeyboardVisible {
                let panel = DesktopCornerKeyboardSpec.panelNormRect(rightAligned: hub.keyboardRightAligned)
                let keys = DesktopCornerKeyboardSpec.buildKeys(rightAligned: hub.keyboardRightAligned, shifted: hub.keyboardShifted)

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
                        let hovered = key.normRect.contains(cur)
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
                // Subtle corner keyboard launcher pill in bottom-right of desktop (can be clicked by cursor OR toggled via phone keyboard button!)
                let pill = DesktopCornerKeyboardSpec.miniToggleRectRight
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
                        HStack(spacing: 10) {
                            Image(systemName: "display")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.orange)
                            Text("请在 Mac 开启「系统屏幕录制」60 帧投屏权限")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.orange)
                        }
                        Text("在电脑端 ARMux 右上角菜单选择「开启录屏与系统录音权限」后即可同网/跨网 60 帧直连")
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
                } else if video.connecting || vnc.connecting || voice.connecting {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            ArmuxBrandIcon(size: 30)
                            Text("ARMux 正在建立 60 帧硬件极速投屏...")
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
                        Text("解锁完成后将立即呈现 60 帧全屏桌面（若未填写开机密码请在手机端补充）")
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

            if !hub.glassesToastText.isEmpty || video.axPermissionNeeded {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: !hub.glassesToastText.isEmpty
                              ? (hub.glassesToastText.contains("静音") ? "mic.slash" : "waveform")
                              : "exclamationmark.triangle")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(!hub.glassesToastText.isEmpty ? hub.glassesToastText : "电脑未开启「辅助功能」权限，暂无法触控与语音唤醒")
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

// MARK: - Instant Zero-Stall 127.0.0.1 SideStore OTA & Multi-Source Release Checker (v1.7.3)

private final class IpaDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Int) -> Void
    private let onComplete: (Data?, Int, Error?) -> Void
    private let lock = NSLock()
    private var capturedData: Data?
    private var capturedStatus: Int = 0
    private var finished = false

    init(
        onProgress: @escaping (Int) -> Void,
        onComplete: @escaping (Data?, Int, Error?) -> Void
    ) {
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let denom = totalBytesExpectedToWrite > 400_000 ? Double(totalBytesExpectedToWrite) : 1_500_000.0
        let pct = Int(min(99, max(1, (Double(totalBytesWritten) * 100.0 / denom).rounded())))
        onProgress(pct)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let d = (status == 200) ? (try? Data(contentsOf: location)) : nil
        lock.lock()
        capturedStatus = status
        capturedData = d
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let d = capturedData
        let st = capturedStatus != 0 ? capturedStatus : ((task.response as? HTTPURLResponse)?.statusCode ?? 0)
        capturedData = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        onComplete(d, st, error)
    }
}

final class IOSGitHubUpdater: ObservableObject {
    static let currentVersion: String = {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v
        }
        return "1.7.3"
    }()
    static let displayVersion: String = {
        return currentVersion
    }()

    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var ipaDownloadUrl = ""
    @Published var releaseUrl = "https://github.com/xinna2001/armux/releases"
    @Published var manualCheckFeedback = ""
    @Published var isDownloadingUpdate = false
    @Published var downloadProgressText = ""
    @Published var cachedLocalIpaUrl: URL? = nil

    private let updaterLock = NSLock()
    private var expectedSha256: String = ""
    private var discoveredMacIpaUrl: String = ""
    private var cachedLocalIpaVersion: String = ""
    private var localOtaListenFd: Int32 = -1
    private var localOtaShutdownWork: DispatchWorkItem?
    private var localOtaBgTask: UIBackgroundTaskIdentifier = .invalid

    private static func compareSemver(_ a: String, _ b: String) -> Int {
        let baseA = String(a.replacingOccurrences(of: "voice-v", with: "").replacingOccurrences(of: "v", with: "").split(separator: "-").first ?? "")
        let baseB = String(b.replacingOccurrences(of: "voice-v", with: "").replacingOccurrences(of: "v", with: "").split(separator: "-").first ?? "")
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

    private static func extractSha256FromText(_ text: String, version: String? = nil) -> String {
        let patterns: [String]
        if let v = version, !v.isEmpty {
            let esc = NSRegularExpression.escapedPattern(for: v)
            patterns = [
                "([0-9a-fA-F]{64})\\s+ARMux-Safe-\(esc)-ios-arm64\\.ipa",
                "([0-9a-fA-F]{64})\\s+ARMux-Safe-[^\\s<`]+-ios-arm64\\.ipa"
            ]
        } else {
            patterns = [
                "([0-9a-fA-F]{64})\\s+ARMux-Safe-[^\\s<`]+-ios-arm64\\.ipa"
            ]
        }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        for pat in patterns {
            if let rx = try? NSRegularExpression(pattern: pat),
               let m = rx.firstMatch(in: text, options: [], range: full),
               m.numberOfRanges >= 2 {
                return ns.substring(with: m.range(at: 1)).lowercased()
            }
        }
        return ""
    }

    private static func collectCandidateMacIps() -> [String] {
        var ips: [String] = []
        let addIp: (String) -> Void = { raw in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != "127.0.0.1" && !ips.contains(clean) {
                ips.append(clean)
            }
        }
        let activeHost = SharedVoiceDesktopHub.shared.voice.activeHost
        if !activeHost.isEmpty { addIp(activeHost) }
        for h in SharedVoiceDesktopHub.shared.fallbackCandidateHosts { addIp(h) }
        let prof = IOSMacPasswordVault.loadProfile()
        for h in prof.candidateIps { addIp(h) }
        if !prof.secret.isEmpty {
            for h in IOSVoiceCodeParser.savedIps(forSecret: prof.secret) { addIp(h) }
        }
        if let savedCode = UserDefaults.standard.string(forKey: "saved_voice_code"),
           let parsed = IOSVoiceCodeParser.parse(savedCode) {
            for h in parsed.hosts { addIp(h) }
            for h in IOSVoiceCodeParser.savedIps(forSecret: parsed.secret) { addIp(h) }
        }
        return Array(ips.prefix(6))
    }

    private static func isValidIpaData(_ data: Data, expectedSha256: String, requireSha256: Bool = false) -> Bool {
        guard data.count > 400_000 else { return false }
        let magic = [UInt8](data.prefix(4))
        guard magic == [0x50, 0x4B, 0x03, 0x04] else { return false }
        let cleanSha = expectedSha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if requireSha256 && cleanSha.count != 64 {
            return false
        }
        if cleanSha.count == 64 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == cleanSha else { return false }
        }
        return true
    }

    private func applyDiscoveredVersion(
        version rawVer: String,
        officialIpa: String,
        macIpa: String = "",
        htmlPage: String,
        sha256 rawSha: String,
        userInitiated: Bool
    ) {
        let ver = rawVer
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "voice-v", with: "")
            .replacingOccurrences(of: "v", with: "")
        guard !ver.isEmpty else { return }
        let cleanSha = rawSha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validSha = (cleanSha.count == 64 && cleanSha.allSatisfy({ $0.isHexDigit })) ? cleanSha : ""
        let resolvedOfficial = !officialIpa.isEmpty
            ? officialIpa
            : "https://github.com/xinna2001/armux/releases/download/voice-v\(ver)/ARMux-Safe-\(ver)-ios-arm64.ipa"
        let resolvedPage = !htmlPage.isEmpty
            ? htmlPage
            : "https://github.com/xinna2001/armux/releases/tag/voice-v\(ver)"

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !self.latestVersion.isEmpty {
                let cmp = Self.compareSemver(ver, self.latestVersion)
                if cmp < 0 {
                    return
                }
                if cmp == 0 {
                    self.updaterLock.lock()
                    if !validSha.isEmpty { self.expectedSha256 = validSha }
                    if !macIpa.isEmpty { self.discoveredMacIpaUrl = macIpa }
                    let curSha = self.expectedSha256
                    self.updaterLock.unlock()
                    if !officialIpa.isEmpty { self.ipaDownloadUrl = officialIpa }
                    if !htmlPage.isEmpty { self.releaseUrl = htmlPage }
                    self.refreshCachedIpaOnDiskIfValid(version: ver, expectedSha: curSha)
                    if userInitiated {
                        let newer = Self.compareSemver(ver, Self.currentVersion) > 0
                        self.manualCheckFeedback = newer
                            ? "发现新版本 v\(ver)！点击上方横幅即可用 SideStore 极速覆盖安装（免卸载）"
                            : "当前已是最新版本 v\(Self.currentVersion)"
                    }
                    return
                }
            }

            self.updaterLock.lock()
            self.expectedSha256 = validSha
            self.discoveredMacIpaUrl = macIpa
            self.updaterLock.unlock()

            let newer = Self.compareSemver(ver, Self.currentVersion) > 0
            self.hasUpdate = newer
            self.latestVersion = ver
            self.ipaDownloadUrl = resolvedOfficial
            self.releaseUrl = resolvedPage
            self.refreshCachedIpaOnDiskIfValid(version: ver, expectedSha: validSha)
            if userInitiated {
                self.manualCheckFeedback = newer
                    ? "发现新版本 v\(ver)！点击上方横幅即可用 SideStore 极速覆盖安装（免卸载）"
                    : "当前已是最新版本 v\(Self.currentVersion)"
            }
        }
    }

    private func refreshCachedIpaOnDiskIfValid(version: String, expectedSha: String) {
        let candidateFile = FileManager.default.temporaryDirectory.appendingPathComponent("ARMux-Safe-\(version)-ios-arm64.ipa")
        if let d = try? Data(contentsOf: candidateFile),
           Self.isValidIpaData(d, expectedSha256: expectedSha) {
            cachedLocalIpaVersion = version
            cachedLocalIpaUrl = candidateFile
        } else if cachedLocalIpaVersion != version {
            cachedLocalIpaUrl = nil
        }
    }

    func check(safeEdition: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            manualCheckFeedback = "正在检查最新版本..."
        }
        let stateLock = NSLock()
        var foundAny = false
        let markFound = {
            stateLock.lock()
            foundAny = true
            stateLock.unlock()
        }

        // Source 1 (Fastest ~2ms offline-capable): Probe paired/saved Mac IPs at http://<ip>:48021/ota/latest.json
        let macIps = Self.collectCandidateMacIps()
        for ip in macIps {
            guard let u = URL(string: "http://\(ip):48021/ota/latest.json") else { continue }
            var mReq = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.8)
            mReq.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: mReq) { [weak self] data, resp, _ in
                guard let self = self,
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let d = data,
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let rawVer = obj["version"] as? String else { return }
                let ver = rawVer
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "voice-v", with: "")
                    .replacingOccurrences(of: "v", with: "")
                guard !ver.isEmpty else { return }
                let sha = (obj["sha256"] as? String) ?? ""
                let rawPath = (obj["ipa_path"] as? String) ?? "/ota/ARMux-Safe-\(ver)-ios-arm64.ipa"
                let macIpa: String
                if rawPath.hasPrefix("http://") || rawPath.hasPrefix("https://") {
                    macIpa = rawPath
                } else if rawPath.hasPrefix("/") {
                    macIpa = "http://\(ip):48021\(rawPath)"
                } else {
                    macIpa = "http://\(ip):48021/\(rawPath)"
                }
                markFound()
                self.applyDiscoveredVersion(
                    version: ver,
                    officialIpa: "https://github.com/xinna2001/armux/releases/download/voice-v\(ver)/ARMux-Safe-\(ver)-ios-arm64.ipa",
                    macIpa: macIpa,
                    htmlPage: "https://github.com/xinna2001/armux/releases/tag/voice-v\(ver)",
                    sha256: sha,
                    userInitiated: userInitiated
                )
            }.resume()
        }

        // Source 2: Official GitHub Releases JSON API (extracts asset URL + SHA-256 from release body/digest)
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=15") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 || data == nil {
                self.fallbackCheckViaJsDelivrAndWeb(
                    safeEdition: safeEdition,
                    userInitiated: userInitiated,
                    fallbackError: err?.localizedDescription ?? "HTTP \(code)",
                    hasAnyResult: { stateLock.lock(); defer { stateLock.unlock() }; return foundAny },
                    markFound: markFound
                )
                return
            }
            guard let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
                self.fallbackCheckViaJsDelivrAndWeb(
                    safeEdition: safeEdition,
                    userInitiated: userInitiated,
                    fallbackError: "响应解析失败",
                    hasAnyResult: { stateLock.lock(); defer { stateLock.unlock() }; return foundAny },
                    markFound: markFound
                )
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
                let bodyText = (item["body"] as? String) ?? ""
                var sha = Self.extractSha256FromText(bodyText, version: ver)
                var foundIpa = ""
                if let assets = item["assets"] as? [[String: Any]] {
                    for asset in assets {
                        let aname = (asset["name"] as? String) ?? ""
                        if aname.hasSuffix("-ios-arm64.ipa") {
                            foundIpa = (asset["browser_download_url"] as? String) ?? ""
                            if sha.isEmpty, let dig = asset["digest"] as? String, dig.lowercased().hasPrefix("sha256:") {
                                let cand = String(dig.dropFirst("sha256:".count)).lowercased()
                                if cand.count == 64 { sha = cand }
                            }
                            break
                        }
                    }
                }
                markFound()
                self.applyDiscoveredVersion(
                    version: ver,
                    officialIpa: foundIpa,
                    htmlPage: htmlUrl,
                    sha256: sha,
                    userInitiated: userInitiated
                )
                return
            }
            self.fallbackCheckViaJsDelivrAndWeb(
                safeEdition: safeEdition,
                userInitiated: userInitiated,
                fallbackError: "未找到发布标签",
                hasAnyResult: { stateLock.lock(); defer { stateLock.unlock() }; return foundAny },
                markFound: markFound
            )
        }.resume()
    }

    /// Source 3: China-reachable jsDelivr CDN tag index (`oice-v...` / `voice-v...`) + GitHub Releases HTML fallback
    private func fallbackCheckViaJsDelivrAndWeb(
        safeEdition: Bool,
        userInitiated: Bool,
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
                let rxFull = try? NSRegularExpression(pattern: #"voice-v(\d+\.\d+\.\d+)"#)
                let rxStripped = try? NSRegularExpression(pattern: #"^oice-v(\d+\.\d+\.\d+)$"#)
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
                    } else if let first = trimmed.first, first.isNumber {
                        extracted = trimmed
                    }
                    if !extracted.isEmpty && (bestVer.isEmpty || Self.compareSemver(extracted, bestVer) > 0) {
                        bestVer = extracted
                    }
                }
                if !bestVer.isEmpty {
                    let tag = safeEdition ? "voice-v\(bestVer)" : "v\(bestVer)"
                    markFound()
                    self.applyDiscoveredVersion(
                        version: bestVer,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/\(tag)/ARMux-Safe-\(bestVer)-ios-arm64.ipa",
                        htmlPage: "https://github.com/xinna2001/armux/releases/tag/\(tag)",
                        sha256: "",
                        userInitiated: userInitiated
                    )
                }
            }.resume()
        }

        if let webUrl = URL(string: "https://github.com/xinna2001/armux/releases") {
            fbGroup.enter()
            var webReq = URLRequest(url: webUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6.0)
            webReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: webReq) { [weak self] data, _, _ in
                defer { fbGroup.leave() }
                guard let self = self,
                      let d = data,
                      let html = String(data: d, encoding: .utf8),
                      let rx = try? NSRegularExpression(pattern: #"voice-v(\d+\.\d+\.\d+)"#) else { return }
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
                    let sha = Self.extractSha256FromText(html, version: bestVer)
                    markFound()
                    self.applyDiscoveredVersion(
                        version: bestVer,
                        officialIpa: "https://github.com/xinna2001/armux/releases/download/\(tag)/ARMux-Safe-\(bestVer)-ios-arm64.ipa",
                        htmlPage: "https://github.com/xinna2001/armux/releases/tag/\(tag)",
                        sha256: sha,
                        userInitiated: userInitiated
                    )
                }
            }.resume()
        }

        fbGroup.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if userInitiated && !hasAnyResult() {
                self.manualCheckFeedback = "检查受限（\(fallbackError)），可点下方打开 GitHub 发布页直接下载覆盖安装"
            }
        }
    }

    func openOneTapUpdate() {
        guard !isDownloadingUpdate else { return }
        let ver = latestVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ver.isEmpty else {
            if let u = URL(string: releaseUrl) { UIApplication.shared.open(u) }
            return
        }

        updaterLock.lock()
        let currentSha = expectedSha256
        let knownMacIpa = discoveredMacIpaUrl
        updaterLock.unlock()

        if let existingUrl = cachedLocalIpaUrl,
           cachedLocalIpaVersion == ver,
           let existingData = try? Data(contentsOf: existingUrl),
           Self.isValidIpaData(existingData, expectedSha256: currentSha) {
            launchSideStoreViaLocalLoopback(ipaData: existingData, version: ver, localFileUrl: existingUrl)
            return
        }

        isDownloadingUpdate = true
        downloadProgressText = "正在拉取 v\(ver) 更新包 0%..."

        let officialUrlStr = !ipaDownloadUrl.isEmpty
            ? ipaDownloadUrl
            : "https://github.com/xinna2001/armux/releases/download/voice-v\(ver)/ARMux-Safe-\(ver)-ios-arm64.ipa"

        probeFastMacIpaIfNeeded(knownMacIpa: knownMacIpa, version: ver) { [weak self] resolvedMacIpa, probedSha in
            guard let self = self else { return }
            if !probedSha.isEmpty {
                self.updaterLock.lock()
                if self.expectedSha256.isEmpty { self.expectedSha256 = probedSha }
                self.updaterLock.unlock()
            }

            var candidates: [(url: URL, reqTimeout: TimeInterval, resTimeout: TimeInterval, isMirror: Bool)] = []
            if !resolvedMacIpa.isEmpty, let mu = URL(string: resolvedMacIpa) {
                candidates.append((mu, 2.5, 10.0, false))
            }
            if let gu = URL(string: officialUrlStr) {
                candidates.append((gu, 12.0, 45.0, false))
            }
            if let m1 = URL(string: "https://gh-proxy.com/\(officialUrlStr)") {
                candidates.append((m1, 10.0, 45.0, true))
            }
            if let m2 = URL(string: "https://ghproxy.net/\(officialUrlStr)") {
                candidates.append((m2, 10.0, 45.0, true))
            }

            self.downloadFromCandidates(candidates, index: 0, version: ver)
        }
    }

    private func probeFastMacIpaIfNeeded(knownMacIpa: String, version: String, completion: @escaping (String, String) -> Void) {
        if !knownMacIpa.isEmpty {
            completion(knownMacIpa, "")
            return
        }
        let ips = Self.collectCandidateMacIps()
        guard !ips.isEmpty else {
            completion("", "")
            return
        }
        let lock = NSLock()
        var done = false
        var finishedCount = 0
        let finishOnce: (String, String) -> Void = { ipa, sha in
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            done = true
            lock.unlock()
            completion(ipa, sha)
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.95) {
            finishOnce("", "")
        }

        for ip in ips {
            guard let u = URL(string: "http://\(ip):48021/ota/latest.json") else {
                lock.lock()
                finishedCount += 1
                let allFailed = finishedCount >= ips.count
                lock.unlock()
                if allFailed { finishOnce("", "") }
                continue
            }
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.9)
            req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { data, resp, _ in
                if (resp as? HTTPURLResponse)?.statusCode == 200,
                   let d = data,
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let rawVer = obj["version"] as? String {
                    let cleanV = rawVer.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "voice-v", with: "")
                        .replacingOccurrences(of: "v", with: "")
                    if cleanV == version {
                        let sha = ((obj["sha256"] as? String) ?? "").lowercased()
                        let rawPath = (obj["ipa_path"] as? String) ?? "/ota/ARMux-Safe-\(version)-ios-arm64.ipa"
                        let macIpa = rawPath.hasPrefix("http") ? rawPath : "http://\(ip):48021\(rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)")"
                        finishOnce(macIpa, sha)
                        return
                    }
                }
                lock.lock()
                finishedCount += 1
                let allFailed = finishedCount >= ips.count
                lock.unlock()
                if allFailed { finishOnce("", "") }
            }.resume()
        }
    }

    private func fetchAuthenticSha256IfMissing(version: String, completion: @escaping (String) -> Void) {
        updaterLock.lock()
        let cur = expectedSha256
        updaterLock.unlock()
        if cur.count == 64 {
            completion(cur)
            return
        }
        guard let tagUrl = URL(string: "https://github.com/xinna2001/armux/releases/tag/voice-v\(version)") else {
            completion("")
            return
        }
        var req = URLRequest(url: tagUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let d = data,
                  let html = String(data: d, encoding: .utf8) else {
                completion("")
                return
            }
            let sha = Self.extractSha256FromText(html, version: version)
            if sha.count == 64 {
                self?.updaterLock.lock()
                self?.expectedSha256 = sha
                self?.updaterLock.unlock()
            }
            completion(sha)
        }.resume()
    }

    private func downloadFromCandidates(
        _ candidates: [(url: URL, reqTimeout: TimeInterval, resTimeout: TimeInterval, isMirror: Bool)],
        index: Int,
        version: String
    ) {
        guard index < candidates.count else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.isDownloadingUpdate = false
                self.downloadProgressText = ""
                self.manualCheckFeedback = "当前网络未能拉取安装包，请开启代理或飞连后重试"
                if let u = URL(string: self.releaseUrl) {
                    UIApplication.shared.open(u)
                }
            }
            return
        }

        let cand = candidates[index]
        let startAttempt: (String) -> Void = { [weak self] activeSha in
            guard let self = self else { return }
            if cand.isMirror && activeSha.count != 64 {
                self.downloadFromCandidates(candidates, index: index + 1, version: version)
                return
            }
            let delegate = IpaDownloadSessionDelegate(
                onProgress: { [weak self] pct in
                    DispatchQueue.main.async {
                        self?.downloadProgressText = "正在拉取 v\(version) 更新包 \(pct)%..."
                    }
                },
                onComplete: { [weak self] data, status, _ in
                    guard let self = self else { return }
                    self.updaterLock.lock()
                    let latestSha = !self.expectedSha256.isEmpty ? self.expectedSha256 : activeSha
                    self.updaterLock.unlock()

                    if status == 200,
                       let validData = data,
                       Self.isValidIpaData(validData, expectedSha256: latestSha, requireSha256: cand.isMirror) {
                        let dstUrl = FileManager.default.temporaryDirectory.appendingPathComponent("ARMux-Safe-\(version)-ios-arm64.ipa")
                        do {
                            try validData.write(to: dstUrl, options: [.atomic])
                            DispatchQueue.main.async {
                                self.cachedLocalIpaVersion = version
                                self.cachedLocalIpaUrl = dstUrl
                                self.isDownloadingUpdate = false
                                self.downloadProgressText = ""
                                self.launchSideStoreViaLocalLoopback(ipaData: validData, version: version, localFileUrl: dstUrl)
                            }
                            return
                        } catch {
                            // Fall through to next candidate or direct local memory loopback
                            DispatchQueue.main.async {
                                self.isDownloadingUpdate = false
                                self.downloadProgressText = ""
                                self.launchSideStoreViaLocalLoopback(ipaData: validData, version: version, localFileUrl: nil)
                            }
                            return
                        }
                    }
                    self.downloadFromCandidates(candidates, index: index + 1, version: version)
                }
            )
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = cand.reqTimeout
            cfg.timeoutIntervalForResource = cand.resTimeout
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            var req = URLRequest(url: cand.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: cand.reqTimeout)
            req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            session.downloadTask(with: req).resume()
        }

        if cand.isMirror {
            fetchAuthenticSha256IfMissing(version: version, completion: startAttempt)
        } else {
            updaterLock.lock()
            let curSha = expectedSha256
            updaterLock.unlock()
            startAttempt(curSha)
        }
    }

    private func stopLocalOtaServerLocked() {
        localOtaShutdownWork?.cancel()
        localOtaShutdownWork = nil
        if localOtaListenFd >= 0 {
            let fd = localOtaListenFd
            localOtaListenFd = -1
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if localOtaBgTask != .invalid {
            let task = localOtaBgTask
            localOtaBgTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// Starts a 127.0.0.1:<ephemeralPort> POSIX HTTP server inside a 28s background task so SideStore downloads the verified IPA
    /// over pure kernel loopback at 0ms even after SideStore's WireGuard VPN kicks off external proxies/Feilian!
    private func startLocalLoopbackHttpServer(ipaData: Data, version: String) -> UInt16? {
        updaterLock.lock()
        stopLocalOtaServerLocked()

        let listenFd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listenFd >= 0 else {
            updaterLock.unlock()
            return nil
        }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(listenFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(0).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)

        let bindRc = withUnsafePointer(to: &addr) { aptr in
            aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(listenFd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0, Darwin.listen(listenFd, 8) == 0 else {
            Darwin.close(listenFd)
            updaterLock.unlock()
            return nil
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRc = withUnsafeMutablePointer(to: &boundAddr) { aptr in
            aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(listenFd, saPtr, &boundLen)
            }
        }
        let actualPort = UInt16(bigEndian: boundAddr.sin_port)
        guard nameRc == 0, actualPort > 0 else {
            Darwin.close(listenFd)
            updaterLock.unlock()
            return nil
        }

        let bgId = UIApplication.shared.beginBackgroundTask(withName: "ARMuxSideStoreLocalOTA") { [weak self] in
            guard let self = self else { return }
            self.updaterLock.lock()
            self.stopLocalOtaServerLocked()
            self.updaterLock.unlock()
        }
        localOtaListenFd = listenFd
        localOtaBgTask = bgId

        let shutdownWork = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.updaterLock.lock()
            if self.localOtaListenFd == listenFd {
                self.stopLocalOtaServerLocked()
            }
            self.updaterLock.unlock()
        }
        localOtaShutdownWork = shutdownWork
        updaterLock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + 28.0, execute: shutdownWork)

        let expectedPath = "/ARMux-Safe-\(version)-ios-arm64.ipa"
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                var peer = sockaddr_in()
                var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFd = withUnsafeMutablePointer(to: &peer) { pptr in
                    pptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.accept(listenFd, saPtr, &plen)
                    }
                }
                if clientFd < 0 {
                    if errno == EINTR { continue }
                    break
                }
                DispatchQueue.global(qos: .userInteractive).async {
                    Self.serveLocalOtaClient(clientFd: clientFd, ipaData: ipaData, expectedPath: expectedPath)
                }
            }
        }
        return actualPort
    }

    private static func serveLocalOtaClient(clientFd: Int32, ipaData: Data, expectedPath: String) {
        defer { Darwin.close(clientFd) }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var rcvTv = timeval(tv_sec: 4, tv_usec: 0)
        _ = Darwin.setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &rcvTv, socklen_t(MemoryLayout<timeval>.size))
        var sndTv = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, socklen_t(MemoryLayout<timeval>.size))

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while reqData.count < 16384 {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(clientFd, base, 4096, 0)
            }
            if n <= 0 { break }
            reqData.append(contentsOf: buf[0..<n])
            if reqData.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) != nil {
                break
            }
        }
        guard !reqData.isEmpty,
              let reqStr = String(data: reqData, encoding: .utf8) ?? String(data: reqData, encoding: .isoLatin1),
              let firstLine = reqStr.split(whereSeparator: \.isNewline).first else {
            return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = parts[0].uppercased()
        let rawTarget = String(parts[1])
        let cleanPath = String(rawTarget.split(separator: "?").first ?? "")

        guard (method == "GET" || method == "HEAD"),
              (cleanPath == expectedPath || cleanPath.hasSuffix(".ipa")) else {
            let notFound = Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            _ = Self.writeAll(fd: clientFd, bytes: notFound)
            return
        }

        let header =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: application/octet-stream\r\n" +
            "Content-Length: \(ipaData.count)\r\n" +
            "Connection: close\r\n\r\n"
        guard Self.writeAll(fd: clientFd, bytes: Array(header.utf8)) else { return }
        if method == "GET" {
            _ = ipaData.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                var sent = 0
                while sent < ipaData.count {
                    let chunk = min(131072, ipaData.count - sent)
                    let w = Darwin.send(clientFd, base.advanced(by: sent), chunk, 0)
                    if w <= 0 {
                        if w < 0 && errno == EINTR { continue }
                        return false
                    }
                    sent += w
                }
                return true
            }
        }
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }
            var sent = 0
            while sent < buf.count {
                let w = Darwin.send(fd, base.advanced(by: sent), buf.count - sent, 0)
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    return false
                }
                sent += w
            }
            return true
        }
    }

    private func launchSideStoreViaLocalLoopback(ipaData: Data, version: String, localFileUrl: URL?) {
        if let port = startLocalLoopbackHttpServer(ipaData: ipaData, version: version) {
            let loopbackUrl = "http://127.0.0.1:\(port)/ARMux-Safe-\(version)-ios-arm64.ipa"
            var comps = URLComponents()
            comps.queryItems = [URLQueryItem(name: "url", value: loopbackUrl)]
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
        }
        if let fileUrl = localFileUrl {
            presentOfflineShareSheet(for: fileUrl)
            return
        }
        if let u = URL(string: releaseUrl) {
            UIApplication.shared.open(u)
        }
    }

    func presentOfflineShareSheet(for localUrl: URL) {
        guard let hostVC = SharedVoiceDesktopHub.shared.phoneHostingController else { return }
        var topVC: UIViewController = hostVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        let activityVC = UIActivityViewController(activityItems: [localUrl], applicationActivities: nil)
        if let pop = activityVC.popoverPresentationController {
            pop.sourceView = topVC.view
            pop.sourceRect = CGRect(x: topVC.view.bounds.midX, y: 80, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        topVC.present(activityVC, animated: true)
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
            feishuStatusMessage = "网络已恢复，正在通过本机 127.0.0.1:5900 自动解锁电脑..."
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
                    self.statusMessage = "未开启麦克风（桌面投屏已继续连接，点此提示可前往系统设置开启）"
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
    @State private var showScreenPermHint = false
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

    private var dualChannelStatusSpec: (dotColor: Color, text: String, tappableScreenHint: Bool) {
        if video.hasFirstFrame {
            let lbl = voice.connected ? "60fps 超清 · 语音" : "60fps 超清"
            return (Color(red: 0.204, green: 0.827, blue: 0.600), lbl, false) // #34D399
        }
        if vnc.hasFirstFrame {
            return (Color(red: 0.984, green: 0.749, blue: 0.141), "兼容画面（待开 Mac 录屏）", true) // #FBBF24
        }
        if voice.connected {
            return (Color(red: 0.220, green: 0.741, blue: 0.973), "语音触控在线 · 等待画面", false) // #38BDF8
        }
        return (Color(red: 0.580, green: 0.639, blue: 0.722), "正在连接桌面", false)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !isWorkspaceActive {
                VStack(spacing: 13) {
                    if updater.hasUpdate {
                        VStack(spacing: 6) {
                            Button(action: {
                                updater.openOneTapUpdate()
                            }) {
                                HStack(spacing: 7) {
                                    if updater.isDownloadingUpdate {
                                        ProgressView()
                                            .tint(.white)
                                            .scaleEffect(0.78)
                                    } else {
                                        Image(systemName: "arrow.up.circle.fill")
                                            .font(.system(size: 13.5, weight: .semibold))
                                    }
                                    Text(updater.isDownloadingUpdate
                                         ? updater.downloadProgressText
                                         : "发现新版本 v\(updater.latestVersion) · 点击用 SideStore 覆盖更新（免卸载）")
                                        .font(.system(size: 12.5, weight: .bold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.05, green: 0.58, blue: 0.82),
                                            Color(red: 0.06, green: 0.68, blue: 0.56)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .cornerRadius(10)
                            }
                            .disabled(updater.isDownloadingUpdate)

                            if let localUrl = updater.cachedLocalIpaUrl {
                                Button(action: {
                                    updater.presentOfflineShareSheet(for: localUrl)
                                }) {
                                    HStack(spacing: 5) {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text("已缓存安装包 · 点此用「系统分享 -> SideStore」离线秒装")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.78)
                                    }
                                    .foregroundColor(Color(red: 0.65, green: 0.95, blue: 0.85))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.055))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(Color.white.opacity(0.10), lineWidth: 1)
                                    )
                                    .cornerRadius(9)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    HStack(alignment: .center, spacing: 8) {
                        ArmuxBrandIcon(size: 24)
                        Text("ARMux")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundColor(.white)
                        Text("v\(IOSGitHubUpdater.displayVersion)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.45))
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
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("检查 GitHub 更新 (当前 v\(IOSGitHubUpdater.displayVersion))")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundColor(.cyan)
                        }
                        .buttonStyle(.plain)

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
                            showScreenPermHint = false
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
                                 ? "眼镜 60 帧满屏桌面 · 手机盲操触控板\n单指移鼠/双击 · 双指滚轮/捏合缩放 · 点下方「键盘」开悬浮键盘"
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
                                HStack(spacing: 7) {
                                    if macLockedNoPass {
                                        SpatialGlyph(kind: .padlockClosed, size: 16, color: .orange)
                                    } else if video.permissionNeeded {
                                        Image(systemName: "display")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(.orange)
                                    } else {
                                        Circle()
                                            .fill(Color(red: 0.204, green: 0.827, blue: 0.600))
                                            .frame(width: 8, height: 8)
                                    }
                                    Text(macLockedNoPass
                                         ? "网络重连后电脑已安全自动锁屏"
                                         : (video.permissionNeeded ? "待开启 Mac 60 帧极速投屏权限" : "全双工 AI 语音与纯黑触控已接通"))
                                        .font(.system(size: 15.5, weight: .bold))
                                        .foregroundColor((video.permissionNeeded || macLockedNoPass) ? .orange : Color(red: 0.43, green: 0.91, blue: 0.72))
                                }
                                Text(!voice.feishuStatusMessage.isEmpty
                                     ? voice.feishuStatusMessage
                                     : (macLockedNoPass
                                        ? "输入电脑开机密码即可走本机 127.0.0.1:5900 秒速解锁并继续保持电脑纯黑防窥"
                                        : (video.permissionNeeded
                                           ? "请在 Mac 端 ARMux 点右上角菜单 ->「开启录屏与系统录音权限」，授权后即可直连 60 帧原生桌面"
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

                            if !hub.externalGlassesConnected {
                                topMiniPill(
                                    icon: useBlackoutTrackpad ? "display" : "viewfinder",
                                    label: useBlackoutTrackpad ? "看画面" : "触控板",
                                    danger: false
                                ) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    manualBlackoutPad.toggle()
                                    hub.phoneManualBlackout = manualBlackoutPad
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }
                            }

                            topMiniPill(icon: "xmark", label: "断开", danger: true) {
                                manualBlackoutPad = false
                                pocketLocked = false
                                showScreenPermHint = false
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

                        if showScreenPermHint && vnc.hasFirstFrame && !video.hasFirstFrame {
                            Button(action: {
                                showScreenPermHint = false
                            }) {
                                HStack(spacing: 5) {
                                    Image(systemName: "display")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("请在 Mac 端 ARMux 菜单开启或重置「系统屏幕录制」权限，授权后自动切换 60fps 超清")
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

                        // Unified 5-Tile Frosted Obsidian Spatial Dock (Subtraction Aesthetics: zero noisy inactive borders!)
                        let silverFg = Color(red: 0.82, green: 0.86, blue: 0.91)
                        let mutedSlate = Color(red: 0.580, green: 0.639, blue: 0.722)
                        let litMint = Color(red: 0.431, green: 0.906, blue: 0.718)
                        let litMintBg = Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.13)
                        let idleTileBg = Color.white.opacity(0.025)

                        HStack(spacing: 6) {
                            dockTileButton(
                                glyph: .mic(muted: voice.muted),
                                label: voice.muted ? "静音" : "开麦",
                                fg: voice.muted ? mutedSlate : litMint,
                                bg: voice.muted ? idleTileBg : litMintBg,
                                border: Color.clear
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
                                .frame(minWidth: 78, maxWidth: .infinity)
                                .frame(height: 46)
                            }
                            .buttonStyle(SpatialHeroDockButtonStyle())

                            dockTileButton(
                                glyph: .interruptStop,
                                label: "打断",
                                fg: Color(red: 0.796, green: 0.835, blue: 0.882),
                                bg: idleTileBg,
                                border: Color.clear
                            ) {
                                voice.interruptAndDismissSkydive()
                            }

                            dockTileButton(
                                glyph: .keyboard,
                                label: hub.desktopKeyboardVisible ? "收键盘" : "键盘",
                                fg: hub.desktopKeyboardVisible ? litMint : silverFg,
                                bg: hub.desktopKeyboardVisible ? litMintBg : idleTileBg,
                                border: Color.clear
                            ) {
                                hub.toggleDesktopKeyboard()
                            }

                            // Fixed Bottom-Right Pocket Lock Target (64x46 — matches unlock target 1:1!)
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                glidePos = nil
                                if hub.desktopKeyboardVisible {
                                    hub.desktopKeyboardVisible = false
                                    hub.keyboardShifted = false
                                }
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
                    // Pure #000000 OLED absorber: blocks all stray pocket finger touches while STILL allowing external Bluetooth HID ring/air-mouse!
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
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            updater.check(safeEdition: true)
        }
        .onChange(of: video.hasFirstFrame) { hasVideo in
            if hasVideo && showScreenPermHint {
                showScreenPermHint = false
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
                showScreenPermHint = false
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
