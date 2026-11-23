import CoreImage
import CoreMedia
import ScreenCaptureKit

/// A captured frame and where it was captured. Rectangles are in global
/// display coordinates (points, origin top left).
struct CapturedFrame {
    var image: CIImage
    /// The window's frame when the frame was captured.
    var window: CGRect
    /// The screen area the frame shows: the part of `window` on its display.
    var area: CGRect
    /// When the frame was captured, in host time (`mach_absolute_time`).
    var time: UInt64
}

/// Captures the screen area a window covers and delivers each changed frame
/// as a `CIImage`.
///
/// The area is captured (without Skärpning!'s own windows) rather than the
/// window alone: some apps draw content in separate windows or layers on top
/// of their window, e.g. the shared screen in a Slack huddle, which a window
/// capture misses. The area follows the window when it moves, is resized,
/// changes display or closes.
///
/// Callbacks are invoked on a private serial queue.
final class WindowCapture: NSObject {
    enum State: Equatable {
        case idle
        case capturing
        case failed(String)
    }

    /// Called for every frame whose content changed.
    var onFrame: ((CapturedFrame) -> Void)?
    /// Called when the capture state changes.
    var onStateChange: ((State) -> Void)?

    private let queue = DispatchQueue(label: "sharpen.capture", qos: .userInteractive)
    private var stream: SCStream?

    /// What is being captured: the area of `display` that the window covers,
    /// in global display coordinates (points, origin top left).
    private struct Source {
        var windowID: CGWindowID
        var display: SCDisplay
        var frame: CGRect
    }
    private var source: Source?
    /// Where the frames were captured, from `since` (host time) on.
    private struct Placement {
        var window: CGRect
        var area: CGRect
        var since: UInt64
    }
    /// Where frames are captured since the stream applied its current
    /// configuration, and where they were before. Frames that were captured
    /// earlier but delivered later have the previous placement.
    private var placement: Placement?
    private var previousPlacement: Placement?
    /// The window's frame when last tracked.
    private var lastTrackedFrame: CGRect?
    /// Follows the window.
    private var trackingTimer: DispatchSourceTimer?

    /// Starts capturing the area of the window with this ID.
    func capture(windowID: CGWindowID) {
        queue.async { [weak self] in self?.captureArea(of: windowID) }
    }

    func stop() {
        queue.async { [weak self] in self?.stopTracking() }
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
        onStateChange?(.idle)
    }

    // MARK: - Stream setup

    /// Captures the screen area the window covers. Call on `queue`.
    private func captureArea(of windowID: CGWindowID) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self else { return }
            self.queue.async {
                guard let content, let frame = Self.frame(of: windowID),
                      let display = Self.display(containing: frame, in: content.displays)
                else {
                    let reason = error?.localizedDescription ?? "The window or its display was not found"
                    DebugLog.log("capture: cannot capture window \(windowID): \(reason)")
                    self.onStateChange?(.failed(reason))
                    return
                }
                // Everything on the display except Sharpen's own windows, so
                // the overlay does not capture itself.
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let filter = SCContentFilter(display: display,
                                             excludingApplications: content.applications.filter { $0.processID == ownPID },
                                             exceptingWindows: [])
                self.source = Source(windowID: windowID, display: display, frame: frame)
                DebugLog.log("capture: capturing the area \(frame) of display \(display.displayID)")
                let (configuration, area) = self.areaConfiguration(frame: frame, display: display, filter: filter)
                self.run(filter: filter, configuration: configuration, window: frame, area: area)
                self.startTracking()
            }
        }
    }

    /// A configuration that captures the part of `frame` on `display`, and
    /// that part in global display coordinates.
    private func areaConfiguration(frame: CGRect, display: SCDisplay,
                                   filter: SCContentFilter) -> (SCStreamConfiguration, CGRect) {
        let area = frame.intersection(display.frame)
        let local = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let scale = CGFloat(filter.pointPixelScale)
        let config = makeConfiguration(pixelSize: CGSize(width: max(2, (local.width * scale).rounded()),
                                                         height: max(2, (local.height * scale).rounded())))
        config.sourceRect = local
        lastAreaFilter = filter
        return (config, area)
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let colorLock = ColorLock()
    /// For debug logging of changes in the frames' color space attachment.
    private var lastColorSpaceAttachment: String?

    /// The display filter of the current area capture.
    private var lastAreaFilter: SCContentFilter?

    /// Starts the stream, or switches the running one to `filter`.
    private func run(filter: SCContentFilter, configuration: SCStreamConfiguration, window: CGRect, area: CGRect) {
        if let stream {
            stream.updateContentFilter(filter) { _ in }
            update(stream, configuration: configuration, window: window, area: area)
        } else {
            placement = Placement(window: window, area: area, since: 0)
            previousPlacement = nil
            colorLock.reset()
            start(with: filter, configuration: configuration)
        }
    }

    /// Switches the stream to a configuration that captures `area` of the
    /// window at `window`.
    private func update(_ stream: SCStream, configuration: SCStreamConfiguration, window: CGRect, area: CGRect) {
        stream.updateConfiguration(configuration) { [weak self] error in
            let now = mach_absolute_time()
            if let error {
                DebugLog.log("capture: changing the area to \(area) failed: \(error)")
                return
            }
            self?.queue.async {
                guard let self else { return }
                self.previousPlacement = self.placement
                self.placement = Placement(window: window, area: area, since: now)
                // The colors of another area say nothing about this one.
                self.colorLock.reset()
            }
        }
    }

    // MARK: - Following the window

    private func startTracking() {
        guard trackingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0 / 30, repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in self?.track() }
        timer.resume()
        trackingTimer = timer
    }

    private func stopTracking() {
        trackingTimer?.cancel()
        trackingTimer = nil
        lastTrackedFrame = nil
    }

    /// Moves the captured area along with the window, once it keeps still:
    /// while it is moved or resized the overlay is hidden anyway.
    private func track() {
        guard let source, let stream else { return }
        let windowID = source.windowID, display = source.display, frame = source.frame
        guard let current = Self.frame(of: windowID) else {
            // The window was closed.
            DebugLog.log("capture: window \(windowID) is gone")
            stop()
            return
        }
        let previous = lastTrackedFrame
        lastTrackedFrame = current
        guard !Self.roughlyEqual(current, frame), let previous, Self.roughlyEqual(current, previous) else { return }
        if display.frame.contains(CGPoint(x: current.midX, y: current.midY)), let filter = lastAreaFilter {
            self.source = Source(windowID: windowID, display: display, frame: current)
            let (configuration, area) = areaConfiguration(frame: current, display: display, filter: filter)
            update(stream, configuration: configuration, window: current, area: area)
        } else {
            // Moved to another display.
            self.source = Source(windowID: windowID, display: display, frame: current)
            captureArea(of: windowID)
        }
    }

    /// The window's frame in global display coordinates (points, origin top left).
    private static func frame(of windowID: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let bounds = list.first?[kCGWindowBounds as String]
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds as! CFDictionary)
    }

    /// The display that contains most of `frame`.
    private static func display(containing frame: CGRect, in displays: [SCDisplay]) -> SCDisplay? {
        displays.max { a, b in
            let areaA = a.frame.intersection(frame), areaB = b.frame.intersection(frame)
            return areaA.width * areaA.height < areaB.width * areaB.height
        }
    }

    private static func roughlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    // MARK: - Stream

    private func start(with filter: SCContentFilter, configuration config: SCStreamConfiguration) {
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            onStateChange?(.failed(error.localizedDescription))
            return
        }
        self.stream = stream
        stream.startCapture { [weak self] error in
            guard let self else { return }
            if let error {
                self.stream = nil
                self.onStateChange?(.failed(error.localizedDescription))
            } else {
                self.onStateChange?(.capturing)
            }
        }
    }

    private func makeConfiguration(pixelSize: CGSize) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = Int(pixelSize.width)
        config.height = Int(pixelSize.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 4
        config.showsCursor = false
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best
        return config
    }
}

// MARK: - SCStreamOutput

extension WindowCapture: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachmentsArray.first
        else { return }

        guard let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        if DebugLog.isEnabled {
            DebugLog.log(every: 1, key: "capture.frame",
                         "capture: frame \(CVPixelBufferGetWidth(pixelBuffer))×\(CVPixelBufferGetHeight(pixelBuffer)), "
                         + "mean brightness and alpha of samples \(Self.sampleBrightness(pixelBuffer))")
        }

        // Some windows (e.g. Electron apps like Slack) are captured with a
        // transparent alpha channel even where they look opaque. Core Image
        // would treat the colors as premultiplied by that alpha and turn
        // them black, so the frame is made opaque.

        // Always read the frame as sRGB, the color space the stream is
        // configured for, whatever the buffer's attachments say.
        if DebugLog.isEnabled {
            let attached = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil)
                .map { "\(($0 as! CGColorSpace).name.map { $0 as String } ?? "unnamed")" } ?? "none"
            if attached != lastColorSpaceAttachment {
                DebugLog.log("capture: color space attachment \(attached) (was \(lastColorSpaceAttachment ?? "-"))")
                lastColorSpaceAttachment = attached
            }
        }
        var image = CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: Self.sRGB])
        image = image.settingAlphaOne(in: image.extent)
        image = colorLock.stabilized(image, buffer: pixelBuffer)

        // Frames captured before the stream applied the current placement
        // show the previous one.
        let time = info[.displayTime] as? UInt64
        let isEarlier = placement.map { time ?? .max < $0.since } ?? false
        guard let placement = isEarlier ? previousPlacement : placement else { return }
        onFrame?(CapturedFrame(image: image, window: placement.window, area: placement.area,
                               time: time ?? mach_absolute_time()))
    }
}

extension WindowCapture {
    /// Average brightness and alpha (0...255) of a grid of pixels, for
    /// diagnostics: tells whether captured frames are black or transparent.
    static func sampleBrightness(_ buffer: CVPixelBuffer) -> (brightness: Int, alpha: Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return (-1, -1) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0, alpha = 0, count = 0
        for gy in 1..<10 {
            for gx in 1..<10 {
                let offset = (height * gy / 10) * bytesPerRow + (width * gx / 10) * 4
                sum += (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
                alpha += Int(pixels[offset + 3])
                count += 1
            }
        }
        return (sum / count, alpha / count)
    }
}

// MARK: - SCStreamDelegate

extension WindowCapture: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stream === self.stream else { return }
        self.stream = nil
        queue.async { [weak self] in self?.stopTracking() }
        if (error as? SCStreamError)?.code == .userStopped {
            // Stopped from the screen recording indicator in the menu bar.
            DebugLog.log("capture: stopped by the user")
            onStateChange?(.idle)
        } else {
            onStateChange?(.failed(error.localizedDescription))
        }
    }
}

/// Cancels slight shifts of the whole image's color between frames.
///
/// The capture of some content flips between two renderings with slightly
/// different colors every few seconds, e.g. Slack's video of a shared
/// screen (about half a level on average), which showed as the whole
/// overlay flickering while the window on screen did not. When most of a
/// frame is unchanged apart from a common small offset, the offset is
/// taken off again, so the colors stay those of the first frame. Real
/// changes move too many samples too far and are not touched.
final class ColorLock {
    /// Grid of samples compared between frames.
    private static let grid = 64
    /// Samples differing by at most this many levels may be a shift.
    private static let maximumShift = 6.0
    /// Fraction of samples that must move together for a shift.
    private static let requiredFraction = 0.8

    /// Offset (levels, per channel) added to the current frame.
    private var offset = [0.0, 0.0, 0.0]
    /// Samples of the last frame whose content changed, as shown (with the
    /// offset applied then). Frames are matched to it, not to the previous
    /// frame, so that the correction cannot swing back and forth.
    private var reference: [[Double]] = []

    /// Forgets the reference and the offset, so the next frame is taken as
    /// it is. Call when the captured area changes: an offset found while
    /// the window moved (when frames show what passes behind it, and much of
    /// a dark screen may change a little) would otherwise stay and tint
    /// every later frame.
    func reset() {
        offset = [0, 0, 0]
        reference = []
    }

    func stabilized(_ image: CIImage, buffer: CVPixelBuffer) -> CIImage {
        let raw = Self.samples(buffer)
        guard reference.count == raw.count, !raw.isEmpty else {
            offset = [0, 0, 0]
            reference = raw
            return image
        }

        // Per channel: the offset that matches the samples that barely moved
        // to the reference.
        var matching = [0.0, 0.0, 0.0]
        for channel in 0..<3 {
            let differences = zip(reference, raw).map { $0[channel] - $1[channel] }
            let small = differences.filter { abs($0) <= Self.maximumShift }.sorted()
            guard Double(small.count) >= Self.requiredFraction * Double(differences.count) else {
                // The content changed: it becomes the new reference, shown
                // with the current offset.
                reference = raw.map { sample in (0..<3).map { sample[$0] + offset[$0] } }
                return corrected(image)
            }
            matching[channel] = small[small.count / 2]
        }
        if matching != offset {
            DebugLog.log(every: 1, key: "colorlock", String(format: "capture: color offset %.0f %.0f %.0f",
                                                            matching[0], matching[1], matching[2]))
        }
        offset = matching
        return corrected(image)
    }

    private func corrected(_ image: CIImage) -> CIImage {
        guard offset.contains(where: { $0 != 0 }) else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputBiasVector": CIVector(x: offset[0] / 255, y: offset[1] / 255, z: offset[2] / 255, w: 0),
        ]).cropped(to: image.extent)
    }

    /// RGB samples (0...255) of a grid over a BGRA buffer.
    private static func samples(_ buffer: CVPixelBuffer) -> [[Double]] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var result: [[Double]] = []
        result.reserveCapacity(grid * grid)
        for gy in 0..<grid {
            for gx in 0..<grid {
                let offset = (height * (2 * gy + 1) / (2 * grid)) * bytesPerRow + (width * (2 * gx + 1) / (2 * grid)) * 4
                result.append([Double(pixels[offset + 2]), Double(pixels[offset + 1]), Double(pixels[offset])])
            }
        }
        return result
    }
}
