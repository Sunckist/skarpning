import Foundation

/// Diagnostics, enabled by starting the app binary with SHARPEN_DEBUG=1 set.
enum DebugLog {
    static let isEnabled = ProcessInfo.processInfo.environment["SHARPEN_DEBUG"] != nil

    private static let lock = NSLock()
    private static var lastLogged: [String: Date] = [:]

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print("[sharpen] \(message())")
        fflush(stdout)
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
