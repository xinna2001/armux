import Foundation
import Combine
import AVFoundation
import CoreImage
import CoreVideo
import IOSurface
import Photos
import QuartzCore
#if os(iOS)
import UIKit
#endif

// Zero-pin detached desktop snapshot buffer:
// Immediately copies & downscales any live `AVSampleBufferVideoRenderer` 3.5K surface into a private
// <= 1920x1240 4-surface pool (and skips GPU work completely when the displayed surface + cursor state
// has not changed), so the live AR glasses hardware decode pool is NEVER retained across frames or starved!
final class EyePlane {
    static func pixelBufferContentSeed(_ pixel: CVPixelBuffer) -> UInt32 {
        if let surf = CVPixelBufferGetIOSurface(pixel)?.takeUnretainedValue() {
            return IOSurfaceGetSeed(surf)
        }
        return 0
    }

    struct SourceCropKey: Equatable {
        let sourceToken: UInt
        let surfaceSeed: UInt32
        let contentGeneration: UInt64
        let cropX: Int
        let cropY: Int
        let width: Int
        let height: Int
        let zoomMilli: Int
    }

    struct SnapshotStateKey: Equatable {
        let source: SourceCropKey
        let cursorXPermille: Int
        let cursorYPermille: Int
        let touching: Bool
        let keyboardVisible: Bool
        let keyboardBottom: Bool
        let keyboardShifted: Bool

        init(
            sourceToken: UInt,
            surfaceSeed: UInt32 = 0,
            contentGeneration: UInt64 = 0,
            cropX: Int = 0,
            cropY: Int = 0,
            width: Int,
            height: Int,
            zoomMilli: Int,
            cursorXPermille: Int,
            cursorYPermille: Int,
            touching: Bool,
            keyboardVisible: Bool,
            keyboardBottom: Bool,
            keyboardShifted: Bool
        ) {
            self.source = SourceCropKey(
                sourceToken: sourceToken,
                surfaceSeed: surfaceSeed,
                contentGeneration: contentGeneration,
                cropX: cropX,
                cropY: cropY,
                width: width,
                height: height,
                zoomMilli: zoomMilli
            )
            self.cursorXPermille = cursorXPermille
            self.cursorYPermille = cursorYPermille
            self.touching = touching
            self.keyboardVisible = keyboardVisible
            self.keyboardBottom = keyboardBottom
            self.keyboardShifted = keyboardShifted
        }
    }

    private let lock = NSLock()
    private let snapQueue = DispatchQueue(label: "com.pockethud.eye.desktopsnap", qos: .userInteractive)
    private lazy var detachContext = CIContext(options: [.cacheIntermediates: false])
    private lazy var snapContext = CIContext(options: [.cacheIntermediates: false])
    private var detachPool: CVPixelBufferPool?
    private var detachPoolWidth: Int = 0
    private var detachPoolHeight: Int = 0
    private var pool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var cachedSourceKey: SourceCropKey?
    private var cachedSourceImage: CIImage?
    private var lastKey: SnapshotStateKey?
    private var generation: UInt64 = 0
    private var snapInFlight = false
    private var value: CIImage?
    private var focusProgress: CGFloat = 1.0
    private var updated: TimeInterval = 0

    func put(_ image: CIImage?, focusProgress: CGFloat = 1.0) {
        lock.lock()
        generation &+= 1
        value = image
        snapInFlight = false
        if image == nil {
            lastKey = nil
            cachedSourceKey = nil
            cachedSourceImage = nil
        }
        self.focusProgress = max(0, min(1, focusProgress))
        updated = CACurrentMediaTime()
        lock.unlock()
    }

    func updateDetached(
        key: SnapshotStateKey,
        focusProgress: CGFloat,
        sourceImage: CIImage,
        buildWorkspaceImage: (_ detachedSource: CIImage) -> CIImage
    ) {
        let clampedFocus = max(0, min(1, focusProgress))
        lock.lock()
        if lastKey == key, value != nil {
            self.focusProgress = clampedFocus
            self.updated = CACurrentMediaTime()
            lock.unlock()
            return
        }
        if snapInFlight {
            self.focusProgress = clampedFocus
            lock.unlock()
            return
        }
        let snapGen = generation
        let wasEmpty = (value == nil)
        let reusableDetached = (cachedSourceKey == key.source) ? cachedSourceImage : nil
        snapInFlight = true
        lock.unlock()

        // Step 1: Synchronously detach from the live hardware CVPixelBuffer BEFORE any async queue boundary!
        let maxW: CGFloat = 1920
        let maxH: CGFloat = 1240
        let detachedSource: CIImage
        if let reusableDetached {
            detachedSource = reusableDetached
        } else {
            let rawExtent = sourceImage.extent
            guard rawExtent.width > 1, rawExtent.height > 1 else {
                lock.lock()
                if generation == snapGen { snapInFlight = false }
                lock.unlock()
                return
            }
            let srcScale = min(1.0, min(maxW / rawExtent.width, maxH / rawExtent.height))
            let detW = max(2, Int((rawExtent.width * srcScale).rounded()) & ~1)
            let detH = max(2, Int((rawExtent.height * srcScale).rounded()) & ~1)
            let detBounds = CGRect(x: 0, y: 0, width: detW, height: detH)
            let detSx = CGFloat(detW) / rawExtent.width
            let detSy = CGFloat(detH) / rawExtent.height

            var detachedBuf: CVPixelBuffer?
            lock.lock()
            let srcPool = Self.ensurePool(
                pool: &detachPool,
                poolW: &detachPoolWidth,
                poolH: &detachPoolHeight,
                width: detW,
                height: detH
            )
            lock.unlock()

            if let srcPool {
                let aux = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
                _ = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, srcPool, aux, &detachedBuf)
            }
            guard let detachedBuf else {
                lock.lock()
                if generation == snapGen { snapInFlight = false }
                lock.unlock()
                return
            }

            autoreleasepool {
                let scaledSource = sourceImage
                    .transformed(by: CGAffineTransform(translationX: -rawExtent.minX, y: -rawExtent.minY))
                    .transformed(by: CGAffineTransform(scaleX: detSx, y: detSy))
                    .cropped(to: detBounds)
                let dest = CIRenderDestination(pixelBuffer: detachedBuf)
                dest.colorSpace = EyeComposition.colorSpace
                if let task = try? detachContext.startTask(toRender: scaledSource, from: detBounds, to: dest, at: .zero) {
                    _ = try? task.waitUntilCompleted()
                } else {
                    detachContext.render(scaledSource, to: detachedBuf, bounds: detBounds, colorSpace: EyeComposition.colorSpace)
                }
                detachContext.clearCaches()
            }
            let freshDetached = CIImage(cvPixelBuffer: detachedBuf)
            lock.lock()
            if generation == snapGen {
                cachedSourceKey = key.source
                cachedSourceImage = freshDetached
            }
            lock.unlock()
            detachedSource = freshDetached
        }

        // Step 2: Build workspace overlay graph on caller thread (referencing ONLY `detachedSource`, never hardware buffer!)
        let renderedWorkspace = buildWorkspaceImage(detachedSource)
        let srcExtent = renderedWorkspace.extent
        guard srcExtent.width > 1, srcExtent.height > 1 else {
            lock.lock()
            if generation == snapGen { snapInFlight = false }
            lock.unlock()
            return
        }

        let scale = min(1.0, min(maxW / srcExtent.width, maxH / srcExtent.height))
        let outW = max(2, Int((srcExtent.width * scale).rounded()) & ~1)
        let outH = max(2, Int((srcExtent.height * scale).rounded()) & ~1)
        let targetBounds = CGRect(x: 0, y: 0, width: outW, height: outH)
        let sx = CGFloat(outW) / srcExtent.width
        let sy = CGFloat(outH) / srcExtent.height
        let preScaled = renderedWorkspace
            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: targetBounds)

        // Step 3: Composite workspace into output buffer pool on snapQueue, guarded by `snapGen` against `put(nil)` races!
        let performRender = { [weak self] in
            autoreleasepool {
                guard let self else { return }
                self.lock.lock()
                guard self.generation == snapGen else {
                    self.lock.unlock()
                    return
                }
                let activePool = Self.ensurePool(
                    pool: &self.pool,
                    poolW: &self.poolWidth,
                    poolH: &self.poolHeight,
                    width: outW,
                    height: outH
                )
                self.lock.unlock()

                var outBuf: CVPixelBuffer?
                if let activePool {
                    let aux = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
                    _ = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, activePool, aux, &outBuf)
                }
                if let outBuf {
                    self.snapContext.render(preScaled, to: outBuf, bounds: targetBounds, colorSpace: EyeComposition.colorSpace)
                    let detachedImage = CIImage(cvPixelBuffer: outBuf)
                    self.lock.lock()
                    if self.generation == snapGen {
                        self.value = detachedImage
                        self.lastKey = key
                        self.focusProgress = clampedFocus
                        self.updated = CACurrentMediaTime()
                        self.snapInFlight = false
                    }
                    self.lock.unlock()
                } else {
                    self.lock.lock()
                    if self.generation == snapGen {
                        self.snapInFlight = false
                    }
                    self.lock.unlock()
                }
            }
        }
        if wasEmpty {
            snapQueue.sync(execute: performRender)
        } else {
            snapQueue.async(execute: performRender)
        }
    }

    private static func ensurePool(
        pool: inout CVPixelBufferPool?,
        poolW: inout Int,
        poolH: inout Int,
        width: Int,
        height: Int
    ) -> CVPixelBufferPool? {
        if let pool, poolW == width, poolH == height {
            return pool
        }
        pool = nil
        poolW = 0
        poolH = 0
        let poolAttrs = [kCVPixelBufferPoolMinimumBufferCountKey: 2] as CFDictionary
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var created: CVPixelBufferPool?
        if CVPixelBufferPoolCreate(nil, poolAttrs, pixelAttrs as CFDictionary, &created) == kCVReturnSuccess,
           let created {
            pool = created
            poolW = width
            poolH = height
            return created
        }
        return nil
    }

    func current(at time: TimeInterval) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return time - updated < 0.45 ? value : nil
    }

    func currentSnapshot(at time: TimeInterval) -> (image: CIImage?, focusProgress: CGFloat) {
        lock.lock()
        defer { lock.unlock() }
        return (time - updated < 0.45 ? value : nil, focusProgress)
    }
}

private final class EyeJob {
    private let queue = DispatchQueue(label:"com.pockethud.eye", qos:.userInitiated, autoreleaseFrequency:.workItem)
    private let plane: EyePlane
    private let recording: Bool
    private let includeDesktop: Bool
    private let layout: EyeComposition
    private let onRecording: (Bool) -> Void
    private let completion: (String) -> Void
    private let canCapture: () -> Bool
    private lazy var context = CIContext(options:[.cacheIntermediates:false])
    private var link: EyeLink?
    private var movie: EyeMovie?
    private var routes: [EyeRoute]
    private var firstFrame: TimeInterval?
    private var lastFrame: TimeInterval = 0
    private var lastPacedCameraTime: TimeInterval = 0
    private var lastValidDesktopAt: TimeInterval = 0
    private var timeout: DispatchSourceTimer?
    private var finished = false
    private var audioTapActive = false
    private let cancelLock = NSLock()
    private var cancelled = false

    init(plane: EyePlane, recording: Bool, includeDesktop: Bool, layout: EyeComposition, routes: [EyeRoute],
         canCapture: @escaping () -> Bool, onRecording: @escaping (Bool) -> Void,
         completion: @escaping (String) -> Void) {
        self.plane = plane
        self.recording = recording
        self.includeDesktop = includeDesktop
        self.layout = layout
        self.routes = routes
        self.canCapture = canCapture
        self.onRecording = onRecording
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            if recording && !audioTapActive {
                EyeAudioTap.shared.beginRecording()
                audioTapActive = true
            }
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
        lastPacedCameraTime = 0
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
        if let firstFrame, recording, includeDesktop, now-firstFrame > 3, (movie?.frames ?? 0) == 0 {
            end(reason:"未获取到电脑画面")
        }
        if ProcessInfo.processInfo.thermalState == .critical { end(reason:"手机过热，已停止取景") }
    }
    private func accept(_ pixel: CVPixelBuffer, at rawTime: TimeInterval) {
        guard allowed, !finished else { return }
        // Smooth out USB-C NCM TCP receive bursts so 2 camera packets coalesced in a single TCP read
        // preserve monotonic camera cadence without drifting away from real-time wall clock!
        let time: TimeInterval
        if lastPacedCameraTime <= 0 {
            time = rawTime
        } else {
            let minStep = lastPacedCameraTime + (1.0 / 60.0)
            let maxLead = rawTime + 0.032
            time = min(maxLead, max(rawTime, minStep))
        }
        lastPacedCameraTime = time

        if firstFrame == nil { firstFrame = time }
        lastFrame = rawTime
        let image = CIImage(cvPixelBuffer:pixel)
        if !recording {
            // A short warm-up avoids the initial exposure ramp on the 1 Pro+.
            guard time - (firstFrame ?? time) >= 0.22 else { return }
            if includeDesktop {
                let snap = plane.currentSnapshot(at: rawTime)
                guard let desktop = snap.image else {
                    if time - (firstFrame ?? time) >= 1.4 { end(reason:"未获取到电脑画面") }
                    return
                }
                var shotLayout = layout
                shotLayout.focusProgress = snap.focusProgress
                let composed = shotLayout.composite(eye: image, desktop: desktop, motion: .still)
                end(reason:"拍照失败", photo:composed)
            } else {
                end(reason:"拍照失败", photo:layout.sceneOnly(eye: image))
            }
            return
        }
        let snap = plane.currentSnapshot(at: rawTime)
        if includeDesktop {
            if snap.image != nil {
                lastValidDesktopAt = rawTime
            } else {
                // Skip brief < 1.5s desktop frame gaps (e.g. corner/focus or stream reconfigure) while unlocked & active;
                // Mac lock or session end flips `allowed == false` and stops immediately.
                if (movie?.frames ?? 0) > 0 && (lastValidDesktopAt <= 0 || (rawTime - lastValidDesktopAt) >= 1.5) {
                    end(reason:"电脑画面中断")
                }
                return
            }
        }
        do {
            if movie == nil {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Eye-\(UUID().uuidString).mp4")
                do { movie = try EyeMovie(url:url,context:context,layout:layout) }
                catch { try? FileManager.default.removeItem(at:url); throw error }
            }
            let wasEmpty = movie?.frames == 0
            try movie?.append(
                eye: image,
                desktop: includeDesktop ? snap.image : nil,
                at: time,
                camera: pixel,
                focusProgress: includeDesktop ? snap.focusProgress : nil
            )
            if wasEmpty, let movie, movie.frames == 1 {
                let hasAudio = movie.hasAudioTrack
                DispatchQueue.main.async { [onRecording] in onRecording(hasAudio) }
            }
        } catch { end(reason:"录制失败，请检查可用空间") }
    }

    private func releaseAudioTapIfNeeded() {
        if audioTapActive {
            audioTapActive = false
            EyeAudioTap.shared.endRecording()
        }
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
                releaseAudioTapIfNeeded()
                guard let jpeg = context.jpegRepresentation(of:photo,colorSpace:EyeComposition.colorSpace) else {
                    complete(reason); return
                }
                addToPhotos(data:jpeg, video:nil)
            } else if let movie {
                movie.finish { [self] ok in
                    releaseAudioTapIfNeeded()
                    if ok { addToPhotos(data:nil,video:movie.url) }
                    else { movie.cancel(); complete(movie.frames < 2 ? "录制太短，未保存" : reason) }
                }
            } else {
                releaseAudioTapIfNeeded()
                complete(reason)
            }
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
            let okText: String
            if video == nil {
                okText = includeDesktop ? "虚实照片已保存到相册" : "实景照片已保存到相册"
            } else {
                okText = includeDesktop ? "虚实录屏已保存到相册" : "实景录屏已保存到相册"
            }
            complete(ok ? okText : "相册写入失败，请检查权限和可用空间")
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
    enum CaptureMode: String, CaseIterable {
        case scenePhoto
        case mrPhoto
        case sceneVideo
        case mrVideo

        var isRecording: Bool { self == .sceneVideo || self == .mrVideo }
        var includesDesktop: Bool { self == .mrPhoto || self == .mrVideo }
        var shortTitle: String {
            switch self {
            case .scenePhoto: return "实景拍照"
            case .mrPhoto: return "虚实拍照"
            case .sceneVideo: return "实景录屏"
            case .mrVideo: return "虚实录屏"
            }
        }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var activeMode: CaptureMode = .mrVideo
    @Published private(set) var attached = false
    @Published private(set) var since = Date()
    @Published var style: EyeComposition.Style = .firstPerson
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
        trigger(recording ? .mrVideo : .scenePhoto)
    }

    func trigger(_ mode: CaptureMode) {
        if running { stop(); return }
        guard phase == .idle, attached, !hub.isDesktopInputBlockedByLock,
              !hub.phonePocketLocked, hub.externalGlassesConnected,
              hub.isEpochActive(hub.currentLogicalSessionEpoch()) else { return }
        if mode.includesDesktop && ((!canRecord && mode.isRecording) || !hub.hasAvailableEyeDesktopSource()) {
            hub.showGlassesToast(mode.isRecording ? "等待电脑画面，暂时无法合录" : "等待电脑画面，暂时无法虚实拍照")
            return
        }
        let epoch = hub.currentLogicalSessionEpoch()
        let request = UUID()
        generation = request
        activeMode = mode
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
                    self.hub.showGlassesToast("请再点一次开始拍摄")
                    return
                }
                self.start(mode: mode, epoch: epoch)
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for:.addOnly)
        if status == .notDetermined { PHPhotoLibrary.requestAuthorization(for:.addOnly,handler:authorized) }
        else { authorized(status) }
    }

    private func start(mode: CaptureMode, epoch: UInt64) {
        activeMode = mode
        phase = mode.isRecording ? .starting : .photo
        if mode.includesDesktop {
            hub.sampleDetachedEyeDesktop(into: plane)
            let t = Timer(timeInterval:1.0/30.0, repeats:true) { [weak self] _ in
                guard let self else { return }
                self.hub.sampleDetachedEyeDesktop(into: self.plane)
            }
            sampling = t
            RunLoop.main.add(t, forMode:.common)
        }
        let layout = EyeComposition(style:style, focusProgress:hub.currentGlassesFocusProgress())
        let job = EyeJob(
            plane:plane,
            recording:mode.isRecording,
            includeDesktop:mode.includesDesktop,
            layout:layout,
            routes:EyeRoute.attached(),
            canCapture:{
                let h = SharedVoiceDesktopHub.shared
                let gate = h.atomicLockGateSnapshot()
                return h.isEpochActive(epoch) && !gate.locked && !gate.awaitingPostUnlockKeyframe
            }, onRecording:{ [weak self] hasAudio in
                guard let self, self.phase == .starting else { return }
                self.since = Date()
                self.phase = .recording
                if !hasAudio {
                    self.hub.showGlassesToast("音频编码器不可用，本次仅录制画面")
                } else if self.hub.voice.muted {
                    self.hub.showGlassesToast("开始录屏 · 闭麦仅静音电脑，仍收录解说")
                }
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
        if phase == .requesting && UIApplication.shared.applicationState != .background {
            return
        }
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
