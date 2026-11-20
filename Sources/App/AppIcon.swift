import AppKit

/// The app's symbol: a window with a magnifying glass over its lower right
/// corner, drawn from SF Symbols.
enum AppIcon {
    /// The symbol in `color`, `pointSize` high.
    static func symbol(pointSize: CGFloat, color: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let window = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        let glass = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize * 0.85, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))) ?? NSImage()
        // The glass mostly over the window, sticking out a little at the
        // lower right.
        let size = CGSize(width: window.size.width + glass.size.width * 0.25,
                          height: window.size.height + glass.size.height * 0.25)
        return NSImage(size: size, flipped: false) { _ in
            window.draw(in: CGRect(x: 0, y: size.height - window.size.height,
                                   width: window.size.width, height: window.size.height))
            let glassRect = CGRect(x: size.width - glass.size.width, y: 0,
                                   width: glass.size.width, height: glass.size.height)
            // Clear the window's lines under the lens (the upper left of the
            // symbol) so that the glass stands out.
            if let context = NSGraphicsContext.current?.cgContext {
                let lens = CGRect(x: glassRect.minX, y: glassRect.minY + glassRect.height * 0.25,
                                  width: glassRect.width * 0.75, height: glassRect.height * 0.75)
                context.setBlendMode(.clear)
                context.fillEllipse(in: lens)
                context.setBlendMode(.normal)
            }
            glass.draw(in: glassRect)
            return true
        }
    }

    /// The Dock icon: the symbol in white on a rounded square in the accent
    /// color.
    static func applicationIcon(side: CGFloat = 512) -> NSImage {
        let unit = side / 512
        let symbol = symbol(pointSize: 230 * unit, color: .white)
        return NSImage(size: CGSize(width: side, height: side), flipped: false) { _ in
            let square = CGRect(x: 50 * unit, y: 50 * unit, width: side - 100 * unit, height: side - 100 * unit)
            let shape = NSBezierPath(roundedRect: square, xRadius: 90 * unit, yRadius: 90 * unit)
            let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
            NSGradient(starting: accent.blended(withFraction: 0.25, of: .white) ?? accent,
                       ending: accent.blended(withFraction: 0.2, of: .black) ?? accent)?
                .draw(in: shape, angle: -90)
            symbol.draw(in: CGRect(x: (side - symbol.size.width) / 2, y: (side - symbol.size.height) / 2,
                                   width: symbol.size.width, height: symbol.size.height))
            return true
        }
    }
}
