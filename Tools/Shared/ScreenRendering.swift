import AppKit
import CoreGraphics

// Rendering of crisp synthetic "screens": themed, syntax highlighted text.
struct Theme {
    var name: String
    var background: NSColor
    var text: NSColor
    var keyword: NSColor
    var string: NSColor
    var comment: NSColor
    var number: NSColor
}

let darkTheme = Theme(
    name: "dark",
    background: NSColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1),
    text: NSColor(srgbRed: 0.83, green: 0.83, blue: 0.83, alpha: 1),
    keyword: NSColor(srgbRed: 0.34, green: 0.61, blue: 0.84, alpha: 1),
    string: NSColor(srgbRed: 0.81, green: 0.57, blue: 0.47, alpha: 1),
    comment: NSColor(srgbRed: 0.42, green: 0.60, blue: 0.33, alpha: 1),
    number: NSColor(srgbRed: 0.71, green: 0.81, blue: 0.66, alpha: 1)
)

let lightTheme = Theme(
    name: "light",
    background: .white,
    text: NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1),
    keyword: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.8, alpha: 1),
    string: NSColor(srgbRed: 0.64, green: 0.08, blue: 0.08, alpha: 1),
    comment: NSColor(srgbRed: 0.0, green: 0.5, blue: 0.0, alpha: 1),
    number: NSColor(srgbRed: 0.6, green: 0.3, blue: 0.0, alpha: 1)
)

func highlighted(_ code: String, theme: Theme, font: NSFont) -> NSAttributedString {
    let result = NSMutableAttributedString(string: code, attributes: [
        .font: font, .foregroundColor: theme.text,
    ])
    let full = NSRange(location: 0, length: (code as NSString).length)
    let rules: [(String, NSColor)] = [
        (#"\b(import|class|private|val|var|fun|return|if|suspend|throw|null|require)\b"#, theme.keyword),
        (#"\b\d+\b"#, theme.number),
        (#""[^"\n]*""#, theme.string),
        (#"//[^\n]*"#, theme.comment),
    ]
    for (pattern, color) in rules {
        let regex = try! NSRegularExpression(pattern: pattern)
        for match in regex.matches(in: code, range: full) {
            result.addAttribute(.foregroundColor, value: color, range: match.range)
        }
    }
    return result
}

func render(_ text: NSAttributedString, background: NSColor, size: CGSize) -> CGImage {
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(background.cgColor)
    context.fill(CGRect(origin: .zero, size: size))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    text.draw(with: CGRect(x: 40, y: 40, width: size.width - 80, height: size.height - 80),
              options: [.usesLineFragmentOrigin])
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()!
}
