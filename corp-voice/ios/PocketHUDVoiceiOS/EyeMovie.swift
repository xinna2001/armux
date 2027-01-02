import Accelerate
import AudioToolbox
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

// Zero-contention in-memory audio tap for MR/scene video recording (Option A):
// - Never opens a competing AVAudioSession or microphone input tap.
// - Mixes live Mac downlink PCM (24 kHz) + live user microphone PCM (any hardware rate,
//   captured even when the Mac uplink mute toggle is on so user narration is preserved)
//   onto a continuous 48 kHz timeline (1,600 exact samples per 30 fps video frame).
final class EyeAudioTap {
    static let shared = EyeAudioTap()
    static let sampleRate: Int = 48_000
    static let samplesPerVideoFrame: Int64 = 1_600 // 48_000 / 30 == 1_600 exact
    private static let maxBufferedSamples = 24_000  // 500 ms bounded ring cap

    private let lock = NSLock()
    private var activeCount = 0
    private var micRing: [Float] = []
    private var micReadIndex = 0
    private var micOverflowDropped = 0
    private var micResamplePos = 0.0
    private var micLastSample: Float = 0

    private var downRing: [Float] = []
    private var downReadIndex = 0
    private var downOverflowDropped = 0
    private var downPrevSample: Float = 0
    private var hasDownPrev = false

    var isActive: Bool {
        lock.lock()
        let on = activeCount > 0
        lock.unlock()
        return on
    }

    func beginRecording() {
        lock.lock()
        activeCount += 1
        if activeCount == 1 {
            resetLocked()
        }
        lock.unlock()
    }

    func endRecording() {
        lock.lock()
        if activeCount > 0 {
            activeCount -= 1
        }
        if activeCount == 0 {
            resetLocked()
        }
        lock.unlock()
    }

    private func resetLocked() {
        micRing.removeAll(keepingCapacity: true)
        micReadIndex = 0
        micOverflowDropped = 0
        micResamplePos = 0
        micLastSample = 0
        downRing.removeAll(keepingCapacity: true)
        downReadIndex = 0
        downOverflowDropped = 0
        downPrevSample = 0
        hasDownPrev = false
    }

    private func compactAndCap(_ ring: inout [Float], readIndex: inout Int, overflowDropped: inout Int) {
        let unread = ring.count - readIndex
        if unread <= 0 {
            ring.removeAll(keepingCapacity: true)
            readIndex = 0
            return
        }
        if unread > Self.maxBufferedSamples {
            let drop = unread - Self.maxBufferedSamples
            readIndex += drop
            overflowDropped = min(Self.sampleRate * 60, overflowDropped + drop)
        }
        if readIndex >= 4096 {
            ring.removeFirst(readIndex)
            readIndex = 0
        }
    }

    /// Accepts raw hardware microphone buffers from `IOSDuplexAudioEngine`'s existing input tap.
    func pushMicBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let inSr = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        guard frameCount > 0, inSr > 1000, channels > 0 else { return }

        lock.lock()
        guard activeCount > 0 else {
            lock.unlock()
            return
        }
        let step = inSr / Double(Self.sampleRate)
        let interleaved = buffer.format.isInterleaved
        let strideStep = interleaved ? max(1, channels) : 1
        var pos = micResamplePos
        var prev = micLastSample

        if let fData = buffer.floatChannelData {
            let ch0 = fData[0]
            while Int(pos) < frameCount {
                let idx = Int(pos)
                let frac = Float(pos - Double(idx))
                let s0 = ch0[idx * strideStep]
                let s1 = (idx + 1 < frameCount) ? ch0[(idx + 1) * strideStep] : s0
                let interp = (s0 + (s1 - s0) * frac) * 1.25
                let clean = interp.isFinite ? max(-1.0, min(1.0, interp)) : 0
                micRing.append(clean)
                prev = clean
                pos += step
            }
            if frameCount > 0 {
                prev = ch0[(frameCount - 1) * strideStep]
            }
        } else if let iData = buffer.int16ChannelData {
            let ch0 = iData[0]
            while Int(pos) < frameCount {
                let idx = Int(pos)
                let frac = Float(pos - Double(idx))
                let s0 = Float(ch0[idx * strideStep]) / 32768.0
                let s1 = (idx + 1 < frameCount) ? (Float(ch0[(idx + 1) * strideStep]) / 32768.0) : s0
                let interp = max(-1.0, min(1.0, (s0 + (s1 - s0) * frac) * 1.25))
                micRing.append(interp)
                prev = interp
                pos += step
            }
            if frameCount > 0 {
                prev = Float(ch0[(frameCount - 1) * strideStep]) / 32768.0
            }
        } else {
            lock.unlock()
            return
        }

        pos -= Double(frameCount)
        if pos < 0 { pos = 0 }
        micResamplePos = pos
        micLastSample = prev
        compactAndCap(&micRing, readIndex: &micReadIndex, overflowDropped: &micOverflowDropped)
        lock.unlock()
    }

    /// Accepts 24 kHz mono float samples decoded from Mac `:48020` downlink packets (exact 1:2 upsample to 48 kHz).
    func pushDownlink24k(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        lock.lock()
        guard activeCount > 0 else {
            lock.unlock()
            return
        }
        var prev = hasDownPrev ? downPrevSample : samples[0]
        for s in samples {
            let clean = s.isFinite ? max(-1.0, min(1.0, s)) : 0
            downRing.append(0.5 * (prev + clean))
            downRing.append(clean)
            prev = clean
        }
        downPrevSample = prev
        hasDownPrev = true
        compactAndCap(&downRing, readIndex: &downReadIndex, overflowDropped: &downOverflowDropped)
        lock.unlock()
    }

    /// Direct helper for 48 kHz mono float test injection.
    func pushTestSamples48k(mic: [Float] = [], downlink: [Float] = []) {
        lock.lock()
        if activeCount > 0 {
            if !mic.isEmpty {
                micRing.append(contentsOf: mic)
                compactAndCap(&micRing, readIndex: &micReadIndex, overflowDropped: &micOverflowDropped)
            }
            if !downlink.isEmpty {
                downRing.append(contentsOf: downlink)
                compactAndCap(&downRing, readIndex: &downReadIndex, overflowDropped: &downOverflowDropped)
            }
        }
        lock.unlock()
    }

    /// Discards pre-roll audio accumulated while the USB camera was opening before video frame 0,
    /// keeping at most `keepLatestSamples` (default 1 video frame = 33.3 ms) so A/V onset aligns at t = 0.
    func alignToFirstVideoFrame(keepLatestSamples: Int = Int(EyeAudioTap.samplesPerVideoFrame)) {
        let cap = max(0, keepLatestSamples)
        lock.lock()
        if micRing.count - micReadIndex > cap {
            micReadIndex = micRing.count - cap
        }
        if downRing.count - downReadIndex > cap {
            downReadIndex = downRing.count - cap
        }
        micOverflowDropped = 0
        downOverflowDropped = 0
        compactAndCap(&micRing, readIndex: &micReadIndex, overflowDropped: &micOverflowDropped)
        compactAndCap(&downRing, readIndex: &downReadIndex, overflowDropped: &downOverflowDropped)
        lock.unlock()
    }

    /// Pops and mixes exact `count` 48 kHz Int16 samples, inserting silence at any overflow-dropped gap FIRST
    /// so surviving post-stall audio never shifts earlier on the MP4 timeline.
    func drainMixedInt16(count: Int) -> [Int16] {
        guard count > 0 else { return [] }
        var out = [Int16](repeating: 0, count: count)
        lock.lock()
        for i in 0..<count {
            let m: Float
            if micOverflowDropped > 0 {
                micOverflowDropped -= 1
                m = 0
            } else if micReadIndex < micRing.count {
                m = micRing[micReadIndex]
                micReadIndex += 1
            } else {
                m = 0
            }

            let d: Float
            if downOverflowDropped > 0 {
                downOverflowDropped -= 1
                d = 0
            } else if downReadIndex < downRing.count {
                d = downRing[downReadIndex]
                downReadIndex += 1
            } else {
                d = 0
            }

            let sum = m + d
            let absSum = abs(sum)
            let soft: Float
            if absSum <= 0.80 {
                soft = sum
            } else {
                // Smooth soft-knee limiter above -1.9 dBFS so simultaneous voice + Mac audio never harsh-clips
                let excess = absSum - 0.80
                let compressed = 0.80 + 0.20 * (excess / (0.20 + excess))
                soft = sum >= 0 ? compressed : -compressed
            }
            let clamped = max(-1.0, min(1.0, soft))
            out[i] = Int16((clamped * 32767.0).rounded())
        }

        compactAndCap(&micRing, readIndex: &micReadIndex, overflowDropped: &micOverflowDropped)
        compactAndCap(&downRing, readIndex: &downReadIndex, overflowDropped: &downOverflowDropped)
        lock.unlock()
        return out
    }
}

// Universal, lighting-frequency-agnostic illumination stabilizer for the real-world Eye camera layer:
// - Measures a coarse 24x18 spatial luma grid on the camera Y-plane (preserving 100% crisp spatial edges -> zero motion ghosting).
// - Suppresses rolling-shutter bands, PWM monitor/LED waves, and auto-exposure stepping when the scene is steady,
//   while adapting immediately on real head pan or foreground occlusion.
// - Applied strictly to the `eye` background before compositing the Mac desktop so desktop text stays 100% untouched.
final class EyeSceneStabilizer {
    static let gridW = 24
    static let gridH = 18
    private static let cellCount = gridW * gridH

    private var emaGrid: [Float] = []
    private var prevNormGrid: [Float] = []
    private var smoothedGain = [Float](repeating: 1.0, count: cellCount)
    private var rgbaQuarterGain = [Float](repeating: 0.25, count: cellCount * 4)

    func reset() {
        emaGrid.removeAll(keepingCapacity: true)
        prevNormGrid.removeAll(keepingCapacity: true)
    }

    static func averageLumaGrids(_ a: [Float]?, _ b: [Float]?) -> [Float]? {
        if let a, let b, a.count == cellCount, b.count == cellCount {
            var out = [Float](repeating: 0, count: cellCount)
            for i in 0..<cellCount {
                out[i] = 0.5 * (a[i] + b[i])
            }
            return out
        }
        return b ?? a
    }

    func stabilize(world: CIImage, camera: CVPixelBuffer?, motion: EyeMotion) -> CIImage {
        guard let camera,
              let curGrid = Self.extractLumaGrid(camera) else {
            return world
        }
        return applyGrid(world: world, curGrid: curGrid, motion: motion)
    }

    func stabilizeWithLumaGrid(world: CIImage, lumaGrid curGrid: [Float], motion: EyeMotion) -> CIImage {
        guard curGrid.count == Self.cellCount else { return world }
        return applyGrid(world: world, curGrid: curGrid, motion: motion)
    }

    private func applyGrid(world: CIImage, curGrid: [Float], motion: EyeMotion) -> CIImage {
        // Compute row-normalized spatial structure to detect genuine scene pan even if `motion` wasn't estimated
        var normGrid = [Float](repeating: 1.0, count: Self.cellCount)
        for gy in 0..<Self.gridH {
            let rowBase = gy * Self.gridW
            var rowSum: Float = 0
            for gx in 0..<Self.gridW { rowSum += curGrid[rowBase + gx] }
            let rowDenom = (rowSum / Float(Self.gridW)) + 16.0
            for gx in 0..<Self.gridW {
                normGrid[rowBase + gx] = curGrid[rowBase + gx] / rowDenom
            }
        }

        guard emaGrid.count == Self.cellCount, prevNormGrid.count == Self.cellCount else {
            emaGrid = curGrid
            prevNormGrid = normGrid
            return world
        }

        var structDiffSum: Float = 0
        for i in 0..<Self.cellCount {
            structDiffSum += abs(normGrid[i] - prevNormGrid[i])
        }
        prevNormGrid = normGrid
        let meanStructDiff = structDiffSum / Float(Self.cellCount)

        let motionSpeed = Float(hypot(motion.x, motion.y) + abs(motion.roll) * 0.6)
        let motionBoost = min(1.0, max(0.0, (motionSpeed - 0.0018) / 0.012))
        let structBoost = min(1.0, max(0.0, (meanStructDiff - 0.040) / 0.085))
        let globalBoost = max(motionBoost, structBoost)

        var rawGain = [Float](repeating: 1.0, count: Self.cellCount)
        var maxDeviation: Float = 0
        for i in 0..<Self.cellCount {
            let cur = curGrid[i]
            let prevEma = emaGrid[i]
            let relDiff = abs(cur - prevEma) / max(prevEma, 18.0)
            let localBoost = min(1.0, max(0.0, (relDiff - 0.42) / 0.35))
            let alpha = 0.085 + 0.815 * max(globalBoost, localBoost)
            let nextEma = prevEma + alpha * (cur - prevEma)
            emaGrid[i] = nextEma
            let g = min(1.48, max(0.66, (nextEma + 14.0) / (cur + 14.0)))
            rawGain[i] = g
            let dev = abs(g - 1.0)
            if dev > maxDeviation { maxDeviation = dev }
        }

        if maxDeviation < 0.004 {
            return world
        }

        // 3x3 Gaussian spatial smoothing across the 24x18 grid so gain transitions are completely seamless
        let gw = Self.gridW, gh = Self.gridH
        for gy in 0..<gh {
            let ym1 = max(0, gy - 1), yp1 = min(gh - 1, gy + 1)
            for gx in 0..<gw {
                let xm1 = max(0, gx - 1), xp1 = min(gw - 1, gx + 1)
                let acc =
                    rawGain[ym1 * gw + xm1] + 2 * rawGain[ym1 * gw + gx] + rawGain[ym1 * gw + xp1] +
                    2 * rawGain[gy * gw + xm1] + 4 * rawGain[gy * gw + gx] + 2 * rawGain[gy * gw + xp1] +
                    rawGain[yp1 * gw + xm1] + 2 * rawGain[yp1 * gw + gx] + rawGain[yp1 * gw + xp1]
                let g = acc * (1.0 / 16.0)
                smoothedGain[gy * gw + gx] = g
                // Convert perceptual sRGB Y' gain `g` into CoreImage's linear-light working space (`L ~ V^2.2`)
                // and scale by 0.25 so `quarter` stays strictly inside [0.05, 0.95] before CIColorMatrix * 4.0!
                let gLin = powf(max(0.1, g), 2.2)
                let quarter = min(0.95, max(0.05, gLin * 0.25))
                // CIImage(bitmapData:) row 0 is the TOP row of the image, matching CVPixelBuffer row 0!
                let pBase = (gy * gw + gx) * 4
                rgbaQuarterGain[pBase] = quarter
                rgbaQuarterGain[pBase + 1] = quarter
                rgbaQuarterGain[pBase + 2] = quarter
                rgbaQuarterGain[pBase + 3] = 1.0
            }
        }

        let canvas = EyeComposition.extent
        let byteLen = rgbaQuarterGain.count * MemoryLayout<Float>.size
        let data = rgbaQuarterGain.withUnsafeBytes { Data($0) }
        guard data.count == byteLen else { return world }
        let smallGain = CIImage(
            bitmapData: data,
            bytesPerRow: gw * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: gw, height: gh),
            format: .RGBAf,
            colorSpace: nil
        )
        let sx = canvas.width / CGFloat(gw)
        let sy = canvas.height / CGFloat(gh)
        let fullQuarterGain = smallGain
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: canvas)

        let quarterScaled = world.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: fullQuarterGain
        ])
        return quarterScaled.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 4.0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 4.0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 4.0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1.0)
        ]).cropped(to: canvas)
    }

    static func extractLumaGrid(_ pixel: CVPixelBuffer) -> [Float]? {
        let fmt = CVPixelBufferGetPixelFormatType(pixel)
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }

        if CVPixelBufferGetPlaneCount(pixel) >= 1,
           fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
           let base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0) {
            let width = CVPixelBufferGetWidthOfPlane(pixel, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixel, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
            guard width >= gridW * 2, height >= gridH * 2 else { return nil }
            // Match `sceneOnly` center-fill 16:9 crop so grid cells align 1:1 with `world`!
            let cropW = min(width, height * 16 / 9)
            let cropH = min(height, width * 9 / 16)
            let x0 = (width - cropW) / 2
            let y0 = (height - cropH) / 2
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var out = [Float](repeating: 0, count: cellCount)
            for gy in 0..<gridH {
                let ys = y0 + (gy * cropH) / gridH
                let ye = max(ys + 1, y0 + ((gy + 1) * cropH) / gridH)
                let yStep = max(1, (ye - ys) / 4)
                for gx in 0..<gridW {
                    let xs = x0 + (gx * cropW) / gridW
                    let xe = max(xs + 1, x0 + ((gx + 1) * cropW) / gridW)
                    let xStep = max(1, (xe - xs) / 4)
                    var sum = 0, cnt = 0
                    var y = ys
                    while y < ye {
                        let row = y * stride
                        var x = xs
                        while x < xe {
                            sum += Int(ptr[row + x])
                            cnt += 1
                            x += xStep
                        }
                        y += yStep
                    }
                    out[gy * gridW + gx] = cnt > 0 ? (Float(sum) / Float(cnt)) : 0
                }
            }
            return out
        }
        return nil
    }
}

struct EyeComposition {
    enum Style: String, CaseIterable {
        case firstPerson, environment
        var title: String {
            switch self {
            case .firstPerson: return "第一视角 · 清晰大屏"
            case .environment: return "全景展示 · 微透"
            }
        }
    }
    static let extent = CGRect(x:0,y:0,width:1920,height:1080)
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let style: Style
    var focusProgress: CGFloat
    init(style: Style = .firstPerson, focusProgress: CGFloat = 1.0) {
        self.style = style
        self.focusProgress = max(0, min(1, focusProgress))
    }

    // The display layer scales with the zoomed cursor but its CVPixelBuffer is
    // still the full desktop. Apply that viewport before the single final resize.
    static func viewport(_ image: CIImage, zoom: CGFloat, cursor: CGPoint) -> CIImage {
        guard zoom > 1.001 else { return image }
        let src = image.extent
        let w = src.width/zoom, h = src.height/zoom
        let x = min(src.width-w, max(0,src.width*cursor.x - w/2))
        let y = min(src.height-h, max(0,src.height*(1-cursor.y) - h/2))
        return image.cropped(to: CGRect(x:src.minX+x,y:src.minY+y,width:w,height:h).integral.intersection(src))
    }

    func desktopRect(_ size: CGSize) -> CGRect {
        let canvas = Self.extent
        let safeW = max(1, size.width)
        let safeH = max(1, size.height)
        let fraction: CGSize
        switch style {
        case .firstPerson: fraction = CGSize(width:0.84,height:0.90)
        case .environment: fraction = CGSize(width:0.70,height:0.78)
        }
        let kFocus = min(canvas.width*fraction.width/safeW,canvas.height*fraction.height/safeH)
        let fw = (safeW*kFocus).rounded(), fh = (safeH*kFocus).rounded()
        let focusCenterY = canvas.height*0.52
        let focusRect = CGRect(x:(canvas.midX-fw/2).rounded(),y:(focusCenterY-fh/2).rounded(),width:fw,height:fh)
        let t = max(0, min(1, focusProgress))
        if t >= 0.9999 { return focusRect }

        let cornerTargetW = (canvas.width * 0.30).rounded()
        let kCorner = min(cornerTargetW / safeW, (canvas.height * 0.42) / safeH)
        let cw = (safeW * kCorner).rounded(), ch = (safeH * kCorner).rounded()
        let cornerRect = CGRect(
            x: (canvas.width - 52 - cw).rounded(),
            y: (canvas.height - 42 - ch).rounded(),
            width: cw,
            height: ch
        )
        if t <= 0.0001 { return cornerRect }

        return CGRect(
            x: cornerRect.origin.x + (focusRect.origin.x - cornerRect.origin.x) * t,
            y: cornerRect.origin.y + (focusRect.origin.y - cornerRect.origin.y) * t,
            width: cornerRect.width + (focusRect.width - cornerRect.width) * t,
            height: cornerRect.height + (focusRect.height - cornerRect.height) * t
        )
    }

    func sceneOnly(eye: CIImage) -> CIImage {
        let canvas = Self.extent, src = eye.extent
        let k = max(canvas.width/max(1, src.width), canvas.height/max(1, src.height))
        return eye.transformed(by:CGAffineTransform(a:k,b:0,c:0,d:k,
                    tx:canvas.midX-k*src.midX,ty:canvas.midY-k*src.midY)).cropped(to:canvas)
    }

    // Small camera rotations change perspective as well as the center of a
    // flat display. Limit all four projected corners, including on tall Macs.
    func corners(_ rect: CGRect, motion: EyeMotion) -> [CGPoint] {
        let canvas = Self.extent
        let f = canvas.width * 0.88
        let dx = motion.x * canvas.width, dy = -motion.y * canvas.height
        let c = cos(motion.roll), s = sin(motion.roll)
        var points: [CGPoint] = []
        for (x,y) in [(-rect.width/2,rect.height/2),(rect.width/2,rect.height/2),
                      (rect.width/2,-rect.height/2),(-rect.width/2,-rect.height/2)] {
            let u = x*c+y*s, v = y*c-x*s
            let depth = max(0.9,1-(dx*u+dy*v)/(f*f))
            points.append(CGPoint(x:rect.midX+(u+dx)/depth, y:rect.midY+(v+dy)/depth))
        }
        let xs = points.map(\.x), ys = points.map(\.y)
        let tx = max(0,10-xs.min()!) - max(0,xs.max()!+10-canvas.width)
        let ty = max(0,10-ys.min()!) - max(0,ys.max()!+10-canvas.height)
        return points.map { CGPoint(x:$0.x+tx,y:$0.y+ty) }
    }

    func composite(eye: CIImage, desktop: CIImage, motion: EyeMotion = .still, preStabilizedWorld: CIImage? = nil) -> CIImage {
        let canvas = Self.extent
        let world = preStabilizedWorld ?? sceneOnly(eye: eye)
        let srcExtent = desktop.extent
        let rect = desktopRect(srcExtent.size)
        let targetW = max(2, rect.width.rounded())
        let targetH = max(2, rect.height.rounded())
        let sx = targetW / max(1, srcExtent.width)
        let sy = targetH / max(1, srcExtent.height)
        // Downscale desktop to output panel bounds FIRST before feathering & perspective warp (~80%-95% less GPU shader fill!)
        let targetLocal = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let scaledInput = desktop
            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: targetLocal)

        let t = max(0, min(1, focusProgress))
        let scaledMotion = EyeMotion(
            x: motion.x * (0.45 + 0.55 * t),
            y: motion.y * (0.45 + 0.55 * t),
            roll: motion.roll * (0.45 + 0.55 * t)
        )
        let p = corners(rect, motion: scaledMotion)
        let inset: CGFloat = 1.0
        let focusAlpha: CGFloat = (style == .environment) ? 0.94 : 1.0
        let panelAlpha = 0.93 + (focusAlpha - 0.93) * t
        let maskColor = CIColor(red:1,green:1,blue:1,alpha:panelAlpha)
        let mask = CIImage(color:maskColor).cropped(to:targetLocal.insetBy(dx:inset,dy:inset))
            .applyingGaussianBlur(sigma:inset).cropped(to:targetLocal)
        let panel = scaledInput.applyingFilter("CISourceInCompositing",parameters:[kCIInputBackgroundImageKey:mask])
            .cropped(to:targetLocal)
            .applyingFilter("CIPerspectiveTransform",parameters:[
                "inputTopLeft":CIVector(cgPoint:p[0]), "inputTopRight":CIVector(cgPoint:p[1]),
                "inputBottomRight":CIVector(cgPoint:p[2]), "inputBottomLeft":CIVector(cgPoint:p[3])])
        return panel.composited(over:world).cropped(to:canvas)
    }
}

// Real-time, bounded video + synchronized 48 kHz AAC audio writer.
// Audio is tapped lock-free in memory from the existing duplex voice engine without competing for hardware ownership.
final class EyeMovie {
    let url: URL
    private let context: CIContext
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let audioFormatDesc: CMAudioFormatDescription?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let layout: EyeComposition
    private let estimator = EyeMotionEstimator()
    private let stabilizer = EyeSceneStabilizer()
    private let audioTap: EyeAudioTap
    private struct PendingSubframe {
        let image: CIImage
        let lumaGrid: [Float]?
        let targetTick: Int64
        let time: TimeInterval
    }

    private var origin: TimeInterval?
    private var lastTick: Int64 = -1
    private var pendingSubframe: PendingSubframe?
    private var audioSamplesWritten: Int64 = 0
    private(set) var frames = 0
    var hasAudioTrack: Bool { audioInput != nil }

    init(url: URL, context: CIContext, layout: EyeComposition = EyeComposition(), audioTap: EyeAudioTap = .shared) throws {
        self.url = url
        self.context = context
        self.layout = layout
        self.audioTap = audioTap
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let rect = EyeComposition.extent
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(rect.width), AVVideoHeightKey: Int(rect.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000,
                AVVideoExpectedSourceFrameRateKey: 30, AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false] as [String: Any]
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(rect.width),
            kCVPixelBufferHeightKey as String: Int(rect.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true])
        guard writer.canAdd(input) else { throw EyeError.encoder }
        writer.add(input)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(EyeAudioTap.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtRc = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmtDesc
        )
        let aSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: EyeAudioTap.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000
        ]
        if fmtRc == noErr, let fmtDesc, writer.canApply(outputSettings: aSettings, forMediaType: .audio) {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            aIn.expectsMediaDataInRealTime = true
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
                audioFormatDesc = fmtDesc
            } else {
                audioInput = nil
                audioFormatDesc = nil
            }
        } else {
            audioInput = nil
            audioFormatDesc = nil
        }

        guard writer.startWriting() else { throw EyeError.encoder }
        writer.startSession(atSourceTime: .zero)
    }

    func append(eye: CIImage, desktop: CIImage? = nil, at time: TimeInterval, camera: CVPixelBuffer? = nil, focusProgress: CGFloat? = nil) throws {
        guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { throw EyeError.encoder }
        let baseOrigin = origin ?? time
        let elapsed = max(0, time - baseOrigin)
        let tick: Int64
        if lastTick < 0 {
            tick = 0
        } else {
            let expectedNext = Double(lastTick + 1) / 30.0
            if elapsed < expectedNext - 0.011 {
                // High-rate (>30fps) intermediate camera frame: cache ONLY for the immediately following target slot!
                let subGrid = camera.flatMap { EyeSceneStabilizer.extractLumaGrid($0) }
                pendingSubframe = PendingSubframe(
                    image: eye,
                    lumaGrid: subGrid,
                    targetTick: lastTick + 1,
                    time: time
                )
                pumpAudio(upToSamples: (lastTick + 1) * EyeAudioTap.samplesPerVideoFrame)
                return
            }
            let rawTick = Int64((elapsed * 30.0).rounded())
            tick = max(lastTick + 1, rawTick)
        }
        guard tick > lastTick else { return }
        guard input.isReadyForMoreMediaData else {
            pendingSubframe = nil
            return
        }

        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        if rc == kCVReturnWouldExceedAllocationThreshold {
            pendingSubframe = nil
            return
        }
        guard rc == kCVReturnSuccess, let pixel else { throw EyeError.encoder }

        let curGrid = camera.flatMap { EyeSceneStabilizer.extractLumaGrid($0) }
        let blendedEye: CIImage
        let effectiveGrid: [Float]?
        if let sub = pendingSubframe,
           sub.targetTick == tick,
           time >= sub.time,
           (time - sub.time) <= (1.0 / 30.0),
           sub.image.extent == eye.extent {
            blendedEye = eye.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: sub.image,
                kCIInputTimeKey: 0.5
            ]).cropped(to: eye.extent)
            effectiveGrid = EyeSceneStabilizer.averageLumaGrids(sub.lumaGrid, curGrid)
        } else {
            blendedEye = eye
            effectiveGrid = curGrid
        }
        pendingSubframe = nil

        let motion: EyeMotion
        if let camera {
            motion = estimator.update(pixel: camera, time: time)
        } else {
            motion = .still
        }
        let rawWorld = layout.sceneOnly(eye: blendedEye)
        let stableWorld: CIImage
        if let effectiveGrid {
            stableWorld = stabilizer.stabilizeWithLumaGrid(world: rawWorld, lumaGrid: effectiveGrid, motion: motion)
        } else {
            stableWorld = rawWorld
        }

        let image: CIImage
        if let desktop {
            var frameLayout = layout
            if let fp = focusProgress { frameLayout.focusProgress = fp }
            image = frameLayout.composite(eye: blendedEye, desktop: desktop, motion: motion, preStabilizedWorld: stableWorld)
        } else {
            image = stableWorld
        }
        context.render(image, to: pixel, bounds: EyeComposition.extent, colorSpace: EyeComposition.colorSpace)
        guard adaptor.append(pixel, withPresentationTime: CMTime(value:tick,timescale:30)) else {
            throw EyeError.encoder
        }
        if origin == nil {
            origin = time
            audioTap.alignToFirstVideoFrame(keepLatestSamples: Int(EyeAudioTap.samplesPerVideoFrame))
        }
        frames += 1
        lastTick = tick
        pumpAudio(upToSamples: (tick + 1) * EyeAudioTap.samplesPerVideoFrame)
    }

    private func pumpAudio(upToSamples targetSamples: Int64) {
        guard writer.status == .writing,
              let audioInput,
              let fmt = audioFormatDesc else { return }
        let chunkCap = 1024
        while audioSamplesWritten < targetSamples, audioInput.isReadyForMoreMediaData {
            let need = Int(min(Int64(chunkCap), targetSamples - audioSamplesWritten))
            guard need > 0 else { break }
            let pcm16 = audioTap.drainMixedInt16(count: need)
            guard let sbuf = Self.makeAudioSampleBuffer(
                samples: pcm16,
                ptsSamples: audioSamplesWritten,
                format: fmt
            ) else {
                break
            }
            if !audioInput.append(sbuf) {
                break
            }
            audioSamplesWritten += Int64(pcm16.count)
        }
    }

    private static func makeAudioSampleBuffer(
        samples: [Int16],
        ptsSamples: Int64,
        format: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        guard !samples.isEmpty else { return nil }
        let byteLen = samples.count * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: 0,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else {
            return nil
        }
        let copyStatus = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteLen
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }
        var sbuf: CMSampleBuffer?
        let pts = CMTime(value: ptsSamples, timescale: CMTimeScale(EyeAudioTap.sampleRate))
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: samples.count,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sbuf
        )
        return status == noErr ? sbuf : nil
    }

    func cancel() {
        pendingSubframe = nil
        stabilizer.reset()
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    func finish(_ done: @escaping (Bool) -> Void) {
        pendingSubframe = nil
        stabilizer.reset()
        guard frames >= 2, writer.status == .writing else { cancel(); done(false); return }
        let endTick = lastTick + 1
        let targetAudioSamples = endTick * EyeAudioTap.samplesPerVideoFrame
        input.markAsFinished()

        let finalizeWriter = { [self] in
            if writer.status == .writing {
                writer.endSession(atSourceTime: CMTime(value: endTick, timescale: 30))
                audioInput?.markAsFinished()
                writer.finishWriting { [self] in done(writer.status == .completed) }
            } else {
                done(false)
            }
        }

        guard let audioInput, audioSamplesWritten < targetAudioSamples else {
            finalizeWriter()
            return
        }

        let drainQueue = DispatchQueue(label: "com.pockethud.eye.audiodrain", qos: .userInitiated)
        let stateLock = NSLock()
        var finalized = false
        let finishOnce = {
            stateLock.lock()
            let shouldRun = !finalized
            finalized = true
            stateLock.unlock()
            if shouldRun {
                finalizeWriter()
            }
        }
        drainQueue.asyncAfter(deadline: .now() + 0.65) {
            finishOnce()
        }
        audioInput.requestMediaDataWhenReady(on: drainQueue) { [weak self] in
            guard let self else {
                finishOnce()
                return
            }
            self.pumpAudio(upToSamples: targetAudioSamples)
            if self.audioSamplesWritten >= targetAudioSamples || self.writer.status != .writing {
                finishOnce()
            }
        }
    }
}
