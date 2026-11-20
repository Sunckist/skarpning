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

/// Draws the most recent captured frame into an `MTKView`, scaled to fit and
/// enhanced according to the current settings.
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
    /// The views drawn into: the preview and, in overlay mode, the overlay.
    private let views = NSHashTable<MTKView>.weakObjects()

    // Settings, only touched on the main thread (like `draw(in:)`).
    var params = EnhanceParams.default { didSet { requestRedraw() } }
    var mode = ViewMode.enhanced { didSet { requestRedraw() } }
    /// Position of the compare divider as a fraction of the view width.
    var splitFraction: CGFloat = 0.5 { didSet { requestRedraw() } }
    /// Measured edge width of the captured frames, used in auto mode.
    var estimatedEdgeWidth: Double? { didSet { requestRedraw() } }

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

    func detach(from view: MTKView) {
        views.remove(view)
        if view.delegate === self {
            view.delegate = nil
        }
    }

    /// Hands over a new frame. May be called from any thread.
    func submit(_ frame: CIImage) {
        lock.lock()
        latestFrame = frame
        lock.unlock()
        requestRedraw()
    }

    func clear() {
        lock.lock()
        latestFrame = nil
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
        lock.lock()
        let frame = latestFrame
        lock.unlock()

        guard let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let drawableSize = view.drawableSize
        let target = CGRect(origin: .zero, size: drawableSize)
        let background = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: target)

        var output = background
        if let frame, frame.extent.width > 0, frame.extent.height > 0 {
            let backingScale = view.window?.backingScaleFactor ?? 2
            output = composeFrame(frame, in: drawableSize, backingScale: backingScale).composited(over: background)
        }

        let destination = CIRenderDestination(
            width: Int(drawableSize.width),
            height: Int(drawableSize.height),
            pixelFormat: view.colorPixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { drawable.texture }
        )
        destination.colorSpace = colorSpace
        _ = try? ciContext.startTask(toRender: output, from: target, to: destination, at: .zero)

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Scales the frame to fit, centers it and applies the view mode.
    private func composeFrame(_ frame: CIImage, in size: CGSize, backingScale: CGFloat) -> CIImage {
        let scale = min(size.width / frame.extent.width, size.height / frame.extent.height)
        let params = self.params.resolved(estimatedEdgeWidth: estimatedEdgeWidth)

        func placed(_ image: CIImage) -> CIImage {
            let offset = CGPoint(x: ((size.width - image.extent.width) / 2).rounded(),
                                 y: ((size.height - image.extent.height) / 2).rounded())
            return image.transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
        }

        switch mode {
        case .original:
            return placed(ImageScaling.lanczos(frame, scale: scale))
        case .enhanced:
            return placed(enhancer.enhance(frame, scale: scale, params: params))
        case .split:
            // Original on the left, enhanced on the right of the divider.
            let original = placed(ImageScaling.lanczos(frame, scale: scale))
            let enhanced = placed(enhancer.enhance(frame, scale: scale, params: params))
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
