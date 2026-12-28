import Foundation
import AVFoundation
import CoreImage
import CoreMedia

// The desktop plane is head-relative. It does not claim a tracked world anchor.
struct EyeComposition {
    static let extent = CGRect(x: 0, y: 0, width: 1280, height: 720)
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let width: CGFloat
    let opacity: CGFloat

    init(width: CGFloat = 0.60, opacity: CGFloat = 0.98) {
        self.width = min(0.82, max(0.38, width))
        self.opacity = min(1, max(0.55, opacity))
    }

    private func fit(_ image: CIImage, in box: CGRect, fill: Bool) -> CIImage {
        let src = image.extent
        let x = box.width / src.width, y = box.height / src.height
        let k = fill ? max(x, y) : min(x, y)
        return image.transformed(by: CGAffineTransform(a:k, b:0, c:0, d:k,
            tx:box.midX - k*src.midX, ty:box.midY - k*src.midY))
    }

    func composite(eye: CIImage, desktop: CIImage) -> CIImage {
        let rect = Self.extent
        let world = fit(eye, in: rect, fill: true).cropped(to: rect)
        let box = CGRect(x: rect.midX - rect.width * width / 2,
                         y: rect.height * (0.55 - width / 2),
                         width: rect.width * width, height: rect.height * width)
        let panel = fit(desktop, in: box, fill: false)
        let frame = panel.extent
        func plate(_ area: CGRect, _ color: CIColor) -> CIImage {
            let params: [String: Any] = ["inputExtent": CIVector(cgRect: area), "inputRadius": 13.0, "inputColor": color]
            return CIFilter(name:"CIRoundedRectangleGenerator", parameters:params)?.outputImage
                ?? CIImage(color: color).cropped(to:area)
        }
        let shadow = plate(frame.offsetBy(dx:0, dy:-10), CIColor(red:0,green:0.02,blue:0.04,alpha:0.48))
            .applyingGaussianBlur(sigma:14)
        let rim = plate(frame.insetBy(dx:-1, dy:-1), CIColor(red:1,green:1,blue:1,alpha:0.32))
        let mask = plate(frame, CIColor(red:1,green:1,blue:1,alpha:opacity)).composited(over: CIImage.empty())
        let edge = rim.applyingFilter("CISourceOutCompositing",parameters:[
            kCIInputBackgroundImageKey: plate(frame, .white)])
        let base = edge.composited(over:shadow).composited(over:world)
        return panel.applyingFilter("CIBlendWithAlphaMask", parameters:[
            kCIInputMaskImageKey:mask, kCIInputBackgroundImageKey:base]).cropped(to:rect)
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
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_500_000,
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

    func append(eye: CIImage, desktop: CIImage, at time: TimeInterval) throws {
        guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { throw EyeError.encoder }
        let tick = Int64(((time - (origin ?? time))*30).rounded(.down))
        guard tick > lastTick, input.isReadyForMoreMediaData else { return }
        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        if rc == kCVReturnWouldExceedAllocationThreshold { return }
        guard rc == kCVReturnSuccess, let pixel else { throw EyeError.encoder }
        let image = layout.composite(eye: eye, desktop: desktop)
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
