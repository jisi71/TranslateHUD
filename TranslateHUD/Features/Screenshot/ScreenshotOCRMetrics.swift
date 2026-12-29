import Foundation

/// Per-analysis counters for the optional local dataset exporter. No text,
/// coordinates or persistent state. Detached jobs capture the instance explicitly.
final class ScreenshotOCRMetrics: @unchecked Sendable {
    @TaskLocal static var current: ScreenshotOCRMetrics?
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func count(_ event: String) {
        lock.withLock { counts[event, default: 0] += 1 }
    }

    var snapshot: [String: Int] { lock.withLock { counts } }
}
