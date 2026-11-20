import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Runs a Core ML restoration model (see Tools/Model) over a frame of any
/// size, in overlapping tiles of the model's fixed input size.
///
/// The model sees `margin` pixels of context around each tile, and only the
/// inner part of each tile is kept, so tile borders do not show.
///
/// The frame is rendered once into a padded buffer and the tiles are copied
/// out of it. A tile whose input is identical to the previous frame's keeps
/// its previous output, so a mostly static share costs little.
final class ModelRestorer {
    let tileSize: Int
    let margin: Int

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let pixelFormat: OSType
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var tilePool: CVPixelBufferPool?
    /// Our own copies of the model's outputs: Core ML reuses its output
    /// buffers for later predictions, so they cannot be kept or shown later.
    private var outputPool: CVPixelBufferPool?

    /// The padded frame, reused while the frame size stays the same.
    private var frameBuffer: CVPixelBuffer?
    /// Input and output of each tile of the previous frame, by grid index.
    private var previousTiles: [Int: (input: CVPixelBuffer, output: CVPixelBuffer)] = [:]
    private var previousFrameSize = CGSize.zero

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
        guard constraint.pixelsWide == constraint.pixelsHigh, constraint.pixelsWide > 4 * margin,
              constraint.pixelFormatType == kCVPixelFormatType_32BGRA
                || constraint.pixelFormatType == kCVPixelFormatType_32ARGB
        else { throw RestorerError.unsupportedModel }
        inputName = input.key
        outputName = output.key
        tileSize = constraint.pixelsWide
        pixelFormat = constraint.pixelFormatType
        self.margin = margin
        tilePool = Self.makePool(width: tileSize, height: tileSize, format: pixelFormat)
    }

    enum RestorerError: Error {
        case unsupportedModel
        case noPixelBuffer
        case noOutput
    }

    /// Time spent in each step of the last `restore`, in milliseconds.
    struct Timings {
        var tiles = 0
        var changedTiles = 0
        var input = 0.0
        var prediction = 0.0
        var output = 0.0
    }

    private(set) var lastTimings = Timings()

    /// Forgets the previous frame, so that every tile is restored again.
    func reset() {
        previousTiles = [:]
    }

    /// Restores `image`, whose extent must start at the origin. Renders the
    /// frame with `context` and runs the model synchronously, so call it off
    /// the main thread, and from one thread at a time. The result is backed
    /// by the model's output buffers.
    func restore(_ image: CIImage, context: CIContext) throws -> CIImage {
        var timings = Timings()
        var start = DispatchTime.now().uptimeNanoseconds

        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        let stride = tileSize - 2 * margin
        let columns = (width + stride - 1) / stride
        let rows = (height + stride - 1) / stride
        if extent.size != previousFrameSize {
            previousTiles = [:]
            frameBuffer = nil
            previousFrameSize = extent.size
        }

        // The frame with `margin` pixels of padding on each side, where the
        // edge pixels are repeated so that border tiles have context too.
        // Rows are top down; tile (column, row) starts at pixel
        // (column * stride, row * stride) of the padded frame.
        let paddedWidth = columns * stride + 2 * margin
        let paddedHeight = rows * stride + 2 * margin
        if frameBuffer == nil {
            frameBuffer = Self.makePool(width: paddedWidth, height: paddedHeight, format: pixelFormat)
                .flatMap(Self.makeBuffer)
        }
        guard let frameBuffer else { throw RestorerError.noPixelBuffer }
        // Core Image's origin is bottom left: the frame's bottom edge goes
        // `margin` pixels above the padded frame's bottom edge.
        let bottomPadding = paddedHeight - margin - height
        context.render(image.clampedToExtent()
                           .transformed(by: CGAffineTransform(translationX: CGFloat(margin), y: CGFloat(bottomPadding))),
                       to: frameBuffer, bounds: CGRect(x: 0, y: 0, width: paddedWidth, height: paddedHeight),
                       colorSpace: colorSpace)

        var tiles: [(index: Int, input: CVPixelBuffer)] = []
        var outputs: [Int: CVPixelBuffer] = [:]
        CVPixelBufferLockBaseAddress(frameBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frameBuffer, .readOnly) }
        for row in 0..<rows {
            for column in 0..<columns {
                let index = row * columns + column
                guard let pool = tilePool, let tile = Self.makeBuffer(pool: pool) else { throw RestorerError.noPixelBuffer }
                copy(from: frameBuffer, x: column * stride, y: row * stride, to: tile)
                if let previous = previousTiles[index], Self.equal(previous.input, tile) {
                    outputs[index] = previous.output
                    previousTiles[index] = (tile, previous.output)
                } else {
                    tiles.append((index, tile))
                }
            }
        }
        timings.tiles = rows * columns
        timings.changedTiles = tiles.count
        timings.input = Self.milliseconds(since: start)

        start = DispatchTime.now().uptimeNanoseconds
        if !tiles.isEmpty {
            let inputs = try tiles.map {
                try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: $0.input)])
            }
            let results = try model.predictions(fromBatch: MLArrayBatchProvider(array: inputs))
            for (position, tile) in tiles.enumerated() {
                guard let modelOutput = results.features(at: position).featureValue(for: outputName)?.imageBufferValue
                else { throw RestorerError.noOutput }
                let output = try ownCopy(of: modelOutput)
                outputs[tile.index] = output
                previousTiles[tile.index] = (tile.input, output)
            }
        }
        timings.prediction = Self.milliseconds(since: start)

        // Put the inner part of each tile in place, in frame coordinates
        // (bottom left origin).
        start = DispatchTime.now().uptimeNanoseconds
        var result = CIImage.empty()
        for row in 0..<rows {
            for column in 0..<columns {
                guard let output = outputs[row * columns + column] else { throw RestorerError.noOutput }
                // The tile's top left in frame pixels (top down) is
                // (column * stride - margin, row * stride - margin).
                let left = CGFloat(column * stride - margin)
                let bottom = CGFloat(height - (row * stride - margin) - tileSize)
                let core = CGRect(x: left + CGFloat(margin), y: bottom + CGFloat(margin),
                                  width: CGFloat(stride), height: CGFloat(stride)).intersection(extent)
                let tile = CIImage(cvPixelBuffer: output, options: [.colorSpace: colorSpace])
                    .transformed(by: CGAffineTransform(translationX: left, y: bottom))
                    .cropped(to: core)
                result = tile.composited(over: result)
            }
        }
        timings.output = Self.milliseconds(since: start)
        lastTimings = timings
        return Self.keepingFlatAreas(of: image, in: result)
    }

    // MARK: - Flat areas

    /// Below this local contrast (max - min within a few pixels, averaged
    /// over the channels) the input is kept as it is; above `fullContrast`
    /// the model's output is used, with a blend in between.
    static let flatContrast = 0.012
    static let fullContrast = 0.04

    /// Keeps the input in flat areas, such as empty backgrounds. The model
    /// only has something to do near text and edges, and it shifts flat
    /// colors slightly and differently per model, which showed as the whole
    /// background changing color now and then.
    static func keepingFlatAreas(of input: CIImage, in restored: CIImage) -> CIImage {
        let extent = input.extent
        let contrast = input.clampedToExtent()
            .applyingFilter("CIMorphologyGradient", parameters: [kCIInputRadiusKey: 3])
        let gain = 1 / (fullContrast - flatContrast)
        let weight = CGFloat(gain / 3)
        let mask = contrast.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: weight, y: weight, z: weight, w: 0),
            "inputGVector": CIVector(x: weight, y: weight, z: weight, w: 0),
            "inputBVector": CIVector(x: weight, y: weight, z: weight, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: -flatContrast * gain, y: -flatContrast * gain, z: -flatContrast * gain, w: 1),
        ])
        .applyingFilter("CIColorClamp")
        return restored.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: input,
            kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }

    // MARK: - Buffers

    private func ownCopy(of buffer: CVPixelBuffer) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if outputPool == nil {
            outputPool = Self.makePool(width: width, height: height, format: CVPixelBufferGetPixelFormatType(buffer))
        }
        guard let pool = outputPool, let copy = Self.makeBuffer(pool: pool) else { throw RestorerError.noPixelBuffer }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            CVPixelBufferUnlockBaseAddress(copy, [])
        }
        guard let source = CVPixelBufferGetBaseAddress(buffer), let destination = CVPixelBufferGetBaseAddress(copy) else {
            throw RestorerError.noPixelBuffer
        }
        let sourceRow = CVPixelBufferGetBytesPerRow(buffer), destinationRow = CVPixelBufferGetBytesPerRow(copy)
        let bytes = min(sourceRow, destinationRow)
        for line in 0..<height {
            memcpy(destination + line * destinationRow, source + line * sourceRow, bytes)
        }
        return copy
    }

    private func copy(from frame: CVPixelBuffer, x: Int, y: Int, to tile: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(tile, [])
        defer { CVPixelBufferUnlockBaseAddress(tile, []) }
        guard let source = CVPixelBufferGetBaseAddress(frame), let destination = CVPixelBufferGetBaseAddress(tile) else {
            return
        }
        let sourceRow = CVPixelBufferGetBytesPerRow(frame)
        let destinationRow = CVPixelBufferGetBytesPerRow(tile)
        let bytes = tileSize * 4
        for line in 0..<tileSize {
            memcpy(destination + line * destinationRow, source + (y + line) * sourceRow + x * 4, bytes)
        }
    }

    private static func equal(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        guard let baseA = CVPixelBufferGetBaseAddress(a), let baseB = CVPixelBufferGetBaseAddress(b) else { return false }
        let rowA = CVPixelBufferGetBytesPerRow(a), rowB = CVPixelBufferGetBytesPerRow(b)
        let bytes = CVPixelBufferGetWidth(a) * 4
        for line in 0..<CVPixelBufferGetHeight(a) where memcmp(baseA + line * rowA, baseB + line * rowB, bytes) != 0 {
            return false
        }
        return true
    }

    private static func makePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    private static func makeBuffer(pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    private static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
}
