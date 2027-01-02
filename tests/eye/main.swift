import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import QuartzCore

// Only the session and audio transport are mocked. No hardware access.
final class TestVoice {
    var connected = true, hasFirstFrame = true, hadSessionFrameOnce = false, micPermissionDenied = false
    var commands: [String] = []
    func sendCommand(_ s:String, haptic:Bool) { commands.append(s) }
}
final class SharedVoiceDesktopHub {
    static let shared = SharedVoiceDesktopHub()
    let voice = TestVoice(), video = TestVoice(), vnc = TestVoice()
    var phonePocketLocked = false, isDesktopInputBlockedByLock = false
    var externalGlassesConnected = true, desktopKeyboardVisible = false
    func toggleDesktopKeyboard() { desktopKeyboardVisible.toggle() }
    func cancelAllTrackpadInteractions(endActiveDrag:Bool) {}
    var lastToast = ""
    func showGlassesToast(_ s:String) { lastToast = s }
    func currentLogicalSessionEpoch() -> UInt64 { 1 }
    func isEpochActive(_ e:UInt64) -> Bool { e == 1 }
}

func testPress() {
    let text = String(repeating:"候选词👩🏽‍💻 标点。", count:150)
    let chunks = HoldDictation.packets(text,id:"12345678")
    precondition(chunks.first == "DICT_SIZE:12345678:" + String(text.utf8.count))
    precondition(chunks.allSatisfy { $0.utf8.count <= 1024 })
    let prefix = "DICT_TEXT:12345678:"
    precondition(chunks.dropFirst().allSatisfy { $0.utf8.starts(with:prefix.utf8) })
    let joined = chunks.dropFirst().flatMap { $0.utf8.dropFirst(prefix.utf8.count) }
    precondition(joined == Array(text.utf8))
    let press = HoldDictation.shared, hub = SharedVoiceDesktopHub.shared
    let fmt = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
    let audio = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:320)!
    audio.frameLength = 320
    press.begin()
    let id = hub.voice.commands.last!.suffix(8)
    precondition(!press.mic.consume(audio,muted:false).send)
    press.handle("DICT:STALE:FN")
    precondition(press.mode == .pending)
    press.handle("DICT:\(id):FN")
    precondition(press.mode == .fn && press.mic.consume(audio,muted:true).send)
    press.release()
    precondition(press.mode == .idle && !press.mic.consume(audio,muted:true).send)
    precondition(hub.voice.commands.last == "DICT_END:\(id)")
    press.handle("DICT:\(id):FN")
    precondition(press.mode == .idle)
    press.begin()
    press.cancel()
    precondition(hub.voice.commands.last!.hasPrefix("DICT_END:"))
    for (code, fragment) in [("FOCUS","光标"),("ACCESS","辅助功能"),("SECURE","密码框"),("CHANGED","切换"),("LOCKED","解锁"),("WRITE","插入")] {
        press.begin()
        let active = hub.voice.commands.last!.suffix(8)
        press.handle("DICT_REASON:unrelated:ACCESS")
        press.handle("DICT_REASON:\(active):\(code)")
        press.handle("DICT:\(active):BLOCKED")
        precondition(press.mode == .idle && hub.lastToast.contains(fragment))
    }
    press.begin()
    let legacy = hub.voice.commands.last!.suffix(8)
    press.handle("DICT:\(legacy):BLOCKED")
    precondition(press.mode == .idle && !hub.lastToast.contains("辅助功能"))
    hub.video.hasFirstFrame = false
    hub.vnc.hasFirstFrame = false
    hub.video.hadSessionFrameOnce = false
    let beforeNoFrame = hub.voice.commands.count
    press.begin()
    precondition(hub.voice.commands.count == beforeNoFrame && press.mode == .idle)
    hub.video.hadSessionFrameOnce = true
    press.begin()
    precondition(press.mode == .pending && hub.voice.commands.count == beforeNoFrame + 1)
    press.cancel()
    hub.video.hasFirstFrame = true
    hub.vnc.hasFirstFrame = true
    hub.video.hadSessionFrameOnce = false
    let total = hub.voice.commands.count
    hub.isDesktopInputBlockedByLock = true
    press.begin()
    precondition(hub.voice.commands.count == total)
    precondition(!hub.voice.commands.contains("WAKE_OPTION"))
}

func testWire() throws {
    precondition(EyeWire.command(start:true,sequence:1) == Data([0x27,0x81,0,0,0,6,128,0,0,1,26,0]))
    precondition(EyeWire.command(start:false,sequence:2)[1] == 0x82)
    var parser = EyeWire()
    var data = Data([0x27,0x8a,0,0,0,0,0x27,0x85,0,0,0,110])
    data.append(Data(repeating:0,count:97))
    data.append(contentsOf:[0,0,0,1,64,1,8,0,0,1,38,1,128])
    var received = [UInt16]()
    for n in [1,5,11,87,126] {
        received.removeAll()
        for i in stride(from:0,to:data.count,by:n) {
            try parser.read(data.subdata(in:i..<min(i+n,data.count))) { kind,body in
                received.append(kind)
                if kind == 0x2785 {
                    let units = try EyeWire.nals(body)
                    precondition(units == [Data([64,1,8]),Data([38,1,128])])
                }
            }
        }
        precondition(received == [0x278a,0x2785])
    }
    do {
        try parser.read(Data([39,133,0xff,0xff,0xff,0xff])) { _,_ in fatalError() }
        fatalError("oversize accepted")
    } catch EyeError.malformed {}
    do { _ = try EyeWire.nals(Data(repeating:0,count:97)); fatalError() }
    catch EyeError.malformed {}
}

func testScreenMovement() {
    // Shift a textured frame without resampling. Exercise still, pan, stop,
    // tracking loss, stale timestamps, and a single object crossing the center.
    let w = EyeMotionEstimator.width, h = EyeMotionEstimator.height
    var seed: UInt32 = 117
    let scene: [UInt8] = (0..<(w*h)).map { _ in
        seed = seed &* 1664525 &+ 1013904223
        return UInt8(seed >> 24)
    }
    func moved(_ amount:Int,local:Bool=false) -> [UInt8] {
        var result = scene
        for y in 0..<h {
            for x in 0..<w where !local || (x > w/3 && x < w*2/3 && y > h/3 && y < h*2/3) {
                result[y*w+x] = scene[y*w+(x+w-amount)%w]
            }
        }
        return result
    }
    let camera = EyeMotionEstimator()
    for n in 0..<5 {
        let still = camera.update(luma:scene,time:Double(n)/30)
        precondition(still.x == 0 && still.y == 0 && still.roll == 0)
    }
    let local = camera.update(luma:moved(4,local:true),time:5.0/30)
    precondition(local.x == 0 && local.y == 0)
    let shift = camera.update(luma:moved(2),time:6.0/30)
    precondition(shift.x > 0 && shift.x < 0.028 && abs(shift.y) < 0.001)
    for n in 7...44 {
        let m = camera.update(luma:moved(2),time:Double(n)/30)
        if n == 44 { precondition(m.x == 0) }
    }
    let reverse = camera.update(luma:scene,time:45.0/30)
    precondition(reverse.x < 0)
    for n in 46...67 {
        let stopped = camera.update(luma:[UInt8](repeating:70,count:w*h),time:Double(n)/30)
        if n == 67 { precondition(stopped.x == 0 && stopped.y == 0) }
    }
    precondition(camera.update(luma:scene,time:4.0).x == 0)

    let desktop = CGSize(width:3456,height:2234)
    precondition(EyeComposition.extent.size == CGSize(width:1920,height:1080))
    precondition(EyeComposition().desktopRect(desktop).height == 972)
    precondition(EyeComposition().desktopRect(desktop).width > 1500)
    precondition(EyeComposition(style:.environment).desktopRect(desktop).width < 1310)
    let cornerBox = EyeComposition(focusProgress:0.0).desktopRect(desktop)
    let midBox = EyeComposition(focusProgress:0.5).desktopRect(desktop)
    precondition(cornerBox.width == 576 && cornerBox.minX > 1250 && cornerBox.minY > 620)
    precondition(midBox.width > cornerBox.width && midBox.width < EyeComposition().desktopRect(desktop).width)
    for style in EyeComposition.Style.allCases {
        let layout = EyeComposition(style:style)
        for source in [desktop, CGSize(width:3840,height:2160), CGSize(width:3024,height:1964),
                       CGSize(width:1180,height:2340), CGSize(width:3080,height:1140)] {
            let box = layout.desktopRect(source)
            precondition(abs(box.width/box.height - source.width/source.height) < 0.006)
            for sx in [-1.0,1.0] {
                for sy in [-1.0,1.0] {
                    for sr in [-1.0,1.0] {
                        let corners = layout.corners(box,motion:EyeMotion(x:sx*0.027,y:sy*0.016,roll:sr*0.014))
                        precondition(corners.count == 4 && corners.allSatisfy {
                            EyeComposition.extent.insetBy(dx:9,dy:9).contains($0)
                        })
                    }
                }
            }
        }
    }
    let testImage = CIImage(color:.white).cropped(to:CGRect(x:0,y:0,width:1600,height:900))
    let crop = EyeComposition.viewport(testImage,zoom:2,cursor:CGPoint(x:1,y:0))
    precondition(crop.extent == CGRect(x:800,y:450,width:800,height:450))
    let workspace = EyeWorkspace()
    var builds = 0
    for top in [false,false,true] {
        let view = workspace.render(testImage,cursor:CGPoint(x:0.45,y:0.9),touching:true,
            keyboardVisible:true,bottom:!top,shifted:false,screen:CGRect(x:0.175,y:top ? 0.35:0,width:0.65,height:0.65)) {
                builds += 1
                return [EyeWorkspace.Key(frame:CGRect(x:0.2,y:top ? 0.1:0.8,width:0.3,height:0.15),legend:"输入",accent:true)]
            }
        precondition(view.extent == EyeComposition.extent)
    }
    precondition(builds == 2)
    print("PASS: scene movement, bounded projection, stillness, local motion, recovery, zoom, keyboard swap")
}

func testMovie() throws {
    let ctx = CIContext(options:[.cacheIntermediates:false])
    let rect = EyeComposition.extent
    let field = CIImage(color:CIColor(red:0.9,green:0,blue:0)).cropped(to:rect)
    let screen = CIImage(color:CIColor(red:0,green:0,blue:1)).cropped(to:rect)
    let mix = EyeComposition().composite(eye:field,desktop:screen)
    func rgb(_ img:CIImage,_ x:Int,_ y:Int) -> [UInt8] {
        var bytes = [UInt8](repeating:0,count:4)
        ctx.render(img,toBitmap:&bytes,rowBytes:4,bounds:CGRect(x:x,y:y,width:1,height:1),
                   format:.RGBA8,colorSpace:EyeComposition.colorSpace)
        return bytes
    }
    precondition(rgb(mix,1,1)[0] > 200 && rgb(mix,640,360)[2] > 200)
    let pureScene = EyeComposition().sceneOnly(eye:field)
    precondition(pureScene.extent == rect)
    precondition(ctx.jpegRepresentation(of:pureScene,colorSpace:EyeComposition.colorSpace) != nil)

    // Verify detached EyePlane downscales 3.5K source to <= 1920x1240, deduplicates identical state keys,
    // updates immediately on 2x zoom viewport pan, releases source CVPixelBuffer before snapQueue drains,
    // and invalidates stale async renders after put(nil).
    let plane = EyePlane()
    let bigSrc = CIImage(color:CIColor(red:0.2,green:0.7,blue:0.9)).cropped(to:CGRect(x:0,y:0,width:3456,height:2234))
    var buildCalls = 0
    let key1 = EyePlane.SnapshotStateKey(
        sourceToken:0x1234, contentGeneration:1, cropX:0, cropY:0, width:3456, height:2234, zoomMilli:1000,
        cursorXPermille:500, cursorYPermille:500, touching:false,
        keyboardVisible:false, keyboardBottom:true, keyboardShifted:false
    )
    plane.updateDetached(key:key1, focusProgress:1.0, sourceImage:bigSrc) { buildCalls += 1; return $0 }
    plane.updateDetached(key:key1, focusProgress:0.5, sourceImage:bigSrc) { buildCalls += 1; return $0 }
    let snap = plane.currentSnapshot(at:CACurrentMediaTime())
    precondition(buildCalls == 1, "Identical SnapshotStateKey must skip redundant GPU render")
    precondition(snap.image != nil && snap.image!.extent.width <= 1920 && snap.image!.extent.height <= 1240)
    precondition(abs(snap.focusProgress - 0.5) < 0.001)

    let splitW = 3456, splitH = 2234
    func makeSplitBuffer(_ signal: DispatchSemaphore? = nil) -> CVPixelBuffer {
        let mem = UnsafeMutableRawPointer.allocate(byteCount:splitW * splitH * 4, alignment:64)
        let words = mem.bindMemory(to:UInt32.self, capacity:splitW * splitH)
        for y in 0..<splitH {
            words.advanced(by:y * splitW).initialize(repeating:0xffff0000, count:splitW / 2)
            words.advanced(by:y * splitW + splitW / 2).initialize(repeating:0xff0000ff, count:splitW / 2)
        }
        var out: CVPixelBuffer?
        let info = signal.map { Unmanaged.passRetained($0).toOpaque() }
        let rc = CVPixelBufferCreateWithBytes(
            nil, splitW, splitH, kCVPixelFormatType_32BGRA, mem, splitW * 4,
            { info, bytes in
                bytes?.deallocate()
                if let info { Unmanaged<DispatchSemaphore>.fromOpaque(info).takeRetainedValue().signal() }
            },
            info, nil, &out
        )
        precondition(rc == kCVReturnSuccess)
        return out!
    }
    func planeRGBA(_ p: EyePlane) -> [UInt8] {
        guard let image = p.currentSnapshot(at:CACurrentMediaTime()).image else { return [] }
        var b = [UInt8](repeating:0, count:4)
        ctx.render(image, toBitmap:&b, rowBytes:4, bounds:CGRect(x:1024,y:300,width:1,height:1),
                   format:.RGBA8, colorSpace:EyeComposition.colorSpace)
        return b
    }
    let panPlane = EyePlane()
    let snapQueue = Mirror(reflecting:panPlane).children.first { $0.label == "snapQueue" }!.value as! DispatchQueue
    let overlayWorkspace = EyeWorkspace()
    func sampleZoomed(_ cursorX: CGFloat, pixel: CVPixelBuffer, into targetPlane: EyePlane) {
        let tok = UInt(bitPattern:Unmanaged.passUnretained(pixel).toOpaque())
        let cropped = EyeComposition.viewport(CIImage(cvPixelBuffer:pixel), zoom:2.0, cursor:CGPoint(x:cursorX, y:0.5))
        let ext = cropped.extent
        let key = EyePlane.SnapshotStateKey(
            sourceToken:tok, contentGeneration:1,
            cropX:Int(ext.minX.rounded()), cropY:Int(ext.minY.rounded()),
            width:Int(ext.width.rounded()), height:Int(ext.height.rounded()),
            zoomMilli:2000, cursorXPermille:500, cursorYPermille:500,
            touching:true, keyboardVisible:false, keyboardBottom:false, keyboardShifted:false
        )
        targetPlane.updateDetached(key:key, focusProgress:1.0, sourceImage:cropped) { detached in
            overlayWorkspace.render(detached, cursor:CGPoint(x:0.5,y:0.5), touching:true,
                                    keyboardVisible:false, bottom:false, shifted:false, screen:.zero) { [] }
        }
    }
    var staticSplit: CVPixelBuffer? = makeSplitBuffer()
    sampleZoomed(0.375, pixel:staticSplit!, into:panPlane)
    let panLeft = planeRGBA(panPlane)
    sampleZoomed(0.625, pixel:staticSplit!, into:panPlane)
    snapQueue.sync {}
    let panRight = planeRGBA(panPlane)
    precondition(panLeft[0] == 255 && panLeft[2] == 0, "Left 2x viewport must sample red half: \(panLeft)")
    precondition(panRight[0] == 0 && panRight[2] == 255, "Panned 2x viewport must update to blue half: \(panRight)")
    staticSplit = nil

    let gateBegan = DispatchSemaphore(value:0)
    let gateResume = DispatchSemaphore(value:0)
    let srcReleased = DispatchSemaphore(value:0)
    snapQueue.async {
        gateBegan.signal()
        _ = gateResume.wait(timeout:.now() + 2.0)
    }
    precondition(gateBegan.wait(timeout:.now() + 2.0) == .success)
    autoreleasepool {
        var transientBuf: CVPixelBuffer? = makeSplitBuffer(srcReleased)
        sampleZoomed(0.75, pixel:transientBuf!, into:panPlane)
        transientBuf = nil
    }
    panPlane.put(nil)
    precondition(planeRGBA(panPlane).isEmpty, "Cleared EyePlane must be empty immediately")
    let sourceFreedBeforeDrain = (srcReleased.wait(timeout:.now() + 0.100) == .success)
    gateResume.signal()
    snapQueue.sync {}
    precondition(sourceFreedBeforeDrain, "Source 3.5K CVPixelBuffer must NOT remain retained while snapQueue is delayed")
    precondition(planeRGBA(panPlane).isEmpty, "Stale snapQueue task must NOT overwrite EyePlane after put(nil)")

    // Verify universal 24x18 EyeSceneStabilizer suppresses rolling-shutter row bands & preserves Y orientation
    let stab = EyeSceneStabilizer()
    let neutralWorld = CIImage(color:CIColor(red:0.5,green:0.5,blue:0.5)).cropped(to:rect)
    let baseGrid = [Float](repeating:128.0, count:EyeSceneStabilizer.gridW * EyeSceneStabilizer.gridH)
    _ = stab.stabilizeWithLumaGrid(world:neutralWorld, lumaGrid:baseGrid, motion:.still)
    // Simulate bright top-band / dark bottom-band rolling-shutter wave on a steady scene
    var waveGrid = baseGrid
    for gy in 0..<EyeSceneStabilizer.gridH {
        let v: Float = gy < (EyeSceneStabilizer.gridH / 2) ? 180.0 : 84.0
        for gx in 0..<EyeSceneStabilizer.gridW {
            waveGrid[gy * EyeSceneStabilizer.gridW + gx] = v
        }
    }
    let waveWorldTopBright = CIImage(color:CIColor(red:0.70,green:0.70,blue:0.70)).cropped(to:CGRect(x:0,y:540,width:1920,height:540))
        .composited(over:CIImage(color:CIColor(red:0.33,green:0.33,blue:0.33)).cropped(to:rect))
    let corrected = stab.stabilizeWithLumaGrid(world:waveWorldTopBright, lumaGrid:waveGrid, motion:.still)
    let rawSpread = abs(Int(rgb(waveWorldTopBright, 960, 900)[0]) - Int(rgb(waveWorldTopBright, 960, 180)[0]))
    let fixedSpread = abs(Int(rgb(corrected, 960, 900)[0]) - Int(rgb(corrected, 960, 180)[0]))
    precondition(fixedSpread < rawSpread / 2 && fixedSpread <= 28,
                 "EyeSceneStabilizer must suppress stationary vertical illumination wave (raw=\(rawSpread), fixed=\(fixedSpread))")

    // Verify EyeMovie discards cross-slot stale subframes AND keeps 0 oscillation on 60fps alternating luma pairs
    func makeNV12(_ y: UInt8) -> CVPixelBuffer {
        var buf: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        let rc = CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs, &buf)
        precondition(rc == kCVReturnSuccess)
        let b = buf!
        CVPixelBufferLockBaseAddress(b, [])
        for p in 0...1 {
            memset(CVPixelBufferGetBaseAddressOfPlane(b, p)!, p == 0 ? Int32(y) : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(b, p) * CVPixelBufferGetHeightOfPlane(b, p))
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }
    func loadTracksSync(_ asset: AVAsset, mediaType: AVMediaType) -> [AVAssetTrack] {
        let sem = DispatchSemaphore(value:0)
        var loaded: [AVAssetTrack] = []
        Task {
            loaded = (try? await asset.loadTracks(withMediaType:mediaType)) ?? []
            sem.signal()
        }
        precondition(sem.wait(timeout:.now() + 5.0) == .success)
        return loaded
    }
    func loadNaturalSizeSync(_ track: AVAssetTrack) -> CGSize {
        let sem = DispatchSemaphore(value:0)
        var size: CGSize = .zero
        Task {
            size = (try? await track.load(.naturalSize)) ?? .zero
            sem.signal()
        }
        precondition(sem.wait(timeout:.now() + 5.0) == .success)
        return size
    }
    func decodeCenterLuma(_ url: URL) throws -> [Int] {
        let asset = AVURLAsset(url:url)
        let vTracks = loadTracksSync(asset, mediaType:.video)
        precondition(!vTracks.isEmpty)
        let reader = try AVAssetReader(asset:asset)
        let out = AVAssetReaderTrackOutput(
            track:vTracks[0],
            outputSettings:[kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(out)
        precondition(reader.startReading())
        var means: [Int] = []
        while let sbuf = out.copyNextSampleBuffer(), let ib = CMSampleBufferGetImageBuffer(sbuf) {
            CVPixelBufferLockBaseAddress(ib, .readOnly)
            let px = CVPixelBufferGetBaseAddress(ib)!.assumingMemoryBound(to:UInt8.self)
            let w = CVPixelBufferGetWidth(ib), h = CVPixelBufferGetHeight(ib), stride = CVPixelBufferGetBytesPerRow(ib)
            var sum = 0
            for r in (h/2 - 16)..<(h/2 + 16) {
                for c in (w/2 - 16)..<(w/2 + 16) {
                    let o = r * stride + c * 4
                    sum += Int(px[o]) + Int(px[o + 1]) + Int(px[o + 2])
                }
            }
            CVPixelBufferUnlockBaseAddress(ib, .readOnly)
            means.append(Int((Double(sum) / Double(32 * 32 * 3)).rounded()))
        }
        precondition(reader.status == .completed)
        return means
    }
    func renderCameraSequence(_ seq: [(Double, UInt8)]) throws -> [Int] {
        let clipUrl = FileManager.default.temporaryDirectory.appendingPathComponent("armux-camseq-\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at:clipUrl) }
        let seqTap = EyeAudioTap()
        seqTap.beginRecording()
        defer { seqTap.endRecording() }
        let m = try EyeMovie(url:clipUrl, context:ctx, audioTap:seqTap)
        for (t, y) in seq {
            let px = makeNV12(y)
            try m.append(eye:CIImage(cvPixelBuffer:px), at:t, camera:px)
            Thread.sleep(forTimeInterval:0.015)
        }
        let sem = DispatchSemaphore(value:0)
        m.finish { ok in precondition(ok); sem.signal() }
        precondition(sem.wait(timeout:.now() + 6.0) == .success)
        return try decodeCenterLuma(clipUrl)
    }
    let gapLumas = try renderCameraSequence([(0.0, 255), (1.0 / 60.0, 0), (0.200, 255), (7.0 / 30.0, 255)])
    precondition(gapLumas.count == 3 && gapLumas[1] >= 250,
                 "Stale 16.7ms black subframe must NOT bleed into 200ms white frame: \(gapLumas)")
    let altLumas = try renderCameraSequence([
        (0.0, 120),
        (1.0 / 60.0, 100), (2.0 / 60.0, 140),
        (3.0 / 60.0, 140), (4.0 / 60.0, 100),
        (5.0 / 60.0, 100), (6.0 / 60.0, 140),
        (7.0 / 60.0, 140), (8.0 / 60.0, 100)
    ])
    precondition(altLumas.count == 5 && abs(altLumas[1] - altLumas[2]) <= 2 && abs(altLumas[2] - altLumas[3]) <= 2,
                 "Alternating 60fps luma pairs must stabilize without frame-to-frame swing: \(altLumas)")

    // Verify EyeAudioTap mixes 16kHz mic + 24kHz Mac downlink onto 48kHz with soft-knee limiting
    let tap = EyeAudioTap()
    tap.beginRecording()
    let micFmt = AVAudioFormat(standardFormatWithSampleRate:16000, channels:1)!
    let micBuf = AVAudioPCMBuffer(pcmFormat:micFmt, frameCapacity:320)!
    micBuf.frameLength = 320
    for i in 0..<320 { micBuf.floatChannelData![0][i] = 0.45 }
    tap.pushMicBuffer(micBuf)
    let downSamples = [Float](repeating:0.40, count:480)
    downSamples.withUnsafeBufferPointer { tap.pushDownlink24k($0) }
    let mixed = tap.drainMixedInt16(count:960)
    precondition(mixed.count == 960 && mixed.dropFirst(8).allSatisfy { $0 > 20000 && $0 <= 32767 })
    tap.endRecording()

    // Verify 300ms pre-first-frame audio backlog is discarded at frame 0 so live audio starts at 0ms (zero lag!)
    let leadTarget = FileManager.default.temporaryDirectory.appendingPathComponent("armux-lead-\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at:leadTarget) }
    let leadTap = EyeAudioTap()
    leadTap.beginRecording()
    let mf48 = AVAudioFormat(standardFormatWithSampleRate:48000, channels:1)!
    func injectTonePair(samples48k: Int, preRoll: Bool) {
        let b = AVAudioPCMBuffer(pcmFormat:mf48, frameCapacity:AVAudioFrameCount(samples48k))!
        b.frameLength = AVAudioFrameCount(samples48k)
        let micHz = preRoll ? 600.0 : 1200.0
        let macHz = preRoll ? 900.0 : 1500.0
        for i in 0..<samples48k {
            b.floatChannelData![0][i] = Float(0.18 * sin(2.0 * .pi * micHz * Double(i) / 48000.0))
        }
        leadTap.pushMicBuffer(b)
        let down24 = (0..<(samples48k / 2)).map { Float(0.20 * sin(2.0 * .pi * macHz * Double($0) / 24000.0)) }
        down24.withUnsafeBufferPointer { leadTap.pushDownlink24k($0) }
    }
    for _ in 0..<15 { injectTonePair(samples48k:960, preRoll:true) } // 300ms pre-first-frame backlog
    let leadMovie = try EyeMovie(url:leadTarget, context:ctx, audioTap:leadTap)
    for tick in 0..<18 {
        injectTonePair(samples48k:1600, preRoll:false)
        try leadMovie.append(eye:field, desktop:nil, at:Double(tick) / 30.0)
        Thread.sleep(forTimeInterval:0.015)
    }
    let leadDone = DispatchSemaphore(value:0)
    leadMovie.finish { ok in precondition(ok); leadDone.signal() }
    precondition(leadDone.wait(timeout:.now() + 6.0) == .success)
    leadTap.endRecording()

    let leadAsset = AVURLAsset(url:leadTarget)
    let leadAudioTracks = loadTracksSync(leadAsset, mediaType:.audio)
    precondition(!leadAudioTracks.isEmpty)
    let aReader = try AVAssetReader(asset:leadAsset)
    let aOut = AVAssetReaderTrackOutput(track:leadAudioTracks[0], outputSettings:[
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ])
    aReader.add(aOut)
    precondition(aReader.startReading())
    var decodedPcm: [Float] = []
    while let sb = aOut.copyNextSampleBuffer(), let bb = CMSampleBufferGetDataBuffer(sb) {
        let len = CMBlockBufferGetDataLength(bb)
        var raw = [Float](repeating:0, count:len / 4)
        _ = raw.withUnsafeMutableBytes { ptr in
            CMBlockBufferCopyDataBytes(bb, atOffset:0, dataLength:len, destination:ptr.baseAddress!)
        }
        decodedPcm.append(contentsOf:raw)
    }
    func toneAmp(_ slice: ArraySlice<Float>, hz: Double) -> Double {
        let w = 2.0 * .pi * hz / 48000.0
        var s = 0.0, c = 0.0
        for (idx, val) in slice.enumerated() {
            s += sin(w * Double(idx)) * Double(val)
            c += cos(w * Double(idx)) * Double(val)
        }
        return 2.0 * hypot(s, c) / Double(max(1, slice.count))
    }
    // Inspect [20ms, 70ms] (samples 960..<3360, well after any 1024-sample AAC MDCT priming):
    // must already carry the live 1200/1500 Hz pair and NOT the 300ms pre-roll 600/900 Hz pair!
    precondition(decodedPcm.count >= 16000)
    let earlyWin = decodedPcm[960..<3360]
    let preEnergy = toneAmp(earlyWin, hz:600.0) + toneAmp(earlyWin, hz:900.0)
    let liveEnergy = toneAmp(earlyWin, hz:1200.0) + toneAmp(earlyWin, hz:1500.0)
    precondition(liveEnergy > 0.20 && preEnergy < 0.04,
                 "300ms pre-roll must be trimmed at frame 0 (live=\(liveEnergy), pre=\(preEnergy))")

    // Verify 1,000ms (30-tick) mid-recording video stall fills the dropped gap with silence FIRST
    // so surviving [700ms, 1200ms) audio stays at [700ms, 1200ms) instead of shifting 500ms early!
    let stallTarget = FileManager.default.temporaryDirectory.appendingPathComponent("armux-stall-\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at:stallTarget) }
    let stallTap = EyeAudioTap()
    stallTap.beginRecording()
    let stallMovie = try EyeMovie(url:stallTarget, context:ctx, audioTap:stallTap)
    for tick in 0..<45 {
        let on = (21..<36).contains(tick) // [700ms, 1200ms)
        let mb = AVAudioPCMBuffer(pcmFormat:mf48, frameCapacity:1600)!
        mb.frameLength = 1600
        for n in 0..<1600 {
            mb.floatChannelData![0][n] = on ? Float(0.16 * sin(2.0 * .pi * 1200.0 * Double(n) / 48000.0)) : 0
        }
        stallTap.pushMicBuffer(mb)
        let d24 = (0..<800).map { on ? Float(0.20 * sin(2.0 * .pi * 1500.0 * Double($0) / 24000.0)) : Float(0) }
        d24.withUnsafeBufferPointer { stallTap.pushDownlink24k($0) }
        if tick <= 5 || tick >= 35 {
            try stallMovie.append(eye:field, desktop:screen, at:Double(tick) / 30.0)
        }
        Thread.sleep(forTimeInterval:0.008)
    }
    let stallDone = DispatchSemaphore(value:0)
    stallMovie.finish { ok in precondition(ok); stallDone.signal() }
    precondition(stallDone.wait(timeout:.now() + 8.0) == .success)
    stallTap.endRecording()

    let stallAsset = AVURLAsset(url:stallTarget)
    let stallATracks = loadTracksSync(stallAsset, mediaType:.audio)
    precondition(!stallATracks.isEmpty)
    let stallAReader = try AVAssetReader(asset:stallAsset)
    let stallAOut = AVAssetReaderTrackOutput(track:stallATracks[0], outputSettings:[
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ])
    stallAReader.add(stallAOut)
    precondition(stallAReader.startReading())
    var stallPcm: [Float] = []
    while let sb = stallAOut.copyNextSampleBuffer(), let bb = CMSampleBufferGetDataBuffer(sb) {
        let len = CMBlockBufferGetDataLength(bb)
        var raw = [Float](repeating:0, count:len / 4)
        _ = raw.withUnsafeMutableBytes { ptr in
            CMBlockBufferCopyDataBytes(bb, atOffset:0, dataLength:len, destination:ptr.baseAddress!)
        }
        stallPcm.append(contentsOf:raw)
    }
    precondition(stallPcm.count >= 64000)
    let gapWin = stallPcm[(250 * 48)..<(650 * 48)]   // [250ms, 650ms) MUST stay silent!
    let onWin = stallPcm[(750 * 48)..<(1150 * 48)]   // [750ms, 1150ms) MUST contain the 1200/1500Hz tone!
    let gapEnergy = toneAmp(gapWin, hz:1200.0) + toneAmp(gapWin, hz:1500.0)
    let onEnergy = toneAmp(onWin, hz:1200.0) + toneAmp(onWin, hz:1500.0)
    precondition(gapEnergy < 0.03 && onEnergy > 0.20,
                 "1000ms video stall must NOT shift [700,1200)ms audio early (gap=\(gapEnergy), on=\(onEnergy))")

    // Verify real IOSurface CVPixelBufferPool A -> B -> A address reuse invalidates EyePlane via pixelBufferContentSeed!
    var abaPool: CVPixelBufferPool?
    let abaPoolAttrs = [kCVPixelBufferPoolMinimumBufferCountKey: 2] as CFDictionary
    let abaPxAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: splitW,
        kCVPixelBufferHeightKey as String: splitH,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
    ]
    precondition(CVPixelBufferPoolCreate(nil, abaPoolAttrs, abaPxAttrs as CFDictionary, &abaPool) == kCVReturnSuccess)
    let reusePlane = EyePlane()
    let reuseQueue = Mirror(reflecting:reusePlane).children.first { $0.label == "snapQueue" }!.value as! DispatchQueue
    let abaLimitTwo = [kCVPixelBufferPoolAllocationThresholdKey: 2] as CFDictionary
    func fillPoolBuffer(_ bgra: UInt32) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        var rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, abaPool!, abaLimitTwo, &pb)
        for _ in 0..<20 where rc == kCVReturnWouldExceedAllocationThreshold {
            CVPixelBufferPoolFlush(abaPool!, [])
            Thread.sleep(forTimeInterval:0.005)
            rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, abaPool!, abaLimitTwo, &pb)
        }
        precondition(rc == kCVReturnSuccess, "2-buffer CVPixelBufferPool allocation failed: \(rc)")
        let b = pb!
        CVPixelBufferLockBaseAddress(b, [])
        let words = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to:UInt32.self)
        words.initialize(repeating:bgra, count:(CVPixelBufferGetBytesPerRow(b) / 4) * splitH)
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }
    func sampleReusable(_ pb: CVPixelBuffer, tokenOverride: UInt? = nil) {
        let tok = tokenOverride ?? UInt(bitPattern:Unmanaged.passUnretained(pb).toOpaque())
        let seed = EyePlane.pixelBufferContentSeed(pb)
        let cropped = EyeComposition.viewport(CIImage(cvPixelBuffer:pb), zoom:2.0, cursor:CGPoint(x:0.375, y:0.5))
        let ext = cropped.extent
        let key = EyePlane.SnapshotStateKey(
            sourceToken:tok, surfaceSeed:seed, contentGeneration:1,
            cropX:Int(ext.minX.rounded()), cropY:Int(ext.minY.rounded()),
            width:Int(ext.width.rounded()), height:Int(ext.height.rounded()),
            zoomMilli:2000, cursorXPermille:500, cursorYPermille:500,
            touching:true, keyboardVisible:false, keyboardBottom:false, keyboardShifted:false
        )
        reusePlane.updateDetached(key:key, focusProgress:1.0, sourceImage:cropped) { $0 }
    }
    var activeDisplayed: CVPixelBuffer?
    var ptrA: UInt = 0, ptrC: UInt = 0
    var surfIdA: IOSurfaceID = 0, surfIdC: IOSurfaceID = 0
    autoreleasepool {
        let bufA = fillPoolBuffer(0xffff0000) // Red
        ptrA = UInt(bitPattern:Unmanaged.passUnretained(bufA).toOpaque())
        surfIdA = IOSurfaceGetID(CVPixelBufferGetIOSurface(bufA)!.takeUnretainedValue())
        activeDisplayed = bufA
        sampleReusable(bufA)
    }
    reuseQueue.sync {}
    let abaOutA = planeRGBA(reusePlane)
    autoreleasepool {
        let bufB = fillPoolBuffer(0xff00ff00) // Green replaces Red
        activeDisplayed = bufB
    }
    autoreleasepool {
        let bufC = fillPoolBuffer(0xff0000ff) // Blue reuses Red's pooled surface!
        ptrC = UInt(bitPattern:Unmanaged.passUnretained(bufC).toOpaque())
        surfIdC = IOSurfaceGetID(CVPixelBufferGetIOSurface(bufC)!.takeUnretainedValue())
        activeDisplayed = bufC
        #if arch(arm64)
        sampleReusable(bufC)
        #else
        sampleReusable(bufC, tokenOverride:ptrA)
        #endif
    }
    reuseQueue.sync {}
    let abaOutC = planeRGBA(reusePlane)
    withExtendedLifetime(activeDisplayed) {}
    activeDisplayed = nil
    precondition(surfIdA != 0 && surfIdA == surfIdC,
                 "Expected 2-buffer CVPixelBufferPool to reuse IOSurface A for frame C (\(surfIdA) vs \(surfIdC))")
    #if arch(arm64)
    precondition(ptrA == ptrC, "Expected 2-buffer CVPixelBufferPool to reuse buffer A address for frame C")
    #endif
    precondition(abaOutA[0] == 255 && abaOutA[2] == 0 && abaOutC[0] == 0 && abaOutC[2] == 255,
                 "CVPixelBufferPool A->B->A reuse (reusedSurf=\(surfIdA == surfIdC), reusedPtr=\(ptrA == ptrC)) must update Red->Blue: \(abaOutA)->\(abaOutC)")

    let target = FileManager.default.temporaryDirectory.appendingPathComponent("armux-test-\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at:target) }
    let movieTap = EyeAudioTap()
    movieTap.beginRecording()
    let movie = try EyeMovie(url:target,context:ctx,audioTap:movieTap)
    for tick in 0..<24 {
        let tone = (0..<1600).map { Float(sin(Double($0 + tick * 1600) * 2.0 * .pi * 440.0 / 48000.0) * 0.35) }
        movieTap.pushTestSamples48k(mic:tone, downlink:tone)
        try movie.append(eye:field,desktop:screen,at:Double(tick)/30)
        try movie.append(eye:field,desktop:screen,at:Double(tick)/30)
        Thread.sleep(forTimeInterval:0.022)
    }
    let done = DispatchSemaphore(value:0)
    movie.finish { ok in precondition(ok); done.signal() }
    precondition(done.wait(timeout:.now()+6) == .success)
    movieTap.endRecording()
    precondition((2...24).contains(movie.frames))
    let file = AVURLAsset(url:target)
    let vTracks = loadTracksSync(file, mediaType:.video)
    let aTracks = loadTracksSync(file, mediaType:.audio)
    precondition(!vTracks.isEmpty && loadNaturalSizeSync(vTracks[0]) == rect.size)
    precondition(!aTracks.isEmpty, "Recorded MP4 must include synchronized AAC audio track")
}

testPress()
try testWire()
testScreenMovement()
try testMovie()
print("PASS: mobile hold/mute, Eye framing, detached desktop pool, illumination stabilizer, JPEG, H.264+AAC MP4")
