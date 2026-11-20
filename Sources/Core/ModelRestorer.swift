import CoreImage
import CoreML
import CoreVideo

/// Runs a Core ML restoration model (see Tools/Model) over a frame of any
/// size, in overlapping tiles of the model's fixed input size.
///
/// The model sees `margin` pixels of context around each tile, and only the
/// inner part of each tile is kept, so tile borders do not show.
final class ModelRestorer {
    let tileSize: Int
    let margin: Int

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var bufferPool: CVPixelBufferPool?

    /// - Parameter url: a compiled model (`.mlmodelc`) or a model package
    ///   (`.mlpackage`), which is compiled first.
    init(contentsOf url: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine, margin: Int = 32) throws {
        let compiled = url.pathExtension == "mlmodelc" ? url : try MLModel.compileModel(at: url)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        model = try MLModel(contentsOf: compiled, configuration: configuration)

        let description = model.modelDescription
        guard let input = description.inputDescriptionsByName.first(where: { $0.value.imageConstraint != nil }),
              let constraint = input.value.imageConstraint,
              let output = description.outputDescriptionsByName.first(where: { $0.value.type == .image })
        else { throw RestorerError.unsupportedModel }
        guard constraint.pixelsWide == constraint.pixelsHigh, constraint.pixelsWide > 4 * margin else {
            throw RestorerError.unsupportedModel
        }
        inputName = input.key
        outputName = output.key
        tileSize = constraint.pixelsWide
        self.margin = margin

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: constraint.pixelFormatType,
            kCVPixelBufferWidthKey: tileSize,
            kCVPixelBufferHeightKey: tileSize,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &bufferPool)
    }

    enum RestorerError: Error {
        case unsupportedModel
        case noPixelBuffer
        case noOutput
    }

    /// Restores `image`, whose extent must start at the origin. Renders the
    /// input tiles with `context` and runs the model synchronously, so call
    /// it off the main thread. The result is backed by the model's output
    /// buffers.
    func restore(_ image: CIImage, context: CIContext) throws -> CIImage {
        let extent = image.extent.integral
        let stride = tileSize - 2 * margin
        // Edge pixels are repeated outside the frame, so that border tiles
        // have context too.
        let padded = image.clampedToExtent()

        var origins: [CGPoint] = []
        var inputs: [MLFeatureProvider] = []
        for y in Swift.stride(from: Int(extent.minY), to: Int(extent.maxY), by: stride) {
            for x in Swift.stride(from: Int(extent.minX), to: Int(extent.maxX), by: stride) {
                let origin = CGPoint(x: x - margin, y: y - margin)
                guard let pool = bufferPool else { throw RestorerError.noPixelBuffer }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw RestorerError.noPixelBuffer }
                context.render(padded.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y)),
                               to: buffer, bounds: CGRect(x: 0, y: 0, width: tileSize, height: tileSize),
                               colorSpace: colorSpace)
                origins.append(origin)
                inputs.append(try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)]))
            }
        }

        let outputs = try model.predictions(fromBatch: MLArrayBatchProvider(array: inputs))
        var result = CIImage.empty()
        for index in 0..<outputs.count {
            guard let buffer = outputs.features(at: index).featureValue(for: outputName)?.imageBufferValue else {
                throw RestorerError.noOutput
            }
            let origin = origins[index]
            // The inner part of the tile, in frame coordinates.
            let core = CGRect(x: origin.x + CGFloat(margin), y: origin.y + CGFloat(margin),
                              width: CGFloat(stride), height: CGFloat(stride)).intersection(extent)
            let tile = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
                .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
                .cropped(to: core)
            result = tile.composited(over: result)
        }
        return result
    }
}
