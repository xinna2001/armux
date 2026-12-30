import Accelerate
import CoreMedia
import CoreVideo
import Foundation

// Normalized screen-space motion in camera coordinates (right and down positive).
// This is a short-lived estimate of relative motion, not a persistent world anchor.
struct EyeMotion {
    var x: Double = 0
    var y: Double = 0
    var roll: Double = 0
    static let still = EyeMotion()
}

// The phone can be in a pocket. Measure the real Eye frame before compositing
// rather than using the phone's orientation or a synthetic wobble.
final class EyeMotionEstimator {
    static let width = 192, height = 108
    private var previous: [UInt8] = []
    private var scratch = [UInt8](repeating: 0, count: width * height)
    private var lastTime: Double?
    private var lag = EyeMotion.still
    private var result = EyeMotion.still

    func update(pixel: CVPixelBuffer, time: Double) -> EyeMotion {
        guard CVPixelBufferGetPlaneCount(pixel) == 2,
              [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                .contains(CVPixelBufferGetPixelFormatType(pixel)),
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return reset() }
        let ok = downsample(pixel)
        CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
        guard ok else { return reset() }
        let motion = update(luma:scratch, time:time)
        return motion
    }

    private func downsample(_ pixel: CVPixelBuffer) -> Bool {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel,0) else { return false }
        let width = CVPixelBufferGetWidthOfPlane(pixel,0), height = CVPixelBufferGetHeightOfPlane(pixel,0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel,0)
        let w = min(width,height*16/9), h = min(height,width*9/16)
        guard w >= Self.width, h >= Self.height else { return false }
        var input = vImage_Buffer(data:base.advanced(by: (height-h)/2 * stride + (width-w)/2),
            height:vImagePixelCount(h),width:vImagePixelCount(w),rowBytes:stride)
        return scratch.withUnsafeMutableBytes { bytes in
            var output = vImage_Buffer(data:bytes.baseAddress,height:vImagePixelCount(Self.height),
                width:vImagePixelCount(Self.width),rowBytes:Self.width)
            return vImageScale_Planar8(&input,&output,nil,vImage_Flags(kvImageDoNotTile)) == kvImageNoError
        }
    }

    @discardableResult
    private func reset() -> EyeMotion {
        previous = []
        lastTime = nil
        lag = .still
        result = .still
        return .still
    }

    func update(luma: [UInt8], time: Double) -> EyeMotion {
        guard time.isFinite, luma.count == Self.width*Self.height else { return reset() }
        let dt = time - (lastTime ?? time)
        guard dt > 0, dt <= 0.18, !previous.isEmpty else {
            reset()
            previous = luma
            lastTime = time
            return .still
        }
        let flow = previous.withUnsafeBufferPointer { a in
            luma.withUnsafeBufferPointer { b in Self.globalMotion(a,b) }
        }
        previous = luma
        lastTime = time
        // Follow the visible scene briefly, then settle. Never extrapolate a
        // lost track. Time constants are independent of the actual input FPS.
        let decay = exp(-dt / (flow == nil ? 0.075 : 0.185))
        let blend = 1 - exp(-dt / 0.042)
        let movement = flow ?? .still
        func follow(_ last: Double, _ step: Double, _ limit: Double) -> Double {
            max(-limit,min(limit, last * decay + step * 0.64))
        }
        lag.x = follow(lag.x,movement.x,0.027)
        lag.y = follow(lag.y,movement.y,0.016)
        lag.roll = follow(lag.roll,movement.roll,0.014)
        result.x += (lag.x - result.x) * blend
        result.y += (lag.y - result.y) * blend
        result.roll += (lag.roll - result.roll) * blend
        if abs(result.x) < 0.00025 && abs(result.y) < 0.0004 && abs(result.roll) < 0.0005 { return .still }
        return result
    }

    private struct Match {
        let x, y, dx, dy: Double
    }

    // Match textured patches spread across the whole camera. The outer cells
    // provide good leverage for roll and resist local motion from moving hands.
    private static func globalMotion(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> EyeMotion? {
        let w = width, h = height
        var votes = [Match]()
        let radius = 7
        for cy in [12, 32, 54, 76, 95] {
            for cx in [12,32,53,75,96,117,139,160,179] {
                let origin = cy*w + cx
                var minimum = 255, maximum = 0
                for j in -3...3 {
                    for i in -3...3 {
                        let value = Int(a[origin+j*w+i])
                        minimum = min(minimum,value)
                        maximum = max(maximum,value)
                    }
                }
                if maximum-minimum < 23 { continue }
                func score(_ x: Int,_ y: Int) -> Int {
                    var cost = 0
                    let delta = y*w + x
                    for j in -3...3 {
                        let row = origin + j*w
                        for i in -3...3 {
                            let v = Int(a[row+i])-Int(b[row+i+delta])
                            cost += v*v
                        }
                    }
                    return cost
                }
                var bx = 0, by = 0, best = score(0,0), second = Int.max
                if best > 49 {
                    for y in -radius...radius {
                        for x in -radius...radius where x != 0 || y != 0 {
                            let cost = score(x,y)
                            if cost < best {
                                second = best
                                best = cost
                                bx = x
                                by = y
                            } else if cost < second { second = cost }
                        }
                    }
                }
                guard abs(bx) < radius, abs(by) < radius, best < 49*24*24,
                      second == Int.max || Double(best) < Double(second)*0.96 else { continue }
                func sub(_ left: Int,_ right: Int) -> Double {
                    let curvature = left + right - 2*best
                    guard curvature > 60, best > 49 else { return 0 }
                    return min(0.5, max(-0.5, Double(left-right) / Double(2*curvature)))
                }
                votes.append(Match(x:Double(cx-w/2),y:Double(cy-h/2),
                    dx:Double(bx)+sub(score(bx-1,by),score(bx+1,by)),
                    dy:Double(by)+sub(score(bx,by-1),score(bx,by+1))))
            }
        }
        guard votes.count >= 6 else { return nil }
        func median(_ a:[Double]) -> Double { a.sorted()[a.count/2] }
        var dx = median(votes.map(\.dx)), dy = median(votes.map(\.dy)), r = 0.0
        // Discard independently moving foreground and repetitive texture.
        for threshold in [2.2, 0.95] {
            let keep = votes.filter { abs($0.dx-dx+r*$0.y) < threshold && abs($0.dy-dy-r*$0.x) < threshold }
            guard keep.count >= max(5,votes.count*2/5) else { return nil }
            let n = Double(keep.count)
            let mx = keep.reduce(0){$0+$1.x}/n, my = keep.reduce(0){$0+$1.y}/n
            var num = 0.0, den = 0.0
            for p in keep {
                let x = p.x-mx, y = p.y-my
                num += x*p.dy-y*p.dx
                den += x*x+y*y
            }
            guard den/n > 550 else { return nil }
            r = num/den
            dx = median(keep.map { $0.dx + r * $0.y })
            dy = median(keep.map { $0.dy - r * $0.x })
        }
        guard abs(r) < 0.07 else { return nil }
        return EyeMotion(x:abs(dx) < 0.033 ? 0 : dx/Double(w),
                         y:abs(dy) < 0.033 ? 0 : dy/Double(h),
                         roll:abs(r) < 0.0005 ? 0 : r)
    }
}
