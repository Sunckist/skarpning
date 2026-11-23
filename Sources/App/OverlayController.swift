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

    /// The captured window.
    private var targetWindowID: CGWindowID?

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

    /// Shows the overlay on top of the window `windowID`.
    func show(over windowID: CGWindowID) {
        guard window == nil else { return }
        targetWindowID = windowID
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
    }

    // MARK: - Tracking

    private func track() {
        guard let window, let id = targetWindowID else { return }

        guard let info = Self.info(of: id), info.isOnScreen, info.bounds.width > 1, info.bounds.height > 1 else {
            // Minimized, hidden, on another space or closed.
            if window.isVisible { DebugLog.log("overlay: hidden, window \(id) is not on screen") }
            window.orderOut(nil)
            isTargetVisible = false
            handle.hide()
            controlPanel?.hide()
            return
        }
        let bounds = info.bounds

        let wasVisible = window.isVisible
        let frame = Self.appKitFrame(fromDisplayRect: bounds)
        let resized = window.frame.size != frame.size
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }

        window.level = .normal
        if !isAbove(id) {
            DebugLog.log("overlay: reordered above window \(id)")
            window.order(.above, relativeTo: Int(id))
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
                     "overlay: target \(id), frame \(window.frame), visible \(window.isVisible), "
                     + "number \(window.windowNumber), above target \(isAbove(id)), "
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

    /// Converts from display coordinates (origin top left of the main display)
    /// to AppKit screen coordinates (origin bottom left of the main display).
    private static func appKitFrame(fromDisplayRect rect: CGRect) -> CGRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
