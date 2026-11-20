import Foundation
import ImageIO

/// Diagnostics, enabled by starting the app binary with SHARPEN_DEBUG=1 set.
/// Messages go to stdout and ~/Library/Logs/Sharpen-debug.log.
enum DebugLog {
    static let isEnabled = ProcessInfo.processInfo.environment["SHARPEN_DEBUG"] != nil

    private static let lock = NSLock()
    private static var lastLogged: [String: Date] = [:]

    /// Also written to ~/Library/Logs/Sharpen-debug.log, which survives the
    /// app being killed and is easier to collect than terminal output.
    private static let file: FileHandle? = {
        guard isEnabled else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Sharpen-debug.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()

    /// Saves `image` as ~/Library/Logs/Sharpen-<name>.png, at most every
    /// few seconds per name, so what the app sees can be inspected.
    static func saveImage(_ image: @autoclosure () -> CGImage?, name: String) {
        guard isEnabled else { return }
        lock.lock()
        let key = "image." + name
        let due = Date().timeIntervalSince(lastLogged[key] ?? .distantPast) >= 3
        if due { lastLogged[key] = Date() }
        lock.unlock()
        guard due, let image = image() else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Sharpen-\(name).png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) [sharpen] \(message())"
        print(line)
        fflush(stdout)
        lock.lock()
        file?.write((line + "\n").data(using: .utf8)!)
        lock.unlock()
    }

    /// Logs at most once per `interval` seconds for each `key`.
    static func log(every interval: TimeInterval, key: String, _ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(lastLogged[key] ?? .distantPast) >= interval
        if due { lastLogged[key] = now }
        lock.unlock()
        if due { log(message()) }
    }
}
