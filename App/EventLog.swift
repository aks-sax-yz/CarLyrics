import Foundation

/// Append-only debug log in Documents (`events.log`, rotating into `events.1.log` at 2 MB, so about
/// 4 MB / several days of drives survive). Pull it off the phone with
/// `xcrun devicectl device copy from --device <id> --domain-type appDataContainer
///   --domain-identifier com.akshatsaxena01.carlyrics[.<TEAMID>] --source Documents/events.log --destination .`
/// or share it from the app (Share Logs). One line per event, millisecond timestamps.
/// Writes run asynchronously on a dedicated serial utility queue so logging never blocks `@MainActor`.
enum EventLog {
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("events.log")
    static let previousURL = url.deletingLastPathComponent().appendingPathComponent("events.1.log")

    private static let writer = Writer(url: url, previousURL: previousURL)

    static func log(_ message: String) {
        writer.append(message, at: Date())
    }

    /// Block until queued log writes reach disk (called on app termination or before sharing logs).
    static func flush() {
        writer.flush()
    }

    /// All mutable state is confined strictly to `queue`.
    private final class Writer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "carlyrics.eventlog", qos: .utility)
        private let url: URL
        private let previousURL: URL
        private let maxBytes: UInt64 = 2_000_000
        private var handle: FileHandle?
        private var currentBytes: UInt64 = 0
        private lazy var stamp: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
            return f
        }()

        init(url: URL, previousURL: URL) {
            self.url = url
            self.previousURL = previousURL
        }

        func append(_ message: String, at date: Date) {
            queue.async { [self] in
                if handle == nil { open() }
                let data = Data("\(stamp.string(from: date)) \(message)\n".utf8)
                do {
                    try handle?.write(contentsOf: data)
                    currentBytes += UInt64(data.count)
                } catch {
                    return
                }
                if currentBytes > maxBytes { rotate() }
            }
        }

        func flush() {
            queue.sync {}
        }

        private func open() {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            currentBytes = (try? handle?.seekToEnd()) ?? 0
        }

        private func rotate() {
            try? handle?.close()
            handle = nil
            currentBytes = 0
            try? FileManager.default.removeItem(at: previousURL)
            try? FileManager.default.moveItem(at: url, to: previousURL)
            open()
        }
    }
}
