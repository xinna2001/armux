import AVFoundation
import CoreImage
import Foundation
import CoreMedia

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

    // Verify detached EyePlane downscales 3.5K source to <= 1920x1240 and deduplicates identical state keys
    let plane = EyePlane()
    let bigSrc = CIImage(color:CIColor(red:0.2,green:0.7,blue:0.9)).cropped(to:CGRect(x:0,y:0,width:3456,height:2234))
    var buildCalls = 0
    let key1 = EyePlane.SnapshotStateKey(
        sourceToken:0x1234, width:3456, height:2234, zoomMilli:1000,
        cursorXPermille:500, cursorYPermille:500, touching:false,
        keyboardVisible:false, keyboardBottom:true, keyboardShifted:false
    )
    plane.updateDetached(key:key1, focusProgress:1.0) { buildCalls += 1; return bigSrc }
    plane.updateDetached(key:key1, focusProgress:0.5) { buildCalls += 1; return bigSrc }
    let snap = plane.currentSnapshot(at:CACurrentMediaTime())
    precondition(buildCalls == 1, "Identical SnapshotStateKey must skip redundant GPU render")
    precondition(snap.image != nil && snap.image!.extent.width <= 1920 && snap.image!.extent.height <= 1240)
    precondition(abs(snap.focusProgress - 0.5) < 0.001)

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
    precondition(fixedSpread < rawSpread / 2, "EyeSceneStabilizer must suppress stationary vertical illumination wave (raw=\(rawSpread), fixed=\(fixedSpread))")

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

    let sceneTarget = FileManager.default.temporaryDirectory.appendingPathComponent("armux-scene-\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at:sceneTarget) }
    let sceneTap = EyeAudioTap()
    sceneTap.beginRecording()
    let sceneMovie = try EyeMovie(url:sceneTarget,context:ctx,audioTap:sceneTap)
    for tick in 0..<6 {
        sceneTap.pushTestSamples48k(mic:[Float](repeating:0.15,count:1600), downlink:[Float](repeating:0.10,count:1600))
        try sceneMovie.append(eye:field,desktop:nil,at:Double(tick)/30)
        Thread.sleep(forTimeInterval:0.015)
    }
    let sceneDone = DispatchSemaphore(value:0)
    sceneMovie.finish { ok in precondition(ok); sceneDone.signal() }
    precondition(sceneDone.wait(timeout:.now()+6) == .success)
    sceneTap.endRecording()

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
    precondition(file.tracks(withMediaType:.video).first?.naturalSize == rect.size)
    precondition(!file.tracks(withMediaType:.audio).isEmpty, "Recorded MP4 must include synchronized AAC audio track")
}

testPress()
try testWire()
testScreenMovement()
try testMovie()
print("PASS: mobile hold/mute, Eye framing, detached desktop pool, illumination stabilizer, JPEG, H.264+AAC MP4")
