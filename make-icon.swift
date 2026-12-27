// Draws the app icon: two windows, the front one with arrows either side.
import AppKit

let side = 1024.0
let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1),
               ending: NSColor(red: 0.16, green: 0.18, blue: 0.55, alpha: 1))!.draw(in: tile, angle: -90)

    func window(_ frame: NSRect, _ alpha: Double) {
        NSColor(white: 1, alpha: alpha).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 44, yRadius: 44).fill()
    }
    window(NSRect(x: 330, y: 470, width: 440, height: 300), 0.35)
    window(NSRect(x: 250, y: 270, width: 524, height: 360), 1)

    NSColor(red: 0.24, green: 0.28, blue: 0.75, alpha: 1).setStroke()
    for (tip, direction) in [(340.0, 1.0), (684.0, -1.0)] {
        let arrow = NSBezierPath()
        arrow.lineWidth = 40
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        arrow.move(to: NSPoint(x: tip + 60 * direction, y: 520))
        arrow.line(to: NSPoint(x: tip, y: 450))
        arrow.line(to: NSPoint(x: tip + 60 * direction, y: 380))
        arrow.move(to: NSPoint(x: tip, y: 450))
        arrow.line(to: NSPoint(x: tip + 125 * direction, y: 450))
        arrow.stroke()
    }
    return true
}
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
