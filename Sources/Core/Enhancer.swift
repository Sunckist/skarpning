import CoreImage
import CoreImage.CIFilterBuiltins

/// Tuning parameters for `Enhancer`. All strengths are in 0...1.
struct EnhanceParams: Equatable, Codable {
    /// Realigns color edges with luma edges (undoes 4:2:0 chroma blur).
    var colorFix: Double = 0.75
    /// Edge-preserving smoothing of luma (removes compression noise).
    var denoise: Double = 1.0
    /// Steepens the transitions of text edges within the local min/max range.
    var crispness: Double = 0.7
    /// Halo-free unsharp masking of luma.
    var sharpen: Double = 0
    /// Window radius in captured pixels for color fix and denoise.
    var radius: Double = 3
    /// How far, in captured pixels, the crisp stage looks for the two sides of
    /// an edge. Should roughly match the width of blurred edges: too small
    /// leaves edges soft, too large closes the gaps between strokes.
    var edgeWidth: Double = 2
    /// Use the edge width measured by `EdgeWidthEstimator` instead.
    var autoEdgeWidth = true

    /// Chosen with `scripts/eval.sh --sweep`: best edge similarity (GMSD)
    /// without making OCR worse. Sharpening on top of crisp edges only hurt.
    static let `default` = EnhanceParams()
}

extension EnhanceParams {
    /// Decodes saved settings, falling back to defaults for missing keys so
    /// that settings saved by older versions keep working.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = EnhanceParams()
        colorFix = try container.decodeIfPresent(Double.self, forKey: .colorFix) ?? defaults.colorFix
        denoise = try container.decodeIfPresent(Double.self, forKey: .denoise) ?? defaults.denoise
        crispness = try container.decodeIfPresent(Double.self, forKey: .crispness) ?? defaults.crispness
        sharpen = try container.decodeIfPresent(Double.self, forKey: .sharpen) ?? defaults.sharpen
        radius = try container.decodeIfPresent(Double.self, forKey: .radius) ?? defaults.radius
        edgeWidth = try container.decodeIfPresent(Double.self, forKey: .edgeWidth) ?? defaults.edgeWidth
        autoEdgeWidth = try container.decodeIfPresent(Bool.self, forKey: .autoEdgeWidth) ?? defaults.autoEdgeWidth
    }

    static let edgeWidthRange = 1.5...6.0

    /// The parameters to render with: in auto mode the edge width is derived
    /// from the measured one (if there is a measurement).
    ///
    /// The measured width is scaled down considerably. Calibrated with
    /// `scripts/eval.sh --calibrate` and real screenshots: the measurement is
    /// dominated by the larger text in a frame, and smaller text in the same
    /// frame (terminals, annotations) closes up quickly when the width is too
    /// large, while a too small width only costs a little sharpness.
    func resolved(estimatedEdgeWidth: Double?) -> EnhanceParams {
        guard autoEdgeWidth, let estimatedEdgeWidth else { return self }
        var params = self
        params.edgeWidth = min(Self.edgeWidthRange.upperBound,
                               max(Self.edgeWidthRange.lowerBound, 0.6 * estimatedEdgeWidth))
        return params
    }
}

/// Text-oriented clean-up of a compressed, downscaled screen share.
///
/// The pipeline never invents detail: it only redistributes what is in the
/// image (color follows luma, transitions get steeper, noise is smoothed).
///
/// 1. Guided filter with luma as guide, computed in one pass for all channels:
///    color channels are regressed on luma in each window (color fix), and
///    luma is regressed on itself (edge-preserving denoise).
/// 2. Lanczos scaling to the output size.
/// 3. Edge steepening and clamped sharpening at output resolution.
final class Enhancer {
    /// Options for the `CIContext` that renders the enhancer's output.
    ///
    /// The working format must be 32-bit float: the guided filter computes
    /// variances as mean(y²) − mean(y)², which half floats cannot resolve on
    /// bright backgrounds.
    static let contextOptions: [CIContextOption: Any] = [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        .workingFormat: CIFormat.RGBAf,
        .cacheIntermediates: false,
    ]

    private let kernels = Kernels.shared

    func enhance(_ image: CIImage, scale: CGFloat, params: EnhanceParams) -> CIImage {
        let source = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                             y: -image.extent.minY))
        var result = source
        if params.colorFix > 0.001 || params.denoise > 0.001 {
            result = guidedFilter(source, params: params)
        }
        result = ImageScaling.lanczos(result, scale: scale)
        if params.crispness > 0.001 || params.sharpen > 0.001 {
            result = crisp(result, params: params, scale: scale)
        }
        return result
    }

    // MARK: - Stages

    private func guidedFilter(_ source: CIImage, params: EnhanceParams) -> CIImage {
        let extent = source.extent
        let radius = max(1, params.radius)
        // Regularization: small for color (follow luma edges closely), larger
        // for luma (only smooth what looks like noise, keep real edges).
        let epsColor: Float = 0.0004
        let epsLuma = Float(0.0002 + 0.004 * params.denoise * params.denoise)

        // Window means. Intermediate images always have alpha = 1: Core Image
        // treats alpha as coverage, so it cannot carry data.
        let meanColor = boxBlur(source, radius: radius)
        let meanLuma = boxBlur(kernels.packLuma.apply(extent: extent, arguments: [source])!, radius: radius)
        let meanProducts = boxBlur(kernels.packProducts.apply(extent: extent, arguments: [source])!, radius: radius)

        let colorArgs: [Any] = [meanColor, meanLuma, meanProducts, epsColor]
        let a = boxBlur(kernels.colorCoeffA.apply(extent: extent, arguments: colorArgs)!, radius: radius)
        let b = boxBlur(kernels.colorCoeffB.apply(extent: extent, arguments: colorArgs)!, radius: radius)
        let lumaCoeffs = boxBlur(kernels.lumaCoeffs.apply(extent: extent, arguments: [meanLuma, epsLuma])!,
                                 radius: radius)

        return kernels.guidedApply.apply(extent: extent, arguments: [
            source, a, b, lumaCoeffs, Float(params.colorFix), Float(min(1, params.denoise * 1.5)),
        ])!
    }

    private func crisp(_ image: CIImage, params: EnhanceParams, scale: CGFloat) -> CIImage {
        // The kernel samples a 5×5 grid with this spacing, i.e. it looks
        // ±edgeWidth captured pixels around each pixel at any output scale.
        let spread = max(1, Float(params.edgeWidth * scale / 2))
        let margin = CGFloat(spread) * 2 + 2
        return kernels.crisp.apply(
            extent: image.extent,
            roiCallback: { _, rect in rect.insetBy(dx: -margin, dy: -margin) },
            arguments: [image.clampedToExtent(), Float(params.crispness), Float(params.sharpen), spread, Float(0.04)]
        )!.cropped(to: image.extent)
    }

    private func boxBlur(_ image: CIImage, radius: Double) -> CIImage {
        let filter = CIFilter.boxBlur()
        filter.inputImage = image.clampedToExtent()
        filter.radius = Float(radius)
        return filter.outputImage!.cropped(to: image.extent)
    }
}

// MARK: - Kernels

private final class Kernels {
    static let shared = Kernels()

    let packLuma: CIColorKernel
    let packProducts: CIColorKernel
    let colorCoeffA: CIColorKernel
    let colorCoeffB: CIColorKernel
    let lumaCoeffs: CIColorKernel
    let guidedApply: CIColorKernel
    let crisp: CIKernel

    private init() {
        packLuma = Self.colorKernel("packLuma")
        packProducts = Self.colorKernel("packProducts")
        colorCoeffA = Self.colorKernel("colorCoeffA")
        colorCoeffB = Self.colorKernel("colorCoeffB")
        lumaCoeffs = Self.colorKernel("lumaCoeffs")
        guidedApply = Self.colorKernel("guidedApply")
        crisp = Self.compile("crisp")
    }

    /// Compiles one kernel at runtime, so that building needs no `metal` tool
    /// (which only ships with full Xcode).
    ///
    /// Each kernel is compiled from its own source: when several kernels with
    /// identical signatures come from one source string, Core Image runs the
    /// first one's code for all of them.
    private static func compile(_ name: String) -> CIKernel {
        guard let body = bodies[name] else { fatalError("unknown kernel '\(name)'") }
        do {
            let kernels = try CIKernel.kernels(withMetalString: prelude + "extern \"C\" {\n" + body + "\n}\n")
            guard let kernel = kernels.first(where: { $0.name == name }) else {
                fatalError("Core Image kernel '\(name)' is missing")
            }
            return kernel
        } catch {
            fatalError("Core Image kernel '\(name)' failed to compile: \(error)")
        }
    }

    private static func colorKernel(_ name: String) -> CIColorKernel {
        guard let kernel = compile(name) as? CIColorKernel else {
            fatalError("Core Image kernel '\(name)' is not a color kernel")
        }
        return kernel
    }

    // Values are gamma-encoded sRGB (the context's working color space), which
    // is also what the video codec operated on.
    private static let prelude = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // Least squares fit rgb = a * y + b in a window, from the window means of
    // rgb (m), (y, y*y) (l) and rgb*y (p).
    inline float3 colorSlope(float3 m, float2 l, float3 p, float eps) {
        float varY = max(l.y - l.x * l.x, 0.0);
        return (p - m * l.x) / (varY + eps);
    }

    """

    private static let bodies: [String: String] = [
        "packLuma": """
        [[stitchable]] float4 packLuma(coreimage::sample_t s) {
            float y = luma(s.rgb);
            return float4(y, y * y, 0.0, 1.0);
        }
        """,

        "packProducts": """
        [[stitchable]] float4 packProducts(coreimage::sample_t s) {
            return float4(s.rgb * luma(s.rgb), 1.0);
        }
        """,

        "colorCoeffA": """
        [[stitchable]] float4 colorCoeffA(coreimage::sample_t m, coreimage::sample_t l, coreimage::sample_t p,
                                          float eps) {
            return float4(colorSlope(m.rgb, l.rg, p.rgb, eps), 1.0);
        }
        """,

        "colorCoeffB": """
        [[stitchable]] float4 colorCoeffB(coreimage::sample_t m, coreimage::sample_t l, coreimage::sample_t p,
                                          float eps) {
            return float4(m.rgb - colorSlope(m.rgb, l.rg, p.rgb, eps) * l.r, 1.0);
        }
        """,

        // Self-guided filter on luma: y' = a * y + b.
        "lumaCoeffs": """
        [[stitchable]] float4 lumaCoeffs(coreimage::sample_t l, float eps) {
            float varY = max(l.g - l.r * l.r, 0.0);
            float a = varY / (varY + eps);
            return float4(a, (1.0 - a) * l.r, 0.0, 1.0);
        }
        """,

        "guidedApply": """
        [[stitchable]] float4 guidedApply(coreimage::sample_t s, coreimage::sample_t a, coreimage::sample_t b,
                                          coreimage::sample_t ly, float colorFix, float denoise) {
            float y = luma(s.rgb);
            // Color predicted from luma, with the original luma kept.
            float3 q = a.rgb * y + b.rgb;
            q += y - luma(q);
            float3 c = mix(s.rgb, q, colorFix);
            float smoothY = ly.r * y + ly.g;
            c += (smoothY - y) * denoise;
            return float4(clamp(c, 0.0, 1.0), s.a);
        }
        """,

        // Steepens edge transitions within the local luma range and adds
        // unsharp masking clamped to that range (no halos).
        "crisp": """
        [[stitchable]] float4 crisp(coreimage::sampler s, float steepness, float sharpen, float spread,
                                    float threshold, coreimage::destination dest) {
            float2 dc = dest.coord();
            float4 c = s.sample(s.transform(dc));
            float y = luma(c.rgb);
            float lo = y;
            float hi = y;
            float sum = 0.0;
            for (int j = -2; j <= 2; j++) {
                for (int i = -2; i <= 2; i++) {
                    float2 o = float2(i, j) * spread;
                    float v = luma(s.sample(s.transform(dc + o)).rgb);
                    lo = min(lo, v);
                    hi = max(hi, v);
                    if (abs(i) <= 1 && abs(j) <= 1) {
                        sum += v;
                    }
                }
            }
            float range = hi - lo;
            float gate = smoothstep(threshold, 2.0 * threshold, range);

            float t = clamp((y - lo) / max(range, 0.0001), 0.0, 1.0);
            float k = steepness * 8.0;
            float ts = k > 0.01 ? 0.5 + 0.5 * tanh(k * (t - 0.5)) / tanh(0.5 * k) : t;
            float ys = mix(y, lo + ts * range, gate);
            ys += sharpen * 2.0 * (y - sum / 9.0) * mix(0.25, 1.0, gate);
            ys = clamp(ys, lo, hi);

            return float4(clamp(c.rgb + (ys - y), 0.0, 1.0), c.a);
        }
        """,
    ]
}
