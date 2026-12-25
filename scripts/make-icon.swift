// Draws the app icon into an .iconset PNG set. Run via scripts/make-icon.sh.
import AppKit
import CoreGraphics
import Foundation

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/SecondScreen.iconset"
try? FileManager.default.removeItem(atPath: outDir)
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func drawIcon(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: pixelSize, height: pixelSize)

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.scaleBy(x: CGFloat(pixelSize) / 1024.0, y: CGFloat(pixelSize) / 1024.0)
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    let space = CGColorSpaceCreateDeviceRGB()
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bgPath = CGPath(roundedRect: rect, cornerWidth: 186, cornerHeight: 186, transform: nil)

    // Soft drop shadow under the tile.
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: CGColor(colorSpace: space, components: [0, 0, 0, 0.45])!)
    cg.addPath(bgPath)
    cg.setFillColor(CGColor(colorSpace: space, components: [0.05, 0.09, 0.17, 1])!)
    cg.fillPath()
    cg.restoreGState()

    // Tile gradient.
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()
    let colors = [
        CGColor(colorSpace: space, components: [0.13, 0.24, 0.44, 1])!,
        CGColor(colorSpace: space, components: [0.04, 0.07, 0.14, 1])!,
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
        cg.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    }
    // Subtle top sheen.
    let sheen = [
        CGColor(colorSpace: space, components: [1, 1, 1, 0.16])!,
        CGColor(colorSpace: space, components: [1, 1, 1, 0.0])!,
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: space, colors: sheen, locations: [0, 1]) {
        cg.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 900), end: CGPoint(x: 512, y: 500), options: [])
    }
    cg.restoreGState()

    // Back display (slightly up and left), light blue.
    let back = CGRect(x: 236, y: 474, width: 322, height: 222)
    let backPath = CGPath(roundedRect: back, cornerWidth: 30, cornerHeight: 30, transform: nil)
    cg.addPath(backPath)
    cg.setFillColor(CGColor(colorSpace: space, components: [0.42, 0.68, 1.0, 0.18])!)
    cg.fillPath()
    cg.addPath(backPath)
    cg.setStrokeColor(CGColor(colorSpace: space, components: [0.55, 0.78, 1.0, 0.95])!)
    cg.setLineWidth(26)
    cg.setLineJoin(.round)
    cg.strokePath()

    // Front display, white, lower right.
    let front = CGRect(x: 398, y: 330, width: 406, height: 280)
    let frontPath = CGPath(roundedRect: front, cornerWidth: 34, cornerHeight: 34, transform: nil)
    cg.addPath(frontPath)
    cg.setFillColor(CGColor(colorSpace: space, components: [0.04, 0.07, 0.13, 0.96])!)
    cg.fillPath()
    cg.addPath(frontPath)
    cg.setStrokeColor(CGColor(colorSpace: space, components: [0.97, 0.98, 1.0, 1.0])!)
    cg.setLineWidth(30)
    cg.setLineJoin(.round)
    cg.strokePath()

    // Stand behind the front display's bottom edge.
    let neck = CGRect(x: 560, y: 272, width: 82, height: 66)
    cg.addPath(CGPath(roundedRect: neck, cornerWidth: 16, cornerHeight: 16, transform: nil))
    cg.setFillColor(CGColor(colorSpace: space, components: [0.97, 0.98, 1.0, 1.0])!)
    cg.fillPath()
    let base = CGRect(x: 464, y: 238, width: 274, height: 36)
    cg.addPath(CGPath(roundedRect: base, cornerWidth: 18, cornerHeight: 18, transform: nil))
    cg.setFillColor(CGColor(colorSpace: space, components: [0.97, 0.98, 1.0, 1.0])!)
    cg.fillPath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, size) in entries {
    guard let data = drawIcon(pixelSize: size) else {
        fputs("failed to draw \(name)\n", stderr)
        exit(1)
    }
    try data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
}
print("wrote iconset to \(outDir)")
