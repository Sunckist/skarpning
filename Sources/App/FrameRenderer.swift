import CoreImage
import MetalKit

/// Draws the most recent captured frame into an `MTKView`, scaled to fit.
///
/// Rendering is on demand: the view only redraws when a new frame arrives or
/// the view changes.
final class FrameRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private let lock = NSLock()
    private var latestFrame: CIImage?
    private weak var view: MTKView?

    /// Turns the captured frame into the displayed image for a given scale.
    var process: (CIImage, CGFloat) -> CIImage = { image, scale in
        ImageScaling.lanczos(image, scale: scale)
    }

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.ciContext = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: colorSpace,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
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
        self.view = view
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
            self?.view?.needsDisplay = true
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
            let scale = min(drawableSize.width / frame.extent.width,
                            drawableSize.height / frame.extent.height)
            let processed = process(frame, scale)
            let offset = CGPoint(x: ((drawableSize.width - processed.extent.width) / 2).rounded(),
                                 y: ((drawableSize.height - processed.extent.height) / 2).rounded())
            output = processed
                .transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
                .composited(over: background)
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
}
