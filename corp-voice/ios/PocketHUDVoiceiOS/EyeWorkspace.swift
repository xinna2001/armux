import CoreGraphics
import CoreImage
import CoreText
import Foundation

// Record the controls drawn on the external display, never the phone view or
// transient toast, permission prompt, transcript, pairing data or record timer.
final class EyeWorkspace {
    struct Key {
        let frame: CGRect   // UIKit-normalized
        let legend: String
        let accent: Bool
    }
    private struct Keyboard {
        let bottom: Bool
        let shifted: Bool
        let bitmap: CIImage
        let keys: [Key]
    }
    private var keyboard: Keyboard?
    private static let canvas = EyeComposition.extent
    private static let arrow = makePointer(drag:false)
    private static let dot = makePointer(drag:true)

    private static func context(width:Int,height:Int) -> CGContext? {
        CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
            space:EyeComposition.colorSpace,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    private static func makePointer(drag:Bool) -> CIImage? {
        guard let c = context(width:40,height:44) else { return nil }
        c.setShadow(offset:CGSize(width:0,height:-1),blur:2)
        c.setLineJoin(.round)
        c.setLineWidth(2)
        if drag {
            c.setFillColor(red:0.1,green:0.92,blue:0.73,alpha:1)
            c.setStrokeColor(gray:1,alpha:1)
            c.addEllipse(in:CGRect(x:10,y:12,width:20,height:20))
        } else {
            c.setStrokeColor(gray:0.06,alpha:0.95)
            c.setFillColor(gray:1,alpha:1)
            c.addLines(between:[CGPoint(x:4,y:40),CGPoint(x:4,y:10),CGPoint(x:12,y:18),
                CGPoint(x:18,y:5),CGPoint(x:24,y:8),CGPoint(x:18,y:21),CGPoint(x:30,y:21)])
            c.closePath()
        }
        c.drawPath(using:.fillStroke)
        return c.makeImage().map { CIImage(cgImage:$0) }
    }
    private static func toPixels(_ r:CGRect) -> CGRect {
        CGRect(x:r.minX*canvas.width,y:(1-r.maxY)*canvas.height,width:r.width*canvas.width,height:r.height*canvas.height)
    }
    private static func drawKeyboard(_ keys:[Key]) -> CIImage? {
        guard !keys.isEmpty, let c = context(width:Int(canvas.width),height:Int(canvas.height)) else { return nil }
        let panel = keys.reduce(CGRect.null) { $0.union(toPixels($1.frame)) }.insetBy(dx:-7,dy:-7)
        c.setFillColor(red:0.025,green:0.045,blue:0.065,alpha:0.82)
        c.addPath(CGPath(roundedRect:panel,cornerWidth:15,cornerHeight:15,transform:nil))
        c.fillPath()
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString,22,nil)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        for key in keys {
            let r = toPixels(key.frame).insetBy(dx:2,dy:2)
            c.setFillColor(red:0.10,green:key.accent ? 0.28 : 0.15,blue:0.20,alpha:1)
            c.addPath(CGPath(roundedRect:r,cornerWidth:8,cornerHeight:8,transform:nil))
            c.fillPath()
            let color = key.accent ? CGColor(red:0.49,green:1,blue:0.82,alpha:1) : CGColor(gray:0.97,alpha:1)
            let attr = NSAttributedString(string:key.legend,attributes:[fontKey:font,colorKey:color])
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line,[.useGlyphPathBounds])
            c.textPosition = CGPoint(x:r.midX-bounds.midX,y:r.midY-bounds.midY)
            CTLineDraw(line,c)
        }
        return c.makeImage().map { CIImage(cgImage:$0) }
    }

    func render(_ source: CIImage, cursor: CGPoint, touching: Bool, keyboardVisible:Bool,
                bottom:Bool, shifted:Bool, screen:CGRect, keys:() -> [Key]) -> CIImage {
        let area = Self.canvas
        var frame = source
        if keyboardVisible {
            let target = Self.toPixels(screen)
            let zoom = min(target.width/source.extent.width,target.height/source.extent.height)
            let scaled = source.transformed(by:CGAffineTransform(a:zoom,b:0,c:0,d:zoom,
                tx:target.midX-source.extent.midX*zoom, ty:target.midY-source.extent.midY*zoom))
            // Keep the space beside the reduced desktop see-through on the recording.
            let backing = CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0)).cropped(to:area)
            frame = scaled.composited(over:backing)
            if keyboard?.bottom != bottom || keyboard?.shifted != shifted {
                let layout = keys()
                keyboard = Self.drawKeyboard(layout).map { Keyboard(bottom:bottom,shifted:shifted,bitmap:$0,keys:layout) }
            }
            if let keyboard {
                frame = keyboard.bitmap.composited(over:frame)
                if let key = keyboard.keys.first(where: { $0.frame.contains(cursor) }) {
                    let highlight = CIImage(color:CIColor(red:0.25,green:0.94,blue:0.83,alpha:0.30))
                        .cropped(to:Self.toPixels(key.frame).insetBy(dx:2,dy:2))
                    frame = highlight.composited(over:frame)
                }
            }
        } else {
            keyboard = nil
        }
        guard let cursorArt = touching ? Self.dot : Self.arrow else { return frame }
        let r = frame.extent
        let scale = max(r.width/area.width,0.5)
        let x = r.minX + cursor.x*r.width - (touching ? 20 : 4)*scale
        let y = r.maxY - cursor.y*r.height - (touching ? 22 : 40)*scale
        return cursorArt.transformed(by:CGAffineTransform(a:scale,b:0,c:0,d:scale,tx:x,ty:y))
            .composited(over:frame).cropped(to:r)
    }
}
