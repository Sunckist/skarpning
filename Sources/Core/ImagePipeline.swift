import CoreImage
import CoreImage.CIFilterBuiltins

/// Shared Core Image settings and helpers.
enum ImagePipeline {
    /// Options for every Core Image context: work in sRGB, the color space
    /// the frames are captured in and the model was trained on.
    static let contextOptions: [CIContextOption: Any] = [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        .cacheIntermediates: false,
    ]

    /// Scales `image` by `scale` with a Lanczos filter and moves it to the origin.
    /// The extent is snapped to whole pixels.
    static func lanczos(_ image: CIImage, scale: CGFloat) -> CIImage {
        let image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                            y: -image.extent.minY))
        guard abs(scale - 1) > 0.001 else { return image }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image.clampedToExtent()
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        let size = CGSize(width: (image.extent.width * scale).rounded(),
                          height: (image.extent.height * scale).rounded())
        return filter.outputImage!.cropped(to: CGRect(origin: .zero, size: size))
    }
}
