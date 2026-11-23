import AppKit
import CoreImage
import IOSurface
import Metal

/// In the order of the toolbar buttons, which matches Compare's layout:
/// original on the left, sharpened on the right.
enum ViewMode: String, CaseIterable, Identifiable {
    case original
    case split
    case sharpened

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: "Original"
        case .split: "Compare"
        case .sharpened: "Skärpning!"
        }
    }
}

/// Draws the most recent captured frame into the overlay's `SurfaceView`,
/// scaled to fit: the model's restoration of it, the original, or both
/// side by side.
///
/// Rendering is on demand: the view only redraws when a new frame arrives or
/// a setting or the view size changes.
final class FrameRenderer {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private let lock = NSLock()
    private var latestFrame: CapturedFrame?
    /// The latest frame restored by the model; may lag behind `latestFrame`.
    private var latestRestored: CapturedFrame?
    /// The views drawn into (the overlay).
    private let views = NSHashTable<SurfaceView>.weakObjects()

    // Settings, only touched on the main thread (like `draw(in:)`).
    var mode = ViewMode.sharpened { didSet { requestRedraw() } }
    /// Position of the compare divider as a fraction of the view width.
    var splitFraction: CGFloat = 0.5 { didSet { requestRedraw() } }

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.ciContext = CIContext(mtlCommandQueue: queue, options: ImagePipeline.contextOptions)
    }

    func attach(to view: SurfaceView) {
        view.renderer = self
        views.add(view)
    }

    func detach(from view: SurfaceView) {
        views.remove(view)
        if view.renderer === self {
            view.renderer = nil
        }
    }

    /// Hands over a new frame. May be called from any thread.
    func submit(_ frame: CapturedFrame) {
        lock.lock()
        latestFrame = frame
        lock.unlock()
        requestRedraw()
    }

    /// Hands over a frame restored by the model, with where the frame it was
    /// restored from was captured. May be called from any thread.
    func submitRestored(_ frame: CapturedFrame) {
        lock.lock()
        latestRestored = frame
        lock.unlock()
        requestRedraw()
    }

    /// The most recent captured frame. May be called from any thread.
    var currentFrame: CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latestFrame
    }

    /// Whether the latest frame was captured with the window at `window`,
    /// at host time `since` or later, and, if `restored` and the sharpened
    /// image shows, whether the model has restored such a frame. Main thread.
    func hasFrame(of window: CGRect, since: UInt64, restored: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let latestFrame, Self.sameRect(latestFrame.window, window), latestFrame.time >= since
        else { return false }
        guard restored, mode != .original else { return true }
        return latestRestored.map { Self.matches($0, latestFrame) && $0.time >= since } ?? false
    }

    /// Whether `restored` was restored from a frame captured with the window
    /// at the same place as `frame`, so it can be shown in its place.
    private static func matches(_ restored: CapturedFrame, _ frame: CapturedFrame) -> Bool {
        sameRect(restored.window, frame.window) && sameRect(restored.area, frame.area)
            && restored.image.extent.size == frame.image.extent.size
    }

    private static func sameRect(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    func clear() {
        lock.lock()
        latestFrame = nil
        latestRestored = nil
        lock.unlock()
        requestRedraw()
    }

    func requestRedraw() {
        DispatchQueue.main.async { [weak self] in
            self?.views.allObjects.forEach { $0.needsDisplay = true }
        }
    }

    // MARK: - Drawing

    /// Renders into the next free surface of `view` and shows it when the GPU
    /// is done. Called by the view on the main thread.
    func draw(in view: SurfaceView) {
        let viewName = view.window?.title ?? "?"
        let size = view.pixelSize
        guard let buffer = view.takeBuffer(size: size, device: device) else {
            DebugLog.log(every: 1, key: "draw.nobuffer.\(viewName)", "draw [\(viewName)]: no buffer for size \(size)")
            return
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            view.renderDidFinish()
            return
        }
        render(size: size, backingScale: view.window?.backingScaleFactor ?? 2,
               to: { buffer.texture }, pixelFormat: buffer.texture.pixelFormat,
               commandBuffer: commandBuffer, viewName: viewName)
        commandBuffer.addCompletedHandler { [weak view] commandBuffer in
            if DebugLog.isEnabled {
                DebugLog.log(every: 1, key: "draw.done.\(viewName)",
                             "draw [\(viewName)]: GPU status \(commandBuffer.status.rawValue), "
                             + "error \(commandBuffer.error.map { "\($0)" } ?? "none"), "
                             + "surface \(IOSurfaceGetID(buffer.surface)) brightness \(Self.brightness(of: buffer.surface))")
            }
            DispatchQueue.main.async { view?.show(buffer) }
        }
        commandBuffer.commit()
    }

    /// Average brightness (0...255) of a grid of pixels in a BGRA surface,
    /// for diagnostics.
    static func brightness(of surface: IOSurface) -> Int {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let pixels = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        var sum = 0, count = 0
        for y in stride(from: 0, to: surface.height, by: 16) {
            for x in stride(from: 0, to: surface.width, by: 16) {
                let offset = y * surface.bytesPerRow + x * 4
                sum += (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
                count += 1
            }
        }
        return count > 0 ? sum / count : -1
    }

    /// Encodes rendering of the current frame, composed for a target of
    /// `size` pixels, into `commandBuffer`.
    private func render(size: CGSize, backingScale: CGFloat, to texture: @escaping () -> MTLTexture,
                        pixelFormat: MTLPixelFormat, commandBuffer: MTLCommandBuffer, viewName: String) {
        lock.lock()
        let frame = latestFrame
        let restored = latestRestored
        lock.unlock()

        DebugLog.log(every: 1, key: "draw.\(viewName)",
                     "draw [\(viewName)]: target \(size), frame \(frame.map { "\($0.image.extent) of \($0.area) in \($0.window)" } ?? "nil"), "
                     + "restored \(restored.map { "\($0.image.extent) of \($0.area) in \($0.window)" } ?? "nil"), mode \(mode)")
        let target = CGRect(origin: .zero, size: size)
        // Blue in debug mode: the view draws, but has no frame to show.
        let backgroundColor = DebugLog.isEnabled
            ? CIColor(red: 0, green: 0, blue: 0.6) : CIColor(red: 0.1, green: 0.1, blue: 0.1)
        let background = CIImage(color: backgroundColor).cropped(to: target)

        var output = background
        if let frame, frame.image.extent.width > 0, frame.image.extent.height > 0 {
            output = composeFrame(frame, restored: restored, in: size, backingScale: backingScale)
                .composited(over: background)
        }

        let destination = CIRenderDestination(
            width: Int(size.width),
            height: Int(size.height),
            pixelFormat: pixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: texture
        )
        destination.colorSpace = colorSpace
        do {
            _ = try ciContext.startTask(toRender: output, from: target, to: destination, at: .zero)
        } catch {
            DebugLog.log("draw [\(viewName)]: render failed: \(error)")
        }
    }

    /// Scales the frame to fit, centers it and applies the view mode.
    private func composeFrame(_ captured: CapturedFrame, restored: CapturedFrame?, in size: CGSize,
                              backingScale: CGFloat) -> CIImage {
        let frame = captured.image
        let scale = min(size.width / frame.extent.width, size.height / frame.extent.height)

        /// The model's restoration, or the original until the model has
        /// caught up with a frame of this area (or if there is no model).
        func sharpened() -> CIImage {
            let image = restored.flatMap { Self.matches($0, captured) ? $0.image : nil } ?? frame
            return ImagePipeline.lanczos(image, scale: scale)
        }

        func placed(_ image: CIImage) -> CIImage {
            let offset = CGPoint(x: ((size.width - image.extent.width) / 2).rounded(),
                                 y: ((size.height - image.extent.height) / 2).rounded())
            return image.transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
        }

        switch mode {
        case .original:
            return placed(ImagePipeline.lanczos(frame, scale: scale))
        case .sharpened:
            return placed(sharpened())
        case .split:
            // Original on the left, sharpened on the right of the divider.
            // The divider line itself is drawn by the overlay's handle.
            let original = placed(ImagePipeline.lanczos(frame, scale: scale))
            let right = CGRect(x: (size.width * splitFraction).rounded(), y: 0, width: size.width, height: size.height)
            return placed(sharpened()).cropped(to: right).composited(over: original)
        }
    }
}
