import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Network
import QuartzCore
import SwiftUI
import UIKit

// MARK: - PocketHUD-Voice iOS v1.6.4-beta1 All-in-One (Turbo Montgomery ARD + Zero-Lag CALayer Canvas + Parallel Connect + HID Air-Pointer)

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

// MARK: - Direct GPU CALayer Canvas + External HID Air-Pointer / Scroll Support

final class DesktopCanvasUIView: UIView {
    private let imageLayer = CALayer()
    private let cursorLayer = CALayer()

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
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                imageLayer.isHidden = !showImage
                cursorLayer.isHidden = !showImage
                CATransaction.commit()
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

    private var logicalSize = CGSize(width: 1280, height: 800)
    private var cursorPos = CGPoint(x: 640, y: 400)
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
        layer.addSublayer(imageLayer)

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
        super.layoutSubviews()
        updateLayerFrames()
    }

    func renderFrame(_ cgImg: CGImage, logicalSize: CGSize, cursor: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = cgImg
        let sizeChanged = (self.logicalSize != logicalSize)
        self.logicalSize = logicalSize
        self.cursorPos = cursor
        imageLayer.isHidden = !showImage
        cursorLayer.isHidden = !showImage
        if sizeChanged || imageLayer.frame.isEmpty {
            applyGeometryNoTransaction()
        } else {
            applyCursorPositionNoTransaction()
        }
        CATransaction.commit()
    }

    func renderCursor(_ cursor: CGPoint, logicalSize: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.cursorPos = cursor
        self.logicalSize = logicalSize
        applyCursorPositionNoTransaction()
        CATransaction.commit()
    }

    func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        cursorLayer.isHidden = true
        CATransaction.commit()
    }

    private func updateLayerFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometryNoTransaction()
        CATransaction.commit()
    }

    private func applyGeometryNoTransaction() {
        let W = bounds.width
        let H = bounds.height
        guard W > 1, H > 1 else { return }
        let fw = max(1.0, logicalSize.width)
        let fh = max(1.0, logicalSize.height)
        let dw: CGFloat
        let dh: CGFloat
        let ox: CGFloat
        let oy: CGFloat
        if fillFullScreen {
            dw = W
            dh = H
            ox = 0
            oy = 0
        } else {
            let scale = min(W / fw, H / fh)
            dw = fw * scale
            dh = fh * scale
            ox = (W - dw) * 0.5
            oy = (H - dh) * 0.5
        }
        imageLayer.frame = CGRect(x: ox, y: oy, width: dw, height: dh)
        cursorLayer.position = CGPoint(
            x: ox + (cursorPos.x / fw) * dw,
            y: oy + (cursorPos.y / fh) * dh
        )
    }

    private func applyCursorPositionNoTransaction() {
        let r = imageLayer.frame
        guard r.width > 1, r.height > 1 else { return }
        let fw = max(1.0, logicalSize.width)
        let fh = max(1.0, logicalSize.height)
        cursorLayer.position = CGPoint(
            x: r.minX + (cursorPos.x / fw) * r.width,
            y: r.minY + (cursorPos.y / fh) * r.height
        )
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
        if abs(delta) >= 18 {
            scrollAccumY = ty
            SharedVoiceDesktopHub.shared.routeScroll(up: delta > 0)
        }
    }
}

struct DesktopCanvasRepresentable: UIViewRepresentable {
    @ObservedObject var vnc: IOSBuiltinVncEngine
    var fillFullScreen: Bool
    var showImage: Bool
    var enableHIDInput: Bool

    func makeUIView(context: Context) -> DesktopCanvasUIView {
        let v = DesktopCanvasUIView()
        v.fillFullScreen = fillFullScreen
        v.showImage = showImage
        v.enableHIDInput = enableHIDInput
        vnc.registerCanvas(v)
        return v
    }

    func updateUIView(_ uiView: DesktopCanvasUIView, context: Context) {
        uiView.fillFullScreen = fillFullScreen
        uiView.showImage = showImage
        uiView.enableHIDInput = enableHIDInput
        vnc.registerCanvas(uiView)
    }
}

/// Absorbs 100% of direct pocket finger/thigh touches while STILL forwarding external Bluetooth/HID air-pointer hover, clicks & scroll!
final class PocketLockAbsorberUIView: UIView {
    private var lastHoverLoc: CGPoint?
    private var scrollAccumY: CGFloat = 0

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

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}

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

// MARK: - Built-in C11 Apple ARD Type-30 VNC Engine Wrapper (Turbo Pipeline + Latest-Frame Latch + Coalesced 60Hz Input)

final class IOSBuiltinVncEngine: ObservableObject {
    @Published var connected = false
    @Published var connecting = false
    @Published var hasFirstFrame = false
    @Published var fbSize = CGSize(width: 1280, height: 800)
    @Published var errorMessage = ""
    @Published var prefer16BitTurbo: Bool = UserDefaults.standard.bool(forKey: "armux_vnc_16bit_turbo")

    private(set) var cursorPos = CGPoint(x: 640, y: 400)
    private(set) var latestDesktopImage: CGImage?

    private var rfbPtr: OpaquePointer?
    private let ptrLock = NSLock()
    private var running = false
    private var connectAttemptId: UInt64 = 0

    private let canvases = NSHashTable<DesktopCanvasUIView>.weakObjects()
    private let frameLock = NSLock()
    private var pendingImage: CGImage?
    private var pendingLogicalSize = CGSize(width: 1280, height: 800)
    private var framePushScheduled = false

    private let inputQueue = DispatchQueue(label: "com.pockethud.voice.vnc.input", qos: .userInteractive)
    private let pointerLock = NSLock()
    private var pendingPointerXY: (UInt16, UInt16)?
    private var pointerDrainScheduled = false

    func setPrefer16BitTurbo(_ enabled: Bool) {
        prefer16BitTurbo = enabled
        UserDefaults.standard.set(enabled, forKey: "armux_vnc_16bit_turbo")
    }

    func registerCanvas(_ view: DesktopCanvasUIView) {
        if !canvases.contains(view) {
            canvases.add(view)
        }
        if let img = latestDesktopImage {
            view.renderFrame(img, logicalSize: fbSize, cursor: cursorPos)
        }
    }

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
        let use16Bit: Int32 = prefer16BitTurbo ? 1 : 0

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
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self else { return }
                            self.ptrLock.lock()
                            let match = self.running && (self.connectAttemptId == myAttempt)
                            self.ptrLock.unlock()
                            if match {
                                self.connecting = false
                                self.connected = false
                                self.errorMessage = finalMsg.isEmpty ? "桌面连接失败" : finalMsg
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
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        var bmpCtx: CGContext?
        var ctxW: Int32 = 0
        var ctxH: Int32 = 0

        while true {
            ptrLock.lock()
            let isRun = running && (rfbPtr == cli) && (connectAttemptId == attemptId)
            ptrLock.unlock()
            if !isRun { break }

            let stepRc = phud_rfb_step(cli)
            if stepRc < 0 { break }
            if stepRc == 1 {
                // Coalesce burst micro-updates already buffered in kernel socket (up to 4 packets / 6ms)
                let burstDeadline = CFAbsoluteTimeGetCurrent() + 0.006
                var coalesced = 0
                while coalesced < 4 && CFAbsoluteTimeGetCurrent() < burstDeadline && phud_rfb_has_pending_data(cli) == 1 {
                    let nextRc = phud_rfb_step(cli)
                    if nextRc < 0 { break }
                    coalesced += 1
                }

                var lw: Int32 = 0
                var lh: Int32 = 0
                _ = phud_rfb_get_dimensions(cli, &lw, &lh)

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

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let match = self.running && (self.connectAttemptId == attemptId)
            self.ptrLock.unlock()
            if match {
                self.connected = false
                self.connecting = false
                self.hasFirstFrame = false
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
        latestDesktopImage = cgImg
        if fbSize != sz {
            fbSize = sz
        }
        if !hasFirstFrame {
            hasFirstFrame = true
        }
        for canvas in canvases.allObjects {
            canvas.renderFrame(cgImg, logicalSize: sz, cursor: cursorPos)
        }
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
        for canvas in canvases.allObjects {
            canvas.clearFrame()
        }
    }

    func moveRelative(dx: CGFloat, dy: CGFloat) {
        guard connected else { return }
        let nx = max(0, min(fbSize.width - 1, cursorPos.x + dx))
        let ny = max(0, min(fbSize.height - 1, cursorPos.y + dy))
        cursorPos = CGPoint(x: nx, y: ny)
        for canvas in canvases.allObjects {
            canvas.renderCursor(cursorPos, logicalSize: fbSize)
        }
        enqueueCoalescedPointer(ux: UInt16(nx), uy: UInt16(ny))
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
            let nx = max(0, min(fbSize.width - 1, np.x * fbSize.width))
            let ny = max(0, min(fbSize.height - 1, np.y * fbSize.height))
            cursorPos = CGPoint(x: nx, y: ny)
            for canvas in canvases.allObjects {
                canvas.renderCursor(cursorPos, logicalSize: fbSize)
            }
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

    func sendKeysym(_ keysym: UInt32) {
        inputQueue.async { [weak self] in
            guard let self = self else { return }
            self.ptrLock.lock()
            let p = self.rfbPtr
            self.ptrLock.unlock()
            if let cli = p {
                _ = phud_rfb_send_key(cli, 1, keysym)
                usleep(10_000)
                _ = phud_rfb_send_key(cli, 0, keysym)
                _ = phud_rfb_request_update(cli, 1)
            }
        }
    }
}

// MARK: - Shared Session Coordinator + iOS 16+ Independent Dual-WindowScene AR Glasses Engine

final class SharedVoiceDesktopHub: ObservableObject {
    static let shared = SharedVoiceDesktopHub()

    let voice = IOSDuplexAudioEngine()
    let vnc = IOSBuiltinVncEngine()
    @Published var externalGlassesConnected: Bool = (UIScreen.screens.count > 1)
    @Published var externalResolutionLabel: String = ""
    @Published var glassesFillFullScreen: Bool = {
        if UserDefaults.standard.object(forKey: "armux_glasses_fill_16_9") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "armux_glasses_fill_16_9")
    }()
    @Published var phonePocketLocked: Bool = false
    @Published var phoneManualBlackout: Bool = false
    @Published var hidePhoneSystemBars: Bool = false
    @Published var incomingDeepLink: String = ""

    weak var phoneScreen: UIScreen?
    weak var phoneHostingController: UIViewController?
    private var pendingUnplugWorkItem: DispatchWorkItem?

    private init() {}

    var isAnySessionActive: Bool {
        voice.connected || vnc.connected || voice.connecting || vnc.connecting
    }

    var shouldDimPhoneScreen: Bool {
        (voice.connected || vnc.connected) && (externalGlassesConnected || phonePocketLocked || phoneManualBlackout)
    }

    func toggleGlassesFillMode() {
        glassesFillFullScreen.toggle()
        UserDefaults.standard.set(glassesFillFullScreen, forKey: "armux_glasses_fill_16_9")
    }

    func setPhoneSystemBarsHidden(_ hidden: Bool) {
        if hidePhoneSystemBars != hidden {
            hidePhoneSystemBars = hidden
        }
        phoneHostingController?.setNeedsStatusBarAppearanceUpdate()
        phoneHostingController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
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
        let hideBars = (voice.connected || vnc.connected) && (phonePocketLocked || externalGlassesConnected || phoneManualBlackout)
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
        if voice.connected || vnc.connected {
            phonePocketLocked = false
            phoneManualBlackout = false
            vnc.stop()
            voice.userDisconnect(reason: "检测到头显拔出，已自动断开并把电脑重新锁屏")
        }
        reapplyPhonePowerAndBrightnessPolicy()
    }

    func routePointerDelta(rawDx: CGFloat, rawDy: CGFloat, surfaceWidth: CGFloat) {
        let stepDist = hypot(rawDx, rawDy)
        guard stepDist > 0 else { return }
        let baseGain = vnc.connected
            ? max(1.85, (vnc.fbSize.width / max(360.0, surfaceWidth)) * 0.55)
            : 1.85
        let accel = min(2.15, 1.0 + stepDist * 0.032)
        let dx = rawDx * baseGain * accel
        let dy = rawDy * baseGain * accel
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

    func routeMouseClick(rightButton: Bool) {
        if vnc.connected {
            vnc.click(buttonMask: rightButton ? 4 : 1)
        } else if voice.connected {
            UIImpactFeedbackGenerator(style: rightButton ? .medium : .light).impactOccurred()
            voice.sendCommand(rightButton ? "MOUSE_CLICK:2" : "MOUSE_CLICK:1", haptic: false)
        }
    }

    func routeScroll(up: Bool) {
        if vnc.connected {
            vnc.scroll(up: up)
        } else if voice.connected {
            voice.sendCommand(up ? "MOUSE_CLICK:4" : "MOUSE_CLICK:5", haptic: false)
        }
    }
}

struct ExternalGlassesDesktopView: View {
    @ObservedObject var hub: SharedVoiceDesktopHub
    @ObservedObject var vnc: IOSBuiltinVncEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea(.all)
            if vnc.hasFirstFrame {
                DesktopCanvasRepresentable(
                    vnc: vnc,
                    fillFullScreen: hub.glassesFillFullScreen,
                    showImage: true,
                    enableHIDInput: false
                )
                .ignoresSafeArea(.all)
            } else if vnc.connecting {
                VStack(spacing: 12) {
                    Text("🕶️ ARMux 正在极速解锁并拉取 Mac 桌面...")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                    Text("连接成功后将自动以 100% 电脑原生视野铺满头显")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.65))
                }
            } else if !vnc.errorMessage.isEmpty {
                VStack(spacing: 10) {
                    Text("⚠️ 暂未接通电脑屏幕共享 (:5900)")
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
                    Text("请在手机端点击「🚀 一键连接」· 开启揣兜模式后头显画面保持常亮")
                        .font(.system(size: 16.5, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.68))
                }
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
        ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()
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

// MARK: - GitHub Release Version Checker (v1.6.4)

final class IOSGitHubUpdater: ObservableObject {
    static let currentVersion = "1.6.4"
    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var ipaDownloadUrl = ""
    @Published var releaseUrl = "https://github.com/xinna2001/armux/releases"
    @Published var manualCheckFeedback = ""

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

    func check(safeEdition: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            manualCheckFeedback = "正在检查 GitHub 最新版本..."
        }
        guard let url = URL(string: "https://api.github.com/repos/xinna2001/armux/releases?per_page=10") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ARMux-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let d = data,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
                if userInitiated {
                    DispatchQueue.main.async {
                        self?.manualCheckFeedback = "检查失败：\(err?.localizedDescription ?? "请检查网络")"
                    }
                }
                return
            }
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
                            ? "发现新版本 v\(ver)！点击上方横幅即可用 SideStore 一键覆盖更新"
                            : "✅ 当前已是最新版本 v\(Self.currentVersion)"
                    }
                }
                break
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
    @Published var connected = false
    @Published var connecting = false
    @Published var muted = false
    @Published var statusMessage = ""
    @Published var activeHost = ""
    @Published var feishuStatusMessage = ""
    @Published var lastMeetingUrl = ""
    @Published var macVncUser = UserDefaults.standard.string(forKey: "saved_mac_user") ?? "bytedance"

    private var connection: NWConnection?
    private var candidateConnections: [NWConnection] = []
    private var voiceAttemptId: UInt64 = 0
    private var voiceFailedCount: Int = 0
    private let audioQueue = DispatchQueue(label: "com.pockethud.voice.audio", qos: .userInitiated)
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
            SharedVoiceDesktopHub.shared.vnc.start(hosts: parsed.hosts, username: cleanUser, password: macPassword)
        }

        // Fast-path: if mic permission is already granted, connect IMMEDIATELY with zero async callback delay!
        if AVAudioSession.sharedInstance().recordPermission == .granted {
            raceCandidates(hosts: parsed.hosts, port: parsed.port, secret: parsed.secret, macUser: cleanUser, macPass: macPassword)
            return
        }

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !granted {
                    self.statusMessage = "请允许麦克风权限以开启蓝牙耳机全双工语音"
                    return
                }
                self.raceCandidates(hosts: parsed.hosts, port: parsed.port, secret: parsed.secret, macUser: cleanUser, macPass: macPassword)
            }
        }
    }

    private func raceCandidates(hosts: [String], port: UInt16, secret: String, macUser: String, macPass: String) {
        disconnect()
        voiceAttemptId &+= 1
        let attempt = voiceAttemptId
        voiceFailedCount = 0
        connecting = true
        statusMessage = "正在极速并发连接 \(hosts[0])..."
        let authHex = IOSVoiceCodeParser.authHex(secret: secret)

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
                        guard let self = self, self.voiceAttemptId == attempt, !self.connected else { return }
                        switch state {
                        case .ready:
                            self.performHandshake(conn: conn, attempt: attempt, host: host, authHex: authHex, macUser: macUser, macPass: macPass)
                        case .failed:
                            self.voiceFailedCount += 1
                            if self.voiceFailedCount >= hosts.count && !self.connected {
                                self.disconnect(message: "连接失败：请确认已开飞连 VPN 且连接码一致")
                            }
                        default:
                            break
                        }
                    }
                }
                conn.start(queue: DispatchQueue.global(qos: .userInteractive))
            }
        }
    }

    private func performHandshake(conn: NWConnection, attempt: UInt64, host: String, authHex: String, macUser: String, macPass: String) {
        let cmd = Data("AUTH \(authHex)\n".utf8)
        conn.send(content: cmd, completion: .contentProcessed { [weak self] err in
            if err != nil {
                DispatchQueue.main.async {
                    guard let self = self, self.voiceAttemptId == attempt, !self.connected else { return }
                    conn.cancel()
                }
                return
            }
            conn.receive(minimumIncompleteLength: 7, maximumLength: 64) { data, _, _, rxErr in
                DispatchQueue.main.async {
                    guard let self = self, self.voiceAttemptId == attempt else {
                        conn.cancel()
                        return
                    }
                    if self.connected {
                        if self.connection !== conn { conn.cancel() }
                        return
                    }
                    let resp = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    if rxErr == nil && resp.hasPrefix("OK PHV1") {
                        // Cancel all other candidate connections immediately
                        for other in self.candidateConnections where other !== conn {
                            other.cancel()
                        }
                        self.candidateConnections.removeAll()
                        self.connection = conn
                        self.connecting = false
                        self.connected = true
                        self.activeHost = host
                        self.statusMessage = ""

                        let vnc = SharedVoiceDesktopHub.shared.vnc
                        if !macPass.isEmpty && !vnc.connected && !vnc.connecting {
                            vnc.start(hosts: [host], username: macUser, password: macPass)
                        }
                        SharedVoiceDesktopHub.shared.reapplyPhonePowerAndBrightnessPolicy()

                        // Start network receive & ping IMMEDIATELY; setup Bluetooth AVAudioSession on background audioQueue so UI NEVER freezes!
                        self.receiveNextFrameHeader(conn: conn)
                        self.pingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                            guard let self = self, self.connected else { return }
                            let ping = Data([0x50, 0x48, 0x56, 0x31, 0x04, 0x00, 0x00, 0x00])
                            conn.send(content: ping, completion: .contentProcessed { _ in })
                        }
                        self.startAudioSessionInBackground(conn: conn, attempt: attempt)
                    } else {
                        conn.cancel()
                        self.disconnect(message: "密钥校验未通过，请核对连接码")
                    }
                }
            }
        })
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
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker, .mixWithOthers])
                try session.setActive(true)

                var stillValid = false
                DispatchQueue.main.sync {
                    stillValid = self.connected && (self.voiceAttemptId == attempt) && (self.connection === conn)
                }
                guard stillValid else { return }

                if !self.playerAttached {
                    self.audioEngine.attach(self.playerNode)
                    self.audioEngine.connect(self.playerNode, to: self.audioEngine.mainMixerNode, format: self.downFormat)
                    self.playerAttached = true
                }

                let inputNode = self.audioEngine.inputNode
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

                self.audioEngine.prepare()
                try self.audioEngine.start()
                self.playerNode.play()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.statusMessage = "音频路由提示: \(error.localizedDescription)"
                }
            }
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
        audioQueue.async { [weak self] in
            guard let self = self, self.audioEngine.isRunning else { return }
            self.playerNode.scheduleBuffer(pcmBuf, completionHandler: nil)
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
        if muted {
            muted = false
        }
        sendCommand("WAKE_OPTION")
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
        voiceAttemptId &+= 1
        pingTimer?.invalidate()
        pingTimer = nil
        for cand in candidateConnections {
            cand.cancel()
        }
        candidateConnections.removeAll()
        connection?.cancel()
        connection = nil
        connecting = false
        connected = false
        restorePhoneScreenBrightness()
        statusMessage = message
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioEngine.inputNode.removeTap(onBus: 0)
            if self.audioEngine.isRunning { self.audioEngine.stop() }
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
    @ObservedObject private var vnc = SharedVoiceDesktopHub.shared.vnc
    @StateObject private var updater = IOSGitHubUpdater()

    @State private var codeText: String = UserDefaults.standard.string(forKey: "saved_voice_code") ?? ""
    @State private var macUserText: String = UserDefaults.standard.string(forKey: "saved_mac_user") ?? "bytedance"
    @State private var macPassText: String = UserDefaults.standard.string(forKey: "saved_mac_pass") ?? ""
    @State private var showUserEditor = false
    @State private var manualBlackoutPad = false
    @State private var dismissFeishuCard = false
    @State private var pocketLocked = false
    @State private var showKeyboardSheet = false
    @State private var keyboardInput = ""
    @State private var lastDragPos: CGPoint?
    @State private var glidePos: CGPoint?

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
                            updater.openOneTapUpdate()
                        }) {
                            Text("⬆️ 发现新版本 v\(updater.latestVersion) · 点击用 SideStore 一键更新")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Color.cyan.opacity(0.86))
                                .cornerRadius(10)
                        }
                    }

                    HStack {
                        Text("🕶️ ARMux 安全版 v1.6.4-beta1")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.white)
                        Spacer()
                        Button(action: { showUserEditor.toggle() }) {
                            Text("⚙️")
                                .font(.system(size: 19))
                        }
                    }

                    Text("极速并发秒连 · 零积压直绘 1080p 头显桌面 · 外接蓝牙指环/飞鼠悬停操控")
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

                        Toggle(isOn: Binding(
                            get: { vnc.prefer16BitTurbo },
                            set: { vnc.setPrefer16BitTurbo($0) }
                        )) {
                            Text("⚡ 弱网省流模式（16-bit 极速色彩，热点弱网开启）")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.86))
                        }
                        .tint(.cyan)

                        Button(action: { updater.check(safeEdition: true, userInitiated: true) }) {
                            Text("🔄 检查 GitHub 新版本 (当前 v1.6.4-beta1)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.cyan)
                        }
                        if !updater.manualCheckFeedback.isEmpty {
                            Text(updater.manualCheckFeedback)
                                .font(.system(size: 11.5))
                                .foregroundColor(.cyan.opacity(0.9))
                                .multilineTextAlignment(.center)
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
                            dismissFeishuCard = false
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
                // Active Full-Screen Built-in Desktop OR Spatial Obsidian Pure-Black OLED Trackpad
                GeometryReader { geo in
                    ZStack {
                        // Underlying UIView handles GPU CALayer rendering (when !useBlackoutTrackpad) AND external HID Air-Pointer hover/scroll!
                        DesktopCanvasRepresentable(
                            vnc: vnc,
                            fillFullScreen: false,
                            showImage: (!useBlackoutTrackpad && vnc.hasFirstFrame),
                            enableHIDInput: true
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
                                     ? "眼镜独立显示桌面 · 纯黑无背光触控板\n单指滑动移鼠标 · 轻点左键 · 长按右键 · 支持蓝牙指环/飞鼠"
                                     : "纯黑无背光 · 单指滑动移鼠标\n轻点左键 · 长按右键 · 支持蓝牙指环/飞鼠")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.19))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(3)
                            }
                            .allowsHitTesting(false)
                        } else if vnc.hasFirstFrame {
                            EmptyView()
                        } else if voice.connected && !vnc.connecting {
                            SpatialCornerBracketsShape(length: 18, radius: 8)
                                .stroke(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.18), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                                .padding(.horizontal, 18)
                                .padding(.top, 58)
                                .padding(.bottom, 82)
                                .allowsHitTesting(false)

                            if !dismissFeishuCard {
                                VStack(spacing: 12) {
                                    Text("🟢 全双工 AI 语音与纯黑触控已接通")
                                        .font(.system(size: 15.5, weight: .bold))
                                        .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                                    Text(voice.feishuStatusMessage.isEmpty
                                         ? "跨飞连网段下可一键拉起工位 Mac 飞书会议看桌面\n本页黑色背景已作为远程鼠标触控板实时生效"
                                         : voice.feishuStatusMessage)
                                        .font(.system(size: 12))
                                        .foregroundColor(Color(red: 0.78, green: 0.83, blue: 0.89))
                                        .multilineTextAlignment(.center)
                                        .lineSpacing(2)
                                    HStack(spacing: 8) {
                                        Button(action: {
                                            if !voice.lastMeetingUrl.isEmpty, let u = URL(string: voice.lastMeetingUrl) {
                                                UIApplication.shared.open(u)
                                            } else {
                                                voice.sendCommand("START_FEISHU_SHARE")
                                            }
                                        }) {
                                            Text(voice.lastMeetingUrl.isEmpty ? "📹 拉起飞书投屏" : "🎥 返回飞书看桌面")
                                                .font(.system(size: 13.5, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 16)
                                                .padding(.vertical, 11)
                                                .background(Color(red: 0.06, green: 0.73, blue: 0.51).opacity(0.88))
                                                .cornerRadius(12)
                                        }
                                        Button(action: {
                                            dismissFeishuCard = true
                                            manualBlackoutPad = true
                                            hub.phoneManualBlackout = true
                                            hub.reapplyPhonePowerAndBrightnessPolicy()
                                        }) {
                                            Text("🕶️ 纯黑全屏触控")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(Color(red: 0.78, green: 0.83, blue: 0.89))
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                                .background(Color.white.opacity(0.08))
                                                .cornerRadius(12)
                                        }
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
                                    Text("纯黑无背光 · 单指滑动移鼠标\n轻点左键 · 长按右键")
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
                        if let gp = glidePos, (useBlackoutTrackpad || !vnc.hasFirstFrame) {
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
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                guard !pocketLocked else { return }
                                if let prev = lastDragPos {
                                    hub.routePointerDelta(
                                        rawDx: val.location.x - prev.x,
                                        rawDy: val.location.y - prev.y,
                                        surfaceWidth: geo.size.width
                                    )
                                }
                                lastDragPos = val.location
                                if useBlackoutTrackpad || !vnc.hasFirstFrame {
                                    glidePos = val.location
                                }
                            }
                            .onEnded { val in
                                lastDragPos = nil
                                if glidePos != nil { glidePos = nil }
                                guard !pocketLocked else { return }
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
                            guard !pocketLocked else { return }
                            hub.routeMouseClick(rightButton: true)
                        }
                    )
                }
                .allowsHitTesting(!pocketLocked)

                // Top Spatial Bar + Bottom Frosted Obsidian Spatial Dock (Hidden while Pocket-Locked)
                if !pocketLocked {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(red: 0.06, green: 0.73, blue: 0.51))
                                    .shadow(color: Color(red: 0.06, green: 0.73, blue: 0.51), radius: 4)
                                    .frame(width: 7, height: 7)
                                Text(hub.externalGlassesConnected ? "双屏头显在线" : "全双工在线")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(Color(red: 0.43, green: 0.91, blue: 0.72))
                                    .lineLimit(1)
                                if !voice.activeHost.isEmpty {
                                    Text("· \(voice.activeHost)")
                                        .font(.system(size: 11, weight: .regular))
                                        .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72))
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                Capsule()
                                    .fill(Color(red: 0.05, green: 0.10, blue: 0.13).opacity(0.82))
                            )
                            .overlay(
                                Capsule()
                                    .stroke(Color(red: 0.20, green: 0.83, blue: 0.60).opacity(0.28), lineWidth: 1)
                            )

                            Spacer(minLength: 4)

                            if hub.externalGlassesConnected {
                                topMiniPill(hub.glassesFillFullScreen ? "🖥️ 满屏" : "📐 等比", danger: false) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    hub.toggleGlassesFillMode()
                                }
                            } else {
                                topMiniPill(useBlackoutTrackpad ? "🖥️ 画面" : "🕶️ 黑屏", danger: false) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    manualBlackoutPad.toggle()
                                    hub.phoneManualBlackout = manualBlackoutPad
                                    hub.reapplyPhonePowerAndBrightnessPolicy()
                                }
                            }

                            topMiniPill("📹 飞书", danger: false) {
                                dismissFeishuCard = false
                                voice.sendCommand("START_FEISHU_SHARE")
                            }

                            topMiniPill("✕ 断开", danger: true) {
                                manualBlackoutPad = false
                                pocketLocked = false
                                hub.phoneManualBlackout = false
                                hub.phonePocketLocked = false
                                glidePos = nil
                                lastDragPos = nil
                                voice.userDisconnect()
                                hub.reapplyPhonePowerAndBrightnessPolicy()
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)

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
                                voice.sendCommand("DOUBLE_ESC")
                            }

                            dockTileButton(
                                icon: "⌨️",
                                label: "键盘",
                                fg: Color(red: 0.80, green: 0.84, blue: 0.88),
                                bg: Color.white.opacity(0.04),
                                border: Color.white.opacity(0.07)
                            ) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showKeyboardSheet = true
                            }

                            // Fixed Bottom-Right Pocket Lock Target (64x46 — matches 🔓 解锁 1:1!)
                            Button(action: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                glidePos = nil
                                lastDragPos = nil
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
                                     ? "手机触屏已锁 · 蓝牙指环/飞鼠仍可操控\n双击圆圈唤醒 AI（勿按侧边锁屏键）"
                                     : "触控板已冻结不乱动鼠标\n双击圆圈 = 盲按 ⌥ 唤醒 AI")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.17))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                            }
                            .padding(14)
                        )
                        .onTapGesture(count: 2) {
                            voice.wakeAiEnsuringUnmuted()
                        }
                        .onLongPressGesture(minimumDuration: 1.4) {
                            unlockPocketMode()
                        }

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
        .sheet(isPresented: $showKeyboardSheet) {
            VStack(spacing: 14) {
                Text("⌨️ 无线虚拟键盘 & 滚轮操控")
                    .font(.headline)
                TextField("输入中英文或终端命令发送到 Mac...", text: $keyboardInput)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                HStack(spacing: 10) {
                    Button("发送文字") {
                        guard !keyboardInput.isEmpty else { return }
                        if vnc.connected {
                            vnc.sendText(keyboardInput)
                        } else if voice.connected {
                            voice.sendCommand("KEY_TEXT:" + keyboardInput, haptic: false)
                        }
                        keyboardInput = ""
                    }
                    .buttonStyle(.bordered)

                    Button("发送并回车 ⏎") {
                        if vnc.connected {
                            vnc.sendText(keyboardInput + "\n")
                        } else if voice.connected {
                            if !keyboardInput.isEmpty { voice.sendCommand("KEY_TEXT:" + keyboardInput, haptic: false) }
                            voice.sendCommand("KEY_SPECIAL:RETURN", haptic: false)
                        }
                        keyboardInput = ""
                        showKeyboardSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                }
                HStack(spacing: 8) {
                    Button("退格 ⌫") {
                        if vnc.connected { vnc.sendKeysym(0xFF08) }
                        else { voice.sendCommand("KEY_SPECIAL:BACKSPACE", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("回车 ⏎") {
                        if vnc.connected { vnc.sendKeysym(0xFF0D) }
                        else { voice.sendCommand("KEY_SPECIAL:RETURN", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("Tab ⇥") {
                        if vnc.connected { vnc.sendKeysym(0xFF09) }
                        else { voice.sendCommand("KEY_SPECIAL:TAB", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("Esc") {
                        if vnc.connected { vnc.sendKeysym(0xFF1B) }
                        else { voice.sendCommand("KEY_SPECIAL:ESC", haptic: false) }
                    }.buttonStyle(.bordered)
                }
                HStack(spacing: 10) {
                    Button("⬆️ 向上滚轮") {
                        if vnc.connected { vnc.scroll(up: true) }
                        else { voice.sendCommand("MOUSE_CLICK:4", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("⬇️ 向下滚轮") {
                        if vnc.connected { vnc.scroll(up: false) }
                        else { voice.sendCommand("MOUSE_CLICK:5", haptic: false) }
                    }.buttonStyle(.bordered)
                    Button("完成") { showKeyboardSheet = false }.buttonStyle(.bordered)
                }
            }
            .padding()
        }
        .onAppear {
            updater.check(safeEdition: true)
            ExternalDisplayWindowRegistry.shared.reconcileConnectedScenes()
            if !hub.incomingDeepLink.isEmpty {
                let link = hub.incomingDeepLink
                hub.incomingDeepLink = ""
                codeText = link
                if !macPassText.isEmpty {
                    voice.connectAllInOne(rawInput: codeText, macUser: macUserText, macPassword: macPassText)
                }
            }
        }
        .onChange(of: hub.externalGlassesConnected) { _ in
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: vnc.connected) { _ in
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: isWorkspaceActive) { active in
            if !active {
                pocketLocked = false
                manualBlackoutPad = false
                hub.phonePocketLocked = false
                hub.phoneManualBlackout = false
                glidePos = nil
                lastDragPos = nil
            }
            hub.reapplyPhonePowerAndBrightnessPolicy()
        }
        .onChange(of: hub.incomingDeepLink) { link in
            guard !link.isEmpty else { return }
            hub.incomingDeepLink = ""
            codeText = link
            if !macPassText.isEmpty {
                voice.connectAllInOne(rawInput: codeText, macUser: macUserText, macPassword: macPassText)
            }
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
