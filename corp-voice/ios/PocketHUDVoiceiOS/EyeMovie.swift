import Foundation
import AVFoundation
import CoreImage
import CoreMedia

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

    func composite(eye: CIImage, desktop: CIImage, motion: EyeMotion = .still) -> CIImage {
        let canvas = Self.extent
        let world = sceneOnly(eye: eye)
        let rect = desktopRect(desktop.extent.size)
        let input = desktop.transformed(by:CGAffineTransform(translationX:-desktop.extent.minX,y:-desktop.extent.minY))
        // Only the edge mask is feathered. Keep text opaque in Focus mode;
        // Corner mode (30% top-right) uses subtle 0.93 translucency.
        let t = max(0, min(1, focusProgress))
        let scaledMotion = EyeMotion(
            x: motion.x * (0.45 + 0.55 * t),
            y: motion.y * (0.45 + 0.55 * t),
            roll: motion.roll * (0.45 + 0.55 * t)
        )
        let p = corners(rect, motion: scaledMotion)
        let local = input.extent
        let inset = max(0.75, local.width / max(1, rect.width))
        let focusAlpha: CGFloat = (style == .environment) ? 0.94 : 1.0
        let panelAlpha = 0.93 + (focusAlpha - 0.93) * t
        let maskColor = CIColor(red:1,green:1,blue:1,alpha:panelAlpha)
        let mask = CIImage(color:maskColor).cropped(to:local.insetBy(dx:inset,dy:inset))
            .applyingGaussianBlur(sigma:inset).cropped(to:local)
        let panel = input.applyingFilter("CISourceInCompositing",parameters:[kCIInputBackgroundImageKey:mask])
            .cropped(to:local)
            .applyingFilter("CIPerspectiveTransform",parameters:[
                "inputTopLeft":CIVector(cgPoint:p[0]), "inputTopRight":CIVector(cgPoint:p[1]),
                "inputBottomRight":CIVector(cgPoint:p[2]), "inputBottomLeft":CIVector(cgPoint:p[3])])
        return panel.composited(over:world).cropped(to:canvas)
    }
}

// Real-time, bounded video writer. The voice engine keeps exclusive ownership
// of all audio. Never write a real-world-only movie if the desktop goes away.
final class EyeMovie {
    let url: URL
    private let context: CIContext
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let layout: EyeComposition
    private let estimator = EyeMotionEstimator()
    private var origin: TimeInterval?
    private var lastTick: Int64 = -1
    private(set) var frames = 0

    init(url: URL, context: CIContext, layout: EyeComposition = EyeComposition()) throws {
        self.url = url
        self.context = context
        self.layout = layout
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
        guard writer.startWriting() else { throw EyeError.encoder }
        writer.startSession(atSourceTime: .zero)
    }

    func append(eye: CIImage, desktop: CIImage? = nil, at time: TimeInterval, camera: CVPixelBuffer? = nil, focusProgress: CGFloat? = nil) throws {
        guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { throw EyeError.encoder }
        let tick = Int64(((time - (origin ?? time))*30).rounded())
        guard tick > lastTick, input.isReadyForMoreMediaData else { return }
        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        if rc == kCVReturnWouldExceedAllocationThreshold { return }
        guard rc == kCVReturnSuccess, let pixel else { throw EyeError.encoder }
        let image: CIImage
        if let desktop {
            let motion: EyeMotion
            if let camera { motion = estimator.update(pixel:camera,time:time) }
            else { motion = .still }
            var frameLayout = layout
            if let fp = focusProgress { frameLayout.focusProgress = fp }
            image = frameLayout.composite(eye:eye,desktop:desktop,motion:motion)
        } else {
            image = layout.sceneOnly(eye: eye)
        }
        context.render(image, to: pixel, bounds: EyeComposition.extent, colorSpace: EyeComposition.colorSpace)
        guard adaptor.append(pixel, withPresentationTime: CMTime(value:tick,timescale:30)) else {
            throw EyeError.encoder
        }
        if origin == nil { origin = time }
        frames += 1
        lastTick = tick
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    func finish(_ done: @escaping (Bool) -> Void) {
        guard frames >= 2, writer.status == .writing else { cancel(); done(false); return }
        writer.endSession(atSourceTime: CMTime(value:lastTick+1, timescale:30))
        input.markAsFinished()
        writer.finishWriting { [self] in done(writer.status == .completed) }
    }
}
