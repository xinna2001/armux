import AppKit
import CoreGraphics
import Foundation

// Usage: swift gen_armux_icon.swift <safe|personal> <mode: macos-iconset | ios-appdir> <out-dir>
let args = CommandLine.arguments
let edition = args.count > 1 ? args[1] : "safe"
let mode = args.count > 2 ? args[2] : "macos-iconset"
let outDir = args.count > 3 ? args[3] : "."

func renderIconPng(size sz: Int, safeEdition: Bool) -> Data {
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

    let fullRect = CGRect(x: 0, y: 0, width: s, height: s)
    if mode == "macos-iconset" {
        let inset = s * 0.045
        let radius = s * 0.225
        let clipPath = CGPath(roundedRect: fullRect.insetBy(dx: inset, dy: inset), cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()
    }

    // 1. Deep Obsidian Spatial Gradient Background
    let bgColors: [CGColor] = safeEdition
        ? [CGColor(red: 0.02, green: 0.06, blue: 0.11, alpha: 1.0),
           CGColor(red: 0.04, green: 0.17, blue: 0.22, alpha: 1.0),
           CGColor(red: 0.02, green: 0.09, blue: 0.15, alpha: 1.0)]
        : [CGColor(red: 0.02, green: 0.05, blue: 0.13, alpha: 1.0),
           CGColor(red: 0.06, green: 0.15, blue: 0.32, alpha: 1.0),
           CGColor(red: 0.03, green: 0.08, blue: 0.20, alpha: 1.0)]
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors as CFArray, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // 2. AmbientRadial Aura Glow behind Visor
    let auraColor = safeEdition
        ? CGColor(red: 0.06, green: 0.73, blue: 0.51, alpha: 0.28)
        : CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.30)
    let auraGrad = CGGradient(colorsSpace: cs, colors: [auraColor, CGColor(red: 0, green: 0, blue: 0, alpha: 0)] as CFArray, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        auraGrad,
        startCenter: CGPoint(x: s * 0.5, y: s * 0.52),
        startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: s * 0.52),
        endRadius: s * 0.44,
        options: []
    )

    // 3. Futuristic Wrap-Around AR Glasses Visor Path (CoreGraphics bottom-left origin)
    let visor = CGMutablePath()
    visor.move(to: CGPoint(x: s * 0.17, y: s * 0.61))
    visor.addLine(to: CGPoint(x: s * 0.83, y: s * 0.61))
    visor.addQuadCurve(to: CGPoint(x: s * 0.90, y: s * 0.54), control: CGPoint(x: s * 0.90, y: s * 0.61))
    visor.addLine(to: CGPoint(x: s * 0.90, y: s * 0.42))
    visor.addQuadCurve(to: CGPoint(x: s * 0.77, y: s * 0.30), control: CGPoint(x: s * 0.90, y: s * 0.30))
    visor.addLine(to: CGPoint(x: s * 0.63, y: s * 0.30))
    visor.addQuadCurve(to: CGPoint(x: s * 0.56, y: s * 0.39), control: CGPoint(x: s * 0.59, y: s * 0.30))
    visor.addQuadCurve(to: CGPoint(x: s * 0.44, y: s * 0.39), control: CGPoint(x: s * 0.50, y: s * 0.45))
    visor.addQuadCurve(to: CGPoint(x: s * 0.37, y: s * 0.30), control: CGPoint(x: s * 0.41, y: s * 0.30))
    visor.addLine(to: CGPoint(x: s * 0.23, y: s * 0.30))
    visor.addQuadCurve(to: CGPoint(x: s * 0.10, y: s * 0.42), control: CGPoint(x: s * 0.10, y: s * 0.30))
    visor.addLine(to: CGPoint(x: s * 0.10, y: s * 0.54))
    visor.addQuadCurve(to: CGPoint(x: s * 0.17, y: s * 0.61), control: CGPoint(x: s * 0.10, y: s * 0.61))
    visor.closeSubpath()

    // Translucent HUD Glass Fill
    ctx.saveGState()
    ctx.addPath(visor)
    ctx.clip()
    let glassColors: [CGColor] = safeEdition
        ? [CGColor(red: 0.06, green: 0.34, blue: 0.38, alpha: 0.88),
           CGColor(red: 0.04, green: 0.16, blue: 0.24, alpha: 0.92)]
        : [CGColor(red: 0.09, green: 0.28, blue: 0.52, alpha: 0.88),
           CGColor(red: 0.05, green: 0.13, blue: 0.30, alpha: 0.92)]
    let glassGrad = CGGradient(colorsSpace: cs, colors: glassColors as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(glassGrad, start: CGPoint(x: s * 0.2, y: s * 0.62), end: CGPoint(x: s * 0.8, y: s * 0.30), options: [])
    ctx.restoreGState()

    // Crisp Neon Visor Rim
    ctx.saveGState()
    let rimColor = safeEdition
        ? CGColor(red: 0.20, green: 0.85, blue: 0.62, alpha: 1.0)
        : CGColor(red: 0.22, green: 0.74, blue: 0.98, alpha: 1.0)
    ctx.setShadow(offset: .zero, blur: max(1.5, s * 0.035), color: rimColor)
    ctx.setStrokeColor(rimColor)
    ctx.setLineWidth(max(1.5, s * 0.042))
    ctx.setLineJoin(.round)
    ctx.addPath(visor)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. HUD Reticle Bars inside Left & Right Lenses
    let accentColor = safeEdition
        ? CGColor(red: 0.45, green: 0.95, blue: 0.78, alpha: 0.92)
        : CGColor(red: 0.56, green: 0.85, blue: 1.00, alpha: 0.92)
    ctx.setFillColor(accentColor)
    let barH = max(1.0, s * 0.026)
    for r in [
        CGRect(x: s * 0.18, y: s * 0.49, width: s * 0.13, height: barH),
        CGRect(x: s * 0.18, y: s * 0.43, width: s * 0.08, height: barH),
        CGRect(x: s * 0.69, y: s * 0.49, width: s * 0.13, height: barH),
        CGRect(x: s * 0.74, y: s * 0.43, width: s * 0.08, height: barH),
    ] {
        let p = CGPath(roundedRect: r, cornerWidth: barH * 0.5, cornerHeight: barH * 0.5, transform: nil)
        ctx.addPath(p)
        ctx.fillPath()
    }

    // 5. Central AI Voice Multiplexer (3 Glowing Wave Pillars above/across bridge)
    let muxColor = safeEdition
        ? CGColor(red: 0.22, green: 0.75, blue: 0.98, alpha: 1.0)
        : CGColor(red: 0.65, green: 0.55, blue: 0.98, alpha: 1.0)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: max(1.0, s * 0.03), color: muxColor)
    ctx.setFillColor(muxColor)
    let bw = max(1.2, s * 0.038)
    for pill in [
        CGRect(x: s * 0.50 - bw * 0.5, y: s * 0.54, width: bw, height: s * 0.22),
        CGRect(x: s * 0.42 - bw * 0.5, y: s * 0.57, width: bw, height: s * 0.14),
        CGRect(x: s * 0.58 - bw * 0.5, y: s * 0.57, width: bw, height: s * 0.14),
    ] {
        let p = CGPath(roundedRect: pill, cornerWidth: bw * 0.5, cornerHeight: bw * 0.5, transform: nil)
        ctx.addPath(p)
        ctx.fillPath()
    }
    ctx.restoreGState()

    // 6. Subtle Outer Squircle Bezel on macOS
    if mode == "macos-iconset" {
        let inset = s * 0.045
        let radius = s * 0.225
        let bezel = CGPath(roundedRect: fullRect.insetBy(dx: inset, dy: inset), cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(max(1.0, s * 0.012))
        ctx.addPath(bezel)
        ctx.strokePath()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let isSafe = (edition == "safe")
if mode == "macos-iconset" {
    for sz in [16, 32, 64, 128, 256, 512, 1024] {
        let data = renderIconPng(size: sz, safeEdition: isSafe)
        try! data.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(sz)x\(sz).png"))
    }
} else {
    try! renderIconPng(size: 120, safeEdition: isSafe).write(to: URL(fileURLWithPath: "\(outDir)/AppIcon60x60@2x.png"))
    try! renderIconPng(size: 180, safeEdition: isSafe).write(to: URL(fileURLWithPath: "\(outDir)/AppIcon60x60@3x.png"))
    try! renderIconPng(size: 1024, safeEdition: isSafe).write(to: URL(fileURLWithPath: "\(outDir)/AppIcon1024x1024.png"))
}
