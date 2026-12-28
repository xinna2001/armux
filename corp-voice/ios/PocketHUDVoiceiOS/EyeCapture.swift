import Foundation
import Combine
import AVFoundation
import CoreImage
import Photos
import QuartzCore
#if os(iOS)
import UIKit
#endif

// One latest rendered desktop only. Never snapshot the phone UI, record the
// microphone, or decode the Mac's H.264 a second time.
final class EyePlane {
    private let lock = NSLock()
    private var value: CIImage?
    private var updated: TimeInterval = 0
    func put(_ image: CIImage?) {
        lock.lock()
        value = image
        updated = CACurrentMediaTime()
        lock.unlock()
    }
    func current(at time: TimeInterval) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return time - updated < 0.45 ? value : nil
    }
}

private final class EyeJob {
    private let queue = DispatchQueue(label:"com.pockethud.eye", qos:.userInitiated, autoreleaseFrequency:.workItem)
    private let plane: EyePlane
    private let recording: Bool
    private let layout: EyeComposition
    private let onRecording: () -> Void
    private let completion: (String) -> Void
    private let canCapture: () -> Bool
    private lazy var context = CIContext(options:[.cacheIntermediates:false])
    private var link: EyeLink?
    private var movie: EyeMovie?
    private var routes: [EyeRoute]
    private var firstFrame: TimeInterval?
    private var lastFrame: TimeInterval = 0
    private var timeout: DispatchSourceTimer?
    private var finished = false
    private let cancelLock = NSLock()
    private var cancelled = false

    init(plane: EyePlane, recording: Bool, layout: EyeComposition, routes: [EyeRoute],
         canCapture: @escaping () -> Bool, onRecording: @escaping () -> Void,
         completion: @escaping (String) -> Void) {
        self.plane = plane
        self.recording = recording
        self.layout = layout
        self.routes = routes
        self.canCapture = canCapture
        self.onRecording = onRecording
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline:.now()+0.25, repeating:0.25)
            timer.setEventHandler { [weak self] in self?.tick() }
            timeout = timer
            timer.resume()
            tryNext()
        }
    }
    private var allowed: Bool {
        cancelLock.lock()
        let ok = !cancelled
        cancelLock.unlock()
        return ok && canCapture()
    }
    func stop() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
        queue.async { [self] in end(reason:"已停止取景") }
    }
    private func tryNext() {
        guard !finished, allowed else { end(reason:"已取消取景"); return }
        guard !routes.isEmpty else { end(reason:"Eye 未返回画面，请检查镜头和有线连接"); return }
        let route = routes.removeFirst()
        lastFrame = CACurrentMediaTime()
        let source = EyeLink(queue:queue)
        link = source
        source.onFrame = { [weak self] pixel,time in self?.accept(pixel, at:time) }
        source.failed = { [weak self] in self?.lostLink() }
        do { try source.open(route) } catch { lostLink() }
    }
    private func lostLink() {
        guard !finished, let old = link else { return }
        if firstFrame != nil { end(reason:"Eye 已断开"); return }
        link = nil
        old.stop { [weak self] in self?.tryNext() }
    }
    private func tick() {
        guard !finished else { return }
        guard allowed else { end(reason:"已停止取景"); return }
        let now = CACurrentMediaTime()
        if now - lastFrame > 3 { lostLink(); return }
        if let firstFrame, recording, now-firstFrame > 3, (movie?.frames ?? 0) == 0 {
            end(reason:"未获取到电脑画面")
        }
        if ProcessInfo.processInfo.thermalState == .critical { end(reason:"手机过热，已停止取景") }
    }
    private func accept(_ pixel: CVPixelBuffer, at time: TimeInterval) {
        guard allowed, !finished else { return }
        if firstFrame == nil { firstFrame = time }
        lastFrame = time
        let image = CIImage(cvPixelBuffer:pixel)
        if !recording {
            // A short warm-up avoids the initial exposure ramp on the 1 Pro+.
            guard time - (firstFrame ?? time) >= 0.22 else { return }
            end(reason:"拍照失败", photo:image)
            return
        }
        guard let desktop = plane.current(at:time) else {
            if (movie?.frames ?? 0) > 0 { end(reason:"电脑画面中断") }
            return
        }
        do {
            if movie == nil {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Eye-\(UUID().uuidString).mp4")
                do { movie = try EyeMovie(url:url,context:context,layout:layout) }
                catch { try? FileManager.default.removeItem(at:url); throw error }
            }
            let wasEmpty = movie?.frames == 0
            try movie?.append(eye:image, desktop:desktop, at:time)
            if wasEmpty && movie?.frames == 1 { DispatchQueue.main.async(execute:onRecording) }
        } catch { end(reason:"录制失败，请检查可用空间") }
    }

    private func end(reason: String, photo: CIImage? = nil) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        let closing = link
        link = nil
        let save = { [self] in
            if let photo {
                guard let jpeg = context.jpegRepresentation(of:photo,colorSpace:EyeComposition.colorSpace) else {
                    complete(reason); return
                }
                addToPhotos(data:jpeg, video:nil)
            } else if let movie {
                movie.finish { [self] ok in
                    if ok { addToPhotos(data:nil,video:movie.url) }
                    else { movie.cancel(); complete(movie.frames < 2 ? "录制太短，未保存" : reason) }
                }
            } else { complete(reason) }
        }
        if let closing { closing.stop(save) } else { save() }
    }
    private func addToPhotos(data: Data?, video: URL?) {
        PHPhotoLibrary.shared().performChanges({
            let item = PHAssetCreationRequest.forAsset()
            if let video {
                item.addResource(with:.video,fileURL:video,options:nil)
            } else if let data {
                item.addResource(with:.photo,data:data,options:nil)
            }
        }, completionHandler:{ [self] ok, _ in
            if let video { try? FileManager.default.removeItem(at:video) }
            complete(ok ? (video == nil ? "照片已保存到相册" : "虚实录屏已保存到相册") : "相册写入失败，请检查权限和可用空间")
        })
    }
    private func complete(_ message: String) {
        DispatchQueue.main.async { [self] in completion(message) }
    }
}

#if os(iOS)
// All interaction state is main-thread only. The USB stream has its own queue.
final class EyeCapture: ObservableObject {
    static let shared = EyeCapture()
    enum Phase { case idle, requesting, photo, starting, recording, saving }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var attached = false
    @Published private(set) var since = Date()
    @Published var wide = false
    private var job: EyeJob?
    private let plane = EyePlane()
    private var sampling: Timer?
    private var discovery: Timer?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var generation = UUID()
    private var hub: SharedVoiceDesktopHub { .shared }
    var canRecord: Bool {
        if #available(iOS 17.4, *) { return true }
        return hub.vnc.hasFirstFrame && !hub.video.hasFirstFrame
    }
    var running: Bool { phase == .recording || phase == .starting }

    func monitor(_ connected: Bool) {
        discovery?.invalidate()
        discovery = nil
        guard connected else { attached = false; stop(); return }
        refresh()
        let timer = Timer(timeInterval:2, repeats:true) { [weak self] _ in self?.refresh() }
        discovery = timer
        RunLoop.main.add(timer, forMode:.common)
    }
    private func refresh() {
        let found = hub.externalGlassesConnected && !EyeRoute.attached().isEmpty
        if attached != found { attached = found }
        if !found { stop() }
    }

    func take(recording: Bool) {
        if recording && running { stop(); return }
        guard phase == .idle, attached, !hub.isDesktopInputBlockedByLock,
              !hub.phonePocketLocked, hub.externalGlassesConnected,
              hub.isEpochActive(hub.currentLogicalSessionEpoch()) else { return }
        if recording && (!canRecord || hub.eyeDesktopImage() == nil) {
            hub.showGlassesToast("等待电脑画面，暂时无法合录"); return
        }
        let epoch = hub.currentLogicalSessionEpoch()
        let request = UUID()
        generation = request
        phase = .requesting
        let authorized: (PHAuthorizationStatus) -> Void = { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.generation == request, self.phase == .requesting else { return }
                guard status == .authorized || status == .limited else {
                    self.phase = .idle
                    self.hub.showGlassesToast("请允许 ARMux 添加到相册")
                    return
                }
                guard self.hub.isEpochActive(epoch), self.attached, !self.hub.phonePocketLocked,
                      !self.hub.isDesktopInputBlockedByLock,
                      UIApplication.shared.applicationState == .active else {
                    self.phase = .idle
                    self.hub.showGlassesToast("请再点一次开始取景")
                    return
                }
                self.start(recording:recording, epoch:epoch)
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for:.addOnly)
        if status == .notDetermined { PHPhotoLibrary.requestAuthorization(for:.addOnly,handler:authorized) }
        else { authorized(status) }
    }

    private func start(recording: Bool, epoch: UInt64) {
        phase = recording ? .starting : .photo
        if recording {
            plane.put(hub.eyeDesktopImage())
            let t = Timer(timeInterval:1.0/30.0, repeats:true) { [weak self] _ in
                guard let self else { return }
                self.plane.put(self.hub.eyeDesktopImage())
            }
            sampling = t
            RunLoop.main.add(t, forMode:.common)
        }
        let layout = wide ? EyeComposition(width:0.7,opacity:0.84) : EyeComposition()
        let job = EyeJob(plane:plane, recording:recording, layout:layout, routes:EyeRoute.attached(),
            canCapture:{
                let h = SharedVoiceDesktopHub.shared
                let gate = h.atomicLockGateSnapshot()
                return h.isEpochActive(epoch) && !gate.locked && !gate.awaitingPostUnlockKeyframe
            }, onRecording:{ [weak self] in
                guard let self, self.phase == .starting else { return }
                self.since = Date()
                self.phase = .recording
            }, completion:{ [weak self] message in
                guard let self else { return }
                self.releaseDesktop()
                self.job = nil
                self.phase = .idle
                if self.hub.isEpochActive(epoch) { self.hub.showGlassesToast(message) }
                self.finishBackgroundTask()
            })
        self.job = job
        job.start()
    }
    private func releaseDesktop() {
        sampling?.invalidate()
        sampling = nil
        plane.put(nil)
    }
    func stop() {
        guard phase != .idle, phase != .saving else { return }
        generation = UUID()
        releaseDesktop()
        guard let job else { phase = .idle; return }
        phase = .saving
        job.stop()
    }
    func foregroundLost() {
        if job != nil && background == .invalid {
            background = UIApplication.shared.beginBackgroundTask(withName:"保存虚实录屏") { [weak self] in
                self?.finishBackgroundTask()
            }
        }
        stop()
    }
    private func finishBackgroundTask() {
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }
}
#endif
