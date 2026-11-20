import CoreML
import CoreVideo
import Foundation

/// Measures how long a Core ML restoration model takes per frame on each
/// kind of compute unit.
func benchmarkModel(at path: String, iterations: Int = 30) {
    let url = URL(fileURLWithPath: path)
    let compiled: URL
    do {
        compiled = try MLModel.compileModel(at: url)
    } catch {
        fatalError("cannot compile \(path): \(error)")
    }
    defer { try? FileManager.default.removeItem(at: compiled) }

    print(url.deletingPathExtension().lastPathComponent)
    let units: [(String, MLComputeUnits)] = [
        ("Neural Engine", .cpuAndNeuralEngine),
        ("GPU", .cpuAndGPU),
        ("all", .all),
    ]
    for (name, computeUnits) in units {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits

        let loadStart = Date()
        guard let model = try? MLModel(contentsOf: compiled, configuration: configuration),
              let inputName = model.modelDescription.inputDescriptionsByName.keys.first,
              let constraint = model.modelDescription.inputDescriptionsByName[inputName]?.imageConstraint,
              let buffer = makeTestPixelBuffer(width: constraint.pixelsWide, height: constraint.pixelsHigh,
                                               format: constraint.pixelFormatType)
        else {
            print("  \(name): cannot load model")
            continue
        }
        let loadTime = Date().timeIntervalSince(loadStart)

        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)])
            for _ in 0..<3 { _ = try model.prediction(from: input) }  // warm up
            var times: [Double] = []
            for _ in 0..<iterations {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = try model.prediction(from: input)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            times.sort()
            print("  " + name.padding(toLength: 14, withPad: " ", startingAt: 0)
                  + String(format: "median %6.1f ms, p90 %6.1f ms (%d×%d, load %.1f s)",
                         times[times.count / 2], times[times.count * 9 / 10],
                         constraint.pixelsWide, constraint.pixelsHigh, loadTime))
        } catch {
            print("  \(name): prediction failed: \(error)")
        }
    }
}

/// A pixel buffer with a varying pattern (speed does not depend on content).
private func makeTestPixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, format, attributes, &buffer) == kCVReturnSuccess,
          let buffer
    else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    let pixels = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<bytesPerRow {
            pixels[y * bytesPerRow + x] = UInt8(truncatingIfNeeded: x &* 7 &+ y &* 13)
        }
    }
    return buffer
}
