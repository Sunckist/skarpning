import AppKit
import Darwin

/// The compare divider: a line that can be dragged sideways.
///
/// The overlay lets all clicks through to the captured window, so the
/// divider is a separate, narrow window on top of it that takes the mouse.
/// It draws the line itself, so the line follows the mouse without waiting
/// for the overlay to render.
final class DividerHandle {
    /// Width of the area that can be grabbed, in points.
    static let width: CGFloat = 14
    /// Width of the visible line, in points.
    static let lineWidth: CGFloat = 4

    /// Called with the new divider position, as a fraction of the overlay
    /// width, while the line is dragged.
    var onDrag: ((CGFloat) -> Void)?

    private let panel: NSPanel
    private let view = HandleView(frame: CGRect(x: 0, y: 0, width: DividerHandle.width, height: 100))

    init() {
        Self.allowCursorChangesInBackground()
        // Non-activating, so that dragging does not bring Sharpen to the
        // front of the meeting app. Clicks on the transparent parts beside
        // the line go through to the windows below.
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.ignoresCycle, .fullScreenAuxiliary]
        // Shows and hides along with the overlay, without animation.
        panel.animationBehavior = .none
        panel.contentView = view
        view.onDrag = { [weak self] screenX in self?.dragged(to: screenX) }
    }

    /// The overlay frame the divider spans, in screen coordinates.
    private var overlayFrame = CGRect.zero

    /// Shows the divider at `fraction` of `overlayFrame`, just above `overlay`.
    func show(at fraction: CGFloat, in overlayFrame: CGRect, above overlay: NSWindow) {
        self.overlayFrame = overlayFrame
        let x = overlayFrame.minX + overlayFrame.width * fraction
        let frame = CGRect(x: (x - Self.width / 2).rounded(), y: overlayFrame.minY,
                           width: Self.width, height: overlayFrame.height)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        // A new level puts the panel in front of all windows of that level,
        // so it is ordered just above the overlay again.
        let levelChanged = panel.level != overlay.level
        panel.level = overlay.level
        if levelChanged || !panel.isVisible || !isDirectlyAbove(overlay) {
            panel.order(.above, relativeTo: overlay.windowNumber)
        }
    }

    /// The handle's window, which fades along with the overlay.
    var window: NSWindow { panel }

    func hide() {
        panel.orderOut(nil)
    }

    /// Lets this app set the mouse cursor while another app is active, so
    /// the cursor changes over the line during a meeting. macOS has no
    /// public API for this; the window server's undocumented
    /// "SetsCursorInBackground" connection property is looked up at run
    /// time, and without it the line only highlights.
    private static let allowCursorChangesInBackground: () -> Void = {
        var done = false
        return {
            guard !done else { return }
            done = true
            typealias ConnectionFunction = @convention(c) () -> Int32
            typealias SetPropertyFunction = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
            guard let handle = dlopen(nil, RTLD_NOW),
                  let connectionSymbol = dlsym(handle, "_CGSDefaultConnection"),
                  let setSymbol = dlsym(handle, "CGSSetConnectionProperty")
            else {
                DebugLog.log("cursor: window server functions not found")
                return
            }
            let connection = unsafeBitCast(connectionSymbol, to: ConnectionFunction.self)()
            let setProperty = unsafeBitCast(setSymbol, to: SetPropertyFunction.self)
            let status = setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
            DebugLog.log("cursor: SetsCursorInBackground -> \(status)")
        }
    }()

    private func dragged(to screenX: CGFloat) {
        guard overlayFrame.width > 0 else { return }
        onDrag?(min(1, max(0, (screenX - overlayFrame.minX) / overlayFrame.width)))
    }

    private func isDirectlyAbove(_ overlay: NSWindow) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow],
                                                     CGWindowID(overlay.windowNumber)) as? [[String: Any]]
        else { return false }
        // Front to back, so the last entry is the one directly above.
        return (above.last?[kCGWindowNumber as String] as? Int) == panel.windowNumber
    }
}

private final class HandleView: NSView {
    /// Called with the mouse position in screen coordinates while dragging.
    var onDrag: ((CGFloat) -> Void)?
    private var isDragging = false

    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Dragging moves the divider, not the window.
    override var mouseDownCanMoveWindow: Bool { false }

    // Cursor rects only apply while Sharpen is the active app, which it
    // usually is not while the meeting has focus. A tracking area that is
    // always active sets the cursor explicitly instead.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                       owner: self))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseMoved(with event: NSEvent) { setHovered(true) }

    override func mouseExited(with event: NSEvent) {
        if !isDragging { setHovered(false) }
    }

    private func setHovered(_ hovered: Bool) {
        guard !isDragging else { return }
        isHovered = hovered
        (hovered ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        needsDisplay = true
        NSCursor.resizeLeftRight.set()
    }

    override func mouseDragged(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
        onDrag?(NSEvent.mouseLocation.x)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        setHovered(bounds.contains(convert(event.locationInWindow, from: nil)))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // Clicks on fully transparent pixels go through the window, so the
        // whole width gets an almost invisible fill to be easy to grab.
        NSColor.black.withAlphaComponent(0.01).setFill()
        bounds.fill()

        // The line, brighter while hovered or dragged as a hint that it can
        // be grabbed, with a thin dark edge to stand out on light content.
        let width = DividerHandle.lineWidth
        let line = CGRect(x: bounds.midX - width / 2, y: 0, width: width, height: bounds.height)
        NSColor.black.withAlphaComponent(0.3).setFill()
        line.insetBy(dx: -1, dy: 0).fill()
        (isDragging || isHovered ? NSColor(srgbRed: 1, green: 0.9, blue: 0.35, alpha: 1)
                                 : NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 0.95)).setFill()
        line.fill()
    }
}
