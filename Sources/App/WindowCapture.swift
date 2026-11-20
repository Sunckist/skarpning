import CoreImage
import CoreMedia
import ScreenCaptureKit

/// Captures a single window chosen with the system content sharing picker and
/// delivers each changed frame as a `CIImage`.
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
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
        picker.isActive = false
        onStateChange?(.idle)
    }

    // MARK: - Stream setup

    private func start(with filter: SCContentFilter) {
        let config = makeConfiguration(pixelSize: Self.pixelSize(of: filter))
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

        if let rectValue = info[.screenRect],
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
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        image = image.settingAlphaOne(in: image.extent)

        // The window content may not fill the whole buffer (e.g. right after
        // the window was resized). Crop to the content and ask for a new size.
        if let rectValue = info[.contentRect],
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
            if let current = self.stream {
                let config = self.makeConfiguration(pixelSize: Self.pixelSize(of: filter))
                current.updateContentFilter(filter) { _ in }
                current.updateConfiguration(config) { _ in }
            } else {
                self.start(with: filter)
            }
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        onStateChange?(.failed(error.localizedDescription))
    }
}
