import AppKit
import Darwin

/// The compare divider line with a draggable handle in the middle.
///
/// The overlay lets all clicks through to the captured window, so the
/// divider is a separate, mostly transparent window on top of it that takes
/// the mouse. It draws the line itself, so line and handle move together
/// without waiting for the overlay to render.
final class DividerHandle {
    static let width: CGFloat = 22
    static let gripHeight: CGFloat = 64

    /// Called with the new divider position, as a fraction of the overlay
    /// width, while the handle is dragged.
    var onDrag: ((CGFloat) -> Void)?

    private let panel: NSPanel
    private let view = HandleView(frame: CGRect(x: 0, y: 0, width: DividerHandle.width, height: DividerHandle.gripHeight))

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
        panel.level = overlay.level
        if !panel.isVisible || !isDirectlyAbove(overlay) {
            panel.order(.above, relativeTo: overlay.windowNumber)
        }
    }

    func hide() {
        panel.orderOut(nil)
    }

    /// Lets this app set the mouse cursor while another app is active, so
    /// the cursor changes over the handle during a meeting. macOS has no
    /// public API for this; the window server's undocumented
    /// "SetsCursorInBackground" connection property is looked up at run
    /// time, and without it the handle only highlights.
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Dragging moves the divider, not the window.
    override var mouseDownCanMoveWindow: Bool { false }

    private var grip: CGRect {
        CGRect(x: 0, y: (bounds.midY - DividerHandle.gripHeight / 2).rounded(),
               width: bounds.width, height: DividerHandle.gripHeight)
    }

    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    /// Where the mouse grabs the divider: the grip and the line.
    private var grabArea: [CGRect] {
        [grip, CGRect(x: bounds.midX - 3, y: 0, width: 6, height: bounds.height)]
    }

    private func isInGrabArea(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return grabArea.contains { $0.contains(point) }
    }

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

    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }

    override func mouseExited(with event: NSEvent) {
        if !isDragging {
            isHovered = false
            NSCursor.arrow.set()
        }
    }

    private func updateHover(_ event: NSEvent) {
        guard !isDragging else { return }
        isHovered = isInGrabArea(event)
        (isHovered ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
    }

    override func resetCursorRects() {
        grabArea.forEach { addCursorRect($0, cursor: .resizeLeftRight) }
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
        updateHover(event)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let yellow = NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)
        // The divider line, full height.
        yellow.withAlphaComponent(0.9).setFill()
        CGRect(x: bounds.midX - 1, y: 0, width: 2, height: bounds.height).fill()

        // A pill with three grip lines in the middle.
        let grip = self.grip
        let body = NSBezierPath(roundedRect: grip.insetBy(dx: 1, dy: 1), xRadius: grip.width / 2 - 1,
                                yRadius: grip.width / 2 - 1)
        // Brighter while hovered or dragged, as a hint that it can be grabbed.
        (isDragging || isHovered ? NSColor(srgbRed: 1, green: 0.9, blue: 0.35, alpha: 1)
                                 : yellow.withAlphaComponent(0.92)).setFill()
        body.fill()
        NSColor.black.withAlphaComponent(0.25).setStroke()
        body.lineWidth = 1
        body.stroke()

        NSColor.black.withAlphaComponent(0.55).setStroke()
        for offset in [-4.0, 0, 4] {
            let line = NSBezierPath()
            let x = bounds.midX + offset
            line.move(to: CGPoint(x: x, y: grip.midY - 10))
            line.line(to: CGPoint(x: x, y: grip.midY + 10))
            line.lineWidth = 1.5
            line.stroke()
        }
    }
}
