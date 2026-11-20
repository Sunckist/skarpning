import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Degradation of crisp screens the way a meeting app's screen share does.

func resample(_ image: CGImage, to size: CGSize, quality: CGInterpolationQuality) -> CGImage {
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = quality
    context.draw(image, in: CGRect(origin: .zero, size: size))
    return context.makeImage()!
}

/// JPEG uses 4:2:0 chroma subsampling and block DCT quantization, which is a
/// reasonable stand-in for a low-bitrate H.264 key frame.
func jpegRoundTrip(_ image: CGImage, quality: Double) -> CGImage {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(destination)
    let source = CGImageSourceCreateWithData(data, nil)!
    return CGImageSourceCreateImageAtIndex(source, 0, nil)!
}

func degrade(_ reference: CGImage, scale: Double, quality: Double) -> CGImage {
    let full = CGSize(width: reference.width, height: reference.height)
    let small = CGSize(width: (full.width * scale).rounded(), height: (full.height * scale).rounded())
    let sent = jpegRoundTrip(resample(reference, to: small, quality: .high), quality: quality)
    return resample(sent, to: full, quality: .medium)
}
