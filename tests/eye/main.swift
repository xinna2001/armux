import AVFoundation
import CoreImage
import Foundation
import CoreMedia

// Only the session and audio transport are mocked. No hardware access.
final class TestVoice {
    var connected = true, hasFirstFrame = true, micPermissionDenied = false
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
    func showGlassesToast(_ s:String) {}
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

func testMovie() throws {
    let ctx = CIContext(options:[.cacheIntermediates:false])
    let rect = EyeComposition.extent
    let field = CIImage(color:CIColor(red:0.9,green:0,blue:0)).cropped(to:rect)
    let screen = CIImage(color:CIColor(red:0,green:0,blue:1)).cropped(to:rect)
    let mix = EyeComposition().composite(eye:field,desktop:screen)
    func rgb(_ x:Int,_ y:Int) -> [UInt8] {
        var bytes = [UInt8](repeating:0,count:4)
        ctx.render(mix,toBitmap:&bytes,rowBytes:4,bounds:CGRect(x:x,y:y,width:1,height:1),
                   format:.RGBA8,colorSpace:EyeComposition.colorSpace)
        return bytes
    }
    precondition(rgb(1,1)[0] > 200 && rgb(640,360)[2] > 200)
    precondition(ctx.jpegRepresentation(of:field,colorSpace:EyeComposition.colorSpace) != nil)
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("armux-test-\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at:target) }
    let movie = try EyeMovie(url:target,context:ctx)
    for tick in 0..<24 {
        try movie.append(eye:field,desktop:screen,at:Double(tick)/30)
        try movie.append(eye:field,desktop:screen,at:Double(tick)/30)
        Thread.sleep(forTimeInterval:0.022)
    }
    let done = DispatchSemaphore(value:0)
    movie.finish { ok in precondition(ok); done.signal() }
    precondition(done.wait(timeout:.now()+6) == .success)
    precondition((2...24).contains(movie.frames))
    let file = AVURLAsset(url:target)
    precondition(file.tracks(withMediaType:.video).first?.naturalSize == rect.size)
    precondition(file.tracks(withMediaType:.audio).isEmpty)
}

testPress()
try testWire()
try testMovie()
print("PASS: mobile hold/mute, Eye framing, alpha composite, JPEG, H.264 MP4 without audio")
