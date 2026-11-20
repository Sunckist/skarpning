import CoreImage
import CoreImage.CIFilterBuiltins

/// Estimates how wide (in pixels) the blurred edges in an image are.
///
/// For an edge between two flat levels, the steepest gradient is roughly the
/// contrast divided by the edge width. The estimator takes every pixel that is
/// the steepest point of a high-contrast edge in its neighborhood, computes
/// contrast / gradient there and averages the result.
final class EdgeWidthEstimator {
    /// Neighborhood radius for local contrast and gradient peaks. Must be
    /// larger than half the widest edge expected.
    private let radius: Float = 6
    /// Minimum local luma contrast for an edge to count (text, not noise).
    private let minContrast: Float = 0.25

    private let gradientKernel: CIColorKernel
    private let lumaKernel: CIColorKernel
    private let sampleKernel: CIColorKernel

    init() {
        gradientKernel = Self.colorKernel("gradient", """
        [[stitchable]] float4 gradient(coreimage::sample_t c, coreimage::sample_t l, coreimage::sample_t r,
                                       coreimage::sample_t d, coreimage::sample_t u) {
            float gx = (luma(r.rgb) - luma(l.rgb)) * 0.5;
            float gy = (luma(u.rgb) - luma(d.rgb)) * 0.5;
            float g = sqrt(gx * gx + gy * gy);
            return float4(g, g, g, 1.0);
        }
        """)
        lumaKernel = Self.colorKernel("lumaGray", """
        [[stitchable]] float4 lumaGray(coreimage::sample_t s) {
            float y = luma(s.rgb);
            return float4(y, y, y, 1.0);
        }
        """)
        sampleKernel = Self.colorKernel("widthSample", """
        // hi/lo: local luma max/min, g: gradient, gmax: local gradient max.
        // Output: (width * mask, mask, 0, 1) for averaging.
        [[stitchable]] float4 widthSample(coreimage::sample_t hi, coreimage::sample_t lo,
                                          coreimage::sample_t g, coreimage::sample_t gmax, float minContrast) {
            float range = hi.r - lo.r;
            float isPeak = (g.r >= gmax.r * 0.999 && g.r > 0.001) ? 1.0 : 0.0;
            float mask = (range >= minContrast ? 1.0 : 0.0) * isPeak;
            float width = range / max(g.r, 0.001);
            return float4(min(width, 32.0) * mask, mask, 0.0, 1.0);
        }
        """)
    }

    /// Returns the mean edge width in pixels of `image`, or nil if the image
    /// has too few high-contrast edges to tell.
    func estimate(_ image: CIImage, context: CIContext) -> Double? {
        let extent = image.extent
        let luma = lumaKernel.apply(extent: extent, arguments: [image])!

        let clamped = luma.clampedToExtent()
        func shifted(_ dx: CGFloat, _ dy: CGFloat) -> CIImage {
            clamped.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: extent)
        }
        // Neighbors: the image moved right samples the pixel to the left, etc.
        let gradient = gradientKernel.apply(extent: extent, arguments: [
            luma, shifted(1, 0), shifted(-1, 0), shifted(0, 1), shifted(0, -1),
        ])!

        let hi = morphology(luma, maximum: true)
        let lo = morphology(luma, maximum: false)
        let gradientMax = morphology(gradient, maximum: true)

        let samples = sampleKernel.apply(extent: extent, arguments: [hi, lo, gradient, gradientMax, minContrast])!

        let average = CIFilter.areaAverage()
        average.inputImage = samples
        average.extent = extent
        var pixel = [Float](repeating: 0, count: 4)
        context.render(average.outputImage!, toBitmap: &pixel, rowBytes: 16,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)

        let edgeFraction = pixel[1]
        guard edgeFraction * Float(extent.width * extent.height) >= 200 else { return nil }
        return Double(pixel[0] / edgeFraction)
    }

    private func morphology(_ image: CIImage, maximum: Bool) -> CIImage {
        let input = image.clampedToExtent()
        let output: CIImage?
        if maximum {
            let filter = CIFilter.morphologyMaximum()
            filter.inputImage = input
            filter.radius = radius
            output = filter.outputImage
        } else {
            let filter = CIFilter.morphologyMinimum()
            filter.inputImage = input
            filter.radius = radius
            output = filter.outputImage
        }
        return output!.cropped(to: image.extent)
    }

    private static func colorKernel(_ name: String, _ body: String) -> CIColorKernel {
        let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;
        inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
        extern "C" {
        \(body)
        }
        """
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: source).first(where: { $0.name == name })
                    as? CIColorKernel
            else { fatalError("Core Image kernel '\(name)' is missing") }
            return kernel
        } catch {
            fatalError("Core Image kernel '\(name)' failed to compile: \(error)")
        }
    }
}
