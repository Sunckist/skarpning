// make-icon: writes the app icon (Sources/App/AppIcon.swift) as an .icns
// file, without iconutil: the format is a header followed by PNG images
// tagged with their size.
//
// Usage: make-icon FILE.icns

import AppKit

func png(pixels: Int) -> Data {
    let image = AppIcon.applicationIcon(side: CGFloat(pixels))
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = CGSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func bigEndian(_ value: Int) -> Data {
    withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
}

// Icon types holding PNG data, by pixel size.
let types: [(String, Int)] = [("ic11", 32), ("ic12", 64), ("ic07", 128), ("ic13", 256), ("ic08", 256),
                              ("ic14", 512), ("ic09", 512), ("ic10", 1024)]
var body = Data()
for (type, pixels) in types {
    let data = png(pixels: pixels)
    body.append(type.data(using: .ascii)!)
    body.append(bigEndian(8 + data.count))
    body.append(data)
}
var file = "icns".data(using: .ascii)!
file.append(bigEndian(8 + body.count))
file.append(body)
try file.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
