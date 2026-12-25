// Draws the DMG window's background: swift scripts/dmg/background.swift, then make-layout.py.
// Light on purpose: over a picture Finder writes the icon names in black, in dark mode too.
import AppKit

let size = NSSize(width: 660, height: 400)
let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func draw(scale: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 660 * scale, pixelsHigh: 400 * scale, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!.retagging(with: .sRGB)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // From the bottom up: the site's sky, clear at the top and white by the icon names.
    NSGradient(
        colors: [rgb(0xFFFFFF), rgb(0xF4F8FF), rgb(0xC6D9FF), rgb(0x7FABFF)],
        atLocations: [0, 0.30, 0.62, 1], colorSpace: .sRGB
    )!.draw(in: NSRect(origin: .zero, size: size), angle: 90)

    // The arrow, level with the icons' middle.
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 296, y: 220)); arrow.line(to: NSPoint(x: 364, y: 220))
    arrow.move(to: NSPoint(x: 342, y: 242)); arrow.line(to: NSPoint(x: 364, y: 220)); arrow.line(to: NSPoint(x: 342, y: 198))
    arrow.lineWidth = 7
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    rgb(0x4D8CFF).setStroke()
    arrow.stroke()

    let text = NSAttributedString(string: "Drag Yuri to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: rgb(0x4D586C),
    ])
    text.draw(at: NSPoint(x: (size.width - text.size().width) / 2, y: 22))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// One TIFF with both sizes: Finder picks the sharp one on Retina.
try NSBitmapImageRep.representationOfImageReps(in: [draw(scale: 1), draw(scale: 2)], using: .tiff, properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue])!
    .write(to: folder.appendingPathComponent("background.tiff"))
