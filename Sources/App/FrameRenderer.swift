import CoreImage
import MetalKit

enum ViewMode: String, CaseIterable, Identifiable {
    case enhanced
    case split
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .enhanced: "Enhanced"
        case .split: "Compare"
        case .original: "Original"
        }
    }
}

/// Draws the most recent captured frame into an `MTKView` or a `SurfaceView`,
/// scaled to fit and enhanced according to the current settings.
///
/// Rendering is on demand: the view only redraws when a new frame arrives or
/// a setting or the view size changes.
final class FrameRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let enhancer = Enhancer()

    private let lock = NSLock()
    private var latestFrame: CIImage?
    /// The latest frame restored by the model; may lag behind `latestFrame`.
    private var latestRestored: CIImage?
    /// The views drawn into: the preview and, in overlay mode, the overlay.
    private let views = NSHashTable<NSView>.weakObjects()

    // Settings, only touched on the main thread (like `draw(in:)`).
    var params = EnhanceParams.default { didSet { requestRedraw() } }
    var mode = ViewMode.enhanced { didSet { requestRedraw() } }
    /// Position of the compare divider as a fraction of the view width.
    var splitFraction: CGFloat = 0.5 { didSet { requestRedraw() } }
    /// Measured edge width of the captured frames, used in auto mode.
    var estimatedEdgeWidth: Double? { didSet { requestRedraw() } }
    /// Show the model's restoration instead of the filter, once there is one.
    var useModel = false { didSet { requestRedraw() } }

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.ciContext = CIContext(mtlCommandQueue: queue, options: Enhancer.contextOptions)
        super.init()
    }

    func attach(to view: MTKView) {
        view.device = device
        view.delegate = self
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = colorSpace
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        views.add(view)
    }

    func attach(to view: SurfaceView) {
        view.renderer = self
        views.add(view)
    }

    func detach(from view: NSView) {
        views.remove(view)
        if let view = view as? MTKView, view.delegate === self {
            view.delegate = nil
        }
        if let view = view as? SurfaceView, view.renderer === self {
            view.renderer = nil
        }
    }

    /// Hands over a new frame. May be called from any thread.
    func submit(_ frame: CIImage) {
        lock.lock()
        latestFrame = frame
        lock.unlock()
        requestRedraw()
    }

    /// Hands over a frame restored by the model. May be called from any thread.
    func submitRestored(_ frame: CIImage) {
        lock.lock()
        latestRestored = frame
        lock.unlock()
        requestRedraw()
    }

    /// The most recent captured frame. May be called from any thread.
    var currentFrame: CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return latestFrame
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

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.needsDisplay = true
    }

    func draw(in view: MTKView) {
        let viewName = view.window?.title ?? "?"
        guard let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            DebugLog.log(every: 1, key: "draw.nodrawable.\(viewName)",
                         "draw [\(viewName)]: no drawable, drawable size \(view.drawableSize)")
            return
        }
        let size = view.drawableSize
        render(size: size, backingScale: view.window?.backingScaleFactor ?? 2,
               to: { drawable.texture }, pixelFormat: view.colorPixelFormat,
               commandBuffer: commandBuffer, viewName: viewName)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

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
        commandBuffer.addCompletedHandler { [weak view] _ in
            DispatchQueue.main.async { view?.show(buffer) }
        }
        commandBuffer.commit()
    }

    /// Encodes rendering of the current frame, composed for a target of
    /// `size` pixels, into `commandBuffer`.
    private func render(size: CGSize, backingScale: CGFloat, to texture: @escaping () -> MTLTexture,
                        pixelFormat: MTLPixelFormat, commandBuffer: MTLCommandBuffer, viewName: String) {
        lock.lock()
        let frame = latestFrame
        let restored = useModel ? latestRestored : nil
        lock.unlock()

        DebugLog.log(every: 1, key: "draw.\(viewName)",
                     "draw [\(viewName)]: target \(size), frame \(frame.map { "\($0.extent.size)" } ?? "nil"), mode \(mode)")
        let target = CGRect(origin: .zero, size: size)
        // Blue in debug mode: the view draws, but has no frame to show.
        let backgroundColor = DebugLog.isEnabled
            ? CIColor(red: 0, green: 0, blue: 0.6) : CIColor(red: 0.1, green: 0.1, blue: 0.1)
        let background = CIImage(color: backgroundColor).cropped(to: target)

        var output = background
        if let frame, frame.extent.width > 0, frame.extent.height > 0 {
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
    private func composeFrame(_ frame: CIImage, restored: CIImage?, in size: CGSize, backingScale: CGFloat) -> CIImage {
        let scale = min(size.width / frame.extent.width, size.height / frame.extent.height)
        let params = self.params.resolved(estimatedEdgeWidth: estimatedEdgeWidth)

        /// The model's restoration if there is one of the same size, else the filter.
        func improved() -> CIImage {
            if let restored, restored.extent.size == frame.extent.size {
                return ImageScaling.lanczos(restored, scale: scale)
            }
            return enhancer.enhance(frame, scale: scale, params: params)
        }

        func placed(_ image: CIImage) -> CIImage {
            let offset = CGPoint(x: ((size.width - image.extent.width) / 2).rounded(),
                                 y: ((size.height - image.extent.height) / 2).rounded())
            return image.transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
        }

        switch mode {
        case .original:
            return placed(ImageScaling.lanczos(frame, scale: scale))
        case .enhanced:
            return placed(improved())
        case .split:
            // Original on the left, enhanced on the right of the divider.
            let original = placed(ImageScaling.lanczos(frame, scale: scale))
            let enhanced = placed(improved())
            let x = (size.width * splitFraction).rounded()
            let right = CGRect(x: x, y: 0, width: size.width - x, height: size.height)
            let lineWidth = max(1, backingScale.rounded())
            let divider = CIImage(color: CIColor(red: 1, green: 0.8, blue: 0, alpha: 0.9))
                .cropped(to: CGRect(x: x - lineWidth / 2, y: 0, width: lineWidth, height: size.height))
            return divider
                .composited(over: enhanced.cropped(to: right))
                .composited(over: original)
        }
    }
}
