import AppKit

// Preserve the familiar mark inside a bright tile, with a label legible at Dock sizes.
guard CommandLine.arguments.count == 3,
      let source = NSImage(contentsOfFile: CommandLine.arguments[1]),
      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fatalError("Expected a source icon and output PNG path")
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
let amber = NSColor(srgbRed: 1, green: 0.71, blue: 0.12, alpha: 1)
amber.setFill()
NSBezierPath(roundedRect: NSRect(x: 66, y: 66, width: 892, height: 892), xRadius: 204, yRadius: 204).fill()
source.draw(in: NSRect(x: 119, y: 167, width: 786, height: 786))
let badge = NSRect(x: 218, y: 68, width: 588, height: 223)
amber.setFill()
NSBezierPath(roundedRect: badge, xRadius: 60, yRadius: 60).fill()
let label = NSAttributedString(string: "DEV", attributes: [
    .font: NSFont.systemFont(ofSize: 190, weight: .black),
    .foregroundColor: NSColor(srgbRed: 0.06, green: 0.08, blue: 0.14, alpha: 1)
])
let size = label.size()
label.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Could not encode Dev icon")
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
