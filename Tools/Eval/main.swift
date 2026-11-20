// sharpen-eval: offline quality check of the restoration model.
//
// Renders crisp reference "screens" (code and prose), degrades them the way a
// meeting app does (downscale, H.264 round trip, upscale back to window size),
// restores them with the model and compares against the reference.
//
// Metrics (on luma):
//   PSNR  - higher is better
//   GMSD  - gradient magnitude similarity deviation, lower is better;
//           sensitive to blurred or misplaced edges
//   CER   - character error rate of Apple Vision OCR against the source text,
//           a proxy for readability; lower is better
//
// Usage: sharpen-eval [--model PATH.mlpackage] [--no-ocr] [--out DIR]
//        sharpen-eval --image PATH [--scale S] [--crop x,y,w,h ...]
//        sharpen-eval --image PATH --benchmark-restore
//        sharpen-eval --benchmark-model PATH.mlpackage
//        sharpen-eval --codec-sweep
//
// The model defaults to build/models/Restoration.mlpackage, the one the app
// bundles. With --image, real screenshots are restored instead (no
// reference, so only comparison crops and OCR statistics).

import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - Test content

let codeSample = """
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

class InvoiceRepository(private val db: Database, private val clock: Clock) {
    // Returns invoices that are overdue by at least `graceDays` days.
    fun overdue(graceDays: Int = 14): Flow<List<Invoice>> =
        db.invoices.observeAll().map { all ->
            val cutoff = clock.today().minusDays(graceDays.toLong())
            all.filter { it.dueDate < cutoff && it.paidAt == null }
               .sortedBy { it.dueDate }
        }

    suspend fun markPaid(id: InvoiceId, amount: BigDecimal) {
        require(amount > BigDecimal.ZERO) { "amount must be positive: $amount" }
        val invoice = db.invoices.find(id) ?: throw NotFound("invoice $id")
        db.invoices.update(invoice.copy(paidAt = clock.now(), paid = amount))
        log.info("marked {} as paid ({} SEK)", id, amount.setScale(2))
    }
}

fun parseRow(line: String): Row? {
    val parts = line.split(';').map(String::trim)
    if (parts.size != 4) return null
    return Row(parts[0], parts[1].toIntOrNull() ?: 0, parts[2], parts[3] == "1")
}
"""

let proseSample = """
Release notes 2.14.0
The importer now accepts semicolon separated files and detects the encoding
automatically. Rows with fewer than four columns are skipped and reported in
the summary at the end of the run. Invoices that were already marked as paid
keep their original payment date, even if the file contains a later one.
Known issues: very large files (above 250 MB) may take several minutes to
process; progress is written to the log every 10 000 rows. Timeouts can be
configured with IMPORT_TIMEOUT_SECONDS (default 600) or --timeout on the CLI.
Contact the platform team in #team-platform if an import fails repeatedly.
"""

// MARK: - Metrics

/// BT.709 Y'CbCr planes of an image, values in 0...1 (chroma centered on 0).
struct Planes {
    var luma: [Float]
    var chroma: [Float] // Cb and Cr, interleaved
}

func planes(_ image: CGImage) -> Planes {
    let width = image.width, height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var luma = [Float](repeating: 0, count: width * height)
    var chroma = [Float](repeating: 0, count: width * height * 2)
    for i in 0..<(width * height) {
        let r = Float(rgba[i * 4]) / 255, g = Float(rgba[i * 4 + 1]) / 255, b = Float(rgba[i * 4 + 2]) / 255
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        luma[i] = y
        chroma[i * 2] = (b - y) / 1.8556
        chroma[i * 2 + 1] = (r - y) / 1.5748
    }
    return Planes(luma: luma, chroma: chroma)
}

func meanSquaredError(_ a: [Float], _ b: [Float]) -> Double {
    var sum = 0.0
    for i in a.indices {
        let d = Double(a[i] - b[i])
        sum += d * d
    }
    return sum / Double(a.count)
}

func psnr(_ a: [Float], _ b: [Float]) -> Double {
    let mse = meanSquaredError(a, b)
    return mse == 0 ? 99 : 10 * log10(1 / mse)
}

func gmsd(_ a: [Float], _ b: [Float], width: Int, height: Int) -> Double {
    func gradient(_ p: [Float], _ x: Int, _ y: Int) -> Float {
        func v(_ dx: Int, _ dy: Int) -> Float { p[(y + dy) * width + (x + dx)] }
        let gx = (v(1, -1) + v(1, 0) + v(1, 1) - v(-1, -1) - v(-1, 0) - v(-1, 1)) / 3
        let gy = (v(-1, 1) + v(0, 1) + v(1, 1) - v(-1, -1) - v(0, -1) - v(1, -1)) / 3
        return (gx * gx + gy * gy).squareRoot()
    }
    let c: Float = 0.0026
    var values = [Float]()
    values.reserveCapacity(width * height)
    for y in 1..<(height - 1) {
        for x in 1..<(width - 1) {
            let g1 = gradient(a, x, y), g2 = gradient(b, x, y)
            values.append((2 * g1 * g2 + c) / (g1 * g1 + g2 * g2 + c))
        }
    }
    let mean = values.reduce(0, +) / Float(values.count)
    let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(values.count)
    return Double(variance.squareRoot())
}

func recognizedText(_ image: CGImage) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image).perform([request])
    let lines = (request.results ?? [])
        .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
        .compactMap { $0.topCandidates(1).first?.string }
    return lines.joined(separator: "\n")
}

/// OCR statistics for images without ground truth: how much text Vision finds
/// and how confident it is. Only a rough proxy for readability.
func ocrStatistics(_ image: CGImage) -> (characters: Int, confidence: Double) {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image).perform([request])
    let candidates = (request.results ?? []).compactMap { $0.topCandidates(1).first }
    let characters = candidates.map { $0.string.filter { !$0.isWhitespace }.count }.reduce(0, +)
    guard characters > 0 else { return (0, 0) }
    // Confidence weighted by the number of characters in each line.
    let weighted = candidates.map { Double($0.confidence) * Double($0.string.filter { !$0.isWhitespace }.count) }
    return (characters, weighted.reduce(0, +) / Double(characters))
}

func normalizedForOCR(_ text: String) -> [Character] {
    Array(text.filter { !$0.isWhitespace })
}

func editDistance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var previous = Array(0...b.count)
    var current = [Int](repeating: 0, count: b.count + 1)
    for i in 1...a.count {
        current[0] = i
        for j in 1...b.count {
            current[j] = min(previous[j] + 1, current[j - 1] + 1,
                             previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        swap(&previous, &current)
    }
    return previous[b.count]
}

func characterErrorRate(_ image: CGImage, truth: String) -> Double {
    let expected = normalizedForOCR(truth)
    let actual = normalizedForOCR(recognizedText(image))
    return Double(editDistance(actual, expected)) / Double(expected.count)
}

// MARK: - Cases

struct TestCase {
    var name: String
    var reference: CGImage
    var degraded: CGImage
    var truth: String
    var referencePlanes: Planes
}

func makeCases() -> [TestCase] {
    let canvas = CGSize(width: 1800, height: 1000)
    let code13 = NSFont.monospacedSystemFont(ofSize: 26, weight: .regular) // 13 pt at 2x
    let code11 = NSFont(name: "Menlo", size: 22) ?? NSFont.monospacedSystemFont(ofSize: 22, weight: .regular)
    let prose = NSFont.systemFont(ofSize: 26)

    func proseText(_ theme: Theme) -> NSAttributedString {
        NSAttributedString(string: proseSample, attributes: [.font: prose, .foregroundColor: theme.text])
    }

    let specs: [(String, NSAttributedString, Theme, String, ShareDegradation)] = [
        ("dark-code-mild", highlighted(codeSample, theme: darkTheme, font: code13), darkTheme, codeSample,
         ShareDegradation(scale: 0.62, quality: 0.4)),
        ("dark-code-harsh", highlighted(codeSample, theme: darkTheme, font: code11), darkTheme, codeSample,
         ShareDegradation(scale: 0.5, quality: 0.25)),
        ("light-code-harsh", highlighted(codeSample, theme: lightTheme, font: code11), lightTheme, codeSample,
         ShareDegradation(scale: 0.5, quality: 0.25)),
        ("light-prose-harsh", proseText(lightTheme), lightTheme, proseSample,
         ShareDegradation(scale: 0.45, quality: 0.25)),
        // Resembles real Zoom shares of a large screen: heavily downscaled,
        // so very soft, but with moderate compression.
        ("dark-code-zoom", highlighted(codeSample, theme: darkTheme, font: code13), darkTheme, codeSample,
         ShareDegradation(scale: 0.38, quality: 0.4)),
    ]
    var cases = specs.map { name, text, theme, truth, degradation in
        let reference = render(text, background: theme.background, size: canvas)
        return TestCase(name: name, reference: reference,
                        degraded: degrade(reference, degradation).image,
                        truth: truth, referencePlanes: planes(reference))
    }

    // Small code in a share sent larger than the window shows it, e.g. a
    // big screen in a small meeting window: rendered at the sent size and
    // scaled down by the receiver. Wide letters like m and w are only a few
    // pixels wide, which is where a model may start to invent shapes.
    let sentScale = 1.6
    let sent = CGSize(width: canvas.width * sentScale, height: canvas.height * sentScale)
    let small = NSFont(name: "Menlo", size: 11 * sentScale) ?? NSFont.monospacedSystemFont(ofSize: 11 * sentScale, weight: .regular)
    let large = render(highlighted(codeSample, theme: darkTheme, font: small), background: darkTheme.background, size: sent)
    let reference = resample(large, to: canvas, quality: .high)
    let video = H264.roundTrip(large, quality: 0.4)
    cases.append(TestCase(name: "dark-code-small-downscaled", reference: reference,
                          degraded: resample(video.image, to: canvas, quality: .high),
                          truth: codeSample, referencePlanes: planes(reference)))
    return cases
}

// MARK: - Evaluation

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: ImagePipeline.contextOptions)

/// The restoration model (--model, by default the one the app bundles).
var restorer: ModelRestorer!

/// The frame restored by the model, then scaled with Lanczos.
func restored(_ image: CGImage, scale: CGFloat = 1) -> (image: CGImage, milliseconds: Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let output = try! restorer.restore(CIImage(cgImage: image), context: ciContext)
    let rendered = ciContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: colorSpace)!
    let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    guard scale != 1 else { return (rendered, milliseconds) }
    let scaled = ImagePipeline.lanczos(CIImage(cgImage: rendered), scale: scale)
    return (ciContext.createCGImage(scaled, from: scaled.extent, format: .RGBA8, colorSpace: colorSpace)!, milliseconds)
}

/// What the app shows in Original mode: the frame scaled with Lanczos.
func scaledOriginal(_ image: CGImage, scale: CGFloat) -> CGImage {
    let output = ImagePipeline.lanczos(CIImage(cgImage: image), scale: scale)
    return ciContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: colorSpace)!
}

struct Score {
    var psnr = 0.0
    var gmsd = 0.0
    var chromaMSE = 0.0
    var cer: Double?

    var chromaPSNR: Double { chromaMSE == 0 ? 99 : 10 * log10(1 / chromaMSE) }
}

func score(_ image: CGImage, _ testCase: TestCase, ocr: Bool) -> Score {
    let actual = planes(image)
    let reference = testCase.referencePlanes
    return Score(psnr: psnr(actual.luma, reference.luma),
                 gmsd: gmsd(actual.luma, reference.luma, width: image.width, height: image.height),
                 chromaMSE: meanSquaredError(actual.chroma, reference.chroma),
                 cer: ocr ? characterErrorRate(image, truth: testCase.truth) : nil)
}

func describe(_ s: Score) -> String {
    var text = String(format: "PSNR %5.2f dB  GMSD %.4f  chroma PSNR %5.2f dB", s.psnr, s.gmsd, s.chromaPSNR)
    if let cer = s.cer { text += String(format: "  CER %5.1f%%", cer * 100) }
    return text
}

/// Puts the same crop of several images side by side, optionally magnified
/// with nearest-neighbor sampling.
func sideBySide(_ images: [CGImage], crop: CGRect, magnification: Int) -> CGImage {
    let panelWidth = Int(crop.width) * magnification, panelHeight = Int(crop.height) * magnification
    let gap = 8
    let width = images.count * panelWidth + (images.count - 1) * gap
    let context = CGContext(data: nil, width: width, height: panelHeight, bitsPerComponent: 8,
                            bytesPerRow: 0, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .none
    context.setFillColor(NSColor.magenta.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: panelHeight))
    for (index, image) in images.enumerated() {
        context.draw(image.cropping(to: crop)!,
                     in: CGRect(x: index * (panelWidth + gap), y: 0, width: panelWidth, height: panelHeight))
    }
    return context.makeImage()!
}

func writeComparison(_ testCase: TestCase, restored: CGImage, to directory: URL) {
    let images = [testCase.reference, testCase.degraded, restored]
    savePNG(sideBySide(images, crop: CGRect(x: 0, y: 0, width: 900, height: 500), magnification: 1),
            to: directory.appendingPathComponent("\(testCase.name).png"))
    savePNG(sideBySide(images, crop: CGRect(x: 30, y: 30, width: 260, height: 130), magnification: 3),
            to: directory.appendingPathComponent("\(testCase.name)-zoom.png"))
}

// MARK: - Main

var ocr = true
var outputDirectory = URL(fileURLWithPath: "build/eval")
var imagePaths: [String] = []
var imageScale: CGFloat = 1
var crops: [CGRect] = []
var benchmarkPaths: [String] = []
var codecSweep = false
var modelPath = "build/models/Restoration.mlpackage"
var benchmarkRestore = false
var pairsDirectory: String?

var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--codec-sweep": codecSweep = true
    case "--model": modelPath = arguments.popFirst() ?? modelPath
    case "--benchmark-restore": benchmarkRestore = true
    case "--no-ocr": ocr = false
    case "--pairs": pairsDirectory = arguments.popFirst()
    case "--out": outputDirectory = URL(fileURLWithPath: arguments.popFirst() ?? "build/eval")
    case "--image": imagePaths.append(arguments.popFirst() ?? "")
    case "--benchmark-model": benchmarkPaths.append(arguments.popFirst() ?? "")
    case "--scale":
        guard let value = Double(arguments.popFirst() ?? "") else { fatalError("bad --scale") }
        imageScale = CGFloat(value)
    case "--crop":
        let values = (arguments.popFirst() ?? "").split(separator: ",").compactMap { Double($0) }
        guard values.count == 4 else { fatalError("--crop expects x,y,width,height") }
        crops.append(CGRect(x: values[0], y: values[1], width: values[2], height: values[3]))
    default: fatalError("unknown argument \(argument)")
    }
}

if !benchmarkPaths.isEmpty {
    benchmarkPaths.forEach { benchmarkModel(at: $0) }
    exit(0)
}

try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let cases = makeCases()

if codecSweep {
    // How much each H.264 setting sends and loses.
    for testCase in cases.prefix(2) {
        print(testCase.name)
        for scale in [0.38, 0.5, 0.62] {
            for quality in [0.1, 0.25, 0.4, 0.6, 0.8] {
                let result = degrade(testCase.reference, ShareDegradation(scale: scale, quality: quality))
                let size = sentSize(for: CGSize(width: testCase.reference.width, height: testCase.reference.height), scale: scale)
                let bitsPerPixel = Double(result.bytes * 8) / Double(size.width * size.height)
                print(String(format: "  scale %.2f quality %.2f: %6d bytes (%.3f bits/pixel)  ", scale, quality,
                             result.bytes, bitsPerPixel) + describe(score(result.image, testCase, ocr: ocr)))
            }
        }
    }
    exit(0)
}

guard FileManager.default.fileExists(atPath: modelPath) else {
    fatalError("no model at \(modelPath); train and export one (see README) or pass --model")
}
restorer = try ModelRestorer(contentsOf: URL(fileURLWithPath: modelPath))

/// Real screenshots have no reference: write original | restored crops (in
/// coordinates of the input image, top left origin) and OCR statistics.
func evaluateImage(at path: String) {
    let url = URL(fileURLWithPath: path)
    guard let image = loadImage(url) else { fatalError("cannot read \(path)") }

    let original = scaledOriginal(image, scale: imageScale)
    let output = restored(image, scale: imageScale)
    let name = url.deletingPathExtension().lastPathComponent
    print("\(name) (\(image.width)×\(image.height), scale \(imageScale)), model took \(Int(output.milliseconds)) ms")

    if ocr {
        let before = ocrStatistics(original), after = ocrStatistics(output.image)
        print(String(format: "  original: %5d characters, mean confidence %.3f", before.characters, before.confidence))
        print(String(format: "  restored: %5d characters, mean confidence %.3f", after.characters, after.confidence))
    }

    savePNG(output.image, to: outputDirectory.appendingPathComponent("\(name)-restored.png"))
    let regions = crops.isEmpty
        ? [CGRect(x: image.width / 4, y: image.height / 4, width: image.width / 4, height: image.height / 8)]
        : crops
    for (index, region) in regions.enumerated() {
        let scaled = CGRect(x: region.minX * imageScale, y: region.minY * imageScale,
                            width: region.width * imageScale, height: region.height * imageScale).integral
        savePNG(sideBySide([original, output.image], crop: scaled, magnification: 2),
                to: outputDirectory.appendingPathComponent("\(name)-crop\(index + 1).png"))
    }
}

if benchmarkRestore {
    // Times model restoration of whole frames, step by step.
    for path in imagePaths {
        guard let image = loadImage(URL(fileURLWithPath: path)) else { fatalError("cannot read \(path)") }
        let input = CIImage(cgImage: image)
        var totals: [Double] = []
        for iteration in 0..<10 {
            // Every other run has no previous frame, so all tiles are restored;
            // in the runs between, the same frame repeats and no tile changed.
            let cold = iteration % 2 == 0
            if cold { restorer.reset() }
            let start = DispatchTime.now().uptimeNanoseconds
            let output = try restorer.restore(input, context: ciContext)
            // Render the result, as the app does when it draws.
            _ = ciContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: colorSpace)
            let total = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            if iteration >= 2, cold { totals.append(total) }
            let t = restorer.lastTimings
            print(String(format: "%@ %d×%d: %d/%d tiles changed, input %.1f ms, prediction %.1f ms, output %.1f ms, total with render %.1f ms",
                         (path as NSString).lastPathComponent, image.width, image.height,
                         t.changedTiles, t.tiles, t.input, t.prediction, t.output, total))
        }
        print(String(format: "  median total with all tiles changed %.1f ms", totals.sorted()[totals.count / 2]))

        // A live window: the same frame with a small part changing, as with
        // a blinking cursor. Every result must look like the first.
        restorer.reset()
        func meanBrightness(_ image: CIImage) -> Double {
            let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
            var pixel = [UInt8](repeating: 0, count: 4)
            ciContext.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                             format: .RGBA8, colorSpace: colorSpace)
            return Double(Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3
        }
        var results: [CIImage] = []
        for iteration in 0..<12 {
            let blink = CIImage(color: iteration % 2 == 0 ? .white : .black)
                .cropped(to: CGRect(x: 100 + iteration * 40, y: 100, width: 4, height: 30))
            let frame = blink.composited(over: input)
            let output = try restorer.restore(frame, context: ciContext)
            results.append(output)
            print(String(format: "  live frame %2d: %d/%d tiles changed, mean brightness %.1f (input %.1f)", iteration,
                         restorer.lastTimings.changedTiles, restorer.lastTimings.tiles, meanBrightness(output),
                         meanBrightness(frame)))
        }
        // Results kept for later drawing must not change afterwards.
        print(String(format: "  first result rendered again at the end: mean brightness %.1f", meanBrightness(results[0])))
    }
    exit(0)
}

if let pairsDirectory {
    // Real pairs from Tools/Model/real_pairs.py: the receiver's view
    // (-sent) and the sender's original (-ref), at the same size.
    let directory = URL(fileURLWithPath: pairsDirectory)
    let references = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix("-ref.png") }
        .sorted { $0.path < $1.path }
    var before: [Double] = [], after: [Double] = [], gmsdBefore: [Double] = [], gmsdAfter: [Double] = []
    for url in references {
        let sentURL = URL(fileURLWithPath: url.path.replacingOccurrences(of: "-ref.png", with: "-sent.png"))
        guard let reference = loadImage(url), let sent = loadImage(sentURL) else { continue }
        let testCase = TestCase(name: url.lastPathComponent, reference: reference, degraded: sent, truth: "",
                                referencePlanes: planes(reference))
        let model = restored(sent)
        let a = score(sent, testCase, ocr: false), b = score(model.image, testCase, ocr: false)
        before.append(a.psnr); after.append(b.psnr); gmsdBefore.append(a.gmsd); gmsdAfter.append(b.gmsd)
        print(String(format: "%@: PSNR %.2f -> %.2f dB, GMSD %.4f -> %.4f", url.lastPathComponent, a.psnr, b.psnr, a.gmsd, b.gmsd))
    }
    func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(max(1, values.count)) }
    print(String(format: "mean over %d pairs: PSNR %.2f -> %.2f dB, GMSD %.4f -> %.4f",
                 before.count, mean(before), mean(after), mean(gmsdBefore), mean(gmsdAfter)))
    exit(0)
}

if !imagePaths.isEmpty {
    print("model: \(modelPath)")
    imagePaths.forEach(evaluateImage)
    print("images (original | restored): \(outputDirectory.path)")
    exit(0)
}

print("model: \(modelPath)")
for testCase in cases {
    let model = restored(testCase.degraded)
    print(testCase.name)
    print("  degraded: " + describe(score(testCase.degraded, testCase, ocr: ocr)))
    print("  restored: " + describe(score(model.image, testCase, ocr: ocr)) + String(format: "  (%.0f ms)", model.milliseconds))
    writeComparison(testCase, restored: model.image, to: outputDirectory)
}
print("comparison images (reference | degraded | restored): \(outputDirectory.path)")
