import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// H.264 round trip with VideoToolbox, as a meeting app's screen share does
/// it: 4:2:0 chroma subsampling, block transforms, quantization and the
/// deblocking filter.
enum H264 {
    struct Result {
        var image: CGImage
        /// Size of the encoded frames.
        var bytes: Int
    }

    /// Encodes `frames` copies of `image` (a static screen) and returns the
    /// last decoded frame. `quality` is VideoToolbox's 0...1 quality setting.
    /// Width and height must be even.
    static func roundTrip(_ image: CGImage, quality: Double, frames: Int = 1) -> Result {
        precondition(image.width % 2 == 0 && image.height % 2 == 0, "H.264 needs even dimensions")
        let input = pixelBuffer(from: image)
        let samples = encode(input, width: image.width, height: image.height, quality: quality, frames: frames)
        let decoded = decode(samples)
        return Result(image: cgImage(from: decoded), bytes: samples.map(\.totalSampleSize).reduce(0, +))
    }

    // MARK: - Encoding

    private static func encode(_ buffer: CVPixelBuffer, width: Int, height: Int,
                               quality: Double, frames: Int) -> [CMSampleBuffer] {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { fatalError("cannot create H.264 encoder: \(status)") }
        defer { VTCompressionSessionInvalidate(session) }

        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_Quality: quality,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 10_000,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }

        var samples: [CMSampleBuffer] = []
        let lock = NSLock()
        for index in 0..<frames {
            let time = CMTime(value: CMTimeValue(index), timescale: 10)
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer, presentationTimeStamp: time,
                duration: CMTime(value: 1, timescale: 10), frameProperties: nil, infoFlagsOut: nil
            ) { status, _, sample in
                guard status == noErr, let sample else { return }
                lock.lock()
                samples.append(sample)
                lock.unlock()
            }
            guard status == noErr else { fatalError("H.264 encoding failed: \(status)") }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard !samples.isEmpty else { fatalError("H.264 encoder produced no frames") }
        return samples
    }

    // MARK: - Decoding

    private static func decode(_ samples: [CMSampleBuffer]) -> CVPixelBuffer {
        guard let format = CMSampleBufferGetFormatDescription(samples[0]) else {
            fatalError("encoded frame has no format description")
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
        guard status == noErr, let session else { fatalError("cannot create H.264 decoder: \(status)") }
        defer { VTDecompressionSessionInvalidate(session) }

        var last: CVPixelBuffer?
        for sample in samples {
            let status = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
            ) { status, _, buffer, _, _ in
                if status == noErr, let buffer { last = buffer }
            }
            guard status == noErr else { fatalError("H.264 decoding failed: \(status)") }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard let last else { fatalError("H.264 decoder produced no frames") }
        return last
    }

    // MARK: - Conversion

    private static let bgraInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private static func pixelBuffer(from image: CGImage) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA,
                            attributes as CFDictionary, &buffer)
        guard let buffer else { fatalError("cannot create pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bgraInfo)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // Tell the encoder how to convert to Y'CbCr.
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    private static func cgImage(from buffer: CVPixelBuffer) -> CGImage {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bgraInfo)!
        return context.makeImage()!
    }
}
