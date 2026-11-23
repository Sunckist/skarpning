import AppKit
import IOSurface
import Metal

/// Shows rendered frames as the contents of a plain layer, rendering into a
/// small pool of IOSurfaces.
///
/// Used for the overlay window, where an `MTKView` rendered and presented
/// frames that never appeared on screen.
final class SurfaceView: NSView {
    struct Buffer {
        let surface: IOSurface
        let texture: MTLTexture
    }

    weak var renderer: FrameRenderer?
    /// Called on the main thread after a frame is shown.
    var onShow: (() -> Void)?

    private var buffers: [Buffer] = []
    /// The surface currently set as the layer's contents.
    private var shown: IOSurface?
    private static let maximumBuffers = 6
    private var isRendering = false
    private var needsAnotherDraw = false
    /// Counts `clear()` calls, so that a frame whose render started before
    /// the last one is not shown.
    private var clearCount = 0
    private var clearCountAtRenderStart = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.contentsGravity = .resize
        layer?.isOpaque = false
        if DebugLog.isEnabled {
            // Orange means the layer is on screen but no frame reached it.
            layer?.backgroundColor = NSColor.systemOrange.cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let renderer else { return }
        // One frame in flight at a time; a request in the meantime is
        // handled when it is done.
        guard !isRendering else {
            needsAnotherDraw = true
            return
        }
        renderer.draw(in: self)
    }

    /// The view size in pixels.
    var pixelSize: CGSize {
        let size = convertToBacking(bounds).size
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }

    /// A buffer of the given pixel size that is not on screen, or nil if one
    /// cannot be created.
    func takeBuffer(size: CGSize, device: MTLDevice) -> Buffer? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0 else { return nil }
        if buffers.first.map({ $0.texture.width != width || $0.texture.height != height }) ?? true {
            buffers = []
            shown = nil
        }
        // A surface the window server still composites from must not be
        // written to, or a half-rendered frame shows as flicker. Take one
        // that is not shown and not in use, or make another.
        let free = buffers.first { buffer in
            buffer.surface !== shown && !IOSurfaceIsInUse(buffer.surface)
        }
        guard let buffer = free ?? (buffers.count < Self.maximumBuffers
                                        ? Self.makeBuffer(width: width, height: height, device: device) : nil)
        else {
            // All busy: try again shortly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in self?.needsDisplay = true }
            return nil
        }
        if free == nil { buffers.append(buffer) }
        isRendering = true
        clearCountAtRenderStart = clearCount
        return buffer
    }

    /// Shows a rendered buffer. Call on the main thread once the GPU is done.
    func show(_ buffer: Buffer) {
        guard clearCountAtRenderStart == clearCount else {
            renderDidFinish()
            return
        }
        DebugLog.saveImage(Self.bitmap(of: buffer.surface), name: "overlay")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = buffer.surface
        shown = buffer.surface
        CATransaction.commit()
        renderDidFinish()
        onShow?()
    }

    /// Removes the shown frame, so the view is transparent until the next
    /// frame is drawn. Main thread.
    func clear() {
        clearCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = nil
        shown = nil
        CATransaction.commit()
    }

    /// Call on the main thread when a render taken with `takeBuffer` ends.
    func renderDidFinish() {
        isRendering = false
        if needsAnotherDraw {
            needsAnotherDraw = false
            needsDisplay = true
        }
    }

    /// A CGImage with a copy of a BGRA surface's pixels, for diagnostics.
    private static func bitmap(of surface: IOSurface) -> CGImage? {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let data = Data(bytes: surface.baseAddress, count: surface.bytesPerRow * surface.height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: surface.width, height: surface.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: surface.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                    | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func makeBuffer(width: Int, height: Int, device: MTLDevice) -> Buffer? {
        let properties: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4),
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ]
        guard let surface = IOSurface(properties: properties) else { return nil }
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, CGColorSpace.sRGB)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderWrite, .shaderRead]
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
        else { return nil }
        return Buffer(surface: surface, texture: texture)
    }
}
