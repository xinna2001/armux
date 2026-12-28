import AppKit
import CoreGraphics
import Foundation

// Usage: swift gen_armux_icon.swift <safe|personal> <mode: macos-iconset | ios-appdir> <out-dir>
let args = CommandLine.arguments
let edition = args.count > 1 ? args[1] : "safe"
let mode = args.count > 2 ? args[2] : "macos-iconset"
let outDir = args.count > 3 ? args[3] : "."

func renderIconPng(size sz: Int, safeEdition: Bool) -> Data {
    _ = safeEdition
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: sz,
        pixelsHigh: sz,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(sz)
    let cs = CGColorSpaceCreateDeviceRGB()

    // Helper: convert top-left normalized canvas coordinate (cx, cy) -> bottom-left CoreGraphics point
    func pt(_ cx: CGFloat, _ cy: CGFloat) -> CGPoint {
        return CGPoint(x: s * cx, y: s * (1.0 - cy))
    }

    let fullRect = CGRect(x: 0, y: 0, width: s, height: s)
    if mode == "ios-appdir" {
        ctx.setFillColor(CGColor(red: 11.0 / 255.0, green: 16.0 / 255.0, blue: 28.0 / 255.0, alpha: 1.0))
        ctx.fill(fullRect)
    } else {
        ctx.clear(fullRect)
    }

    ctx.saveGState()
    if mode == "macos-iconset" {
        let inset = s * 0.045
        let radius = s * 0.225
        let clipPath = CGPath(
            roundedRect: fullRect.insetBy(dx: inset, dy: inset),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        ctx.addPath(clipPath)
        ctx.clip()
    }

    // 1. Deep Spatial Obsidian-Sapphire Linear Gradient Background (#162033 -> #0B101C -> #05070D)
    let bgColors: [CGColor] = [
        CGColor(red: 22.0 / 255.0, green: 32.0 / 255.0, blue: 51.0 / 255.0, alpha: 1.0),
        CGColor(red: 11.0 / 255.0, green: 16.0 / 255.0, blue: 28.0 / 255.0, alpha: 1.0),
        CGColor(red: 5.0 / 255.0, green: 7.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
    ]
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors as CFArray, locations: [0.0, 0.48, 1.0])!
    ctx.drawLinearGradient(
        bgGrad,
        start: pt(0.22, 0.0),
        end: pt(0.78, 1.0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 2. Soft Radial Subsurface Glows (Teal-Cyan around (0.44, 0.54) CG & Indigo-Sapphire around (0.62, 0.44) CG)
    let glow1Colors: [CGColor] = [
        CGColor(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0, alpha: 0.42),
        CGColor(red: 14.0 / 255.0, green: 165.0 / 255.0, blue: 233.0 / 255.0, alpha: 0.20),
        CGColor(red: 14.0 / 255.0, green: 165.0 / 255.0, blue: 233.0 / 255.0, alpha: 0.05),
        CGColor(red: 0, green: 0, blue: 0, alpha: 0)
    ]
    let glow1Grad = CGGradient(colorsSpace: cs, colors: glow1Colors as CFArray, locations: [0.0, 0.52, 0.80, 1.0])!
    let glow1Center = CGPoint(x: s * 0.44, y: s * 0.54)
    ctx.drawRadialGradient(
        glow1Grad,
        startCenter: glow1Center,
        startRadius: 0,
        endCenter: glow1Center,
        endRadius: s * 0.43,
        options: []
    )

    let glow2Colors: [CGColor] = [
        CGColor(red: 99.0 / 255.0, green: 102.0 / 255.0, blue: 241.0 / 255.0, alpha: 0.40),
        CGColor(red: 99.0 / 255.0, green: 102.0 / 255.0, blue: 241.0 / 255.0, alpha: 0.16),
        CGColor(red: 0, green: 0, blue: 0, alpha: 0)
    ]
    let glow2Grad = CGGradient(colorsSpace: cs, colors: glow2Colors as CFArray, locations: [0.0, 0.55, 1.0])!
    let glow2Center = CGPoint(x: s * 0.62, y: s * 0.44)
    ctx.drawRadialGradient(
        glow2Grad,
        startCenter: glow2Center,
        startRadius: 0,
        endCenter: glow2Center,
        endRadius: s * 0.39,
        options: []
    )

    // 3. True 3D Over-Under Interlocking Sculpture ("A" Arch + Slimmed Cyan-Sapphire Liquid-Glass Wing)
    let wing = CGMutablePath()
    wing.move(to: pt(0.16, 0.63))
    wing.addCurve(to: pt(0.85, 0.46), control1: pt(0.30, 0.49), control2: pt(0.58, 0.43))
    wing.addCurve(to: pt(0.83, 0.558), control1: pt(0.90, 0.468), control2: pt(0.895, 0.545))
    wing.addCurve(to: pt(0.20, 0.715), control1: pt(0.58, 0.595), control2: pt(0.34, 0.62))
    wing.addCurve(to: pt(0.16, 0.63), control1: pt(0.145, 0.748), control2: pt(0.125, 0.675))
    wing.closeSubpath()

    let arch = CGMutablePath()
    arch.move(to: pt(0.275, 0.76))
    arch.addQuadCurve(to: pt(0.50, 0.18), control: pt(0.435, 0.18))
    arch.addQuadCurve(to: pt(0.725, 0.76), control: pt(0.565, 0.18))

    let archStrokeWidth = s * 0.105

    func paintWing() {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.014),
            blur: max(1.0, s * 0.027),
            color: CGColor(red: 6.0 / 255.0, green: 182.0 / 255.0, blue: 212.0 / 255.0, alpha: 0.38)
        )
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.saveGState()
        ctx.addPath(wing)
        ctx.clip()
        let wingColors: [CGColor] = [
            CGColor(red: 20.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0, alpha: 0.88), // #14B8A6
            CGColor(red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, alpha: 0.92), // #38BDF8
            CGColor(red: 99.0 / 255.0, green: 102.0 / 255.0, blue: 241.0 / 255.0, alpha: 0.94), // #6366F1
            CGColor(red: 165.0 / 255.0, green: 243.0 / 255.0, blue: 252.0 / 255.0, alpha: 0.96) // #A5F3FC
        ]
        let wingGrad = CGGradient(colorsSpace: cs, colors: wingColors as CFArray, locations: [0.0, 0.46, 0.82, 1.0])!
        ctx.drawLinearGradient(
            wingGrad,
            start: pt(0.14, 0.68),
            end: pt(0.88, 0.46),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Subtle internal liquid-glass top sheen inside wing clip
        ctx.saveGState()
        ctx.addPath(wing)
        ctx.clip()
        let sheenColors: [CGColor] = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.42),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.06),
            CGColor(red: 8.0 / 255.0, green: 47.0 / 255.0, blue: 73.0 / 255.0, alpha: 0.32)
        ]
        let sheenGrad = CGGradient(colorsSpace: cs, colors: sheenColors as CFArray, locations: [0.0, 0.35, 1.0])!
        ctx.drawLinearGradient(
            sheenGrad,
            start: pt(0.50, 0.43),
            end: pt(0.50, 0.66),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }

    func paintArch() {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.018),
            blur: max(1.0, s * 0.032),
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.68)
        )
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.saveGState()
        ctx.addPath(arch)
        ctx.setLineWidth(archStrokeWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let archColors: [CGColor] = [
            CGColor(red: 248.0 / 255.0, green: 250.0 / 255.0, blue: 252.0 / 255.0, alpha: 1.0), // #F8FAFC
            CGColor(red: 226.0 / 255.0, green: 232.0 / 255.0, blue: 240.0 / 255.0, alpha: 1.0), // #E2E8F0
            CGColor(red: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0), // #94A3B8
            CGColor(red: 100.0 / 255.0, green: 116.0 / 255.0, blue: 139.0 / 255.0, alpha: 1.0)  // #64748B
        ]
        let archGrad = CGGradient(colorsSpace: cs, colors: archColors as CFArray, locations: [0.0, 0.38, 0.75, 1.0])!
        ctx.drawLinearGradient(
            archGrad,
            start: pt(0.28, 0.18),
            end: pt(0.72, 0.78),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Crisp top-left titanium specular highlight along the A arch
        ctx.saveGState()
        ctx.addPath(arch)
        ctx.setLineWidth(max(0.75, s * (6.0 / 1024.0)))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let specColors: [CGColor] = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.92),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.28),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ]
        let specGrad = CGGradient(colorsSpace: cs, colors: specColors as CFArray, locations: [0.0, 0.5, 1.0])!
        ctx.drawLinearGradient(
            specGrad,
            start: pt(0.25, 0.18),
            end: pt(0.65, 0.70),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }

    // Pass 1: Left half of Wing [0, 0.50*s] tucked BEHIND left leg of A
    ctx.saveGState()
    ctx.clip(to: CGRect(x: 0, y: 0, width: s * 0.50, height: s))
    paintWing()
    ctx.restoreGState()

    // Pass 2: Full Brushed Silver-Titanium "A" Arch sitting cleanly ON TOP OF left half of Wing
    paintArch()

    // Pass 3: Right half of Wing [0.50*s, 1.0*s] passing IN FRONT OF right leg of A + refraction & specular seam
    ctx.saveGState()
    ctx.clip(to: CGRect(x: s * 0.50, y: 0, width: s * 0.50, height: s))
    paintWing()

    // Subtle white glass-refraction overlay where Wing & Right Leg intersect
    ctx.saveGState()
    ctx.addPath(wing)
    ctx.clip()
    ctx.addPath(arch)
    ctx.setLineWidth(archStrokeWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.34))
    ctx.strokePath()
    ctx.restoreGState()

    // Razor-crisp white specular highlight seam along the top edge of the wing across the right leg (x: 0.54..0.76)
    ctx.saveGState()
    let seamPath = CGMutablePath()
    seamPath.move(to: pt(0.54, 0.463))
    seamPath.addQuadCurve(to: pt(0.76, 0.458), control: pt(0.66, 0.453))
    ctx.addPath(seamPath)
    ctx.setLineWidth(max(0.8, s * (6.5 / 1024.0)))
    ctx.setLineCap(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let seamColors: [CGColor] = [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.98),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
    ]
    let seamGrad = CGGradient(colorsSpace: cs, colors: seamColors as CFArray, locations: [0.0, 0.45, 1.0])!
    ctx.drawLinearGradient(seamGrad, start: pt(0.54, 0.46), end: pt(0.76, 0.46), options: [])
    ctx.restoreGState()

    ctx.restoreGState()

    // 4. Subtle Outer Squircle Hairline Bezel on macOS
    if mode == "macos-iconset" {
        let inset = s * 0.045
        let radius = s * 0.225
        let bezel = CGPath(
            roundedRect: fullRect.insetBy(dx: inset, dy: inset),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.15))
        ctx.setLineWidth(max(0.9, s * 0.010))
        ctx.addPath(bezel)
        ctx.strokePath()
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    if mode == "ios-appdir" {
        // Export opaque 24-bit RGB PNG (no alpha channel) required by iOS AppIcon validation
        let rgbRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: sz,
            pixelsHigh: sz,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: sz * 3,
            bitsPerPixel: 24
        )!
        if let srcBase = rep.bitmapData, let dstBase = rgbRep.bitmapData {
            let srcBpr = rep.bytesPerRow
            let dstBpr = rgbRep.bytesPerRow
            for y in 0..<sz {
                let srcRow = srcBase.advanced(by: y * srcBpr)
                let dstRow = dstBase.advanced(by: y * dstBpr)
                for x in 0..<sz {
                    dstRow[x * 3 + 0] = srcRow[x * 4 + 0]
                    dstRow[x * 3 + 1] = srcRow[x * 4 + 1]
                    dstRow[x * 3 + 2] = srcRow[x * 4 + 2]
                }
            }
        }
        return rgbRep.representation(using: .png, properties: [:])!
    }

    return rep.representation(using: .png, properties: [:])!
}

let outDirUrl = URL(fileURLWithPath: outDir, isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outDirUrl, withIntermediateDirectories: true, attributes: nil)
} catch {
    fputs("[ERR] Failed to create icon output directory \(outDir): \(error)\n", stderr)
    exit(1)
}

let isSafe = (edition == "safe")
if mode == "macos-iconset" {
    for sz in [16, 32, 64, 128, 256, 512, 1024] {
        let data = renderIconPng(size: sz, safeEdition: isSafe)
        let dst = outDirUrl.appendingPathComponent("icon_\(sz)x\(sz).png")
        try data.write(to: dst, options: .atomic)
    }
} else {
    var cache: [Int: Data] = [:]
    let iosSpecs: [(String, Int)] = [
        ("AppIcon20x20@2x.png", 40),
        ("AppIcon20x20@3x.png", 60),
        ("AppIcon29x29@2x.png", 58),
        ("AppIcon29x29@3x.png", 87),
        ("AppIcon40x40@2x.png", 80),
        ("AppIcon40x40@3x.png", 120),
        ("AppIcon60x60@2x.png", 120),
        ("AppIcon60x60@3x.png", 180),
        ("AppIcon1024x1024.png", 1024)
    ]
    for (filename, px) in iosSpecs {
        let pngData: Data
        if let existing = cache[px] {
            pngData = existing
        } else {
            let rendered = renderIconPng(size: px, safeEdition: isSafe)
            cache[px] = rendered
            pngData = rendered
        }
        let dst = outDirUrl.appendingPathComponent(filename)
        try pngData.write(to: dst, options: .atomic)
    }
}
