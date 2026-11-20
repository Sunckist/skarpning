import AppKit

/// Lets the user click the window to sharpen, like macOS's own window picker:
/// the window under the mouse is highlighted with a "Skaerpning!" button in
/// its middle, a click anywhere in it chooses it, and Escape cancels.
///
/// Every screen gets a transparent panel on top of everything that takes the
/// mouse; windows are found with the window server's list, front to back.
final class WindowPicker {
    /// Called with the chosen window's ID, or nil when cancelled.
    var onFinish: ((CGWindowID?) -> Void)?

    private var panels: [NSPanel] = []
    private var views: [PickerView] = []
    private var keyMonitor: Any?

    func show() {
        for screen in NSScreen.screens {
            let panel = PickerPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let view = PickerView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.screenFrame = screen.frame
            view.isMain = screen == NSScreen.main
            view.onMove = { [weak self] in self?.updateHighlight() }
            view.onClick = { [weak self] in self?.choose() }
            panel.contentView = view
            panel.orderFrontRegardless()
            panels.append(panel)
            views.append(view)
        }
        panels.first { ($0.contentView as? PickerView)?.isMain == true }?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.finish(with: nil)
                return nil
            }
            return event
        }
        updateHighlight()
    }

    // MARK: - Choosing

    /// The window under the mouse, if any.
    private var hovered: (id: CGWindowID, bounds: CGRect)?

    private func updateHighlight() {
        hovered = Self.window(at: Self.mouseLocationInDisplayCoordinates())
        for view in views {
            view.highlight = hovered.map { Self.appKitFrame(fromDisplayRect: $0.bounds) }
        }
    }

    private func choose() {
        updateHighlight()
        guard let hovered else { return }
        finish(with: hovered.id)
    }

    private func finish(with id: CGWindowID?) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panels.forEach { $0.orderOut(nil) }
        panels = []
        views = []
        onFinish?(id)
    }

    // MARK: - Window server

    /// The frontmost ordinary window of another app at `point` (global
    /// display coordinates, origin top left).
    private static func window(at point: CGPoint) -> (id: CGWindowID, bounds: CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        for entry in list {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  (entry[kCGWindowOwnerPID as String] as? Int) != ownPID,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary),
                  bounds.width >= 100, bounds.height >= 60, bounds.contains(point),
                  let number = entry[kCGWindowNumber as String] as? Int
            else { continue }
            return (CGWindowID(number), bounds)
        }
        return nil
    }

    private static var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    private static func mouseLocationInDisplayCoordinates() -> CGPoint {
        let location = NSEvent.mouseLocation
        return CGPoint(x: location.x, y: mainHeight - location.y)
    }

    private static func appKitFrame(fromDisplayRect rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

/// A panel that can become key without a title bar, to receive Escape.
private final class PickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class PickerView: NSView {
    /// This view's screen, in global AppKit coordinates.
    var screenFrame = CGRect.zero
    /// The panel on the main screen, which becomes key to receive Escape.
    var isMain = false
    /// The hovered window, in global AppKit coordinates.
    var highlight: CGRect? {
        didSet { needsDisplay = true }
    }
    var onMove: (() -> Void)?
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) { onMove?() }
    override func mouseEntered(with event: NSEvent) { onMove?() }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        // Almost transparent, so that the panel takes the mouse everywhere.
        NSColor.black.withAlphaComponent(0.01).setFill()
        bounds.fill()

        if let highlight {
            let rect = highlight.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
            if rect.intersects(bounds) {
                let shape = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                shape.fill()
                NSColor.controlAccentColor.setStroke()
                shape.lineWidth = 3
                shape.stroke()
                drawButton(in: rect)
            }
        }
    }

    /// "Skaerpning!" and the app's symbol in the middle of the window, like the
    /// button in macOS's picker.
    private func drawButton(in rect: CGRect) {
        let title = NSAttributedString(string: "Skaerpning!", attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        let textSize = title.size()
        let icon: NSImage? = AppIcon.symbol(pointSize: 15, color: .white)
        let iconSize = icon?.size ?? .zero
        let spacing: CGFloat = 8
        let contentWidth = textSize.width + spacing + iconSize.width
        let height = max(textSize.height, iconSize.height) + 18
        let button = CGRect(x: rect.midX - contentWidth / 2 - 18, y: rect.midY - height / 2,
                            width: contentWidth + 36, height: height)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: button, xRadius: button.height / 2, yRadius: button.height / 2).fill()
        title.draw(at: CGPoint(x: button.minX + 18, y: button.midY - textSize.height / 2))
        icon?.draw(in: CGRect(x: button.minX + 18 + textSize.width + spacing, y: button.midY - iconSize.height / 2,
                              width: iconSize.width, height: iconSize.height))
    }
}
