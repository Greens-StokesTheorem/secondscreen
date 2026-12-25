import Foundation

/// Tiny thread-safe logger. Writes to stdout and to /tmp/secondscreen.log so the
/// app is still diagnosable when launched through `open` (where stdout is lost).
final class Log {
    static let shared = Log()
    static let path: String = {
        if let custom = ProcessInfo.processInfo.environment["SECONDSCREEN_LOG"], !custom.isEmpty {
            return custom
        }
        return "/tmp/secondscreen.log"
    }()

    private let lock = NSLock()
    private let fileHandle: FileHandle?
    private let formatter: DateFormatter

    private init() {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"

        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.path) {
            fm.createFile(atPath: Self.path, contents: nil)
        }
        fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: Self.path))
        let append = ProcessInfo.processInfo.environment["SECONDSCREEN_LOG_APPEND"] == "1"
        if append {
            _ = try? fileHandle?.seekToEnd()
        } else {
            _ = try? fileHandle?.truncate(atOffset: 0)
        }
    }

    func info(_ message: String) { write("INFO ", message) }
    func warn(_ message: String) { write("WARN ", message) }
    func error(_ message: String) { write("ERROR", message) }

    private func write(_ level: String, _ message: String) {
        let line = "\(formatter.string(from: Date())) \(level) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        FileHandle.standardOutput.write(data)
        fileHandle?.write(data)
        lock.unlock()
    }
}
