import AppKit

/// Shows the sharpened image in a borderless, click-through window placed
/// exactly on top of the captured window, so it works like a filter.
///
/// The overlay is not part of the capture: a single-window capture only
/// contains the chosen window.
final class OverlayController {
    private let renderer: FrameRenderer
    private var window: NSWindow?
    private var view: SurfaceView?
    private var timer: Timer?
    private let handle = DividerHandle()
    /// The app's controls, docked at the top of the captured window.
    var controlPanel: ControlPanel?

    /// Position of the compare divider as a fraction of the width, or nil
    /// when not comparing. Shows a draggable handle on the divider.
    var compareFraction: CGFloat? {
        didSet { track() }
    }

    /// Called while the divider handle is dragged, with the new fraction.
    var onDividerDrag: ((CGFloat) -> Void)? {
        get { handle.onDrag }
        set { handle.onDrag = newValue }
    }

    /// The captured window, found by matching its position on screen.
    private var targetWindowID: CGWindowID?
    /// Latest position reported by the capture, used until the window is found.
    private var reportedRect: CGRect?

    init(renderer: FrameRenderer) {
        self.renderer = renderer
    }

    var isShown: Bool { window != nil }

    /// Whether the overlay is on screen over the captured window (false
    /// while the window is minimized, hidden or on another space).
    private(set) var isTargetVisible = true {
        didSet { if isTargetVisible != oldValue { onTargetVisibilityChange?() } }
    }
    /// Called on the main thread when `isTargetVisible` changes.
    var onTargetVisibilityChange: (() -> Void)?

    func show() {
        guard window == nil else { return }
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        // Not opaque, although every pixel drawn is: macOS would otherwise
        // count the captured window as covered, and apps like Slack
        // (Chromium) may then throttle how they draw it.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.ignoresCycle, .fullScreenAuxiliary]
        window.title = "Sharpen Overlay"
        if DebugLog.isEnabled {
            // Pink means the Metal view does not draw at all.
            window.backgroundColor = .systemPink
        }

        let view = SurfaceView(frame: .zero)
        renderer.attach(to: view)
        window.contentView = view

        self.window = window
        self.view = view

        // Follow the captured window when it moves, resizes or changes order.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            self?.track()
        }
        track()
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        if let view {
            renderer.detach(from: view)
        }
        handle.hide()
        controlPanel?.hide()
        window?.orderOut(nil)
        window = nil
        view = nil
        targetWindowID = nil
        reportedRect = nil
    }

    /// The captured window's position as reported by the capture (global
    /// display coordinates in points, origin top left).
    func update(screenRect: CGRect) {
        reportedRect = screenRect
        guard isShown else { return }
        if let id = targetWindowID, let bounds = Self.bounds(of: id),
           Self.roughlyEqual(bounds, screenRect, tolerance: 8) {
            return
        }
        // Not found yet, or a different window was chosen.
        targetWindowID = Self.findWindow(matching: screenRect)
        DebugLog.log("overlay: looked up window for \(screenRect): \(targetWindowID.map(String.init) ?? "not found")")
        track()
    }

    // MARK: - Tracking

    private func track() {
        guard let window else { return }

        var bounds = reportedRect
        if let id = targetWindowID {
            guard let info = Self.info(of: id), info.isOnScreen else {
                // Minimized, hidden or on another space.
                if window.isVisible { DebugLog.log("overlay: hidden, window \(id) is not on screen") }
                window.orderOut(nil)
                isTargetVisible = false
                handle.hide()
                controlPanel?.hide()
                return
            }
            bounds = info.bounds
        }
        guard let bounds, bounds.width > 1, bounds.height > 1 else {
            if window.isVisible { DebugLog.log("overlay: hidden, no window bounds") }
            window.orderOut(nil)
            isTargetVisible = false
            handle.hide()
            controlPanel?.hide()
            return
        }

        let wasVisible = window.isVisible
        let frame = Self.appKitFrame(fromDisplayRect: bounds)
        let resized = window.frame.size != frame.size
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }

        if let id = targetWindowID {
            window.level = .normal
            if !isAbove(id) {
                DebugLog.log("overlay: reordered above window \(id)")
                window.order(.above, relativeTo: Int(id))
            }
        } else {
            // Without the window's identity the overlay cannot be ordered
            // relative to it; keep it on top instead.
            window.level = .floating
            if !window.isVisible { window.orderFront(nil) }
        }

        isTargetVisible = true
        if window.isVisible {
            controlPanel?.show(on: window.frame, above: window)
        }
        if let compareFraction, window.isVisible {
            handle.show(at: compareFraction, in: window.frame, above: window)
        } else {
            handle.hide()
        }

        DebugLog.log(every: 1, key: "overlay.track",
                     "overlay: target \(targetWindowID.map(String.init) ?? "nil"), reported \(reportedRect.map { "\($0)" } ?? "nil"), "
                     + "frame \(window.frame), visible \(window.isVisible), number \(window.windowNumber), "
                     + "above target \(targetWindowID.map(isAbove) ?? false), "
                     + "view \(view.map { "\($0.frame), pixels \($0.pixelSize)" } ?? "nil")")

        // The renderer only draws when a new frame arrives, and a static
        // share delivers none, so the overlay must ask for it whenever it
        // appears or changes size.
        if !wasVisible || resized {
            view?.needsDisplay = true
        }
    }

    /// Whether the overlay is on screen and in front of the window `id`.
    ///
    /// Only then is the overlay reordered, so that windows the user brings
    /// in front of the overlay stay there.
    private func isAbove(_ id: CGWindowID) -> Bool {
        guard let window, window.isVisible, window.windowNumber > 0,
              let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow],
                                                     CGWindowID(window.windowNumber)) as? [[String: Any]]
        else { return false }
        return !above.contains { ($0[kCGWindowNumber as String] as? Int) == Int(id) }
    }

    // MARK: - Window server queries

    private struct WindowInfo {
        var bounds: CGRect
        var isOnScreen: Bool
    }

    private static func info(of id: CGWindowID) -> WindowInfo? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let entry = list.first,
              let boundsValue = entry[kCGWindowBounds as String],
              let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary)
        else { return nil }
        return WindowInfo(bounds: bounds, isOnScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    private static func bounds(of id: CGWindowID) -> CGRect? {
        info(of: id)?.bounds
    }

    private static func findWindow(matching rect: CGRect) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        let match = list.first { entry in
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  (entry[kCGWindowOwnerPID as String] as? Int) != ownPID,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary)
            else { return false }
            return roughlyEqual(bounds, rect, tolerance: 2)
        }
        return (match?[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }
    }

    private static func roughlyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// Converts from display coordinates (origin top left of the main display)
    /// to AppKit screen coordinates (origin bottom left of the main display).
    private static func appKitFrame(fromDisplayRect rect: CGRect) -> CGRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
