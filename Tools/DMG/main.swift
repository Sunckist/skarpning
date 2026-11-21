// dmg-background: draws the background of the disk image window: an arrow
// from the app to the Applications folder with a short instruction.
//
// Usage: dmg-background FILE.png WIDTH HEIGHT
//
// Writes FILE.png at WIDTH x HEIGHT pixels and FILE@2x.png at twice that,
// which dmgbuild combines into one image for regular and Retina displays.

import AppKit

let arguments = CommandLine.arguments
let url = URL(fileURLWithPath: arguments[1])
let width = Int(arguments[2])!, height = Int(arguments[3])!

func draw() {
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    NSGradient(starting: NSColor(white: 0.98, alpha: 1), ending: NSColor(white: 0.9, alpha: 1))!
        .draw(in: bounds, angle: -90)

    // The arrow between the two icons, which Tools/DMG/settings.py places at
    // y = 190 from the top.
    let y = CGFloat(height) - 190
    NSColor(white: 0.55, alpha: 1).setStroke()
    for points in [[CGPoint(x: 245, y: y), CGPoint(x: 345, y: y)],
                   [CGPoint(x: 330, y: y + 16), CGPoint(x: 352, y: y), CGPoint(x: 330, y: y - 16)]] {
        let path = NSBezierPath()
        path.move(to: points[0])
        points.dropFirst().forEach { path.line(to: $0) }
        path.lineWidth = 6
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    let text = NSAttributedString(string: "Drag Skärpning! to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium),
        .foregroundColor: NSColor(white: 0.4, alpha: 1),
    ])
    text.draw(at: CGPoint(x: (CGFloat(width) - text.size().width) / 2, y: 48))
}

for scale in [1, 2] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = CGSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    let name = url.deletingPathExtension().lastPathComponent + (scale == 1 ? ".png" : "@2x.png")
    try rep.representation(using: .png, properties: [:])!.write(to: url.deletingLastPathComponent().appendingPathComponent(name))
}
