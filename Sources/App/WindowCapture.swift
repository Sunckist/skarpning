import CoreImage
import CoreMedia
import ScreenCaptureKit

/// Captures a window chosen with the system content sharing picker and
/// delivers each changed frame as a `CIImage`.
///
/// From macOS 15.2, where the picker tells which window was chosen, the
/// screen area the window covers is captured (without Sharpen's own windows)
/// rather than the window alone. Some apps draw content in separate windows
/// or layers on top of their window, e.g. the shared screen in a Slack
/// huddle, which a window capture misses. The area follows the window when
/// it moves or is resized.
///
/// Callbacks are invoked on a private serial queue.
final class WindowCapture: NSObject {
    enum State: Equatable {
        case idle
        case capturing
        case failed(String)
    }

    /// Called for every frame whose content changed.
    var onFrame: ((CIImage) -> Void)?
    /// Called with the captured window's position on screen (global display
    /// coordinates in points, origin top left), also for frames without new
    /// content, so that moving the window is noticed.
    var onScreenRect: ((CGRect) -> Void)?
    /// Called when the capture state changes.
    var onStateChange: ((State) -> Void)?

    private let queue = DispatchQueue(label: "sharpen.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var configuredSize = CGSize.zero
    private var lastResize = Date.distantPast

    /// What is being captured.
    private enum Source {
        /// The window's own content (before macOS 15.2).
        case window
        /// The area of `display` that the window covers, in global display
        /// coordinates (points, origin top left).
        case area(windowID: CGWindowID, display: SCDisplay, frame: CGRect)
    }
    private var source = Source.window
    /// Follows the window in area capture.
    private var trackingTimer: DispatchSourceTimer?

    private var picker: SCContentSharingPicker { .shared }

    override init() {
        super.init()
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow]
        if let bundleID = Bundle.main.bundleIdentifier {
            config.excludedBundleIDs = [bundleID]
        }
        picker.defaultConfiguration = config
        picker.maximumStreamCount = 1
        picker.add(self)
    }

    deinit {
        picker.remove(self)
    }

    func presentPicker() {
        picker.isActive = true
        if let stream {
            picker.present(for: stream, using: .window)
        } else {
            picker.present(using: .window)
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopTracking() }
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
        picker.isActive = false
        onStateChange?(.idle)
    }

    // MARK: - Stream setup

    /// Captures the window of `filter` itself.
    private func captureWindow(_ filter: SCContentFilter) {
        stopTracking()
        source = .window
        run(filter: filter, configuration: makeConfiguration(pixelSize: Self.pixelSize(of: filter)))
    }

    /// Captures the screen area the window covers, or the window itself if
    /// the area cannot be set up. Call on `queue`.
    private func captureArea(of windowID: CGWindowID, fallback: SCContentFilter?) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self else { return }
            self.queue.async {
                guard let content, let frame = Self.frame(of: windowID),
                      let display = Self.display(containing: frame, in: content.displays)
                else {
                    DebugLog.log("capture: area capture unavailable (\(error.map { "\($0)" } ?? "window or display not found")), capturing the window")
                    if let fallback { self.captureWindow(fallback) }
                    return
                }
                // Everything on the display except Sharpen's own windows, so
                // the overlay does not capture itself.
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let filter = SCContentFilter(display: display,
                                             excludingApplications: content.applications.filter { $0.processID == ownPID },
                                             exceptingWindows: [])
                self.source = .area(windowID: windowID, display: display, frame: frame)
                DebugLog.log("capture: capturing the area \(frame) of display \(display.displayID)")
                self.run(filter: filter, configuration: self.areaConfiguration(frame: frame, display: display, filter: filter))
                self.onScreenRect?(frame)
                self.startTracking()
            }
        }
    }

    private func areaConfiguration(frame: CGRect, display: SCDisplay, filter: SCContentFilter) -> SCStreamConfiguration {
        let local = frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            .intersection(CGRect(origin: .zero, size: display.frame.size))
        let scale = CGFloat(filter.pointPixelScale)
        let config = makeConfiguration(pixelSize: CGSize(width: max(2, (local.width * scale).rounded()),
                                                         height: max(2, (local.height * scale).rounded())))
        config.sourceRect = local
        lastAreaFilter = filter
        return config
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let colorLock = ColorLock()
    /// For debug logging of changes in the frames' color space attachment.
    private var lastColorSpaceAttachment: String?

    /// The display filter of the current area capture.
    private var lastAreaFilter: SCContentFilter?

    /// Starts the stream, or switches the running one to `filter`.
    private func run(filter: SCContentFilter, configuration: SCStreamConfiguration) {
        if let stream {
            stream.updateContentFilter(filter) { _ in }
            stream.updateConfiguration(configuration) { _ in }
        } else {
            start(with: filter, configuration: configuration)
        }
    }

    // MARK: - Following the window

    private func startTracking() {
        guard trackingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.track() }
        timer.resume()
        trackingTimer = timer
    }

    private func stopTracking() {
        trackingTimer?.cancel()
        trackingTimer = nil
    }

    /// Moves the captured area along with the window.
    private func track() {
        guard case .area(let windowID, let display, let frame) = source, stream != nil else { return }
        guard let current = Self.frame(of: windowID) else {
            // The window was closed.
            DebugLog.log("capture: window \(windowID) is gone")
            stop()
            return
        }
        onScreenRect?(current)
        guard !Self.roughlyEqual(current, frame) else { return }
        if display.frame.contains(CGPoint(x: current.midX, y: current.midY)), let filter = lastAreaFilter {
            source = .area(windowID: windowID, display: display, frame: current)
            stream?.updateConfiguration(areaConfiguration(frame: current, display: display, filter: filter)) { _ in }
        } else {
            // Moved to another display.
            source = .area(windowID: windowID, display: display, frame: current)
            captureArea(of: windowID, fallback: nil)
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
        configuredSize = pixelSize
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

    private static func pixelSize(of filter: SCContentFilter) -> CGSize {
        let scale = CGFloat(filter.pointPixelScale)
        return CGSize(width: max(2, (filter.contentRect.width * scale).rounded()),
                      height: max(2, (filter.contentRect.height * scale).rounded()))
    }

    /// Re-configures the stream when the captured window has been resized, so
    /// frames always have the window's native pixel size.
    private func resizeIfNeeded(nativeSize: CGSize) {
        guard let stream,
              abs(nativeSize.width - configuredSize.width) > 2 || abs(nativeSize.height - configuredSize.height) > 2,
              Date().timeIntervalSince(lastResize) > 0.25
        else { return }
        lastResize = Date()
        let size = CGSize(width: max(2, nativeSize.width.rounded()), height: max(2, nativeSize.height.rounded()))
        stream.updateConfiguration(makeConfiguration(pixelSize: size)) { _ in }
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

        let isWindowCapture: Bool
        if case .window = source { isWindowCapture = true } else { isWindowCapture = false }

        // In area capture, the tracking timer reports the window's position.
        if isWindowCapture, let rectValue = info[.screenRect],
           let screenRect = CGRect(dictionaryRepresentation: rectValue as! CFDictionary) {
            onScreenRect?(screenRect)
        }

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

        // The window content may not fill the whole buffer (e.g. right after
        // the window was resized). Crop to the content and ask for a new size.
        if isWindowCapture, let rectValue = info[.contentRect],
           let contentRect = CGRect(dictionaryRepresentation: rectValue as! CFDictionary),
           let scaleFactor = info[.scaleFactor] as? CGFloat,
           let contentScale = info[.contentScale] as? CGFloat,
           contentScale > 0 {
            let extent = image.extent
            let width = min(extent.width, (contentRect.width * scaleFactor).rounded())
            let height = min(extent.height, (contentRect.height * scaleFactor).rounded())
            if width >= 2, height >= 2, width < extent.width - 1 || height < extent.height - 1 {
                // CIImage has its origin in the lower left corner.
                let crop = CGRect(x: 0, y: extent.height - height, width: width, height: height)
                image = image.cropped(to: crop)
                    .transformed(by: CGAffineTransform(translationX: 0, y: -crop.minY))
            }
            resizeIfNeeded(nativeSize: CGSize(width: contentRect.width * scaleFactor / contentScale,
                                              height: contentRect.height * scaleFactor / contentScale))
        }

        onFrame?(image)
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
        onStateChange?(.failed(error.localizedDescription))
    }
}

// MARK: - SCContentSharingPickerObserver

extension WindowCapture: SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if self.stream == nil {
            picker.isActive = false
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        queue.async { [weak self] in
            guard let self else { return }
            if #available(macOS 15.2, *), let window = filter.includedWindows.first {
                self.captureArea(of: window.windowID, fallback: filter)
            } else {
                self.captureWindow(filter)
            }
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        onStateChange?(.failed(error.localizedDescription))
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
