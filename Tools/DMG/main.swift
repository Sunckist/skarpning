// dmg-background: draws the background of the disk image window: an arrow
// from the app to the Applications folder with a short instruction.
//
// Usage: dmg-background FILE.png WIDTH HEIGHT

import AppKit

let arguments = CommandLine.arguments
let url = URL(fileURLWithPath: arguments[1])
let width = Int(arguments[2])!, height = Int(arguments[3])!

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
// Drawn at 2x for Retina displays; Finder shows it at width x height points.
rep.size = CGSize(width: width, height: height)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let bounds = CGRect(x: 0, y: 0, width: width, height: height)
NSGradient(starting: NSColor(white: 0.98, alpha: 1), ending: NSColor(white: 0.9, alpha: 1))!
    .draw(in: bounds, angle: -90)

// The arrow between the two icons (at y = height - 190 in Finder's top-down
// coordinates, see package.sh).
let y = CGFloat(height) - 190
let arrow = NSBezierPath()
arrow.move(to: CGPoint(x: 245, y: y))
arrow.line(to: CGPoint(x: 345, y: y))
arrow.lineWidth = 6
arrow.lineCapStyle = .round
NSColor(white: 0.55, alpha: 1).setStroke()
arrow.stroke()
let head = NSBezierPath()
head.move(to: CGPoint(x: 330, y: y + 16))
head.line(to: CGPoint(x: 352, y: y))
head.line(to: CGPoint(x: 330, y: y - 16))
head.lineWidth = 6
head.lineCapStyle = .round
head.lineJoinStyle = .round
head.stroke()

let text = NSAttributedString(string: "Drag Skärpning! to Applications", attributes: [
    .font: NSFont.systemFont(ofSize: 15, weight: .medium),
    .foregroundColor: NSColor(white: 0.4, alpha: 1),
])
let size = text.size()
text.draw(at: CGPoint(x: (CGFloat(width) - size.width) / 2, y: 48))

NSGraphicsContext.restoreGraphicsState()
try rep.representation(using: .png, properties: [:])!.write(to: url)
