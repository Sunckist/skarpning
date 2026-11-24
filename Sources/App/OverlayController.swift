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
    /// Tracks the captured window closely for a moment after clicks and app
    /// switches, see `trackClosely()`.
    private var closeTimer: Timer?
    private var closeTrackingEnd = Date.distantPast
    private var mouseMonitor: Any?
    private var dragMonitor: Any?
    /// Where the left mouse button was pressed in the captured window, in
    /// AppKit screen coordinates, while it is down.
    private var pressLocation: CGPoint?
    /// Whether the mouse is dragging in the captured window, e.g. panning a
    /// zoomed-in share. Every move changes the whole image, which the model
    /// cannot restore as fast as the window draws it, so the overlay is
    /// hidden meanwhile, like while the window is moved.
    private var isDraggingInTarget = false
    private var activationObserver: NSObjectProtocol?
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

    /// The captured window's bounds when last tracked, and since when it
    /// has kept them.
    private var lastBounds: CGRect?
    private var steadySince = Date.distantPast
    /// Host time from which on captured frames show the window as it is
    /// now: after it last moved, or came out from under other apps' windows.
    private var freshSince: UInt64 = 0
    /// Whether windows of other apps covered the captured window when last
    /// tracked. The capture then shows them.
    private var isCoveredByOtherApps = false
    /// Whether the overlay, shown transparent, fades in once it has drawn
    /// its first frame.
    private var fadesInOnNextFrame = false

    init(renderer: FrameRenderer) {
        self.renderer = renderer
    }

    var isShown: Bool { window != nil }

    /// Whether the captured window is on screen and keeps still, so that the
    /// overlay shows or is about to (false while the window is minimized,
    /// hidden, on another space, being moved or resized, or dragged in).
    private(set) var isTargetSteady = true {
        didSet { if isTargetSteady != oldValue { onTargetSteadinessChange?() } }
    }
    /// Called on the main thread when `isTargetSteady` changes.
    var onTargetSteadinessChange: (() -> Void)?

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
        // Without this, macOS animates the overlay in, growing from the
        // middle, each time it shows again after the window was moved.
        window.animationBehavior = .none
        window.title = "Sharpen Overlay"
        if DebugLog.isEnabled {
            // Pink means the Metal view does not draw at all.
            window.backgroundColor = .systemPink
        }

        let view = SurfaceView(frame: .zero)
        renderer.attach(to: view)
        view.onShow = { [weak self] in self?.frameShown() }
        window.contentView = view

        self.window = window
        self.view = view

        // Follow the captured window when it moves, resizes or changes order.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            self?.track()
        }
        // A click in the captured window, or switching to its app, brings it
        // in front of the overlay.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in self?.trackClosely()
        }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
            [weak self] event in self?.handleLeftMouse(event)
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.trackClosely() }
        track()
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        closeTimer?.invalidate()
        closeTimer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        dragMonitor = nil
        pressLocation = nil
        isDraggingInTarget = false
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        if let view {
            renderer.detach(from: view)
        }
        handle.hide()
        controlPanel?.hide()
        window?.orderOut(nil)
        window = nil
        view = nil
        targetWindowID = nil
        lastBounds = nil
    }

    // MARK: - Tracking

    /// How long the window must keep still before the overlay shows again.
    private static let minimumSteadyTime: TimeInterval = 0.1
    /// How long the overlay waits for the model to restore the first frame
    /// of the window's new area before it shows the original instead.
    private static let restorationWaitTime: TimeInterval = 0.5
    /// How long the overlay waits for a frame of the window's new area at
    /// all before it shows whatever it has, so it cannot stay hidden.
    private static let frameWaitTime: TimeInterval = 1

    private func track() {
        guard let window, let id = targetWindowID else { return }

        guard let info = Self.info(of: id), info.isOnScreen, let area = Self.capturedPart(of: info.bounds),
              area.width > 1, area.height > 1 else {
            // Minimized, hidden, on another space or closed.
            if window.isVisible { DebugLog.log("overlay: hidden, window \(id) is not on screen") }
            conceal()
            isTargetSteady = false
            lastBounds = nil
            return
        }
        let bounds = info.bounds

        // While the window is moved or resized, the overlay cannot keep up
        // with it, and the capture still shows the area the window left, so
        // the overlay is hidden and the window itself shows.
        if bounds != lastBounds {
            if window.isVisible { DebugLog.log("overlay: hidden while window \(id) moves to \(bounds)") }
            conceal()
            isTargetSteady = false
            lastBounds = bounds
            steadySince = Date()
            freshSince = mach_absolute_time()
            return
        }
        if isDraggingInTarget {
            conceal()
            isTargetSteady = false
            return
        }
        isTargetSteady = true

        // When windows of other apps no longer cover the window, e.g. because
        // it was brought to the front, the latest frames still show them, so
        // the overlay waits for new ones like after a move.
        let covering = Self.coveringWindows(id, bounds: bounds, ownerPID: info.ownerPID)
        let isCovered = covering.ofOtherApps
        defer { isCoveredByOtherApps = isCovered }
        if isCoveredByOtherApps && !isCovered {
            freshSince = mach_absolute_time()
            if window.isVisible {
                DebugLog.log("overlay: hidden until window \(id), no longer covered, is captured again")
                conceal()
                steadySince = Date()
                return
            }
        }

        let wasVisible = window.isVisible
        if !wasVisible {
            // Not while a mouse button is down: the window may still be
            // dragged, even if it keeps still for the moment.
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            // Show again once a frame of the window at its new place,
            // restored by the model, is ready, so that nothing out of place
            // flashes up.
            let steadyTime = Date().timeIntervalSince(steadySince)
            let ready = renderer.hasFrame(of: bounds, since: freshSince, restored: steadyTime < Self.restorationWaitTime)
            guard steadyTime >= Self.minimumSteadyTime, ready || steadyTime >= Self.frameWaitTime else { return }
            DebugLog.log("overlay: shown over window \(id) at \(area) after \(Int(steadyTime * 1000)) ms"
                         + (ready ? "" : " without a frame of it"))
            // Shown transparent, and faded in once it has drawn, so that it
            // blends from the window below to the sharpened image.
            setAlpha(0)
            fadesInOnNextFrame = true
        }

        // Only the part of the window on its display is captured, so the
        // overlay covers only that part.
        let frame = Self.appKitFrame(fromDisplayRect: area)
        let resized = window.frame.size != frame.size
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }

        // While the window's app is active and no other window covers the
        // window, the overlay floats above normal windows: a click in the
        // window brings it to the front, and would otherwise put it in front
        // of the overlay for a moment. Otherwise the overlay is a normal
        // window just above the captured one, so other windows can be in
        // front of it.
        let isAppActive = info.ownerPID.map { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t($0) }
            ?? false
        let level: NSWindow.Level = isAppActive && !covering.any ? .floating : .normal
        if window.level != level {
            DebugLog.log("overlay: level \(level == .floating ? "floating" : "normal") over window \(id)")
            window.level = level
            // A new level puts the overlay in front of all windows of that
            // level, so it is ordered just above the captured window again.
            if window.isVisible { window.order(.above, relativeTo: Int(id)) }
        }
        if !isAbove(id) {
            DebugLog.log("overlay: reordered above window \(id)")
            window.order(.above, relativeTo: Int(id))
        }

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

    /// Takes the overlay and its controls off screen. The overlay's image is
    /// dropped, so that it shows transparent, not out of place or stretched,
    /// until the next frame is drawn when it shows again.
    private func conceal() {
        guard let window else { return }
        fadesInOnNextFrame = false
        if window.isVisible {
            window.orderOut(nil)
            view?.clear()
        }
        handle.hide()
        controlPanel?.hide()
    }

    /// How long the overlay takes to fade in.
    private static let fadeInDuration: TimeInterval = 0.15

    /// Fades the overlay in if it waits for its first frame.
    private func frameShown() {
        guard fadesInOnNextFrame, let window, window.isVisible else { return }
        fadesInOnNextFrame = false
        setAlpha(1, duration: Self.fadeInDuration)
    }

    /// Sets the opacity of the overlay and its controls, at once (ending a
    /// fade in progress) or fading over `duration`.
    private func setAlpha(_ alpha: CGFloat, duration: TimeInterval = 0) {
        let windows = [window, controlPanel?.window, handle.window].compactMap { $0 }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            for window in windows {
                window.animator().alphaValue = alpha
            }
        }
    }

    /// How long and how often the window is tracked after a click or an
    /// app switch.
    private static let closeTrackingDuration: TimeInterval = 0.4
    private static let closeTrackingInterval: TimeInterval = 1.0 / 120

    /// Tracks the window often for a moment, so that the overlay is put back
    /// in front of it quickly when a click or an app switch brings it to the
    /// front, instead of disappearing for up to a tracking interval.
    private func trackClosely() {
        closeTrackingEnd = Date().addingTimeInterval(Self.closeTrackingDuration)
        guard closeTimer == nil else { return }
        closeTimer = Timer.scheduledTimer(withTimeInterval: Self.closeTrackingInterval, repeats: true) {
            [weak self] timer in
            guard let self, Date() < self.closeTrackingEnd else {
                timer.invalidate()
                self?.closeTimer = nil
                return
            }
            self.track()
        }
    }

    /// How far the mouse must move with the button down before it counts as
    /// dragging, in points, so that clicks do not hide the overlay.
    private static let dragThreshold: CGFloat = 4
    /// Host time of the last mouse move of the current drag.
    private var lastDragTime: UInt64 = 0

    /// Hides the overlay while the left mouse button drags in the captured
    /// window, and lets it show again, once the model has restored a frame
    /// of where the drag ended, when the button is released. Only sees
    /// events sent to other apps, so not drags of the divider handle.
    private func handleLeftMouse(_ event: NSEvent) {
        let location = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            // In the captured window, not in another app's window in front of
            // it. The captured window's app may draw parts of it in windows of
            // its own, like Slack the shared screen, so any of its windows count.
            pressLocation = nil
            guard let window, window.frame.contains(location),
                  let owner = targetWindowID.flatMap({ Self.info(of: $0)?.ownerPID }),
                  Self.ownerOfFrontmostWindow(at: CGPoint(x: location.x, y: Self.mainHeight - location.y)) == owner
            else { return }
            pressLocation = location
        case .leftMouseDragged:
            guard let pressLocation else { return }
            if !isDraggingInTarget {
                guard hypot(location.x - pressLocation.x, location.y - pressLocation.y) >= Self.dragThreshold
                else { return }
                DebugLog.log("overlay: hidden while dragging in window \(targetWindowID.map { "\($0)" } ?? "?")")
                isDraggingInTarget = true
                track()
            }
            lastDragTime = mach_absolute_time()
        case .leftMouseUp:
            pressLocation = nil
            guard isDraggingInTarget else { return }
            isDraggingInTarget = false
            // Frames captured after the last move show where the drag ended.
            freshSince = lastDragTime
            steadySince = Date()
            track()
        default:
            break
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
        var ownerPID: Int?
    }

    private static func info(of id: CGWindowID) -> WindowInfo? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let entry = list.first,
              let boundsValue = entry[kCGWindowBounds as String],
              let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary)
        else { return nil }
        return WindowInfo(bounds: bounds, isOnScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false,
                          ownerPID: entry[kCGWindowOwnerPID as String] as? Int)
    }

    /// Whether normal windows (other than Skärpning!'s) are in front of the
    /// window `id` and overlap `bounds`: any, and any of another app than
    /// the window's own (`ownerPID`).
    private static func coveringWindows(_ id: CGWindowID, bounds: CGRect,
                                        ownerPID: Int?) -> (any: Bool, ofOtherApps: Bool) {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], id) as? [[String: Any]]
        else { return (false, false) }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        let covering = above.filter { entry in
            let pid = entry[kCGWindowOwnerPID as String] as? Int
            guard (entry[kCGWindowLayer as String] as? Int) == 0, pid != ownPID,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let other = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary)
            else { return false }
            return !other.intersection(bounds).isEmpty
        }
        return (!covering.isEmpty,
                covering.contains { ($0[kCGWindowOwnerPID as String] as? Int) != ownerPID })
    }

    /// The process owning the frontmost normal window (other than
    /// Skärpning!'s) at `point`, in global display coordinates.
    private static func ownerOfFrontmostWindow(at point: CGPoint) -> Int? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        for entry in list {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int, pid != ownPID,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary),
                  bounds.contains(point)
            else { continue }
            return pid
        }
        return nil
    }

    private static var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// The part of `bounds` (global display coordinates) on the display
    /// that shows most of it, like the part `WindowCapture` captures.
    private static func capturedPart(of bounds: CGRect) -> CGRect? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count))
            .map { CGDisplayBounds($0).intersection(bounds) }
            .filter { !$0.isNull }
            .max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Converts from display coordinates (origin top left of the main display)
    /// to AppKit screen coordinates (origin bottom left of the main display).
    private static func appKitFrame(fromDisplayRect rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
