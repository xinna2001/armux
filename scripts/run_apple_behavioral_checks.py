#!/usr/bin/env python3
"""Compile and execute isolated Swift & C11 behavioral regression checks for ARMux Safe v1.7.4+.

Covers all 6 reviewer counterexamples directly against the real repository source functions:
  1. mkcases + handoff: A->B->A same-subnet capture reuse & rebuild IDR acceptance (`sendSlotEncodeEpoch`),
     congestion width downshift teardown reset (`3456`), old-client write-failure isolation, and OTA HTTP 200/206/404.
  2. pair: URL canonical target roundtrip (`?ips=...&port=49998`, `65534 -> 65535`), transactional Keychain-first
     rollback on write failure, and `KeychainSecretEnvelopeV3` owner-binding isolation.
  3. repro: VNC `beginClose()` in-flight close lease (`destroy` strictly after `phud_rfb_close` returns),
     macOS `performGracefulShutdownAndCleanup()` keeping `LocalPrivacyShield` opaque while screen lock is unconfirmed,
     8/8 floating keyboard zoom/corner/340ms hit-test, and monotonic 2-canvas FPS deduplication (`4`, never `8`).
  4. canvas: 121x active `recoverVideoPresentationIfNeeded` (`0` preview re-injections, `0` IDR requests),
     rejection of late stale-format IDR `(5, 1)` when canvas is at `(5, 2)` across both legacy & iOS 17+ paths,
     and audio hotplug/interruption playback gate.
  5. audio: C11 SPSC `phud_float_ring_mark_handover_cut` + resampler reset (`old-positive=0 new-negative=960`).
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile


def extract_swift_block(src: str, header_pattern: str) -> str:
    """Extract a complete brace-balanced Swift declaration starting at `header_pattern`."""
    match = re.search(header_pattern, src, flags=re.MULTILINE)
    if not match:
        raise ValueError(f"Could not find Swift declaration matching: {header_pattern}")

    start = match.start()
    idx = match.start()
    n = len(src)
    depth = 0
    saw_open = False

    while idx < n:
        ch = src[idx]
        nxt = src[idx + 1] if idx + 1 < n else ""

        # Line comment
        if ch == "/" and nxt == "/":
            nl = src.find("\n", idx + 2)
            if nl < 0:
                break
            idx = nl + 1
            continue

        # Nested block comment
        if ch == "/" and nxt == "*":
            cdepth = 1
            idx += 2
            while idx < n and cdepth > 0:
                if src[idx : idx + 2] == "/*":
                    cdepth += 1
                    idx += 2
                elif src[idx : idx + 2] == "*/":
                    cdepth -= 1
                    idx += 2
                else:
                    idx += 1
            continue

        # Multiline string literal
        if src[idx : idx + 3] == '"""':
            idx += 3
            while idx < n:
                if src[idx] == "\\":
                    idx += 2
                    continue
                if src[idx : idx + 3] == '"""':
                    idx += 3
                    break
                idx += 1
            continue

        # Single-line string literal
        if ch == '"':
            idx += 1
            while idx < n:
                if src[idx] == "\\":
                    idx += 2
                    continue
                if src[idx] == '"':
                    idx += 1
                    break
                idx += 1
            continue

        if ch == "{":
            depth += 1
            saw_open = True
        elif ch == "}":
            depth -= 1
            if saw_open and depth == 0:
                return src[start : idx + 1]
        idx += 1

    raise ValueError(f"Unbalanced braces while extracting: {header_pattern}")


def replace_swift_block(src: str, header_pattern: str, replacement: str) -> str:
    block = extract_swift_block(src, header_pattern)
    if block not in src:
        raise ValueError(f"Extracted block not found verbatim for: {header_pattern}")
    return src.replace(block, replacement, 1)


def build_handoff_and_mkcases_swift(mac_src: str, ipa_path: Path | None, expected_ver: str) -> str:
    tail_marker = '\nif CommandLine.arguments.contains("--self-test")'
    cut = mac_src.find(tail_marker)
    if cut < 0:
        raise ValueError("Could not locate --self-test entrypoint guard in main.swift")
    prefix = mac_src[:cut]
    if "NSApplication.shared" in prefix and "app.run()" in prefix:
        raise ValueError("Unexpected app.run() inside extracted main.swift prefix")

    old_send = "let ok = targetCli.sendAll(pkt)"
    if old_send not in prefix:
        raise ValueError("Could not find targetCli.sendAll(pkt) hook target in main.swift")
    hooked_send = (
        "let ok: Bool\n"
        "            if let f = armuxTestWriteHook { armuxTestWriteHook = nil; f(); ok = false } "
        "else { ok = targetCli.sendAll(pkt) }"
    )
    prefix = prefix.replace(old_send, hooked_send, 1)

    old_candidates = (
        '        let candidates: [URL] = [\n'
        '            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ARMux-Safe-ios-latest.ipa"),\n'
        '            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pockethud-voice/ARMux-Safe-ios-latest.ipa")\n'
        '        ]'
    )
    if old_candidates not in prefix:
        raise ValueError("Could not find OTA IPA candidates list in main.swift")
    prefix = prefix.replace(old_candidates, "        let candidates: [URL] = armuxTestIpaCandidates", 1)

    ipa_literal = json.dumps(str(ipa_path.resolve()) if ipa_path else "")
    ver_literal = json.dumps(expected_ver)
    return (
        prefix
        + f"""

var armuxTestWriteHook: (() -> Void)? = nil
let armuxTestIpaPath = {ipa_literal}
let armuxTestExpectedVer = {ver_literal}
let armuxTestIpaCandidates: [URL] = armuxTestIpaPath.isEmpty ? [] : [URL(fileURLWithPath: armuxTestIpaPath)]

extension IntranetH264DesktopServer {{
    func runMkcasesAndHandoffChecks() throws {{
        MacSessionLockController.testOverrideLockedState = false
        defer {{ MacSessionLockController.testOverrideLockedState = nil }}
        guard runHandoverAndClaritySelfTest() else {{
            fatalError("runHandoverAndClaritySelfTest() returned false")
        }}

        do {{
            var fds = [Int32](repeating: -1, count: 2)
            precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            defer {{
                Darwin.close(fds[0])
                Darwin.close(fds[1])
            }}
            let a = VideoClientConn(fd: fds[0], peerIp: "10.79.241.59")
            let b = VideoClientConn(fd: fds[1], peerIp: "10.79.241.88")

            func attach(_ client: VideoClientConn) {{
                stateLock.lock()
                activeClient = client
                currentOrJustActiveSessionOrigin = client.identity
                currentClientEpoch &+= 1
                currentEncodeEpoch &+= 1
                let encEpoch = currentEncodeEpoch
                sendSlotLock.lock()
                resetSendSlotLocked(for: client, encodeEpoch: encEpoch)
                sendSlotLock.unlock()
                stateLock.unlock()
            }}

            func simulateStreamSetup() {{
                stateLock.lock()
                guard let curActive = activeClient, curActive.isAlive else {{
                    stateLock.unlock()
                    return
                }}
                currentEncodeEpoch &+= 1
                let nextEpoch = currentEncodeEpoch
                sendSlotLock.lock()
                if sendSlotTargetClient === curActive {{
                    sendSlotEncodeEpoch = nextEpoch
                    awaitingFirstKeyframe = true
                    forceNextKeyframe = true
                    pendingVideoFrames.removeAll(keepingCapacity: true)
                    pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
                    pendingVideoBytes = 0
                    droppedReferenceFrame = false
                }}
                sendSlotLock.unlock()
                stateLock.unlock()
            }}

            func assertIdrAccepted(_ label: String) {{
                sendSlotLock.lock()
                isDrainingSendQueue = true
                sendSlotLock.unlock()
                stateLock.lock()
                let enc = currentEncodeEpoch
                let cliEp = currentClientEpoch
                stateLock.unlock()
                enqueueEncodedVideoBundle(Data([1, 2, 3, 4]), isKeyframe: true, frameEpoch: enc)
                sendSlotLock.lock()
                let slot = sendSlotEncodeEpoch
                let count = pendingVideoFrames.count
                let waiting = awaitingFirstKeyframe
                pendingVideoFrames.removeAll(keepingCapacity: true)
                pendingVideoFrameEnqueuedUptime.removeAll(keepingCapacity: true)
                pendingVideoBytes = 0
                sendSlotLock.unlock()
                print(label, "client", cliEp, "encoder", enc, "slot", slot, "keyframes", count, "stillWaiting", waiting)
                precondition(enc == slot && count == 1 && !waiting, "IDR rejected at step: \\(label)")
            }}

            attach(a)
            simulateStreamSetup()
            assertIdrAccepted("A starts")
            attach(b)
            assertIdrAccepted("B reuses capture")
            assertIdrAccepted("B retries")
            simulateStreamSetup()
            assertIdrAccepted("B reconfigures")
            attach(a)
            assertIdrAccepted("A retakes over")
            simulateStreamSetup()
            assertIdrAccepted("A after rebuild")

            didDownshiftWidthForCongestion = true
            teardownCaptureOnCaptureQueue()
            let capWidth = didDownshiftWidthForCongestion ? 1920 : 3456
            print("cap after teardown", capWidth)
            precondition(capWidth == 3456, "Expected cap after teardown == 3456")

            stateLock.lock()
            activeClient = nil
            sendSlotLock.lock()
            isDrainingSendQueue = false
            resetSendSlotLocked(for: nil, encodeEpoch: currentEncodeEpoch)
            sendSlotLock.unlock()
            stateLock.unlock()
        }}

        do {{
            var af = [Int32](repeating: -1, count: 2)
            var bf = [Int32](repeating: -1, count: 2)
            precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &af) == 0)
            precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &bf) == 0)
            defer {{
                Darwin.close(af[1])
                Darwin.close(bf[1])
            }}
            let a = VideoClientConn(fd: af[0])
            let b = VideoClientConn(fd: bf[0])
            stateLock.lock()
            activeClient = a
            currentEncodeEpoch = 1
            sendSlotLock.lock()
            resetSendSlotLocked(for: a, encodeEpoch: 1)
            isDrainingSendQueue = true
            sendSlotLock.unlock()
            stateLock.unlock()

            enqueueEncodedVideoBundle(Data([1]), isKeyframe: true, frameEpoch: 1)
            armuxTestWriteHook = {{ [unowned self] in
                self.stateLock.lock()
                self.activeClient = b
                self.currentEncodeEpoch = 2
                self.sendSlotLock.lock()
                self.resetSendSlotLocked(for: b, encodeEpoch: 2)
                self.sendSlotLock.unlock()
                self.stateLock.unlock()
                self.enqueueControlPacket(Data([2]))
                self.enqueueEncodedVideoBundle(Data([3]), isKeyframe: true, frameEpoch: 2)
            }}
            drainSendQueue()
            var bytes = [UInt8](repeating: 0, count: 2)
            let n = Darwin.recv(bf[1], &bytes, 2, Int32(MSG_DONTWAIT))
            print("matching epochs B output", n, bytes)
            precondition(n == 2 && bytes == [2, 3], "Expected B to receive [2, 3] after A write failure")
        }}

        do {{
            var fds = [Int32](repeating: -1, count: 2)
            precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            defer {{
                Darwin.close(fds[0])
                Darwin.close(fds[1])
            }}
            let c = VideoClientConn(fd: fds[0], peerIp: "10.79.241.99")
            stateLock.lock()
            activeClient = c
            currentEncodeEpoch = 10
            sendSlotLock.lock()
            resetSendSlotLocked(for: c, encodeEpoch: 10)
            isDrainingSendQueue = true
            sendSlotLock.unlock()
            stateLock.unlock()

            enqueueEncodedVideoBundle(Data([9, 9, 9]), isKeyframe: true, frameEpoch: 10)
            sendSlotLock.lock()
            pendingCursorPacket = Data([7, 7])
            let queuedBeforeLock = pendingVideoFrames.count
            sendSlotLock.unlock()
            precondition(queuedBeforeLock == 1, "Expected 1 pre-lock frame queued")

            MacSessionLockController.testOverrideLockedState = true
            let lockSyncMeta = purgeQueuedVideoForScreenLock()
            precondition(lockSyncMeta.encodeEpoch == 11, "Expected lock purge to bump encodeEpoch 10 -> 11")

            enqueueEncodedVideoBundle(Data([8, 8, 8]), isKeyframe: true, frameEpoch: 11)
            sendSlotLock.lock()
            let queuedDuringLock = pendingVideoFrames.count
            let curDuringLock = pendingCursorPacket
            isDrainingSendQueue = false
            sendSlotLock.unlock()
            precondition(queuedDuringLock == 0 && curDuringLock == nil, "Must drop video & cursor packets while Mac is locked")

            let syncPayload = PhdvWireCodec.buildLockSyncPayload(stateByte: 1, lockSeq: lockSyncMeta.seq, encodeEpoch: lockSyncMeta.encodeEpoch)
            precondition(syncPayload.count == 17 && syncPayload[0] == 1, "0x1A LOCK_SYNC payload layout mismatch")
            let vcfg = PhdvWireCodec.buildVideoConfigPayload(
                encW: 1920,
                encH: 1080,
                logicalW: 1440,
                logicalH: 900,
                sps: Data([0x67, 0x42]),
                pps: Data([0x68, 0xCE]),
                encodeEpoch: lockSyncMeta.encodeEpoch
            )
            precondition(vcfg.count == 12 + 4 + 8, "0x02 VIDEO_CONFIG trailing 8-byte encodeEpoch mismatch")

            MacSessionLockController.testOverrideLockedState = false
            sendSlotLock.lock()
            isDrainingSendQueue = true
            sendSlotLock.unlock()
            enqueueEncodedVideoBundle(Data([4, 5, 6]), isKeyframe: true, frameEpoch: 11)
            sendSlotLock.lock()
            let queuedAfterUnlock = pendingVideoFrames.count
            pendingVideoFrames.removeAll()
            pendingVideoFrameEnqueuedUptime.removeAll()
            pendingVideoBytes = 0
            isDrainingSendQueue = false
            resetSendSlotLocked(for: nil, encodeEpoch: currentEncodeEpoch)
            sendSlotLock.unlock()
            stateLock.lock()
            activeClient = nil
            stateLock.unlock()
            print("v1.8.1 Mac lock purge & post-unlock IDR:", queuedBeforeLock, queuedDuringLock, queuedAfterUnlock, lockSyncMeta.encodeEpoch)
            precondition(queuedAfterUnlock == 1, "Post-unlock IDR with bumped encodeEpoch must be accepted")
        }}

        if !armuxTestIpaPath.isEmpty {{
            let ipaURL = URL(fileURLWithPath: armuxTestIpaPath)
            let data = try Data(contentsOf: ipaURL)
            let curName = "ARMux-Safe-\\(armuxTestExpectedVer)-ios-arm64.ipa"
            let sideStoreAliasName = "com.pockethud.voice.ios.ipa"
            let cases: [(String, Bool, String)] = [
                ("latest.json", false, "200 OK"),
                (curName, false, "200 OK"),
                (curName, true, "206 Partial Content"),
                (sideStoreAliasName, false, "200 OK"),
                (sideStoreAliasName, true, "206 Partial Content"),
                ("ARMux-Safe-1.7.3-ios-arm64.ipa", false, "404 Not Found")
            ]
            for (path, isRange, expectedStatus) in cases {{
                var fds = [Int32](repeating: -1, count: 2)
                precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
                let srvFd = fds[0]
                let cliFd = fds[1]
                let firstLine = "GET /ota/" + path + " HTTP/1.1"
                DispatchQueue.global().async {{
                    self.handleOtaHttpRequest(fd: srvFd, firstLine: firstLine, authHex: String(repeating: "1", count: 64))
                }}
                let fh = FileHandle(fileDescriptor: cliFd, closeOnDealloc: true)
                let reqTail = isRange ? "Host: test\\r\\nRange: bytes=0-16383\\r\\n\\r\\n" : "Host: test\\r\\n\\r\\n"
                fh.write(Data(reqTail.utf8))
                let resp = fh.readDataToEndOfFile()
                try fh.close()
                guard let sep = resp.range(of: Data("\\r\\n\\r\\n".utf8)) else {{
                    fatalError("Malformed HTTP response for \\(path)")
                }}
                let statusLine = String(decoding: resp[..<sep.lowerBound], as: UTF8.self).components(separatedBy: "\\r\\n").first ?? ""
                let body = Data(resp[sep.upperBound...])
                let tag = (body == data) ? "match" : (body == data.prefix(16384) ? "range-match" : "")
                print(path, statusLine, body.count, tag)
                precondition(statusLine.contains(expectedStatus), "Unexpected status for \\(path): \\(statusLine)")
                if path == "latest.json" {{
                    let latestStr = String(decoding: body, as: UTF8.self)
                    precondition(latestStr.contains("\\"sidestore_ipa_path\\":\\"/ota/com.pockethud.voice.ios.ipa\\""), "Missing sidestore_ipa_path in /ota/latest.json")
                }} else if (path == curName || path == sideStoreAliasName) && !isRange {{
                    precondition(tag == "match", "Full IPA OTA body mismatch for \\(path)")
                }} else if (path == curName || path == sideStoreAliasName) && isRange {{
                    precondition(tag == "range-match", "Range IPA OTA body mismatch for \\(path)")
                }} else if path.contains("1.7.3") {{
                    precondition(body.isEmpty, "Expected empty body on 404")
                }}
            }}
        }}
    }}
}}

try IntranetH264DesktopServer().runMkcasesAndHandoffChecks()
"""
    )


def build_pair_swift(ios_src: str) -> str:
    parser_block = extract_swift_block(ios_src, r"^enum IOSVoiceCodeParser \{")
    vault_block = extract_swift_block(ios_src, r"^enum IOSMacPasswordVault \{")
    sess_pkt_fn = extract_swift_block(ios_src, r"^    static func encodeClientSessionPacket\(")
    route_enum_block = extract_swift_block(ios_src, r"^    enum RouteSourceKind: String \{")
    route_select_fn = extract_swift_block(ios_src, r"^    static func selectPreferredRouteKind\(")
    mirror_url_fn = extract_swift_block(ios_src, r"^    private static func buildConfiguredDomesticMirrorIpaUrl\(")
    mirror_url_fn = mirror_url_fn.replace("private static func", "static func", 1)
    m_const = re.search(r'^\s*static let configuredDomesticMirrorBaseUrl:\s*String\s*=\s*"([^"]*)"', ios_src, flags=re.MULTILINE)
    if not m_const:
        raise ValueError("Missing configuredDomesticMirrorBaseUrl in AppMain.swift")
    mirror_base_literal = json.dumps(m_const.group(1))

    parser_block = parser_block.replace("UserDefaults.standard", "MemoryDefaults.standard")
    vault_block = vault_block.replace("UserDefaults.standard", "MemoryDefaults.standard")

    mock_keychain_methods = """
    static var store: [String: Data] = [:]
    static var writesEnabled: Bool = true
    static var simulateTemporarilyLocked: Bool = false

    private static func readKeychainData(service: String, account: String) -> KeychainReadResult {
        if simulateTemporarilyLocked {
            return .temporarilyLocked(-25308)
        }
        if let data = store[service + "|" + account] {
            return .found(data)
        }
        return .notFound
    }

    @discardableResult
    private static func upsertKeychainData(service: String, account: String, data: Data) -> Bool {
        if !writesEnabled || simulateTemporarilyLocked {
            return false
        }
        store[service + "|" + account] = data
        return true
    }

    private static func deleteKeychainItem(service: String, account: String) {
        if !writesEnabled { return }
        store.removeValue(forKey: service + "|" + account)
    }
"""
    vault_block = replace_swift_block(
        vault_block,
        r"^    @discardableResult\s*\n    private static func upsertKeychainData\(|^    private static func upsertKeychainData\(",
        "",
    )
    vault_block = replace_swift_block(vault_block, r"^    private static func deleteKeychainItem\(", "")
    vault_block = replace_swift_block(vault_block, r"^    private static func readKeychainData\(", mock_keychain_methods.strip())
    if "SecItemUpdate" in vault_block or "SecItemCopyMatching" in vault_block or "SecItemDelete" in vault_block:
        raise ValueError("Real Security.framework Keychain calls still present in isolated pair harness")

    return f"""import Foundation
import Darwin
import Security
import CryptoKit

final class MemoryDefaults {{
    static let standard = MemoryDefaults()
    var dict: [String: Any] = [:]
    func integer(forKey k: String) -> Int {{ dict[k] as? Int ?? 0 }}
    func stringArray(forKey k: String) -> [String]? {{ dict[k] as? [String] }}
    func string(forKey k: String) -> String? {{ dict[k] as? String }}
    func data(forKey k: String) -> Data? {{ dict[k] as? Data }}
    func object(forKey k: String) -> Any? {{ dict[k] }}
    func bool(forKey k: String) -> Bool {{ dict[k] as? Bool ?? false }}
    func set(_ v: Any?, forKey k: String) {{
        if let v = v {{ dict[k] = v }} else {{ dict.removeValue(forKey: k) }}
    }}
    func removeObject(forKey k: String) {{ dict.removeValue(forKey: k) }}
    func dictionaryRepresentation() -> [String: Any] {{ dict }}
}}

{parser_block}

enum VideoSessionPacketCheck {{
{sess_pkt_fn}
}}

enum UpdaterRoutePolicyCheck {{
    static let configuredDomesticMirrorBaseUrl: String = {mirror_base_literal}
{route_enum_block}
{route_select_fn}
{mirror_url_fn}
}}

{vault_block}

let builtMirrorUrl = UpdaterRoutePolicyCheck.buildConfiguredDomesticMirrorIpaUrl(version: "1.8.6")
precondition(
    builtMirrorUrl == "https://cnb.cool/xinna2001/armux/-/releases/download/voice-v1.8.6/com.pockethud.voice.ios.ipa",
    "Unexpected built-in iOS CNB mirror SideStore URL: \\(builtMirrorUrl)"
)
precondition(
    URL(string: builtMirrorUrl)?.deletingPathExtension().lastPathComponent == "com.pockethud.voice.ios",
    "SideStore direct install URL filename stem MUST match CFBundleIdentifier com.pockethud.voice.ios"
)
precondition(
    UpdaterRoutePolicyCheck.selectPreferredRouteKind(
        ghOk: true, ghBps: 450_000, ghTtfbSec: 0.45,
        canProbeMirror: true, mirrorOk: true, mirrorBps: 2_800_000,
        sizesConsistent: true, canProbeMac: true, macOk: true
    ) == .officialGitHub,
    "Must prefer official GitHub whenever GitHub is healthy"
)
precondition(
    UpdaterRoutePolicyCheck.selectPreferredRouteKind(
        ghOk: false, ghBps: 0, ghTtfbSec: 0,
        canProbeMirror: true, mirrorOk: true, mirrorBps: 1_200_000,
        sizesConsistent: true, canProbeMac: false, macOk: false
    ) == .verifiedDomesticMirror,
    "Must fall back to verified CNB mirror when GitHub fails"
)
precondition(
    UpdaterRoutePolicyCheck.selectPreferredRouteKind(
        ghOk: true, ghBps: 25_000, ghTtfbSec: 1.9,
        canProbeMirror: true, mirrorOk: true, mirrorBps: 1_200_000,
        sizesConsistent: true, canProbeMac: false, macOk: false
    ) == .verifiedDomesticMirror,
    "Must fall back to verified CNB mirror when GitHub stalls (<100KB/s)"
)
precondition(
    UpdaterRoutePolicyCheck.selectPreferredRouteKind(
        ghOk: true, ghBps: 25_000, ghTtfbSec: 1.9,
        canProbeMirror: true, mirrorOk: true, mirrorBps: 1_200_000,
        sizesConsistent: false, canProbeMac: false, macOk: false
    ) == .officialGitHub,
    "Must reject mirror when Content-Range total size disagrees with official GitHub"
)
print("iOS updater GitHub-first + CNB fallback policy verified:", builtMirrorUrl)

let sessTok1 = IOSVoiceCodeParser.generateSessionTokenHex()
let sessTok2 = IOSVoiceCodeParser.generateSessionTokenHex()
precondition(sessTok1.count == 32 && IOSVoiceCodeParser.isValidSessionTokenHex(sessTok1), "Invalid generated session token 1")
precondition(sessTok2.count == 32 && IOSVoiceCodeParser.isValidSessionTokenHex(sessTok2), "Invalid generated session token 2")
precondition(sessTok1 != sessTok2, "Generated 128-bit session tokens must be unique")
let phdvSessPkt = VideoSessionPacketCheck.encodeClientSessionPacket(sessTok1)!
precondition(
    phdvSessPkt.count == 42 &&
    Array(phdvSessPkt.prefix(10)) == [0x50, 0x48, 0x44, 0x56, 0x19, 0x00, 0x00, 0x00, 0x00, 0x20] &&
    String(decoding: phdvSessPkt.dropFirst(10), as: UTF8.self) == sessTok1,
    "PHDV 0x19 client session packet wire layout mismatch"
)
precondition(VideoSessionPacketCheck.encodeClientSessionPacket("not-a-valid-hex-token") == nil, "Invalid token must return nil")

let a = IOSVoiceCodeParser.encodeIpv4("192.168.6.21")! + "-AAAAAA"
let b = IOSVoiceCodeParser.encodeIpv4("192.168.6.22")! + "-BBBBBB"
let url = "phudvoice://" + b + "?ips=192.168.6.23&port=49998"
let target = IOSVoiceCodeParser.parseTarget(url, includeCachedIps: false)!
let after = IOSVoiceCodeParser.parse(target.canonicalPairingSpec, includeCachedIps: false)!
print("target before and after canonical roundtrip", target.port, target.hosts.count, after.port, after.hosts.count)
precondition(target.displayShortCode == b, "Display short code should be clean 14-char code")
precondition(target.port == 49998 && target.hosts.count == 2 && after.port == 49998 && after.hosts.count == 2, "Canonical spec lost custom port or multi-IPs")

let p65534Valid = IOSVoiceCodeParser.isValidVoicePort(65534)
let p65535VideoValid = IOSVoiceCodeParser.isValidVideoOrOtaPort(65535)
print("port 65534->65535 valid", p65534Valid, p65535VideoValid)
precondition(p65534Valid && p65535VideoValid, "Port 65534 -> 65535 must be valid")

let savedA = IOSMacPasswordVault.savePairing(
    shortCode: a,
    secret: "AAAAAA",
    ips: ["192.168.6.21"],
    port: 48020,
    macUser: "A",
    password: "mock-value-for-A",
    remember: true
)
precondition(savedA, "Initial savePairing for A must succeed")

IOSMacPasswordVault.writesEnabled = false
let savedBWhenFail = IOSMacPasswordVault.savePairing(
    shortCode: b,
    secret: "BBBBBB",
    ips: ["192.168.6.22"],
    port: 48020,
    macUser: "B",
    password: "",
    remember: true
)
IOSMacPasswordVault.writesEnabled = true
let restored = IOSMacPasswordVault.loadProfile()
print("after failed B write: saveOk=\\(savedBWhenFail) shortCodeMatchesA=\\(restored.shortCode == a) passMatchesA=\\(restored.macPassword == "mock-value-for-A")")
precondition(!savedBWhenFail && restored.shortCode == a && restored.macPassword == "mock-value-for-A", "Failed B write must not clobber confirmed profile A")

// Also verify forced route/Keychain owner mismatch NEVER leaks A's password onto B:
struct TamperedRoute: Codable {{
    var rememberEnabled: Bool
    var shortCode: String
    var secret: String
    var candidateIps: [String]
    var port: UInt16
    var macUser: String
}}
let tampered = try JSONEncoder().encode(TamperedRoute(
    rememberEnabled: true,
    shortCode: b,
    secret: "BBBBBB",
    candidateIps: ["192.168.6.22"],
    port: 48020,
    macUser: "B"
))
MemoryDefaults.standard.set(tampered, forKey: "saved_route_record_v3")
let mismatchLoaded = IOSMacPasswordVault.loadProfile()
print("tampered B route with A keychain: loadedB=\\(mismatchLoaded.shortCode == b) passwordEmpty=\\(mismatchLoaded.macPassword.isEmpty)")
precondition(mismatchLoaded.shortCode == b && mismatchLoaded.macPassword.isEmpty, "Target B must NEVER read Target A's stored password")
"""


def build_isolated_macos_lock_harness(mac_src: str, extra_methods: list[str] | None = None) -> str:
    """Build isolated LockTest class from macOS NSApplicationDelegate lock/termination methods without AppKit/OS side effects."""
    app_delegate_block = extract_swift_block(
        mac_src,
        r"^(?:@objc[^\n]*\n)?(?:final\s+|private\s+)?class\s+[A-Za-z0-9_]+\s*:\s*[^{]*\bNSApplicationDelegate\b",
    )
    wanted_methods = [
        "pollUntilLockedThenIlluminate",
        "performGracefulShutdownAndCleanup",
        "lockAndIlluminateLockScreen",
        "completeDeferredTerminationIfReady",
        "ensureTerminationLockWatchRunning",
    ]
    if extra_methods:
        for m in extra_methods:
            if m not in wanted_methods:
                wanted_methods.append(m)

    extracted_members: dict[str, str] = {}
    for name in wanted_methods:
        pat = rf"^    (?:@objc\s+)?(?:private\s+)?func {re.escape(name)}\("
        if re.search(pat, app_delegate_block, flags=re.MULTILINE):
            raw = extract_swift_block(app_delegate_block, pat)
            cleaned = re.sub(r"^    (?:@objc\s+)?private\s+func\b", "    func", raw, count=1)
            extracted_members[name] = cleaned

    if "pollUntilLockedThenIlluminate" not in extracted_members or "performGracefulShutdownAndCleanup" not in extracted_members:
        raise ValueError("Missing required lock lifecycle methods in AppDelegate")

    known_names = {
        "lockController",
        "videoServer",
        "privacyShield",
        "backlight",
        "brightnessBlocker",
        "caffeinate",
        "supervisor",
        "store",
        "awaitingLockForceRequired",
        "awaitingLockConfirmation",
        "wasConnected",
        "lockSequenceId",
        "config",
        "lastLockRetryUptime",
        "didPerformShutdownCleanup",
        "fastPollTimer",
        "pendingAutoRelockUptime",
        "terminationWatchTimer",
        "pendingAppTerminateReply",
        "pendingSignalExitAfterLock",
        "pendingRelaunchBundlePath",
        "pendingAutoRelockHardCapUptime",
        "writeAppStatusSnapshot",
        "refreshFullUiStatus",
        "simulate",
        *extracted_members.keys(),
    }
    forbidden_ui_tokens = ("NSMenu", "NSStatusItem", "NSAlert", "NSWindow", "NSPasteboard", "NSImage")

    # Pull in any referenced private helper computed properties, stored vars, or non-UI helper funcs in AppDelegate
    changed = True
    while changed:
        changed = False
        combined = "\n".join(extracted_members.values())
        for tok in set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", combined)):
            if tok in known_names:
                continue
            comp_pat = rf"^    private\s+var\s+{re.escape(tok)}\s*:\s*[^{{=\n]+\{{"
            fn_pat = rf"^    (?:@objc\s+)?private\s+func\s+{re.escape(tok)}\("
            stored_pat = rf"^    private\s+(?:var|let)\s+{re.escape(tok)}\b[^\n]*"
            if re.search(comp_pat, app_delegate_block, flags=re.MULTILINE):
                blk = extract_swift_block(app_delegate_block, comp_pat)
                if not any(u in blk for u in forbidden_ui_tokens):
                    extracted_members[tok] = re.sub(r"^    private\s+var\b", "    var", blk, count=1)
                    known_names.add(tok)
                    changed = True
            elif re.search(fn_pat, app_delegate_block, flags=re.MULTILINE):
                blk = extract_swift_block(app_delegate_block, fn_pat)
                if not any(u in blk for u in forbidden_ui_tokens):
                    extracted_members[tok] = re.sub(r"^    (?:@objc\s+)?private\s+func\b", "    func", blk, count=1)
                    known_names.add(tok)
                    changed = True
            else:
                m_stored = re.search(stored_pat, app_delegate_block, flags=re.MULTILINE)
                if m_stored:
                    line = m_stored.group(0)
                    if not any(u in line for u in forbidden_ui_tokens):
                        extracted_members[tok] = re.sub(r"^    private\s+", "    ", line, count=1)
                        known_names.add(tok)
                        changed = True

    joined_members = "\n\n".join(extracted_members.values())
    return f"""enum NSApp {{
    static var terminateReplies: [Bool] = []
    static func reply(toApplicationShouldTerminate yes: Bool) {{ terminateReplies.append(yes) }}
    static func terminate(_ sender: Any?) {{}}
}}
final class MacSessionLockController {{
    static var locked = false
    static func isScreenLocked() -> Bool {{ locked }}
    var retries = 0
    func lockScreenImmediateOnly() {{ retries += 1 }}
    func wakeDisplayForLockScreenConfirmation() {{}}
}}
struct Config {{
    var autoLockOnDisconnect: Bool = true
    var isAutoLockOnDisconnectEnabled: Bool {{
        get {{ autoLockOnDisconnect }}
        set {{ autoLockOnDisconnect = newValue }}
    }}
}}
final class Fake {{
    var hasActiveClient = false
    var isDimmedByApp = true
    var visible = true
    var isInteractiveRetryMode = false
    var stops = 0
    func restoreOriginal() {{ isDimmedByApp = false }}
    func setEnforced(_ x: Bool) {{}}
    func show(interactiveLockRetry: Bool) {{
        visible = true
        isInteractiveRetryMode = interactiveLockRetry
    }}
    func hide() {{
        visible = false
        isInteractiveRetryMode = false
    }}
    func stop() {{}}
    func shutdownPermanently() {{ stops += 1 }}
    func runAudioFlag(_ flag: String) -> String {{ "" }}
    func save(_ config: Config) {{}}
}}
struct NSWorkspace {{
    static let shared = NSWorkspace()
    let notificationCenter = NotificationCenter.default
}}
final class LockTest {{
    let lockController = MacSessionLockController()
    let videoServer = Fake()
    let privacyShield = Fake()
    let backlight = Fake()
    let brightnessBlocker = Fake()
    let caffeinate = Fake()
    let supervisor = Fake()
    let store = Fake()
    var awaitingLockForceRequired = false
    var awaitingLockConfirmation = true
    var wasConnected = false
    var lockSequenceId: UInt64 = 1
    var config: Config! = Config()
    var lastLockRetryUptime: TimeInterval = 0
    var didPerformShutdownCleanup = false
    var fastPollTimer: Timer?
    var pendingAutoRelockUptime: TimeInterval?
    var terminationWatchTimer: Timer?
    var pendingAppTerminateReply = false
    var pendingSignalExitAfterLock = false
    var pendingRelaunchBundlePath: String?
    var pendingAutoRelockHardCapUptime: TimeInterval?
    func writeAppStatusSnapshot(terminating: Bool = false, running: Bool = true) {{}}
    func refreshFullUiStatus() {{}}

{joined_members}
"""


def build_repro_swift(ios_src: str, mac_src: str) -> str:
    vnc_handle = extract_swift_block(ios_src, r"^    private final class VncSessionHandle \{").replace(
        "private final class VncSessionHandle", "final class VncSessionHandle", 1
    )
    lock_harness_prefix = build_isolated_macos_lock_harness(mac_src)

    corner_key = extract_swift_block(ios_src, r"^struct CornerVirtualKey:")
    kb_spec = extract_swift_block(ios_src, r"^enum DesktopCornerKeyboardSpec \{")
    overlay_vis = extract_swift_block(ios_src, r"^    var isOverlayDesktopVisible: Bool \{")
    kb_focus = extract_swift_block(ios_src, r"^    var isKeyboardHoldingCursorFocus: Bool \{")
    kb_layout = extract_swift_block(ios_src, r"^    var activeKeyboardLayoutMode: DesktopCornerKeyboardSpec\.LayoutMode \{")

    kb_methods = [
        extract_swift_block(ios_src, r"^    var isCanvasDecodeBlockedByLock: Bool \{"),
        extract_swift_block(ios_src, r"^    var isDesktopInputBlockedByLock: Bool \{"),
        extract_swift_block(ios_src, r"^    func atomicLockGateSnapshot\("),
        extract_swift_block(ios_src, r"^    func latchManualMacLockForCurrentEpoch\("),
        extract_swift_block(ios_src, r"^    func clearManualMacLockLatch\("),
        extract_swift_block(ios_src, r"^    func isManualMacLockLatched\("),
        extract_swift_block(ios_src, r"^    func confirmPostUnlockKeyframeDisplayed\("),
        extract_swift_block(ios_src, r"^    func recoverSingleCanvas\(").replace("DesktopCanvasUIView", "Channel"),
        extract_swift_block(ios_src, r"^    func registerCanvas\(").replace("DesktopCanvasUIView", "Channel"),
        extract_swift_block(ios_src, r"^    func deliverHardwareVideoSampleBuffer\(").replace("CMSampleBuffer", "Int"),
        extract_swift_block(ios_src, r"^    func deliverVncFrame\(").replace("CGImage", "Int"),
        extract_swift_block(ios_src, r"^    private func reconcileDualChannelLockTransition\("),
        extract_swift_block(ios_src, r"^    func onVoiceReportedMacLockState\("),
        extract_swift_block(ios_src, r"^    func onVideoReportedMacLockState\("),
        extract_swift_block(ios_src, r"^    func closeFloatingKeyboardAndReleaseFocus\("),
        extract_swift_block(ios_src, r"^    func handleGlassesUnplugged\("),
        extract_swift_block(ios_src, r"^    private func computeOverlayNorm\("),
        extract_swift_block(ios_src, r"^    private func syncAuthoritativeKeyboardOverlayCoordinate\("),
        extract_swift_block(ios_src, r"^    func onServerNormalizedCursor\("),
        extract_swift_block(ios_src, r"^    func markUserCursorTouchActive\("),
        extract_swift_block(ios_src, r"^    func onFingerGestureEnded\("),
        extract_swift_block(ios_src, r"^    private func scheduleCursorTouchReleaseDebounce\("),
        extract_swift_block(ios_src, r"^    func routePointerDelta\("),
        extract_swift_block(ios_src, r"^    @discardableResult\s*\n    func handleHudOverlayClickIfHit\(|^    func handleHudOverlayClickIfHit\("),
        extract_swift_block(ios_src, r"^    func routeMouseClick\("),
    ]
    fps_fn = extract_swift_block(ios_src, r"^    private func recordRenderedVideoFramePts\(")

    glasses_view_blk = extract_swift_block(ios_src, r"^struct ExternalGlassesDesktopView: View \{")
    root_view_blk = extract_swift_block(ios_src, r"^struct PocketHUDVoiceRootView: View \{|^private struct PocketHUDVoiceRootView: View \{")
    m_glasses_show = re.search(r"DesktopCanvasRepresentable\([\s\S]*?showImage:\s*([^\n,]+)", glasses_view_blk)
    m_phone_show = re.search(r"DesktopCanvasRepresentable\([\s\S]*?showImage:\s*([^\n,]+)", root_view_blk)
    m_blackout_prop = re.search(r"private\s+var\s+useBlackoutTrackpad:\s*Bool\s*\{\s*([^\}]+)\}", root_view_blk)
    if not (m_glasses_show and m_phone_show and m_blackout_prop):
        raise ValueError("Failed to extract real SwiftUI showImage bindings from ExternalGlassesDesktopView / PocketHUDVoiceRootView")
    glasses_show_expr = m_glasses_show.group(1).strip()
    phone_show_expr = m_phone_show.group(1).strip()
    blackout_expr = m_blackout_prop.group(1).strip()

    joined_kb = "\n\n".join(kb_methods)

    return f"""import Foundation
import Darwin
import CoreGraphics
import CoreMedia

let entered = DispatchSemaphore(value: 0)
let freed = DispatchSemaphore(value: 0)
let finish = DispatchSemaphore(value: 0)
let completed = DispatchSemaphore(value: 0)

func phud_rfb_close(_ ptr: OpaquePointer) {{
    entered.signal()
    finish.wait()
    completed.signal()
}}
func phud_rfb_destroy(_ ptr: OpaquePointer) {{
    freed.signal()
}}

{vnc_handle}

let session = VncSessionHandle(cli: OpaquePointer(bitPattern: 1)!, attemptId: 1, logicalEpoch: 1)
DispatchQueue.global().async {{ session.beginClose() }}
entered.wait()
session.beginClose()
session.releaseLease()
let earlyDestroy = (freed.wait(timeout: .now() + 0.35) == .success)
print("VNC destroy requested before close returns:", earlyDestroy)
precondition(!earlyDestroy, "VNC handle must NOT be destroyed while phud_rfb_close is still executing")
finish.signal()
completed.wait()
let destroyedAfterClose = (freed.wait(timeout: .now() + 1.0) == .success)
print("VNC destroy after close returns:", destroyedAfterClose)
precondition(destroyedAfterClose, "VNC handle must be destroyed once phud_rfb_close and all leases finish")

{lock_harness_prefix}
    func simulate() {{
        MacSessionLockController.locked = false
        pendingAppTerminateReply = true
        pollUntilLockedThenIlluminate(seq: 1, attempt: 22)
        print("lock pending at attempt 22 shield", privacyShield.visible, "dimmed", backlight.isDimmedByApp)
        precondition(privacyShield.visible && !backlight.isDimmedByApp, "Attempt 22 must keep shield visible while restoring backlight behind shield")

        performGracefulShutdownAndCleanup()
        print("quit with unconfirmed lock shield", privacyShield.visible, "dimmed", backlight.isDimmedByApp)
        precondition(privacyShield.visible && !didPerformShutdownCleanup, "Graceful shutdown must NOT lift shield before lock is confirmed")

        MacSessionLockController.locked = true
        performGracefulShutdownAndCleanup()
        print("quit after lock confirmed shield", privacyShield.visible, "dimmed", backlight.isDimmedByApp)
        precondition(!privacyShield.visible && didPerformShutdownCleanup, "Graceful shutdown must lift shield once lock is confirmed")
        lockSequenceId &+= 1
        fastPollTimer?.invalidate()
        terminationWatchTimer?.invalidate()
    }}
}}
LockTest().simulate()

{corner_key}

{kb_spec}

struct UIScreen {{
    static let main = UIScreen()
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
}}
struct UIImpactFeedbackGenerator {{
    enum Style {{ case medium, light }}
    init(style: Style) {{}}
    func impactOccurred() {{}}
}}
final class Channel {{
    var connected = false
    var connecting = false
    var hasFirstFrame = false
    var errorMessage = ""
    var showImage = false
    var isBackgroundSuspended = false
    var streamEpoch: UInt64 = 0
    var formatVersion: UInt64 = 0
    var authoritativeStreamEpoch: UInt64 = 1
    var authoritativeFormatVersion: UInt64 = 1
    var cachedSample: Int? = nil
    var cachedStreamEpoch: UInt64 = 0
    var cachedFormatVersion: UInt64 = 0
    var cachedServerEncodeEpoch: UInt64 = 0
    var logicalSize = CGSize(width: 1920, height: 1080)
    var fbSize = CGSize(width: 1920, height: 1080)
    var latestDesktopImage: Int? = nil
    var clicks = 0
    var moves = 0
    var touch = false
    var unlockTriggers = 0
    var idrRequests = 0
    var purgedMinEpoch: UInt64 = 0
    var clearedVideo = 0
    var clearedVnc = 0
    var displayedKeyframes = 0
    var disconnectReasons: [String] = []
    var onNeedVideoKeyframe: (() -> Void)?
    var onDecoderFailedNeedKeyframe: (() -> Void)?
    var onVideoFrameEnqueuedForDisplay: ((CMTime, UInt64) -> Void)?
    var onPostUnlockKeyframeDisplayed: ((UInt64) -> Void)?
    var onBoundsChanged: ((CGSize) -> Void)?
    func sendPointerOp(op: Int, arg: Int, normX: CGFloat, normY: CGFloat) {{
        if op == 1 {{ clicks += 1 }}
        if op == 0 {{ moves += 1 }}
    }}
    func sendTouchActive(_ x: Bool) {{ touch = x }}
    func syncCursorFromNormalized(_ p: CGPoint) {{}}
    func click(buttonMask: Int, at: CGPoint) {{ clicks += 1 }}
    func moveNormalized(nx: CGFloat, ny: CGFloat) {{ moves += 1 }}
    func sendCommand(_ msg: String, haptic: Bool) {{}}
    func updateCursorState(normCursor: CGPoint, logicalSize: CGSize, userTouching: Bool) {{}}
    func setViewportZoom(scale: CGFloat) {{}}
    func currentAuthoritativeStreamFormat() -> (streamEpoch: UInt64, formatVersion: UInt64) {{
        return (authoritativeStreamEpoch, authoritativeFormatVersion)
    }}
    func currentCachedKeyframeSnapshot() -> (sample: Int?, streamEpoch: UInt64, formatVersion: UInt64, serverEncodeEpoch: UInt64) {{
        return (cachedSample, cachedStreamEpoch, cachedFormatVersion, cachedSample != nil ? cachedServerEncodeEpoch : 0)
    }}
    @discardableResult
    func configureStreamFormat(streamEpoch newEpoch: UInt64, formatVersion newFormatVer: UInt64) -> Bool {{
        guard newEpoch != 0, newFormatVer != 0 else {{ return false }}
        let isNewer = (newEpoch > streamEpoch) || (newEpoch == streamEpoch && newFormatVer > formatVersion)
        if isNewer {{
            streamEpoch = newEpoch
            formatVersion = newFormatVer
        }}
        return isNewer
    }}
    func recoverVideoPresentationIfNeeded(
        streamEpoch targetEpoch: UInt64,
        formatVersion targetFormatVer: UInt64,
        logicalSize newLogicalSize: CGSize,
        normCursor newNormCursor: CGPoint,
        userTouching: Bool,
        cachedKeyframe: Int?,
        cachedEpoch: UInt64,
        cachedFormatVer: UInt64,
        cachedServerEncodeEpoch: UInt64 = 0,
        forceFlush: Bool
    ) {{
        guard targetEpoch != 0, targetFormatVer != 0 else {{ return }}
        streamEpoch = targetEpoch
        formatVersion = targetFormatVer
        if showImage && !isBackgroundSuspended, let kf = cachedKeyframe, cachedEpoch == targetEpoch, cachedFormatVer == targetFormatVer {{
            enqueueVideoSampleBuffer(
                kf,
                isKeyframe: true,
                streamEpoch: cachedEpoch,
                formatVersion: cachedFormatVer,
                serverEncodeEpoch: cachedServerEncodeEpoch,
                logicalSize: newLogicalSize,
                normCursor: newNormCursor,
                userTouching: userTouching
            )
        }}
        if showImage && !isBackgroundSuspended {{
            onNeedVideoKeyframe?()
        }}
    }}
    func purgeDecoderForMacLock(minNextServerEncodeEpoch: UInt64) {{
        hasFirstFrame = false
        purgedMinEpoch = minNextServerEncodeEpoch
        authoritativeStreamEpoch &+= 1
        authoritativeFormatVersion &+= 1
        cachedSample = nil
        cachedStreamEpoch = 0
        cachedFormatVersion = 0
        cachedServerEncodeEpoch = 0
    }}
    func purgeFrameForMacLock() {{ hasFirstFrame = false; latestDesktopImage = nil }}
    func stop() {{ connected = false; connecting = false }}
    func markVideoUnlockedOnHubApproval(minNextServerEncodeEpoch: UInt64) {{}}
    func requestImmediateKeyframe() {{ idrRequests += 1 }}
    func onCanvasDecoderFailedNeedKeyframe() {{ idrRequests += 1 }}
    func triggerEncryptedUnlock(overridePassword: String? = nil, force: Bool = false, userInitiated: Bool = false, hub: Hub? = nil) {{
        if let h = hub {{
            if userInitiated {{
                h.clearManualMacLockLatch()
            }} else if h.isManualMacLockLatched(forEpoch: h.currentLogicalSessionEpoch()) {{
                return
            }}
        }}
        unlockTriggers += 1
    }}
    func enqueueVideoSampleBuffer(
        _ sbuf: Int,
        isKeyframe: Bool = false,
        streamEpoch sampleStreamEpoch: UInt64,
        formatVersion sampleFormatVersion: UInt64,
        serverEncodeEpoch: UInt64 = 0,
        logicalSize: CGSize,
        normCursor: CGPoint,
        userTouching: Bool
    ) {{
        guard showImage &&
              !isBackgroundSuspended &&
              sampleStreamEpoch != 0 &&
              sampleFormatVersion != 0 &&
              self.streamEpoch == sampleStreamEpoch &&
              self.formatVersion == sampleFormatVersion else {{ return }}
        if isKeyframe {{
            displayedKeyframes += 1
            onPostUnlockKeyframeDisplayed?(serverEncodeEpoch)
        }}
    }}
    @discardableResult
    func renderVncFrame(_ cgImg: Int, logicalSize: CGSize, normCursor: CGPoint, userTouching: Bool) -> Bool {{
        return showImage && !isBackgroundSuspended
    }}
    func clearVideoFrame() {{
        streamEpoch = 0
        formatVersion = 0
        clearedVideo += 1
    }}
    func clearVncFrame() {{ clearedVnc += 1 }}
    func userDisconnect(reason: String = "", contextPrefix: String = "", reasonCode: String = "USER_BTN") {{
        disconnectReasons.append(reasonCode)
    }}
}}
final class CanvasTable {{
    var allObjects: [Channel] = []
    func contains(_ c: Channel) -> Bool {{ allObjects.contains(where: {{ $0 === c }}) }}
    func add(_ c: Channel) {{ if !contains(c) {{ allObjects.append(c) }} }}
}}
final class Hub {{
    let video = Channel()
    let vnc = Channel()
    let voice = Channel()
    var externalGlassesConnected = true
    var hadVerifiedExternalGlassesInSession = false
    var externalResolutionLabel = ""
    var desktopKeyboardVisible = true
    var keyboardShifted = false
    var keyboardHasFocus = false
    var keyboardRightAligned = true
    var userTouchingCursor = false
    var phoneManualBlackout = false
    var phonePocketLocked = false
    var macReportedLocked = false
    var awaitingUnlockedDesktopFrame = false
    let lockGateLock = NSLock()
    var voiceChannelLocked = false
    var voiceHighestLockSeq: UInt64 = 0
    var videoChannelLocked = false
    var videoHighestLockSeq: UInt64 = 0
    var effectiveLockEngagedAtomic = false
    var awaitingPostUnlockKeyframeAtomic = false
    var minPostUnlockServerEncodeEpoch: UInt64 = 0
    var manualLockLatchedEpoch: UInt64 = 0
    var pendingVncFallbackWorkItem: DispatchWorkItem?
    var lastKnownHosts: [String] = []
    var lastMacUser = "bytedance"
    var lastMacPassword = ""
    var hudCursorNorm = CGPoint.zero
    var normCursor = CGPoint.zero
    var phoneCanvasBounds = CGSize.zero
    var phoneScreen: UIScreen?
    var desktopZoomScale: CGFloat = 1.0
    let activeLogicalSize = CGSize(width: 1920, height: 1080)
    var canvases = CanvasTable()
    var touchReleaseWorkItem: DispatchWorkItem?
    var keys: [String] = []
    var isAnySessionActive: Bool {{ voice.connected || video.connected || vnc.connected }}
    func executeCornerVirtualKey(_ key: CornerVirtualKey) {{ keys.append(key.id) }}
    func toggleDesktopKeyboard() {{ desktopKeyboardVisible.toggle() }}
    func currentLogicalSessionEpoch() -> UInt64 {{ 1 }}
    func isEpochActive(_ epoch: UInt64) -> Bool {{ epoch == 1 }}
    func phoneDisplayedContentRect(fallbackBounds: CGSize) -> CGRect {{ CGRect(origin: .zero, size: fallbackBounds) }}
    var gestureStops = 0
    func endVoiceAndCaptureGestures() {{ gestureStops += 1 }}
    func cancelAllTrackpadInteractions(endActiveDrag: Bool = true) {{}}
    func syncOffMainCanvasSnapshot() {{}}
    func resetMeasuredFps() {{}}
    func recordRenderedVideoFramePts(_ pts: CMTime, streamEpoch: UInt64) {{}}
    func reapplyPhonePowerAndBrightnessPolicy() {{}}
    func scheduleDelayedVncFallback(hosts: [String], username: String, password: String, logicalEpoch: UInt64) {{}}

{overlay_vis}
{kb_focus}
{kb_layout}
{joined_kb}
}}

for z: CGFloat in [1.0, 2.5] {{
    for corner in [true, false] {{
        for wait in [0.04, 0.34] {{
            let hub = Hub()
            hub.keyboardRightAligned = corner
            hub.desktopZoomScale = z
            hub.video.hasFirstFrame = true
            hub.video.connected = true
            let key = DesktopCornerKeyboardSpec.buildKeys(rightAligned: corner, shifted: false).first(where: {{ $0.id == "a" }})!
            func invert(_ p: CGFloat) -> CGFloat {{ p >= 0.5 ? 1.0 + (p - 1.0) / z : p / z }}
            hub.normCursor = CGPoint(x: invert(key.normRect.midX) - 0.001, y: invert(key.normRect.midY))
            let viewport = DesktopCornerKeyboardSpec.visibleDesktop(bottomKeyboard:corner)
            precondition(!viewport.intersects(DesktopCornerKeyboardSpec.panelNormRect(rightAligned:corner)))
            hub.hudCursorNorm = CGPoint(x:key.normRect.midX - 0.001, y:key.normRect.midY)
            let untouched = hub.normCursor
            hub.routePointerDelta(rawDx: 1, rawDy: 0, surfaceWidth: 390)
            precondition(hub.normCursor == untouched, "Hovering on keys must not move Mac cursor")
            hub.onFingerGestureEnded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
            if !hub.video.touch {{
                hub.onServerNormalizedCursor(normX: 0.42, normY: 0.5, epoch: 1)
            }}
            hub.routeMouseClick(rightButton: false)
            let hitHudA = key.normRect.contains(hub.hudCursorNorm)
            print("keyboard", z, corner, wait, "HUD A", hitHudA, "keys", hub.keys, "desktop clicks", hub.video.clicks)
            precondition(hitHudA && hub.keys == ["a"] && hub.video.clicks == 0, "Floating keyboard click leaked to desktop")
        }}
    }}
}}

final class FpsMeter {{
    let fpsLock = NSLock()
    var maxCountedRenderedPts: CMTime = .invalid
    var fpsStreamEpoch: UInt64 = 0
    var renderedFramesInWindow: Int = 0
    var canvasEnqueuedFrameTotal: UInt64 = 0
    var fpsWindowStartTime: CFAbsoluteTime = 0
    var lastRenderedFrameAt: CFAbsoluteTime = 0

{fps_fn}

    func simulate() {{
        for frame in [0, 1, 2, 3, 0, 1, 2, 3] {{
            recordRenderedVideoFramePts(CMTime(value: Int64(frame), timescale: 60), streamEpoch: 5)
        }}
        print("two canvases, 4 unique PTS, counted:", renderedFramesInWindow)
        precondition(renderedFramesInWindow == 4 && canvasEnqueuedFrameTotal == 8, "Expected 4 unique frames across 2 canvases")
    }}
}}
FpsMeter().simulate()

do {{
    let hub = Hub()
    let phoneCanvas = Channel()
    let glassesCanvas = Channel()
    var manualBlackoutPad = false

    // Exact SwiftUI `DesktopCanvasRepresentable.updateUIView` binding replica extracted from AppMain.swift!
    func syncRealUiBindings() {{
        let useBlackoutTrackpad: Bool = ({blackout_expr})
        phoneCanvas.showImage = ({phone_show_expr})
        hub.registerCanvas(phoneCanvas)
        if hub.externalGlassesConnected {{
            glassesCanvas.showImage = ({glasses_show_expr})
            hub.registerCanvas(glassesCanvas)
        }}
    }}

    hub.voice.connected = true
    hub.video.connected = true
    hub.video.hasFirstFrame = true
    hub.desktopKeyboardVisible = false
    hub.externalGlassesConnected = true
    syncRealUiBindings()
    // Reset initial mount clear counters before lock-transition check
    phoneCanvas.clearedVideo = 0
    glassesCanvas.clearedVideo = 0

    // 1) Dual-channel out-of-order lock gate: :48021 reports LOCKED (seq=2, minEncodeEpoch=9) while :48020 sends stale UNLOCKED (seq=1)
    hub.onVideoReportedMacLockState(true, lockSeq: 2, minEncodeEpoch: 9, epoch: 1)
    hub.onVoiceReportedMacLockState(false, lockSeq: 1, epoch: 1)
    precondition(hub.gestureStops > 0, "Lock must end Fn and Eye")
    let clearsFromTransition = (phoneCanvas.clearedVideo, glassesCanvas.clearedVideo)
    syncRealUiBindings()
    hub.routePointerDelta(rawDx: 12, rawDy: 8, surfaceWidth: 390)
    hub.routeMouseClick(rightButton: false)
    print(
        "dual-channel lock gate:",
        hub.macReportedLocked,
        hub.isDesktopInputBlockedByLock,
        "decodeBlocked:",
        hub.isCanvasDecodeBlockedByLock,
        "purgedMinEpoch:",
        hub.video.purgedMinEpoch,
        "transitionClears:",
        clearsFromTransition.0,
        clearsFromTransition.1,
        "showImage(phone,glasses):",
        phoneCanvas.showImage,
        glassesCanvas.showImage,
        "unlockTriggers:",
        hub.voice.unlockTriggers,
        "clicks:",
        hub.video.clicks
    )
    precondition(
        hub.macReportedLocked &&
        hub.isDesktopInputBlockedByLock &&
        hub.isCanvasDecodeBlockedByLock &&
        !phoneCanvas.showImage &&
        !glassesCanvas.showImage &&
        hub.video.purgedMinEpoch == 9 &&
        clearsFromTransition.0 == 1 &&
        clearsFromTransition.1 == 1 &&
        hub.video.clicks == 0 &&
        hub.video.moves == 0 &&
        hub.voice.unlockTriggers == 1,
        "Dual-channel lock gate failed single-shot canvas clear / unlock trigger or leaked input"
    )

    // 2) Both channels report UNLOCKED: verify 0-canvas delivery, serverEncodeEpoch=0, serverEncodeEpoch=8, and stray VNC frame CANNOT open gate!
    hub.onVideoReportedMacLockState(false, lockSeq: 3, minEncodeEpoch: 9, epoch: 1)
    let authFmt = hub.video.currentAuthoritativeStreamFormat()
    hub.canvases.allObjects = []
    hub.deliverHardwareVideoSampleBuffer(1, isKeyframe: true, streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion, serverEncodeEpoch: 9, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    hub.deliverVncFrame(1, logicalSize: hub.activeLogicalSize)
    precondition(hub.isDesktopInputBlockedByLock, "0 attached canvases must NOT lift post-unlock input gate")

    // Re-attach with REAL SwiftUI bindings (`updateUIView` -> `registerCanvas`) while `awaitingUnlockedDesktopFrame` is still true!
    hub.canvases.allObjects = [phoneCanvas, glassesCanvas]
    syncRealUiBindings()
    precondition(
        !hub.isCanvasDecodeBlockedByLock &&
        glassesCanvas.showImage &&
        !phoneCanvas.showImage &&
        glassesCanvas.streamEpoch == authFmt.streamEpoch &&
        glassesCanvas.formatVersion == authFmt.formatVersion &&
        hub.isDesktopInputBlockedByLock,
        "Post-unlock real UI binding must allow glasses decode & preserve stream format while keeping input blocked"
    )

    hub.deliverHardwareVideoSampleBuffer(2, isKeyframe: true, streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion, serverEncodeEpoch: 0, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    hub.deliverHardwareVideoSampleBuffer(3, isKeyframe: true, streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion, serverEncodeEpoch: 8, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    hub.deliverVncFrame(2, logicalSize: hub.activeLogicalSize)
    hub.routeMouseClick(rightButton: false)
    print("unlocked before epoch>=9 keyframe -> macLocked:", hub.macReportedLocked, "inputBlocked:", hub.isDesktopInputBlockedByLock, "clicks:", hub.video.clicks)
    precondition(!hub.macReportedLocked && hub.isDesktopInputBlockedByLock && hub.video.clicks == 0, "Stale/0 encodeEpoch or stray VNC frame must NOT open input gate")

    // 3) Once post-unlock keyframe (serverEncodeEpoch >= 9) arrives under real UI binding -> decodes on 1st frame, fires callback, and opens gate!
    let prevDisplayedGlasses = glassesCanvas.displayedKeyframes
    hub.deliverHardwareVideoSampleBuffer(4, isKeyframe: true, streamEpoch: authFmt.streamEpoch, formatVersion: authFmt.formatVersion, serverEncodeEpoch: 9, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    syncRealUiBindings()
    hub.routeMouseClick(rightButton: false)
    print("after fresh post-unlock keyframe (epoch=9) -> displayed:", glassesCanvas.displayedKeyframes - prevDisplayedGlasses, "inputBlocked:", hub.isDesktopInputBlockedByLock, "clicks:", hub.video.clicks)
    precondition(
        glassesCanvas.displayedKeyframes == prevDisplayedGlasses + 1 &&
        !hub.isDesktopInputBlockedByLock &&
        hub.video.clicks == 1,
        "Input gate must open on the very 1st post-unlock keyframe>=9 with real UI canvas binding"
    )

    // 3b) Phone-only desktop mode (`externalGlassesConnected = false, manualBlackoutPad = false`) real UI binding check
    hub.externalGlassesConnected = false
    manualBlackoutPad = false
    hub.phoneManualBlackout = false
    hub.canvases.allObjects = [phoneCanvas]
    hub.onVideoReportedMacLockState(true, lockSeq: 4, minEncodeEpoch: 10, epoch: 1)
    syncRealUiBindings()
    precondition(!phoneCanvas.showImage && hub.isDesktopInputBlockedByLock, "Phone canvas must hide on lock")
    hub.onVideoReportedMacLockState(false, lockSeq: 5, minEncodeEpoch: 10, epoch: 1)
    syncRealUiBindings()
    let authFmtPhone = hub.video.currentAuthoritativeStreamFormat()
    precondition(
        phoneCanvas.showImage &&
        phoneCanvas.streamEpoch == authFmtPhone.streamEpoch &&
        phoneCanvas.formatVersion == authFmtPhone.formatVersion &&
        hub.isDesktopInputBlockedByLock,
        "Phone canvas must allow decode & preserve format while awaiting post-unlock keyframe"
    )
    let prevDisplayedPhone = phoneCanvas.displayedKeyframes
    hub.deliverHardwareVideoSampleBuffer(5, isKeyframe: true, streamEpoch: authFmtPhone.streamEpoch, formatVersion: authFmtPhone.formatVersion, serverEncodeEpoch: 10, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    syncRealUiBindings()
    precondition(phoneCanvas.displayedKeyframes == prevDisplayedPhone + 1 && !hub.isDesktopInputBlockedByLock, "Phone-only real UI binding must open gate on 1st epoch>=10 keyframe")

    // 3c) Phone-only pure-black blind OLED trackpad mode (`externalGlassesConnected = false, manualBlackoutPad = true`)
    manualBlackoutPad = true
    hub.phoneManualBlackout = true
    hub.onVideoReportedMacLockState(true, lockSeq: 6, minEncodeEpoch: 11, epoch: 1)
    syncRealUiBindings()
    hub.onVideoReportedMacLockState(false, lockSeq: 7, minEncodeEpoch: 11, epoch: 1)
    syncRealUiBindings()
    let authFmtBlind = hub.video.currentAuthoritativeStreamFormat()
    precondition(!phoneCanvas.showImage && hub.isDesktopInputBlockedByLock, "Blind trackpad mode must keep showImage false and block input before epoch>=11")
    hub.deliverHardwareVideoSampleBuffer(6, isKeyframe: true, streamEpoch: authFmtBlind.streamEpoch, formatVersion: authFmtBlind.formatVersion, serverEncodeEpoch: 10, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    precondition(hub.isDesktopInputBlockedByLock, "Stale epoch=10 must NOT lift blind trackpad lock gate")
    hub.deliverHardwareVideoSampleBuffer(7, isKeyframe: true, streamEpoch: authFmtBlind.streamEpoch, formatVersion: authFmtBlind.formatVersion, serverEncodeEpoch: 11, logicalSize: hub.activeLogicalSize, isFirstFrame: true)
    precondition(!phoneCanvas.showImage && !hub.isDesktopInputBlockedByLock, "Blind trackpad mode must lift lock gate on verified epoch>=11 IDR without turning on OLED display")

    // 4) Manual LOCK_MAC_NOW latch -> survives automatic reconnect (force=true, userInitiated=false), clears ONLY on explicit userInitiated=true!
    let prevUnlocks = hub.voice.unlockTriggers
    hub.latchManualMacLockForCurrentEpoch()
    hub.onVideoReportedMacLockState(true, lockSeq: 8, minEncodeEpoch: 12, epoch: 1)
    hub.voice.triggerEncryptedUnlock(force: true, userInitiated: false, hub: hub)
    print("manual lock latch after auto-reconnect -> latched:", hub.isManualMacLockLatched(forEpoch: 1), "unlockTriggers:", hub.voice.unlockTriggers)
    precondition(hub.isManualMacLockLatched(forEpoch: 1) && hub.voice.unlockTriggers == prevUnlocks, "Auto-reconnect must NOT clear manual LOCK_MAC_NOW latch")
    hub.voice.triggerEncryptedUnlock(force: true, userInitiated: true, hub: hub)
    precondition(!hub.isManualMacLockLatched(forEpoch: 1) && hub.voice.unlockTriggers == prevUnlocks + 1, "Explicit userInitiated unlock must clear manual lock latch")

    // 5) Spurious glasses unplug guard when no external glasses were attached in session -> ZERO userDisconnect!
    hub.externalGlassesConnected = false
    hub.hadVerifiedExternalGlassesInSession = false
    hub.handleGlassesUnplugged(expectedEpoch: 1)
    precondition(hub.voice.disconnectReasons.isEmpty, "Spurious unplug without verified external glasses must NEVER disconnect session")
    hub.hadVerifiedExternalGlassesInSession = true
    let stops = hub.gestureStops
    hub.handleGlassesUnplugged(expectedEpoch: 1)
    precondition(hub.gestureStops == stops + 1, "Unplug must end Fn and Eye")
    print("verified glasses unplug -> reasons:", hub.voice.disconnectReasons)
    precondition(hub.voice.disconnectReasons == ["GLASSES_UNPLUG"], "Verified external glasses unplug must emit GLASSES_UNPLUG")
}}
"""


def _synthesize_tracker_token_binding_swift(tracker_block: str) -> tuple[str, str]:
    """Synthesize Swift statements to bind a 32-hex sessionToken on video and voice in CrossChannelSessionOwnershipTracker."""
    vid_bind_stmt = ""
    voc_bind_stmt = ""

    if re.search(r"^    mutating\s+func\s+observeActiveVideo\(", tracker_block, flags=re.MULTILINE):
        vid_fn_blk = extract_swift_block(tracker_block, r"^    mutating\s+func\s+observeActiveVideo\(")
        vid_sig = vid_fn_blk.split("{", 1)[0]
        if "sessionToken" in vid_sig:
            extra_cur = ", currentVoiceSessionToken: token" if "currentVoiceSessionToken" in vid_sig else ""
            vid_bind_stmt = (
                "tracker.observeActiveVideo(id: vidId, peerIp: vidIp, attachedUptime: vidTs, "
                f"currentVoiceSessionId: voiceSessionId, currentVoiceConnected: true, currentVoicePeerIp: voiceIp, sessionToken: token{extra_cur})"
            )

    if re.search(r"^    mutating\s+func\s+observeVoiceSession\(", tracker_block, flags=re.MULTILINE):
        voc_fn_blk = extract_swift_block(tracker_block, r"^    mutating\s+func\s+observeVoiceSession\(")
        voc_sig = voc_fn_blk.split("{", 1)[0]
        if "sessionToken" in voc_sig:
            extra_act = ", activeVideoSessionToken: token" if "activeVideoSessionToken" in voc_sig else ""
            voc_bind_stmt = (
                "tracker.observeVoiceSession(sessionId: voiceSessionId, connected: true, peerIp: voiceIp, "
                f"nowUptime: nowTs, activeVideo: (id: vidId, peerIp: vidIp, attachedUptime: vidTs), sessionToken: token{extra_act})"
            )

    return vid_bind_stmt, voc_bind_stmt


def build_round2_macos_lifecycle_and_vt_swift(mac_src: str) -> str:
    lock_harness_prefix = build_isolated_macos_lock_harness(
        mac_src,
        extra_methods=["toggleAutoRelock", "confirmLocalManualRecoveryAndUnshield"],
    )
    for req_fn in ("func toggleAutoRelock(", "func confirmLocalManualRecoveryAndUnshield("):
        if req_fn not in lock_harness_prefix:
            raise ValueError(f"Expected {req_fn} in extracted LockTest harness")

    tracker_block = extract_swift_block(
        mac_src,
        r"^(?:private\s+|internal\s+|public\s+)?struct CrossChannelSessionOwnershipTracker\b",
    )
    tracker_block = re.sub(r"^private\s+struct\b", "struct", tracker_block, count=1)
    vid_bind_stmt, voc_bind_stmt = _synthesize_tracker_token_binding_swift(tracker_block)

    reconciler_block = extract_swift_block(
        mac_src,
        r"^(?:private\s+|internal\s+|public\s+)?enum StartupPermissionReconciler\b",
    )

    server_block = extract_swift_block(mac_src, r"^(?:final\s+)?class IntranetH264DesktopServer\b")
    sched_vt_fn = extract_swift_block(server_block, r"^    (?:private\s+)?func scheduleBoundedVtRebuildOnCaptureQueue\(")
    rebuild_vt_fn = extract_swift_block(server_block, r"^    (?:private\s+)?func rebuildCompressionSessionOnCaptureQueue\(")
    on_poll_fn = extract_swift_block(server_block, r"^    (?:private\s+)?func onPollTickOnCaptureQueue\(")
    sched_vt_fn = re.sub(r"^    private\s+func\b", "    func", sched_vt_fn, count=1)
    rebuild_vt_fn = re.sub(r"^    private\s+func\b", "    func", rebuild_vt_fn, count=1)

    # Extract VT poll recovery block from IntranetH264DesktopServer.onPollTickOnCaptureQueue
    poll_body = extract_swift_block(
        on_poll_fn,
        r"^        if\s+scStream\s*!=\s*nil\s*&&\s*vtSession\s*==\s*nil\b",
    )

    # Pull any constants/stored vars/helper methods from IntranetH264DesktopServer referenced by the VT snippets
    vt_known = {
        "isRebuildingVtSession",
        "consecutiveVtRebuildCount",
        "pendingAsyncVtRebuildTier",
        "nextAllowedVtRebuildUptime",
        "activeClient",
        "sendSlotTargetClient",
        "encWidth",
        "encHeight",
        "currentEncodeEpoch",
        "sendSlotEncodeEpoch",
        "awaitingFirstKeyframe",
        "forceNextKeyframe",
        "pendingVideoFrames",
        "pendingVideoFrameEnqueuedUptime",
        "pendingVideoBytes",
        "droppedReferenceFrame",
        "stateLock",
        "sendSlotLock",
        "captureQueue",
        "scStream",
        "vtSession",
        "isStartingCapture",
        "hasActiveClient",
        "starts",
        "retry",
        "failUntilAttempt",
        "setupCompressionSessionOnCaptureQueue",
        "destroyCompressionSessionOnCaptureQueue",
        "teardownCaptureOnCaptureQueue",
        "attemptStartCaptureOrNotifyPermOnCaptureQueue",
        "reencodeLastPixelBufferAsKeyframeOnCaptureQueue",
        "scheduleBoundedVtRebuildOnCaptureQueue",
        "rebuildCompressionSessionOnCaptureQueue",
        "tick",
        "nowUptime",
    }
    vt_extras: dict[str, str] = {}
    changed = True
    while changed:
        changed = False
        combined_vt = "\n".join([sched_vt_fn, rebuild_vt_fn, poll_body, *vt_extras.values()])
        for tok in set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", combined_vt)):
            if tok in vt_known:
                continue
            prop_pat = rf"^    (?:private\s+)?(?:static\s+)?(?:let|var)\s+{re.escape(tok)}\b[^\n]*"
            fn_pat = rf"^    (?:private\s+)?(?:static\s+)?func\s+{re.escape(tok)}\("
            m_prop = re.search(prop_pat, server_block, flags=re.MULTILINE)
            if m_prop and "VTCompressionSession" not in m_prop.group(0) and "SCStream" not in m_prop.group(0):
                vt_extras[tok] = re.sub(r"^    private\s+", "    ", m_prop.group(0), count=1)
                vt_known.add(tok)
                changed = True
            elif re.search(fn_pat, server_block, flags=re.MULTILINE):
                blk = extract_swift_block(server_block, fn_pat)
                if "VTCompressionSessionCreate" not in blk and "SCStream(" not in blk:
                    vt_extras[tok] = re.sub(r"^    private\s+", "    ", blk, count=1)
                    vt_known.add(tok)
                    changed = True
    if "maxConsecutiveVtRebuilds" in "\n".join([sched_vt_fn, rebuild_vt_fn, poll_body]) and "maxConsecutiveVtRebuilds" not in vt_extras:
        vt_extras["maxConsecutiveVtRebuilds"] = "    static let maxConsecutiveVtRebuilds = 3"

    joined_vt_extras = "\n".join(vt_extras.values())
    bind_swift_body = ""
    if vid_bind_stmt and voc_bind_stmt:
        bind_swift_body = f"""
do {{
    let vidId = UUID()
    let vidIp = "192.168.1.42"
    let voiceIp = "10.79.241.88"
    let vidTs: TimeInterval = 103.0
    let nowTs: TimeInterval = 105.0
    let voiceSessionId: UInt64 = 1
    let token = "0123456789abcdef0123456789abcdef"
    var tracker = CrossChannelSessionOwnershipTracker()
    tracker.observeBridgePid(100)
    tracker.observeActiveVideo(
        id: vidId,
        peerIp: vidIp,
        attachedUptime: vidTs,
        currentVoiceSessionId: 0,
        currentVoiceConnected: false,
        currentVoicePeerIp: ""
    )
    {vid_bind_stmt}
    {voc_bind_stmt}
    let boundRes = tracker.canVideoOriginTerminateOrLock(
        videoOrigin: vidId,
        currentVoiceConnected: true,
        currentVoiceSessionId: voiceSessionId,
        activeVideoId: vidId
    )
    let boundVoiceTerm = tracker.evaluateVoiceTerminationOwnership(
        voiceSessionId: voiceSessionId,
        eventPeerIp: voiceIp,
        currentVoiceConnected: true,
        currentVoiceSessionId: voiceSessionId,
        activeVideo: (id: vidId, peerIp: vidIp, attachedUptime: vidTs)
    )
    print("bound matching sessionToken across different IPs -> allowEndVoiceAndLock", boundRes.allowEndVoiceAndLock, "allowDisconnectBoundVideo", boundVoiceTerm.allowDisconnectBoundVideo, "allowLockMac", boundVoiceTerm.allowLockMac)
    precondition(boundRes.allowEndVoiceAndLock, "Matching 32-hex sessionToken must authorize cross-channel end & lock even across different IPs")
    precondition(boundVoiceTerm.allowDisconnectBoundVideo && boundVoiceTerm.allowLockMac, "Matching 32-hex sessionToken must authorize voice termination to disconnect bound video & lock Mac")
}}
"""
    else:
        # Ensure we fail loudly if sessionToken binding methods are missing once main.swift has Blocker 4!
        bind_swift_body = """
// Session-token binding methods not yet present in CrossChannelSessionOwnershipTracker
preconditionFailure("CrossChannelSessionOwnershipTracker missing sessionToken binding methods")
"""

    return f"""import Foundation
import Darwin

{tracker_block}

{lock_harness_prefix}
}}

// 1) Idle disable auto-relock -> must NOT shut down voice bridge or run termination cleanup
MacSessionLockController.locked = false
let idle = LockTest()
idle.awaitingLockConfirmation = false
idle.toggleAutoRelock()
print("idle disable autolock -> cleanup", idle.didPerformShutdownCleanup, "shutdown calls", idle.supervisor.stops)
precondition(!idle.didPerformShutdownCleanup && idle.supervisor.stops == 0, "Idle toggleAutoRelock must NOT stop supervisor")

// 2) Manual local recovery unshield (no pending quit) -> must NOT shut down voice bridge
let manual = LockTest()
manual.confirmLocalManualRecoveryAndUnshield()
print("manual unshield (no quit) -> cleanup", manual.didPerformShutdownCleanup, "shutdown calls", manual.supervisor.stops)
precondition(!manual.didPerformShutdownCleanup && manual.supervisor.stops == 0, "Manual unshield must NOT stop supervisor")

// 3) Live session quit with unconfirmed screen lock -> retries >= 2 within 2.5s, restores backlight behind shield, enters interactive retry mode
MacSessionLockController.locked = false
let liveQuit = LockTest()
liveQuit.awaitingLockConfirmation = false
liveQuit.wasConnected = true
liveQuit.performGracefulShutdownAndCleanup()
liveQuit.pendingAppTerminateReply = true
liveQuit.ensureTerminationLockWatchRunning()
RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.5))
print(
    "live session quit, no lock reply in 2.5s -> requests",
    liveQuit.lockController.retries,
    "interactive",
    liveQuit.privacyShield.isInteractiveRetryMode,
    "dimmed",
    liveQuit.backlight.isDimmedByApp,
    "shield",
    liveQuit.privacyShield.visible
)
precondition(
    liveQuit.lockController.retries >= 2 &&
    liveQuit.privacyShield.isInteractiveRetryMode &&
    !liveQuit.backlight.isDimmedByApp &&
    liveQuit.privacyShield.visible,
    "Live session quit must retry lock, restore backlight behind shield, and show interactive recovery"
)
liveQuit.terminationWatchTimer?.invalidate()
liveQuit.fastPollTimer?.invalidate()

// 4) CrossChannelSessionOwnershipTracker: unbound different IP & unbound same egress IP (2s apart) MUST be false; bound sessionToken MUST be true
do {{
    let vid = (id: UUID(), peerIp: "192.168.1.42", attachedUptime: 103.0)
    for (name, ip, ts) in [
        ("unbound different IP (2s apart)", "192.168.1.43", 105.0),
        ("unbound same egress IP (2s apart)", "192.168.1.42", 105.0),
        ("unbound different IP (>8s apart)", "192.168.1.43", 115.0)
    ] {{
        var tracker = CrossChannelSessionOwnershipTracker()
        tracker.observeBridgePid(100)
        tracker.observeActiveVideo(
            id: vid.id,
            peerIp: vid.peerIp,
            attachedUptime: vid.attachedUptime,
            currentVoiceSessionId: 0,
            currentVoiceConnected: false,
            currentVoicePeerIp: ""
        )
        tracker.observeActiveVideo(
            id: vid.id,
            peerIp: vid.peerIp,
            attachedUptime: vid.attachedUptime,
            currentVoiceSessionId: 1,
            currentVoiceConnected: true,
            currentVoicePeerIp: ip
        )
        tracker.observeVoiceSession(
            sessionId: 1,
            connected: true,
            peerIp: ip,
            nowUptime: ts,
            activeVideo: vid
        )
        let result = tracker.canVideoOriginTerminateOrLock(
            videoOrigin: vid.id,
            currentVoiceConnected: true,
            currentVoiceSessionId: 1,
            activeVideoId: vid.id
        )
        print(name, "-> allowEndVoiceAndLock", result.allowEndVoiceAndLock)
        precondition(!result.allowEndVoiceAndLock, "Unbound video origin must NEVER terminate active voice or lock Mac: \\(name)")
    }}
}}
{bind_swift_body}

// 5) VT encoder rebuild: 1st setup fails, 2nd succeeds -> recovers automatically; 3 consecutive failures -> triggers capture restart
final class VtConn {{ var isAlive = true }}
final class VtRebuildHarness {{
    var isRebuildingVtSession = false
    var consecutiveVtRebuildCount = 0
    var pendingAsyncVtRebuildTier: Int? = nil
    var nextAllowedVtRebuildUptime: TimeInterval = 0
    var activeClient: VtConn? = VtConn()
    var sendSlotTargetClient: VtConn? = nil
    var encWidth = 3024
    var encHeight = 1964
    var currentEncodeEpoch: UInt64 = 2
    var sendSlotEncodeEpoch: UInt64 = 2
    var awaitingFirstKeyframe = false
    var forceNextKeyframe = false
    var pendingVideoFrames: [Data] = []
    var pendingVideoFrameEnqueuedUptime: [TimeInterval] = []
    var pendingVideoBytes = 0
    var droppedReferenceFrame = false
    let stateLock = NSLock()
    let sendSlotLock = NSLock()
    let captureQueue = DispatchQueue.main
    var scStream: Int? = 1
    var vtSession: Int? = 1
    var isStartingCapture = false
    var hasActiveClient = true
    var starts = 0
    var retry = 0
    var failUntilAttempt = 1
{joined_vt_extras}

    func setupCompressionSessionOnCaptureQueue(width: Int, height: Int, initialTier: Int) -> Bool {{
        destroyCompressionSessionOnCaptureQueue()
        starts += 1
        if starts <= failUntilAttempt {{
            return false
        }}
        vtSession = 2
        consecutiveVtRebuildCount = 0
        pendingAsyncVtRebuildTier = nil
        return true
    }}

    func destroyCompressionSessionOnCaptureQueue() {{ vtSession = nil }}
    func teardownCaptureOnCaptureQueue() {{
        scStream = nil
        vtSession = nil
        isRebuildingVtSession = false
        consecutiveVtRebuildCount = 0
        pendingAsyncVtRebuildTier = nil
        nextAllowedVtRebuildUptime = 0
    }}
    func attemptStartCaptureOrNotifyPermOnCaptureQueue() {{
        retry += 1
        scStream = 1
        vtSession = 3
    }}
    func reencodeLastPixelBufferAsKeyframeOnCaptureQueue() {{}}

    func tick(_ nowUptime: TimeInterval) {{
{poll_body}
    }}

{sched_vt_fn}

{rebuild_vt_fn}
}}

do {{
    let h1 = VtRebuildHarness()
    h1.failUntilAttempt = 1
    h1.sendSlotTargetClient = h1.activeClient
    let baseNow = ProcessInfo.processInfo.systemUptime
    h1.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: 1, nowUptime: baseNow)
    for i in 1...120 {{
        h1.tick(baseNow + Double(i) * 0.1)
    }}
    print("VT 1st fail -> 2nd succeed: starts=\\(h1.starts) retry=\\(h1.retry) vtNil=\\(h1.vtSession == nil) pendingTier=\\(String(describing: h1.pendingAsyncVtRebuildTier))")
    precondition(
        h1.starts == 2 && h1.vtSession != nil && h1.pendingAsyncVtRebuildTier == nil,
        "Expected 1st VT setup failure to recover on 2nd attempt without user reconnect"
    )
}}

do {{
    let h3 = VtRebuildHarness()
    h3.failUntilAttempt = 99
    h3.sendSlotTargetClient = h3.activeClient
    let baseNow = ProcessInfo.processInfo.systemUptime
    h3.scheduleBoundedVtRebuildOnCaptureQueue(targetTier: 1, nowUptime: baseNow)
    for i in 1...180 {{
        h3.tick(baseNow + Double(i) * 0.1)
        if h3.retry >= 1 {{ break }}
    }}
    print("VT 3 consecutive failures -> starts=\\(h3.starts) captureRestarts=\\(h3.retry)")
    precondition(h3.starts >= 3 && h3.retry >= 1, "Expected >=3 consecutive VT failures to trigger capture restart")
}}

// 6) StartupPermissionReconciler: full 16-combination matrix (same_build / known_upgrade / legacy_migration / fresh_install × 4 (sc, ax) combos)
{reconciler_block}

do {{
    let oldSha = String(repeating: "a", count: 64)
    let curSha = String(repeating: "b", count: 64)
    let contexts: [(StartupPermissionReconciler.LaunchKind, [String: Any], Bool)] = [
        (.sameBuild, ["last_exec_sha256": curSha, "ever_granted_sc": true, "ever_granted_ax": true], true),
        (.knownUpgrade, ["last_exec_sha256": oldSha, "ever_granted_sc": true, "ever_granted_ax": true], true),
        (.legacyMigration, [:], true),
        (.freshInstall, [:], false),
    ]
    for (expectedKind, initStamp, hasPrior) in contexts {{
        for sc in [false, true] {{
            for ax in [false, true] {{
                let d = StartupPermissionReconciler.evaluate(
                    execSha: curSha,
                    stamp: initStamp,
                    hasPriorInstallEvidence: hasPrior,
                    scGranted: sc,
                    axGranted: ax
                )
                let expActions: [Bool]
                switch expectedKind {{
                case .sameBuild:
                    expActions = [false, false, false, false]
                case .knownUpgrade, .legacyMigration:
                    expActions = [!sc, !sc, !ax, !ax]
                case .freshInstall:
                    expActions = [false, !sc, false, !ax]
                }}
                let gotActions = [d.resetSc, d.promptSc, d.resetAx, d.promptAx]
                print("perm_matrix \\(expectedKind.rawValue) sc=\\(sc) ax=\\(ax) -> kind=\\(d.kind.rawValue) actions=\\(gotActions)")
                precondition(
                    d.kind == expectedKind && gotActions == expActions,
                    "16-combo StartupPermissionReconciler mismatch for \\(expectedKind.rawValue) sc=\\(sc) ax=\\(ax): got kind=\\(d.kind.rawValue) actions=\\(gotActions) expected=\\(expActions)"
                )
            }}
        }}
    }}
}}
"""


def build_canvas_swift(ios_src: str) -> str:
    cfg_fn = extract_swift_block(
        ios_src, r"^    @discardableResult\s*\n    func configureStreamFormat\(|^    func configureStreamFormat\("
    )
    recover_fn = extract_swift_block(ios_src, r"^    func recoverVideoPresentationIfNeeded\(")
    enqueue_fn = extract_swift_block(ios_src, r"^    private func enqueueSampleToDecoder\(")
    audio_fn = extract_swift_block(ios_src, r"^    private func scheduleDownlinkBufferOnQueue\(")

    recover_fn = recover_fn.replace("CMSampleBuffer?", "MockSample?")
    enqueue_fn = (
        enqueue_fn.replace("if #available(iOS 17.0, *),", "if")
        .replace("AVSampleBufferVideoRenderer", "MockVideoRenderer")
        .replace("CMSampleBufferGetPresentationTimeStamp(sbuf)", "sbuf.pts")
        .replace("CMSampleBuffer", "MockSample")
    )

    return f"""import Foundation
import CoreGraphics
import CoreMedia

enum CATransaction {{
    static func begin() {{}}
    static func commit() {{}}
    static func setDisableActions(_ b: Bool) {{}}
}}

struct MockSample {{
    let id: Int
    let pts: CMTime
}}

final class MockVideoRenderer {{
    enum Status {{ case unknown, rendering, failed }}
    var status: Status = .rendering
    var requiresFlushToResumeDecoding = false
    var isReadyForMoreMediaData = true
    var enqueued: [Int] = []
    func flush() {{}}
    func flush(removingDisplayedImage: Bool, completionHandler: (() -> Void)?) {{ completionHandler?() }}
    func enqueue(_ sbuf: MockSample) {{ enqueued.append(sbuf.id) }}
}}

final class FakeVideoLayer {{
    enum Status {{ case unknown, rendering, failed }}
    var frame = CGRect(x: 0, y: 0, width: 100, height: 80)
    var status: Status = .rendering
    var isReadyForMoreMediaData = true
    var enqueued: [Int] = []
    func flush() {{}}
    func flushAndRemoveImage() {{}}
    func enqueue(_ sbuf: MockSample) {{ enqueued.append(sbuf.id) }}
}}

final class CanvasHarness {{
    let videoLayer = FakeVideoLayer()
    let imageLayer = FakeVideoLayer()
    let renderStateLock = NSLock()
    let videoRenderQueue = DispatchQueue(label: "test.canvas.render")
    var boxedSampleRenderer: AnyObject? = nil
    var logicalSize = CGSize(width: 100, height: 80)
    var normCursor = CGPoint.zero
    var userTouchingCursor = false
    var hasVideoFrame = true
    var showImage = true
    var phoneBackgroundPaused = false
    var isActivelyPlayingLive = true
    var needsLiveKeyframe = false
    var offMainRenderAllowed = true
    var primedForOffMain = true
    var mainBootstrapPending = false
    var streamEpoch: UInt64 = 5
    var formatVersion: UInt64 = 2
    var renderEpoch: UInt64 = 1
    var desktopContentGeneration: UInt64 = 0
    var previewedStreamEpoch: UInt64 = 0
    var previewedFormatVersion: UInt64 = 0
    var onNeedVideoKeyframe: (() -> Void)?
    var onDecoderFailedNeedKeyframe: (() -> Void)?
    var onVideoFrameEnqueuedForDisplay: ((CMTime, UInt64) -> Void)?
    var onPostUnlockKeyframeDisplayed: ((UInt64) -> Void)?

    func applyGeometryNoTransaction() {{}}
    func applyCursorPositionNoTransaction() {{}}
    func updateLayerVisibilityNoTransaction() {{}}
    func flushVideoLayerAndRenderer(removeImage: Bool) {{}}

{cfg_fn}

{recover_fn}

{enqueue_fn}

    func deliverSample(_ sbuf: MockSample, isKeyframe: Bool, streamEpoch sEpoch: UInt64, formatVersion sFmt: UInt64) {{
        enqueueSampleToDecoder(
            sbuf,
            isKeyframe: isKeyframe,
            isStaticPreview: false,
            sampleStreamEpoch: sEpoch,
            sampleFormatVersion: sFmt
        )
    }}
}}

// 1) Legacy layer path + 121x active re-register + stale format 1 IDR rejection
do {{
    let view = CanvasHarness()
    var req = 0
    view.onNeedVideoKeyframe = {{ req += 1 }}
    let samplePreview = MockSample(id: 7, pts: CMTime(value: 0, timescale: 60))
    for _ in 0..<121 {{
        view.recoverVideoPresentationIfNeeded(
            streamEpoch: 5,
            formatVersion: 2,
            logicalSize: view.logicalSize,
            normCursor: .zero,
            userTouching: false,
            cachedKeyframe: samplePreview,
            cachedEpoch: 5,
            cachedFormatVer: 2,
            forceFlush: false
        )
    }}
    print("active re-register 121 preview", view.videoLayer.enqueued.count, "idr requests", req)
    precondition(view.videoLayer.enqueued.isEmpty && req == 0, "Active live canvas must not re-inject cached IDR")

    // Late stale IDR from format 1 arriving on stream 5 while canvas is already at (5, 2)
    view.recoverVideoPresentationIfNeeded(
        streamEpoch: 5,
        formatVersion: 1,
        logicalSize: view.logicalSize,
        normCursor: .zero,
        userTouching: false,
        cachedKeyframe: samplePreview,
        cachedEpoch: 5,
        cachedFormatVer: 1,
        forceFlush: false
    )
    view.deliverSample(MockSample(id: 99, pts: CMTime(value: 1, timescale: 60)), isKeyframe: true, streamEpoch: 5, formatVersion: 1)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    print("legacy path stale format 1 IDR enqueued", view.videoLayer.enqueued.count, "canvas now", view.streamEpoch, view.formatVersion)
    precondition(view.videoLayer.enqueued.isEmpty && view.streamEpoch == 5 && view.formatVersion == 2, "Stale format 1 IDR must NEVER downgrade canvas formatVersion")
}}

// 2) Modern off-main renderer path: queued format-1 task invalidated when configureStreamFormat advances to format 2
do {{
    let view = CanvasHarness()
    let renderer = MockVideoRenderer()
    view.boxedSampleRenderer = renderer
    view.streamEpoch = 5
    view.formatVersion = 1
    view.isActivelyPlayingLive = false
    view.needsLiveKeyframe = true

    let gate = DispatchSemaphore(value: 0)
    view.videoRenderQueue.async {{
        gate.wait()
    }}
    // Enqueue late format 1 IDR while renderQueue is busy, then immediately advance authoritative format to (5, 2)
    view.deliverSample(MockSample(id: 101, pts: CMTime(value: 1, timescale: 60)), isKeyframe: true, streamEpoch: 5, formatVersion: 1)
    let advanced = view.configureStreamFormat(streamEpoch: 5, formatVersion: 2)
    precondition(advanced, "configureStreamFormat(5, 2) must advance from (5, 1)")
    gate.signal()
    view.videoRenderQueue.sync {{}}
    print("off-main queued format 1 invalidated enqueued", renderer.enqueued.count, "canvas now", view.streamEpoch, view.formatVersion)
    precondition(renderer.enqueued.isEmpty && view.streamEpoch == 5 && view.formatVersion == 2, "Queued old-format render closure must be invalidated on format advance")
}}

struct AVAudioPCMBuffer {{}}
struct ObjCExceptionCatcher {{
    static func catchException(_ closure: () -> Void) -> String? {{
        closure()
        return nil
    }}
}}
final class Player {{
    var isPlaying = false
    func play() {{ isPlaying = true }}
    func scheduleBuffer(_ pcmBuf: AVAudioPCMBuffer, completion: () -> Void) {{}}
}}
final class TestAudio {{
    var playerNode = Player()
    var audioEngine = (isRunning: true, id: 0)
    var inFlightDownlinkBuffers = 0
    var engineGeneration: UInt64 = 1
    var isAudioInterrupted = false
    var audioPlaybackReady = false
    var engineConfigDirty = true
    var speakerMutedForSilentSafety = false
    let audioQueue = DispatchQueue.main
    func handleAudioEngineExceptionOnQueue() {{}}

{audio_fn}

    func runCheck() {{
        scheduleDownlinkBufferOnQueue(AVAudioPCMBuffer())
        print("route dirty while engine running, play", playerNode.isPlaying)
        precondition(!playerNode.isPlaying)
        audioPlaybackReady = true
        engineConfigDirty = false
        isAudioInterrupted = true
        scheduleDownlinkBufferOnQueue(AVAudioPCMBuffer())
        print("interruption, play", playerNode.isPlaying)
        precondition(!playerNode.isPlaying)
        isAudioInterrupted = false
        scheduleDownlinkBufferOnQueue(AVAudioPCMBuffer())
        print("route confirmed, play", playerNode.isPlaying)
        precondition(playerNode.isPlaying)
    }}
}}
TestAudio().runCheck()
"""


AUDIO_C_SOURCE = r"""#include "phud_voice_proto.h"
#include <stdio.h>
#include <stdlib.h>

int main(void) {
    phud_float_ring_t ring;
    phud_resampler_state_t rs;
    phud_float_ring_init(&ring, 16000u);
    phud_resampler_state_init(&rs);
    float old_samples[640], newer_samples[640], out_buf[960];
    for (int i = 0; i < 640; i++) {
        old_samples[i] = 0.25f;
        newer_samples[i] = -0.25f;
    }
    phud_float_ring_ingest_floats_unclamped(&ring, old_samples, 640, 16000u);
    phud_float_ring_mark_handover_cut(&ring);
    phud_float_ring_ingest_floats_unclamped(&ring, newer_samples, 640, 16000u);
    phud_resampler_render(&rs, &ring, 48000.0, out_buf, 960);
    int pos = 0, neg = 0;
    for (int i = 0; i < 960; i++) {
        pos += (out_buf[i] > 0.0f);
        neg += (out_buf[i] < 0.0f);
    }
    printf("first 20ms after simulated switch, old-positive=%d new-negative=%d\n", pos, neg);
    if (pos != 0 || neg != 960) {
        fprintf(stderr, "ERROR: expected old-positive=0 new-negative=960, got pos=%d neg=%d\n", pos, neg);
        return 1;
    }
    return 0;
}
"""


def compile_swift(src_file: Path, out_bin: Path) -> None:
    arch = platform.machine() or "x86_64"
    if arch == "amd64":
        arch = "x86_64"
    targets = [f"{arch}-apple-macos14.0", f"{arch}-apple-macos13.0"]
    last_err = ""
    for target in targets:
        res = subprocess.run(
            ["swiftc", "-target", target, "-lz", str(src_file), "-o", str(out_bin)],
            capture_output=True,
            text=True,
            timeout=180,
        )
        if res.returncode == 0:
            return
        last_err = f"target={target}:\n{res.stdout}\n{res.stderr}"
    raise RuntimeError(f"Failed to compile {src_file.name}:\n{last_err}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path, help="Path to pocket-mac-hud repository root")
    parser.add_argument("--ipa", type=Path, default=None, help="Optional built iOS IPA for OTA HTTP verification")
    parser.add_argument("--version", default="1.8.6", help="Expected marketing version string")
    parser.add_argument("--emit-only", type=Path, default=None, help="Emit generated sources to directory without running swiftc")
    parser.add_argument("--out", type=Path, default=None, help="Optional output log path")
    args = parser.parse_args()

    root = args.repo.resolve()
    mac_src = (root / "corp-voice/macos/PocketHUDVoiceApp/main.swift").read_text(encoding="utf-8")
    ios_src = (root / "corp-voice/ios/PocketHUDVoiceiOS/AppMain.swift").read_text(encoding="utf-8")
    bridge_inc = root / "corp-voice/macos/VoiceBridge"

    swift_cases = {
        "handoff_and_mkcases": build_handoff_and_mkcases_swift(mac_src, args.ipa, args.version),
        "pair": build_pair_swift(ios_src),
        "repro": build_repro_swift(ios_src, mac_src),
        "canvas": build_canvas_swift(ios_src),
        "round2_macos_lifecycle_and_vt": build_round2_macos_lifecycle_and_vt_swift(mac_src),
    }

    if args.emit_only is not None:
        args.emit_only.mkdir(parents=True, exist_ok=True)
        for name, code in swift_cases.items():
            (args.emit_only / f"{name}.swift").write_text(code, encoding="utf-8")
        (args.emit_only / "audio_switch.c").write_text(AUDIO_C_SOURCE, encoding="utf-8")
        return 0

    logs: list[str] = []

    def record(line: str) -> None:
        print(line, flush=True)
        logs.append(line)

    with tempfile.TemporaryDirectory(prefix="armux-apple-checks-") as tmp:
        work = Path(tmp)

        # Always run C11 audio handover cut check (supported on both Linux and macOS)
        record("=== audio_switch (C11)")
        audio_c = work / "audio_switch.c"
        audio_bin = work / "audio_switch"
        audio_c.write_text(AUDIO_C_SOURCE, encoding="utf-8")
        cc = os.environ.get("CC", "cc")
        subprocess.run(
            [cc, "-O2", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(bridge_inc), str(audio_c), "-o", str(audio_bin)],
            check=True,
        )
        out = subprocess.check_output([str(audio_bin)], text=True).strip()
        record(out)

        if sys.platform == "darwin" and shutil.which("swiftc"):
            for name, code in swift_cases.items():
                record(f"=== {name} (Swift)")
                sf = work / f"{name}.swift"
                bf = work / name
                sf.write_text(code, encoding="utf-8")
                compile_swift(sf, bf)
                out = subprocess.check_output([str(bf)], cwd=work, text=True, timeout=45).strip()
                record(out)
        elif sys.platform == "darwin":
            raise RuntimeError("swiftc not found on macOS runner")

    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text("\n".join(logs) + "\n", encoding="utf-8")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
