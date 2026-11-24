import AppKit
import CoreText

/// Colors of one generated screen.
struct Palette {
    var isDark: Bool
    var background: CGColor
    var panel: CGColor
    var sidebar: CGColor
    var sidebarText: CGColor
    var text: CGColor
    var dim: CGColor
    var accent: CGColor
    var highlight: CGColor
    var syntax: [TokenRole: CGColor]
    /// Italic or bold per token role, like editor themes do.
    var styles: [TokenRole: CTFontSymbolicTraits]
    /// Background of highlighted words (other usages, search results).
    var wordHighlight: CGColor

    func color(_ role: TokenRole) -> CGColor { syntax[role] ?? text }
}

/// Composes random screens: an IDE, a chat, a document or a terminal, with
/// varied fonts, sizes and colors.
struct ScreenGenerator {
    enum Layout: String, CaseIterable {
        case ide, chat, document, terminal
    }

    var random: SeededRandom
    var text: TextGenerator

    private var context: CGContext!
    private var size = CGSize.zero
    private var palette: Palette!
    /// Scale of the rendering relative to the window (the sender's screen
    /// can have more pixels than the window shows).
    private var renderScale: CGFloat = 1

    init(seed: UInt64) {
        random = SeededRandom(seed: seed)
        text = TextGenerator(random: SeededRandom(seed: seed ^ 0x5EED))
    }

    static let monoFonts = ["SystemMono", "JetBrainsMono-Regular", "JetBrainsMono-Regular", "Menlo-Regular",
                            "Monaco", "FiraCode-Regular", "PTMono-Regular", "CourierNewPSMT", "AndaleMono"]
    static let proseFonts = ["System", "System", "Lato-Regular", "Lato-Regular", "Inter", "HelveticaNeue",
                             "ArialMT", "Verdana", "Georgia", "Avenir-Book", "Tahoma", "TrebuchetMS"]

    // MARK: - Icons

    /// SF Symbols like the icons in IDE trees, toolbars and menu bars.
    static let symbolNames = [
        "folder", "folder.fill", "doc", "doc.text", "doc.plaintext", "chevron.right", "chevron.down", "play.fill",
        "ladybug", "hammer", "gearshape", "magnifyingglass", "bell", "terminal", "cube", "bolt", "star", "plus",
        "xmark", "ellipsis", "arrow.clockwise", "square.and.arrow.up", "info.circle", "person.crop.circle", "wifi",
        "battery.75", "sidebar.left", "line.3.horizontal", "checkmark", "exclamationmark.triangle", "bookmark",
        "clock", "trash", "pencil", "link", "lock", "globe", "list.bullet", "square.grid.2x2", "c.circle",
        "k.circle", "j.circle", "curlybraces", "chevron.left.forwardslash.chevron.right", "applelogo",
        "circle.fill", "arrow.triangle.branch", "shippingbox", "server.rack", "mic.slash", "video", "hand.raised",
    ]
    /// Each symbol as a white-on-black grayscale mask, 64 pixels high.
    private(set) static var symbolMasks: [String: CGImage] = [:]

    /// Renders the symbol masks. Call once, on the main thread, before
    /// generating screens.
    static func prepareSymbols() {
        for name in symbolNames {
            guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
                  let image = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 48, weight: .regular))
            else { continue }
            let height = 64
            let width = max(1, Int((CGFloat(height) * image.size.width / max(1, image.size.height)).rounded()))
            // Symbols only draw into RGB contexts; the alpha channel is the mask.
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = context.data?.assumingMemoryBound(to: UInt8.self)
            else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            var alpha = [UInt8](repeating: 0, count: width * height)
            for index in alpha.indices { alpha[index] = pixels[index * 4 + 3] }
            guard let provider = CGDataProvider(data: Data(alpha) as CFData),
                  let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                     bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { continue }
            symbolMasks[name] = mask
        }
    }

    /// Registers the fonts in `directory` (e.g. downloaded open source fonts)
    /// for this process.
    static func registerFonts(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["ttf", "otf"].contains(file.pathExtension.lowercased()) {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }

    /// Renders a screen of `size` window pixels at `renderScale` times that
    /// size. Returns the image and the layout used.
    mutating func make(size windowSize: CGSize, renderScale: CGFloat) -> (CGImage, Layout) {
        self.renderScale = renderScale
        size = CGSize(width: (windowSize.width * renderScale).rounded(), height: (windowSize.height * renderScale).rounded())
        context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Top left origin, like screen coordinates.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setShouldSmoothFonts(random.chance(0.3))
        context.setShouldAntialias(true)

        palette = makePalette(dark: random.chance(0.55))
        fill(CGRect(origin: .zero, size: size), palette.background)

        let layout = random.pick([Layout.ide, .ide, .ide, .chat, .chat, .document, .document, .terminal])
        switch layout {
        case .ide: drawIDE()
        case .chat: drawChat()
        case .document: drawDocument()
        case .terminal: drawTerminal(in: CGRect(origin: .zero, size: size))
        }
        // A shared full screen shows the macOS menu bar.
        if random.chance(0.25) { drawMenuBar() }
        // The sharer's mouse pointer.
        for _ in 0..<(random.chance(0.35) ? Int.random(in: 1...2, using: &random) : 0) { drawPointer() }
        return (context.makeImage()!, layout)
    }

    // MARK: - Layouts

    private mutating func drawIDE() {
        var area = CGRect(origin: .zero, size: size)
        let uiFont = proseFont(size: px(random.logUniform(9...15)))

        // Title and tab bar.
        if random.chance(0.8) {
            let barHeight = lineHeight(uiFont) * CGFloat(Double.random(in: 1.6...2.2, using: &random))
            let bar = CGRect(x: 0, y: 0, width: size.width, height: barHeight)
            fill(bar, palette.panel)
            var x = px(12)
            if random.chance(0.5) {
                // Window buttons.
                for color in [CGColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1),
                              CGColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                              CGColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)] {
                    fill(CGRect(x: x, y: bar.midY - px(6), width: px(12), height: px(12)), color, radius: px(6))
                    x += px(20)
                }
                x += px(10)
            }
            let tabIcons = random.chance(0.6)
            let iconSize = CTFontGetSize(uiFont) * 0.95
            for index in 0..<Int.random(in: 1...6, using: &random) {
                let label = text.camel(2).capitalized + "." + random.pick(["kt", "swift", "ts", "py", "java", "yaml", "md"])
                let iconWidth = tabIcons ? iconSize + px(6) : 0
                let width = textWidth(label, uiFont) + iconWidth + px(28)
                if index == 0 { fill(CGRect(x: x - px(8), y: 0, width: width, height: barHeight), palette.background) }
                if tabIcons {
                    drawSymbol(random.pick(["c.circle", "k.circle", "j.circle", "doc.text", "curlybraces", "doc"]),
                               in: CGRect(x: x, y: bar.midY - iconSize / 2, width: iconSize, height: iconSize),
                               color: random.pick(Array(palette.syntax.values)))
                }
                drawString(label, font: uiFont, color: index == 0 ? palette.text : palette.dim,
                           at: CGPoint(x: x + iconWidth, y: baseline(in: bar, font: uiFont)))
                x += width
            }
            // Toolbar icons on the right.
            var right = size.width - px(14)
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let name = random.pick(["play.fill", "ladybug", "hammer", "gearshape", "magnifyingglass", "bell",
                                        "ellipsis", "arrow.clockwise", "sidebar.left", "checkmark"])
                right -= iconSize * 1.2 + px(10)
                drawSymbol(name, in: CGRect(x: right, y: bar.midY - iconSize * 0.6, width: iconSize * 1.2, height: iconSize * 1.2),
                           color: name == "play.fill" ? CGColor(srgbRed: 0.3, green: 0.75, blue: 0.35, alpha: 1) : palette.dim)
            }
            area = area.divided(atDistance: barHeight, from: .minYEdge).remainder
        }
        // Status bar.
        if random.chance(0.5) {
            let height = lineHeight(uiFont) * 1.4
            let bar = CGRect(x: 0, y: size.height - height, width: size.width, height: height)
            fill(bar, random.chance(0.3) ? palette.accent : palette.panel)
            drawString(text.sentence(words: 4).dropLast() + "   UTF-8   LF   \(Int.random(in: 1...400, using: &random)):\(Int.random(in: 1...80, using: &random))",
                       font: uiFont, color: palette.dim, at: CGPoint(x: px(10), y: baseline(in: bar, font: uiFont)))
            area = area.divided(atDistance: height, from: .maxYEdge).remainder
        }
        // Project tree.
        if random.chance(0.6) {
            let width = size.width * CGFloat(Double.random(in: 0.15...0.28, using: &random))
            let sidebar = CGRect(x: area.minX, y: area.minY, width: width, height: area.height)
            fill(sidebar, palette.sidebar)
            drawTree(in: sidebar.insetBy(dx: px(8), dy: px(8)), font: uiFont)
            area = area.divided(atDistance: width, from: .minXEdge).remainder
            line(from: CGPoint(x: area.minX, y: area.minY), to: CGPoint(x: area.minX, y: area.maxY), palette.dim, alpha: 0.3)
        }
        // Terminal below the editor.
        if random.chance(0.3) {
            let height = area.height * CGFloat(Double.random(in: 0.25...0.45, using: &random))
            let terminal = CGRect(x: area.minX, y: area.maxY - height, width: area.width, height: height)
            fill(terminal, palette.panel)
            line(from: CGPoint(x: terminal.minX, y: terminal.minY), to: CGPoint(x: terminal.maxX, y: terminal.minY), palette.dim, alpha: 0.4)
            drawTerminal(in: terminal.insetBy(dx: px(8), dy: px(6)))
            area = area.divided(atDistance: height, from: .maxYEdge).remainder
        }
        drawEditor(in: area)
    }

    private mutating func drawEditor(in area: CGRect) {
        context.saveGState()
        context.clip(to: area)
        defer { context.restoreGState() }
        let font = monoFont(size: px(random.logUniform(8...28)))
        let height = lineHeight(font) * CGFloat(Double.random(in: 1.05...1.4, using: &random))
        // Hints between code lines, like IntelliJ's "3 usages  Anna 11/19/26".
        let hints = random.chance(0.35)
        let hintFont = proseFont(size: CTFontGetSize(font) * 0.8)
        let count = Int(area.height / height) + 1
        let style = random.pick([TextGenerator.CodeStyle.braces, .braces, .braces, .python, .yaml, .json, .sql])
        let lines = text.code(lines: count, style: style)

        let showGutter = random.chance(0.8)
        let firstNumber = Int.random(in: 1...400, using: &random)
        let gutterWidth = showGutter ? textWidth("0000", font) + px(16) : px(10)
        if showGutter, random.chance(0.4) {
            fill(CGRect(x: area.minX, y: area.minY, width: gutterWidth, height: area.height), palette.panel)
        }
        let currentLine = Int.random(in: 0..<max(1, count), using: &random)
        let indentGuides = random.chance(0.4)
        for (index, tokens) in lines.enumerated() {
            let top = area.minY + px(4) + CGFloat(index) * height
            if top > area.maxY { break }
            let row = CGRect(x: area.minX, y: top, width: area.width, height: height)
            if index == currentLine, random.chance(0.6) {
                fill(row, palette.highlight)
            }
            if random.chance(0.03) {
                // Selection, error or search highlight.
                fill(CGRect(x: area.minX + gutterWidth + px(Double.random(in: 0...200, using: &random)), y: top,
                            width: px(Double.random(in: 30...300, using: &random)), height: height),
                     random.pick([palette.accent, palette.highlight, palette.syntax[.string]!]), alpha: 0.35)
            }
            let base = baseline(in: row, font: font)
            if hints, random.chance(0.08) {
                let indent = tokens.first.map { $0.text.prefix { $0 == " " }.count } ?? 0
                let usages = random.pick(["no usages", "1 usage", "\(Int.random(in: 2...40, using: &random)) usages",
                                          "1 related problem", "\(Int.random(in: 1...9, using: &random)) implementations"])
                let author = text.chatAuthor() + " " + String(format: "%d/%d/%d", Int.random(in: 1...12, using: &random),
                                                              Int.random(in: 1...28, using: &random), Int.random(in: 20...26, using: &random))
                var x = area.minX + gutterWidth + px(4) + CGFloat(indent) * textWidth(" ", font)
                x += drawString(usages, font: hintFont, color: palette.dim, at: CGPoint(x: x, y: base)) + px(12)
                if random.chance(0.6) {
                    let iconSize = CTFontGetSize(hintFont) * 0.85
                    drawSymbol("person.crop.circle", in: CGRect(x: x, y: base - iconSize * 0.9, width: iconSize, height: iconSize),
                               color: palette.dim)
                    x += iconSize + px(4)
                }
                drawString(author, font: hintFont, color: palette.dim, at: CGPoint(x: x, y: base))
                continue
            }
            if showGutter {
                let number = String(firstNumber + index)
                drawString(number, font: font, color: palette.dim,
                           at: CGPoint(x: area.minX + gutterWidth - px(10) - textWidth(number, font), y: base))
            }
            if indentGuides, let first = tokens.first, first.text.allSatisfy({ $0 == " " }), first.text.count >= 4 {
                for level in 0..<(first.text.count / 4) {
                    let x = area.minX + gutterWidth + px(4) + CGFloat(level * 4) * textWidth(" ", font)
                    line(from: CGPoint(x: x, y: top), to: CGPoint(x: x, y: top + height), palette.dim, alpha: 0.25)
                }
            }
            drawTokens(tokens, font: font, at: CGPoint(x: area.minX + gutterWidth + px(4), y: base))
        }
    }

    private mutating func drawTree(in area: CGRect, font: CTFont) {
        context.saveGState()
        context.clip(to: area)
        defer { context.restoreGState() }
        let height = lineHeight(font) * 1.35
        var y = area.minY
        var depth = 0
        let symbolTree = random.chance(0.7)
        let folderColor = random.chance(0.5) ? palette.dim : CGColor(srgbRed: 0.45, green: 0.6, blue: 0.85, alpha: 1)
        while y + height < area.maxY {
            let row = CGRect(x: area.minX, y: y, width: area.width, height: height)
            if random.chance(0.05) { fill(row, palette.highlight) }
            let isFolder = random.chance(0.35)
            let x = area.minX + CGFloat(depth) * px(14)
            let iconSize = CTFontGetSize(font)
            var textX = x + px(16)
            if symbolTree {
                // Disclosure triangle and folder or file icon.
                if isFolder {
                    drawSymbol(random.chance(0.6) ? "chevron.down" : "chevron.right",
                               in: CGRect(x: x, y: row.midY - iconSize * 0.3, width: iconSize * 0.6, height: iconSize * 0.6),
                               color: palette.dim)
                }
                drawSymbol(isFolder ? random.pick(["folder", "folder.fill"])
                                    : random.pick(["doc", "doc.text", "c.circle", "k.circle", "j.circle", "doc.plaintext"]),
                           in: CGRect(x: x + iconSize * 0.8, y: row.midY - iconSize / 2, width: iconSize, height: iconSize),
                           color: isFolder ? folderColor : random.pick(Array(palette.syntax.values)))
                textX = x + iconSize * 2.1
            } else {
                fill(CGRect(x: x, y: row.midY - px(5), width: px(10), height: px(10)),
                     isFolder ? palette.dim : random.pick(Array(palette.syntax.values)), alpha: 0.9, radius: px(2))
            }
            let name = isFolder ? text.word() : text.pascal() + "." + random.pick(["kt", "swift", "ts", "yaml", "md", "json"])
            drawString(name, font: font, color: palette.sidebarText, at: CGPoint(x: textX, y: baseline(in: row, font: font)))
            if isFolder { depth = min(depth + 1, 5) } else if random.chance(0.25) { depth = max(0, depth - 1) }
            y += height
        }
    }

    private mutating func drawTerminal(in area: CGRect) {
        context.saveGState()
        context.clip(to: area)
        defer { context.restoreGState() }
        let font = monoFont(size: px(random.logUniform(8...24)))
        let height = lineHeight(font) * CGFloat(Double.random(in: 1.0...1.3, using: &random))
        var lines = text.code(lines: Int(area.height / height) + 1, style: .shell)
        if random.chance(0.35) {
            // docker compose logs: "service-1  | ..." with a color per service.
            let services = (0..<Int.random(in: 1...4, using: &random)).map { _ in
                text.word() + "-" + text.word() + "-" + random.pick(["backend", "db", "web", "worker", "api"]) + "-1"
            }
            let width = services.map(\.count).max() ?? 0
            let roles: [TokenRole] = [.keyword, .function, .type, .string]
            lines = lines.map { line in
                let index = Int.random(in: 0..<services.count, using: &random)
                let name = services[index].padding(toLength: width + 2, withPad: " ", startingAt: 0)
                return [Token(text: name, role: roles[index % roles.count]), Token(text: "| ", role: .punctuation)] + line
            }
        }
        for (index, tokens) in lines.enumerated() {
            let top = area.minY + CGFloat(index) * height
            if top + height > area.maxY { break }
            var tokens = tokens
            let link = random.chance(0.05)
            if link { tokens.append(Token(text: " " + text.url(), role: .string)) }
            drawTokens(tokens, font: font, at: CGPoint(x: area.minX + px(6), y: baseline(in: CGRect(x: 0, y: top, width: 0, height: height), font: font)),
                       underlineLastToken: link)
        }
    }

    private mutating func drawChat() {
        var area = CGRect(origin: .zero, size: size)
        let uiFont = proseFont(size: px(random.logUniform(12...17)))
        if random.chance(0.8) {
            let width = size.width * CGFloat(Double.random(in: 0.16...0.26, using: &random))
            let sidebar = CGRect(x: 0, y: 0, width: width, height: size.height)
            fill(sidebar, palette.sidebar)
            let height = lineHeight(uiFont) * 1.6
            var y = px(14)
            let bold = boldVariant(uiFont)
            while y + height < size.height {
                let row = CGRect(x: 0, y: y, width: width, height: height)
                if random.chance(0.06) { fill(row.insetBy(dx: px(6), dy: 0), palette.accent, radius: px(4)) }
                let name = random.chance(0.7) ? "# " + text.word() + "-" + text.word() : text.chatAuthor()
                drawString(name, font: random.chance(0.3) ? bold : uiFont, color: palette.sidebarText,
                           at: CGPoint(x: px(16), y: baseline(in: row, font: uiFont)))
                y += height
            }
            area = area.divided(atDistance: width, from: .minXEdge).remainder
        }
        let font = proseFont(size: px(random.logUniform(9...22)))
        let bold = boldVariant(font)
        let mono = monoFont(size: CTFontGetSize(font) * 0.92)
        let height = lineHeight(font) * CGFloat(Double.random(in: 1.15...1.45, using: &random))
        let avatar = height * 1.8
        let left = area.minX + px(20) + avatar + px(12)
        let maxWidth = area.maxX - left - px(24)
        var y = area.minY + px(16)
        while y < area.maxY {
            // Avatar and author line.
            if random.chance(0.8) {
                fill(CGRect(x: area.minX + px(20), y: y + px(4), width: avatar, height: avatar),
                     randomColor(lightness: 0.3...0.7), radius: avatar * CGFloat(random.pick([0.15, 0.5])))
            }
            let author = text.chatAuthor()
            drawString(author, font: bold, color: palette.text, at: CGPoint(x: left, y: y + height * 0.8))
            drawString(text.timestamp(), font: proseFont(size: CTFontGetSize(font) * 0.8), color: palette.dim,
                       at: CGPoint(x: left + textWidth(author, bold) + px(10), y: y + height * 0.8))
            y += height
            for _ in 0..<Int.random(in: 1...2, using: &random) {
                if random.chance(0.15) {
                    // Code block.
                    let lines = text.code(lines: Int.random(in: 2...8, using: &random), style: random.pick(TextGenerator.CodeStyle.allCases))
                    let block = CGRect(x: left, y: y + px(4), width: maxWidth, height: CGFloat(lines.count) * lineHeight(mono) * 1.2 + px(12))
                    fill(block, palette.panel, radius: px(6))
                    for (index, tokens) in lines.enumerated() {
                        drawTokens(tokens, font: mono, at: CGPoint(x: block.minX + px(10),
                                                                   y: block.minY + px(6) + (CGFloat(index) + 0.8) * lineHeight(mono) * 1.2),
                                   plainColor: palette.text, colored: random.chance(0.3))
                    }
                    y = block.maxY + px(8)
                } else {
                    for line in wrap(text.paragraph(sentences: Int.random(in: 1...4, using: &random)), font: font, width: maxWidth) {
                        drawProse(line, font: font, color: palette.text, at: CGPoint(x: left, y: y + height * 0.8))
                        y += height
                    }
                }
            }
            y += height * 0.6
        }
    }

    private mutating func drawDocument() {
        let font = proseFont(size: px(random.logUniform(9...24)))
        let height = lineHeight(font) * CGFloat(Double.random(in: 1.2...1.6, using: &random))
        var area = CGRect(origin: .zero, size: size)
        if random.chance(0.6) {
            let bar = CGRect(x: 0, y: 0, width: size.width, height: px(Double.random(in: 40...64, using: &random)))
            fill(bar, random.chance(0.5) ? palette.sidebar : palette.panel)
            let uiFont = proseFont(size: px(random.logUniform(12...15)))
            var x = px(20)
            for _ in 0..<Int.random(in: 2...6, using: &random) {
                let label = text.word().capitalized
                drawString(label, font: uiFont, color: palette.sidebarText, at: CGPoint(x: x, y: baseline(in: bar, font: uiFont)))
                x += textWidth(label, uiFont) + px(24)
            }
            area = area.divided(atDistance: bar.height, from: .minYEdge).remainder
        }
        let margin = area.width * CGFloat(Double.random(in: 0.04...0.18, using: &random))
        let left = area.minX + margin
        let width = area.width - 2 * margin
        var y = area.minY + px(24)

        let title = proseFont(size: CTFontGetSize(font) * CGFloat(Double.random(in: 1.5...2.2, using: &random)))
        let titleBold = boldVariant(title)
        for line in wrap(text.sentence(words: Int.random(in: 2...7, using: &random)).dropLast().description, font: titleBold, width: width) {
            y += lineHeight(titleBold) * 1.2
            drawString(line, font: titleBold, color: palette.text, at: CGPoint(x: left, y: y))
        }
        y += height

        let bold = boldVariant(font)
        let mono = monoFont(size: CTFontGetSize(font) * 0.9)
        while y < area.maxY {
            let roll = Double.random(in: 0..<1, using: &random)
            if roll < 0.15 {
                let heading = proseFont(size: CTFontGetSize(font) * 1.3)
                y += lineHeight(heading) * 1.3
                drawString(String(text.sentence(words: Int.random(in: 2...5, using: &random)).dropLast()),
                           font: boldVariant(heading), color: palette.text, at: CGPoint(x: left, y: y))
                y += height * 0.6
            } else if roll < 0.3 {
                for _ in 0..<Int.random(in: 2...5, using: &random) {
                    let lines = wrap(text.sentence(words: Int.random(in: 4...14, using: &random)), font: font, width: width - px(30))
                    for (index, line) in lines.enumerated() {
                        y += height
                        if index == 0 {
                            fill(CGRect(x: left + px(8), y: y - CTFontGetSize(font) * 0.45, width: px(5), height: px(5)), palette.text, radius: px(2.5))
                        }
                        drawProse(line, font: font, color: palette.text, at: CGPoint(x: left + px(26), y: y))
                    }
                }
                y += height * 0.5
            } else if roll < 0.42 {
                drawTable(at: &y, left: left, width: width, font: font, bold: bold)
            } else if roll < 0.5 {
                let lines = text.code(lines: Int.random(in: 3...10, using: &random), style: random.pick(TextGenerator.CodeStyle.allCases))
                let rowHeight = lineHeight(mono) * 1.25
                let block = CGRect(x: left, y: y + px(8), width: width, height: CGFloat(lines.count) * rowHeight + px(16))
                fill(block, palette.panel, radius: px(4))
                for (index, tokens) in lines.enumerated() {
                    drawTokens(tokens, font: mono, at: CGPoint(x: block.minX + px(12), y: block.minY + px(8) + (CGFloat(index) + 0.8) * rowHeight))
                }
                y = block.maxY + px(8)
            } else {
                for line in wrap(text.paragraph(sentences: Int.random(in: 1...5, using: &random)), font: font, width: width) {
                    y += height
                    drawProse(line, font: font, color: palette.text, at: CGPoint(x: left, y: y))
                }
                y += height * 0.6
            }
        }
    }

    private mutating func drawTable(at y: inout CGFloat, left: CGFloat, width: CGFloat, font: CTFont, bold: CTFont) {
        let columns = Int.random(in: 2...5, using: &random)
        let rows = Int.random(in: 2...7, using: &random)
        let rowHeight = lineHeight(font) * 1.7
        let columnWidth = width / CGFloat(columns)
        let top = y + px(10)
        fill(CGRect(x: left, y: top, width: width, height: rowHeight), palette.panel)
        for row in 0..<rows {
            let cellTop = top + CGFloat(row) * rowHeight
            for column in 0..<columns {
                let cell = CGRect(x: left + CGFloat(column) * columnWidth, y: cellTop, width: columnWidth, height: rowHeight)
                var label = row == 0 ? text.word().capitalized
                    : random.chance(0.15) ? text.amount()
                    : random.chance(0.1) ? text.symbolPhrase()
                    : random.chance(0.3) ? text.number() : String(text.sentence(words: Int.random(in: 1...3, using: &random)).dropLast())
                while textWidth(label, font) > columnWidth - px(16), label.count > 1 { label.removeLast() }
                drawString(label, font: row == 0 ? bold : font, color: palette.text,
                           at: CGPoint(x: cell.minX + px(8), y: baseline(in: cell, font: font)))
            }
            line(from: CGPoint(x: left, y: cellTop + rowHeight), to: CGPoint(x: left + width, y: cellTop + rowHeight), palette.dim, alpha: 0.4)
        }
        for column in 0...columns {
            let x = left + CGFloat(column) * columnWidth
            line(from: CGPoint(x: x, y: top), to: CGPoint(x: x, y: top + CGFloat(rows) * rowHeight), palette.dim, alpha: 0.4)
        }
        y = top + CGFloat(rows) * rowHeight + px(10)
    }

    // MARK: - Colors

    private mutating func makePalette(dark: Bool) -> Palette {
        let hue = Double.random(in: 0..<1, using: &random)
        let tint = Double.random(in: 0...0.12, using: &random)
        func hsl(_ h: Double, _ s: Double, _ l: Double) -> CGColor {
            let c = (1 - abs(2 * l - 1)) * s
            let hp = (h.truncatingRemainder(dividingBy: 1)) * 6
            let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
            let (r, g, b): (Double, Double, Double) = switch Int(hp) {
            case 0: (c, x, 0)
            case 1: (x, c, 0)
            case 2: (0, c, x)
            case 3: (0, x, c)
            case 4: (x, 0, c)
            default: (c, 0, x)
            }
            let m = l - c / 2
            return CGColor(srgbRed: r + m, green: g + m, blue: b + m, alpha: 1)
        }
        let backgroundL = dark ? Double.random(in: 0.07...0.2, using: &random) : Double.random(in: 0.93...1, using: &random)
        let textL = dark ? Double.random(in: 0.72...0.93, using: &random) : Double.random(in: 0.05...0.28, using: &random)
        let syntaxL = dark ? 0.55...0.78 : 0.22...0.45
        var syntax: [TokenRole: CGColor] = [:]
        for role in [TokenRole.keyword, .type, .function, .string, .number, .comment] {
            syntax[role] = hsl(Double.random(in: 0..<1, using: &random), Double.random(in: 0.3...0.85, using: &random),
                               Double.random(in: syntaxL, using: &random))
        }
        if random.chance(0.4) {
            syntax[.comment] = hsl(hue, 0.05, dark ? 0.5 : 0.5)
        }
        syntax[.plain] = hsl(hue, tint, textL)
        syntax[.punctuation] = hsl(hue, tint, textL)

        var styles: [TokenRole: CTFontSymbolicTraits] = [:]
        if random.chance(0.5) { styles[.comment] = .traitItalic }
        if random.chance(0.35) { styles[.function] = .traitItalic }
        if random.chance(0.15) { styles[.type] = .traitItalic }
        if random.chance(0.1) { styles[.string] = .traitItalic }
        if random.chance(0.3) { styles[.keyword] = .traitBold }
        if random.chance(0.1) { styles[.function] = [styles[.function] ?? [], .traitBold] }

        let panelShift = Double.random(in: 0.03...0.08, using: &random) * (dark ? 1 : -1)
        let coloredSidebar = random.chance(0.3)
        let sidebarL = coloredSidebar ? Double.random(in: 0.15...0.35, using: &random) : backgroundL + panelShift * Double.random(in: 0...1.5, using: &random)
        let sidebar = coloredSidebar ? hsl(Double.random(in: 0..<1, using: &random), 0.4, sidebarL) : hsl(hue, tint, sidebarL)
        return Palette(
            isDark: dark,
            background: hsl(hue, tint, backgroundL),
            panel: hsl(hue, tint, backgroundL + panelShift),
            sidebar: sidebar,
            sidebarText: sidebarL < 0.5 ? hsl(hue, 0.05, Double.random(in: 0.7...0.92, using: &random)) : hsl(hue, 0.05, 0.2),
            text: hsl(hue, tint, textL),
            dim: hsl(hue, tint, (backgroundL + textL) / 2),
            accent: hsl(Double.random(in: 0..<1, using: &random), 0.6, dark ? 0.45 : 0.55),
            highlight: hsl(hue, tint + 0.1, backgroundL + panelShift * 0.7),
            syntax: syntax,
            styles: styles,
            wordHighlight: random.chance(0.6)
                ? hsl(hue, tint, backgroundL + (dark ? 1 : -1) * Double.random(in: 0.08...0.2, using: &random))
                : hsl(Double.random(in: 0..<1, using: &random), 0.5, dark ? 0.3 : 0.82)
        )
    }

    private mutating func randomColor(lightness: ClosedRange<Double>) -> CGColor {
        let color = NSColor(hue: Double.random(in: 0..<1, using: &random), saturation: Double.random(in: 0.3...0.8, using: &random),
                            brightness: Double.random(in: lightness, using: &random), alpha: 1)
        return color.usingColorSpace(.sRGB)!.cgColor
    }

    // MARK: - Fonts

    /// Converts window pixels to rendering pixels.
    private func px(_ value: Double) -> CGFloat { CGFloat(value) * renderScale }

    private mutating func monoFont(size: CGFloat) -> CTFont {
        font(named: random.pick(Self.monoFonts), size: size)
    }

    private mutating func proseFont(size: CGFloat) -> CTFont {
        font(named: random.pick(Self.proseFonts), size: size)
    }

    private func font(named name: String, size: CGFloat) -> CTFont {
        switch name {
        case "SystemMono": return NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        case "System": return NSFont.systemFont(ofSize: size) as CTFont
        default:
            let font = CTFontCreateWithName(name as CFString, size, nil)
            // CTFontCreateWithName falls back silently; use the system font
            // explicitly so the fallback is at least a common one.
            if (CTFontCopyPostScriptName(font) as String) != name, name != "Inter" {
                return NSFont.systemFont(ofSize: size) as CTFont
            }
            return font
        }
    }

    private func boldVariant(_ font: CTFont) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitBold, .traitBold) ?? font
    }

    /// The font with `traits` (italic and/or bold). Fonts without an italic
    /// get a synthetic oblique, as macOS apps show them.
    private func styled(_ font: CTFont, _ traits: CTFontSymbolicTraits) -> CTFont {
        guard !traits.isEmpty else { return font }
        if let exact = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) {
            return exact
        }
        var base = font
        if traits.contains(.traitBold) { base = boldVariant(base) }
        guard traits.contains(.traitItalic) else { return base }
        if let italic = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitItalic, .traitItalic) {
            return italic
        }
        // By name: CTFontCreateWithName never returns NULL, unlike creating
        // a copy with a matrix, which fails for some fonts. System fonts
        // (names starting with a dot) cannot be created by name, but they
        // have real italics.
        let name = CTFontCopyPostScriptName(base) as String
        guard !name.hasPrefix(".") else { return base }
        var skew = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
        return CTFontCreateWithName(name as CFString, CTFontGetSize(base), &skew)
    }

    private func lineHeight(_ font: CTFont) -> CGFloat {
        CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
    }

    private func baseline(in row: CGRect, font: CTFont) -> CGFloat {
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        return (row.midY + (ascent - descent) / 2).rounded()
    }

    // MARK: - Drawing

    private func fill(_ rect: CGRect, _ color: CGColor, alpha: CGFloat = 1, radius: CGFloat = 0) {
        context.saveGState()
        context.setFillColor(color.copy(alpha: alpha) ?? color)
        if radius > 0 {
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        } else {
            context.fill(rect)
        }
        context.restoreGState()
    }

    private func line(from start: CGPoint, to end: CGPoint, _ color: CGColor, alpha: CGFloat) {
        context.saveGState()
        context.setStrokeColor(color.copy(alpha: alpha) ?? color)
        context.setLineWidth(max(1, renderScale))
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()
        context.restoreGState()
    }

    private func attributed(_ string: String, font: CTFont, color: CGColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
    }

    private func textWidth(_ string: String, _ font: CTFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed(string, font: font, color: palette.text)),
                                           nil, nil, nil))
    }

    @discardableResult
    private func drawString(_ string: String, font: CTFont, color: CGColor, at point: CGPoint) -> CGFloat {
        let line = CTLineCreateWithAttributedString(attributed(string, font: font, color: color))
        context.textPosition = point
        CTLineDraw(line, context)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private mutating func drawTokens(_ tokens: TokenLine, font: CTFont, at point: CGPoint,
                                     plainColor: CGColor? = nil, colored: Bool = true, underlineLastToken: Bool = false) {
        let string = NSMutableAttributedString()
        var highlighted: [NSRange] = []
        for token in tokens {
            let color = colored ? palette.color(token.role) : (plainColor ?? palette.text)
            let traits = colored ? palette.styles[token.role] ?? [] : []
            // Words with a background, like other usages of a symbol.
            if colored, token.role != .punctuation, !token.text.allSatisfy({ $0 == " " }), random.chance(0.03) {
                highlighted.append(NSRange(location: string.length, length: (token.text as NSString).length))
            }
            string.append(attributed(token.text, font: styled(font, traits), color: color))
        }
        let line = CTLineCreateWithAttributedString(string)
        for range in highlighted {
            let start = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, range.location + range.length, nil)
            let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
            fill(CGRect(x: point.x + start - px(1), y: point.y - ascent - px(1), width: end - start + px(2),
                        height: ascent + descent + px(2)),
                 palette.wordHighlight, radius: random.chance(0.5) ? px(2) : 0)
        }
        if underlineLastToken, let last = tokens.last {
            // A link: underlined.
            let length = (last.text as NSString).length
            let start = CTLineGetOffsetForStringIndex(line, string.length - length + 1, nil)
            let end = CTLineGetOffsetForStringIndex(line, string.length, nil)
            let y = point.y + max(px(1), CTFontGetUnderlinePosition(font).magnitude)
            context.saveGState()
            context.setStrokeColor(colored ? palette.color(last.role) : palette.text)
            context.setLineWidth(max(1, CTFontGetUnderlineThickness(font)))
            context.move(to: CGPoint(x: point.x + start, y: y))
            context.addLine(to: CGPoint(x: point.x + end, y: y))
            context.strokePath()
            context.restoreGState()
        }
        context.textPosition = point
        CTLineDraw(line, context)
    }

    /// Draws an SF Symbol from `symbolMasks`, fitted into `rect`.
    private func drawSymbol(_ name: String, in rect: CGRect, color: CGColor) {
        guard let mask = Self.symbolMasks[name] else { return }
        let aspect = CGFloat(mask.width) / CGFloat(mask.height)
        let height = min(rect.height, rect.width / aspect)
        let target = CGRect(x: rect.midX - height * aspect / 2, y: rect.midY - height / 2, width: height * aspect, height: height)
        context.saveGState()
        // The context is flipped; masks are drawn upright in their own space.
        context.translateBy(x: target.minX, y: target.maxY)
        context.scaleBy(x: 1, y: -1)
        let local = CGRect(origin: .zero, size: target.size)
        context.interpolationQuality = .high
        context.clip(to: local, mask: mask)
        context.setFillColor(color)
        context.fill(local)
        context.restoreGState()
    }

    /// The macOS menu bar across the top, as in a shared full screen.
    private mutating func drawMenuBar() {
        let font = NSFont.systemFont(ofSize: px(Double.random(in: 12...14, using: &random))) as CTFont
        let bold = boldVariant(font)
        let bar = CGRect(x: 0, y: 0, width: size.width, height: (lineHeight(font) * 1.45).rounded())
        let tinted = random.chance(0.5)
        let background = tinted
            ? CGColor(srgbRed: Double.random(in: 0.1...0.5, using: &random), green: Double.random(in: 0.25...0.55, using: &random),
                      blue: Double.random(in: 0.5...0.9, using: &random), alpha: 1)
            : (random.chance(0.5) ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
        let foreground = tinted || background.components!.first! < 0.5 ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0.05, alpha: 1)
        fill(bar, background)
        let base = baseline(in: bar, font: font)
        let iconSize = CTFontGetSize(font)
        drawSymbol("applelogo", in: CGRect(x: px(16), y: bar.midY - iconSize / 2, width: iconSize, height: iconSize), color: foreground)
        var x = px(16) + iconSize + px(18)
        x += drawString(text.pascal(), font: bold, color: foreground, at: CGPoint(x: x, y: base)) + px(18)
        for item in ["File", "Edit", "View", random.pick(["Navigate", "Insert", "Go", "Format"]), "Code", "Window", "Help"]
            .prefix(Int.random(in: 4...7, using: &random)) {
            x += drawString(item, font: font, color: foreground, at: CGPoint(x: x, y: base)) + px(18)
        }
        var right = size.width - px(14)
        let clock = String(format: "%@ %d %@  %02d:%02d", random.pick(["Mon", "Tue", "Wed", "Thu", "Fri"]),
                           Int.random(in: 1...28, using: &random), random.pick(["Nov", "Dec", "Jan"]),
                           Int.random(in: 7...19, using: &random), Int.random(in: 0...59, using: &random))
        right -= textWidth(clock, font)
        drawString(clock, font: font, color: foreground, at: CGPoint(x: right, y: base))
        for name in ["magnifyingglass", "wifi", "battery.75", "mic.slash", "video"].prefix(Int.random(in: 2...5, using: &random)) {
            right -= iconSize * 1.3 + px(12)
            drawSymbol(name, in: CGRect(x: right, y: bar.midY - iconSize * 0.6, width: iconSize * 1.3, height: iconSize * 1.2),
                       color: foreground)
        }
    }

    /// The sharer's mouse pointer: an arrow or a text cursor.
    private mutating func drawPointer() {
        let position = CGPoint(x: CGFloat.random(in: 0..<size.width, using: &random),
                               y: CGFloat.random(in: 0..<size.height, using: &random))
        let scale = px(Double.random(in: 0.9...1.3, using: &random))
        context.saveGState()
        context.translateBy(x: position.x, y: position.y)
        context.scaleBy(x: scale, y: scale)
        if random.chance(0.6) {
            let arrow = CGMutablePath()
            arrow.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 17), CGPoint(x: 4, y: 13), CGPoint(x: 7, y: 20),
                                     CGPoint(x: 10, y: 19), CGPoint(x: 7, y: 12), CGPoint(x: 12, y: 12)])
            arrow.closeSubpath()
            context.addPath(arrow)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setStrokeColor(CGColor(gray: 1, alpha: 1))
            context.setLineWidth(1.5)
            context.drawPath(using: .fillStroke)
        } else {
            // I-beam.
            for (width, gray) in [(3.0, 1.0), (1.2, 0.0)] {
                context.setStrokeColor(CGColor(gray: gray, alpha: 1))
                context.setLineWidth(width)
                context.move(to: CGPoint(x: -3, y: 0)); context.addLine(to: CGPoint(x: 3, y: 0))
                context.move(to: CGPoint(x: 0, y: 0)); context.addLine(to: CGPoint(x: 0, y: 18))
                context.move(to: CGPoint(x: -3, y: 18)); context.addLine(to: CGPoint(x: 3, y: 18))
                context.strokePath()
            }
        }
        context.restoreGState()
    }

    /// Draws a line of prose with a few words in italic or bold.
    private mutating func drawProse(_ text: String, font: CTFont, color: CGColor, at point: CGPoint) {
        let string = NSMutableAttributedString()
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        var style: CTFontSymbolicTraits = []
        var linkRanges: [NSRange] = []
        for (index, word) in words.enumerated() {
            if random.chance(0.015) {
                // A link, underlined in the accent color.
                let url = self.text.url()
                linkRanges.append(NSRange(location: string.length, length: (url as NSString).length))
                string.append(attributed(url + " ", font: font, color: palette.accent))
                continue
            }
            // Emphasis spans one to a few words.
            if style.isEmpty {
                if random.chance(0.03) { style = .traitItalic } else if random.chance(0.03) { style = .traitBold }
            } else if random.chance(0.5) {
                style = []
            }
            let shown = random.chance(0.01) ? word.uppercased() : String(word)
            string.append(attributed(shown + (index < words.count - 1 ? " " : ""), font: styled(font, style), color: color))
        }
        let line = CTLineCreateWithAttributedString(string)
        for range in linkRanges {
            let start = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, range.location + range.length, nil)
            let y = point.y + max(px(1), CTFontGetUnderlinePosition(font).magnitude)
            context.saveGState()
            context.setStrokeColor(palette.accent)
            context.setLineWidth(max(1, CTFontGetUnderlineThickness(font)))
            context.move(to: CGPoint(x: point.x + start, y: y))
            context.addLine(to: CGPoint(x: point.x + end, y: y))
            context.strokePath()
            context.restoreGState()
        }
        context.textPosition = point
        CTLineDraw(line, context)
    }

    private func wrap(_ string: String, font: CTFont, width: CGFloat) -> [String] {
        let typesetter = CTTypesetterCreateWithAttributedString(attributed(string, font: font, color: palette.text))
        let length = (string as NSString).length
        var lines: [String] = []
        var start = 0
        while start < length {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
            guard count > 0 else { break }
            lines.append((string as NSString).substring(with: NSRange(location: start, length: count))
                .trimmingCharacters(in: .whitespaces))
            start += count
        }
        return lines
    }
}
