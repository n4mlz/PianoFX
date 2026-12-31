import AppKit

let folder = URL(fileURLWithPath: ".build/PianoFX.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let night = NSColor(srgbRed: 0.035, green: 0.045, blue: 0.1, alpha: 1)
let ice = NSColor(srgbRed: 0.38, green: 0.94, blue: 1, alpha: 1)
let lilac = NSColor(srgbRed: 0.72, green: 0.41, blue: 1, alpha: 1)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
            bitsPerPixel: 32)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
        func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ r: CGFloat) -> NSBezierPath {
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
        }
        let background = rect(100, 100, 824, 824, 187)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -10), blur: 25, color: NSColor.black.withAlphaComponent(0.3).cgColor)
        night.setFill()
        background.fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        NSGradient(starting: night, ending: NSColor(srgbRed: 0.16, green: 0.13, blue: 0.34, alpha: 1))!.draw(
            in: background, angle: 75)
        NSColor.white.withAlphaComponent(0.18).setStroke()
        background.lineWidth = 4
        background.stroke()
        for (i, h) in [261, 432, 339, 548, 370].enumerated() {
            let x = 218 + i * 120
            let bar = rect(x, 237, 108, h, 28)
            let tint = ice.blended(withFraction: CGFloat(i) / 4, of: lilac)!
            ctx.setShadow(offset: .zero, blur: 50, color: tint.withAlphaComponent(0.6).cgColor)
            tint.setFill()
            bar.fill()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            NSGradient(starting: NSColor.white, ending: tint)!.draw(in: bar, angle: 90)
        }
        night.setFill()
        for (i, h) in [(1, 243), (2, 333), (4, 370)] {
            rect(176 + i * 120, 397, 72, h, 22).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try rep.representation(using: .png, properties: [:])!.write(
            to: folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
    }
}
