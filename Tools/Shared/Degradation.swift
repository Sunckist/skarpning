import CoreGraphics
import Foundation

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

/// How a screen share is degraded on the way from the sender's screen to
/// the receiver's window.
struct ShareDegradation {
    /// Size of the sent video relative to the receiver's window.
    var scale: Double
    /// H.264 encoder quality, 0...1.
    var quality: Double
    /// Number of encoded frames of the static screen; later frames are
    /// predicted from earlier ones, as in a real share.
    var frames: Int = 1
    /// Filter the receiving app scales the video with.
    var upscaling: CGInterpolationQuality = .medium
}

/// The sent video size for a window of `size`, rounded to even dimensions.
func sentSize(for size: CGSize, scale: Double) -> CGSize {
    func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2).rounded() * 2) }
    return CGSize(width: even(size.width), height: even(size.height))
}

func degrade(_ reference: CGImage, _ degradation: ShareDegradation) -> (image: CGImage, bytes: Int) {
    let full = CGSize(width: reference.width, height: reference.height)
    let small = resample(reference, to: sentSize(for: full, scale: degradation.scale), quality: .high)
    let sent = H264.roundTrip(small, quality: degradation.quality, frames: degradation.frames)
    return (resample(sent.image, to: full, quality: degradation.upscaling), sent.bytes)
}
