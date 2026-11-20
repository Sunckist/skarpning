import AppKit
import MetalKit

/// Shows the enhanced image in a borderless, click-through window placed
/// exactly on top of the captured window, so it works like a filter.
///
/// The overlay is not part of the capture: a single-window capture only
/// contains the chosen window.
final class OverlayController {
    private let renderer: FrameRenderer
    private var window: NSWindow?
    private var view: MTKView?
    private var timer: Timer?

    /// The captured window, found by matching its position on screen.
    private var targetWindowID: CGWindowID?
    /// Latest position reported by the capture, used until the window is found.
    private var reportedRect: CGRect?

    init(renderer: FrameRenderer) {
        self.renderer = renderer
    }

    var isShown: Bool { window != nil }

    func show() {
        guard window == nil else { return }
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.collectionBehavior = [.ignoresCycle, .fullScreenAuxiliary]
        window.title = "Sharpen Overlay"

        let view = MTKView(frame: .zero)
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
        track()
    }

    // MARK: - Tracking

    private func track() {
        guard let window else { return }

        var bounds = reportedRect
        if let id = targetWindowID {
            guard let info = Self.info(of: id), info.isOnScreen else {
                // Minimized, hidden or on another space.
                window.orderOut(nil)
                return
            }
            bounds = info.bounds
        }
        guard let bounds, bounds.width > 1, bounds.height > 1 else {
            window.orderOut(nil)
            return
        }

        let frame = Self.appKitFrame(fromDisplayRect: bounds)
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }

        if let id = targetWindowID {
            window.level = .normal
            if !isDirectlyAbove(id) {
                window.order(.above, relativeTo: Int(id))
            }
        } else {
            // Without the window's identity the overlay cannot be ordered
            // relative to it; keep it on top instead.
            window.level = .floating
            if !window.isVisible { window.orderFront(nil) }
        }
    }

    /// Whether the overlay is the window right above `id`.
    private func isDirectlyAbove(_ id: CGWindowID) -> Bool {
        guard let window, window.isVisible,
              let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], id) as? [[String: Any]]
        else { return false }
        // Front to back, so the last entry is the one directly above.
        let nearest = above.last { ($0[kCGWindowLayer as String] as? Int) == 0 }
        return (nearest?[kCGWindowNumber as String] as? Int) == window.windowNumber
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
