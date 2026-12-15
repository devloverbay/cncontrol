// Renders the DoubaoCall app icon (1024x1024 PNG).
// Usage: swift tools/make_icon.swift <output.png>
import AppKit
import Foundation

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let size: CGFloat = 1024

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                 pixelsWide: Int(size),
                                 pixelsHigh: Int(size),
                                 bitsPerSample: 8,
                                 samplesPerPixel: 4,
                                 hasAlpha: true,
                                 isPlanar: false,
                                 colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0,
                                 bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("cannot create bitmap context")
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high

// ---- rounded dark background ----
let bgRect = NSRect(x: 28, y: 28, width: size - 56, height: size - 56)
let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 230, yRadius: 230)
let bgGradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.17, alpha: 1),
    NSColor(calibratedRed: 0.10, green: 0.08, blue: 0.30, alpha: 1),
    NSColor(calibratedRed: 0.20, green: 0.08, blue: 0.40, alpha: 1),
])!
bgGradient.draw(in: bgPath, angle: -55)

// soft ambient glows
for (center, radius, color) in [
    (NSPoint(x: 760, y: 800), CGFloat(360), NSColor(calibratedRed: 0.35, green: 0.65, blue: 1.0, alpha: 0.22)),
    (NSPoint(x: 280, y: 240), CGFloat(380), NSColor(calibratedRed: 0.75, green: 0.30, blue: 1.0, alpha: 0.20)),
] {
    let glow = NSGradient(starting: color, ending: color.withAlphaComponent(0))!
    let rect = NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    glow.draw(in: NSBezierPath(ovalIn: rect), relativeCenterPosition: .zero)
}

// subtle rim on background tile
NSColor(calibratedWhite: 1, alpha: 0.12).setStroke()
bgPath.lineWidth = 6
bgPath.stroke()

// ---- glowing orb ----
let orbInset: CGFloat = 212
let orbRect = NSRect(x: orbInset, y: orbInset, width: size - orbInset * 2, height: size - orbInset * 2)
let orbPath = NSBezierPath(ovalIn: orbRect)

NSGraphicsContext.saveGraphicsState()
let orbShadow = NSShadow()
orbShadow.shadowBlurRadius = 80
orbShadow.shadowOffset = NSSize(width: 0, height: -26)
orbShadow.shadowColor = NSColor(calibratedRed: 0.35, green: 0.45, blue: 1.0, alpha: 0.65)
orbShadow.set()
NSColor(calibratedRed: 0.30, green: 0.46, blue: 1.0, alpha: 1).setFill()
orbPath.fill()
NSGraphicsContext.restoreGraphicsState()

let orbGradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.44, green: 0.94, blue: 1.0, alpha: 1),
    NSColor(calibratedRed: 0.28, green: 0.55, blue: 1.0, alpha: 1),
    NSColor(calibratedRed: 0.47, green: 0.29, blue: 0.96, alpha: 1),
    NSColor(calibratedRed: 0.88, green: 0.27, blue: 0.86, alpha: 1),
])!
orbGradient.draw(in: orbPath, angle: -55)

// glossy top highlight
NSGraphicsContext.saveGraphicsState()
orbPath.addClip()
let glossRect = NSRect(x: orbRect.minX + 56, y: orbRect.minY + 320, width: orbRect.width - 112, height: 250)
let gloss = NSGradient(starting: NSColor(calibratedWhite: 1, alpha: 0.45),
                       ending: NSColor(calibratedWhite: 1, alpha: 0.0))!
gloss.draw(in: NSBezierPath(ovalIn: glossRect), angle: 90)
NSGraphicsContext.restoreGraphicsState()

// inner rim
let rim = NSBezierPath(ovalIn: orbRect.insetBy(dx: 5, dy: 5))
NSColor(calibratedWhite: 1, alpha: 0.36).setStroke()
rim.lineWidth = 7
rim.stroke()

// glyph 豆
let baseFont = NSFont.systemFont(ofSize: 310, weight: .bold)
let roundedFont: NSFont
if let desc = baseFont.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: desc, size: 310) {
    roundedFont = f
} else {
    roundedFont = baseFont
}
let attrs: [NSAttributedString.Key: Any] = [
    .font: roundedFont,
    .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.98),
]
let glyph = "豆" as NSString
let glyphSize = glyph.size(withAttributes: attrs)
glyph.draw(at: NSPoint(x: orbRect.midX - glyphSize.width / 2,
                       y: orbRect.midY - glyphSize.height / 2 - 8),
           withAttributes: attrs)

// live status dot
let dotCenter = NSPoint(x: orbRect.maxX - 92, y: orbRect.minY + 86)
let dotRect = NSRect(x: dotCenter.x - 54, y: dotCenter.y - 54, width: 108, height: 108)
NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.16, alpha: 0.95).setFill()
NSBezierPath(ovalIn: dotRect.insetBy(dx: -14, dy: -14)).fill()
NSColor(calibratedWhite: 1, alpha: 0.95).setFill()
NSBezierPath(ovalIn: dotRect.insetBy(dx: -10, dy: -10)).fill()
NSColor(calibratedRed: 0.20, green: 0.90, blue: 0.48, alpha: 1).setFill()
NSBezierPath(ovalIn: dotRect).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("cannot encode png")
}
try png.write(to: URL(fileURLWithPath: outputPath))
print("wrote \(outputPath)")
