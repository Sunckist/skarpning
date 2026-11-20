// sharpen-dataset: generates training pairs for the restoration model.
//
// Each sample is a random screen (IDE, chat, document or terminal) rendered
// crisply at the receiver's window size (<index>-ref.png), and the video
// frame a meeting app would deliver for it (<index>-sent.png): rendered at
// the sender's resolution, downscaled to the sent size and passed through
// H.264. The trainer scales the sent frame up to the window size itself, so
// that the upscaling filter can vary.
//
// Usage: sharpen-dataset [--out DIR] [--count N] [--start N] [--seed N] [--render-only]
//
// --render-only writes only the reference screens, to check the generator.
//
// Existing samples are kept, so an interrupted run can be resumed.

import CoreGraphics
import Foundation

var outputDirectory = URL(fileURLWithPath: "build/dataset/train")
var count = 4000
var start = 0
var seed: UInt64 = 1
var renderOnly = false

var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--out": outputDirectory = URL(fileURLWithPath: arguments.popFirst() ?? "")
    case "--count": count = Int(arguments.popFirst() ?? "") ?? count
    case "--start": start = Int(arguments.popFirst() ?? "") ?? start
    case "--seed": seed = UInt64(arguments.popFirst() ?? "") ?? seed
    case "--render-only": renderOnly = true
    default: fatalError("unknown argument \(argument)")
    }
}

try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
ScreenGenerator.registerFonts(in: URL(fileURLWithPath: "build/fonts"))
ScreenGenerator.prepareSymbols()

struct Sample: Codable {
    var index: Int
    var layout: String
    var windowWidth: Int
    var windowHeight: Int
    var renderScale: Double
    var sentWidth: Int
    var sentHeight: Int
    var scale: Double
    var quality: Double
    var bytes: Int
}

func makeSample(_ index: Int) -> Sample? {
    let name = String(format: "%06d", index)
    let referenceURL = outputDirectory.appendingPathComponent("\(name)-ref.png")
    let sentURL = outputDirectory.appendingPathComponent("\(name)-sent.png")
    let sampleSeed = seed &* 0x1_0000_0001 &+ UInt64(index)
    var random = SeededRandom(seed: sampleSeed ^ 0xDA7A)

    let window = CGSize(width: CGFloat(Int.random(in: 384...720, using: &random) * 2),
                        height: CGFloat(Int.random(in: 240...480, using: &random) * 2))
    let renderScale = random.pick([1.0, 1.0, 1.25, 1.5, 2.0, 2.0, 2.5])
    // Size of the sent video relative to the window. Mostly smaller (the
    // receiver scales it up), but the receiver may also show it smaller
    // than it was sent, e.g. a full screen share in a small window.
    let scale = random.chance(0.7) ? random.logUniform(0.3...1.0) : random.logUniform(1.0...2.2)
    let quality = Double.random(in: 0.1...0.65, using: &random)
    let sent = sentSize(for: window, scale: scale)

    if FileManager.default.fileExists(atPath: referenceURL.path), FileManager.default.fileExists(atPath: sentURL.path) {
        return nil
    }

    var generator = ScreenGenerator(seed: sampleSeed)
    let (rendered, layout) = generator.make(size: window, renderScale: CGFloat(renderScale))
    let reference = renderScale == 1 ? rendered : resample(rendered, to: window, quality: .high)
    if renderOnly {
        savePNG(reference, to: referenceURL)
        return nil
    }
    let video = H264.roundTrip(resample(rendered, to: sent, quality: .high), quality: quality)

    savePNG(reference, to: referenceURL)
    savePNG(video.image, to: sentURL)
    return Sample(index: index, layout: layout.rawValue, windowWidth: Int(window.width), windowHeight: Int(window.height),
                  renderScale: renderScale, sentWidth: Int(sent.width), sentHeight: Int(sent.height),
                  scale: scale, quality: quality, bytes: video.bytes)
}

let lock = NSLock()
var samples: [Sample] = []
var done = 0
let started = Date()
DispatchQueue.concurrentPerform(iterations: count) { offset in
    let sample = autoreleasepool { makeSample(start + offset) }
    lock.lock()
    if let sample { samples.append(sample) }
    done += 1
    if done % 100 == 0 || done == count {
        print(String(format: "%d/%d samples (%.0f s)", done, count, Date().timeIntervalSince(started)))
    }
    lock.unlock()
}

if renderOnly {
    print("wrote reference screens to \(outputDirectory.path)")
    exit(0)
}

// Appends to the index, which describes how each sample was made.
let indexURL = outputDirectory.appendingPathComponent("index.jsonl")
if !FileManager.default.fileExists(atPath: indexURL.path) {
    try Data().write(to: indexURL)
}
let handle = try FileHandle(forWritingTo: indexURL)
handle.seekToEndOfFile()
let encoder = JSONEncoder()
encoder.outputFormatting = .sortedKeys
for sample in samples.sorted(by: { $0.index < $1.index }) {
    handle.write(try encoder.encode(sample))
    handle.write("\n".data(using: .utf8)!)
}
try handle.close()
print("wrote \(samples.count) new samples to \(outputDirectory.path)")
