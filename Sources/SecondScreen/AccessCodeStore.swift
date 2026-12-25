import Foundation

/// Keeps the default (non-explicit) access code stable across app launches so a
/// tablet that saved the code can reconnect without typing it again. Stored as a
/// small 0600 file under Application Support (or SECONDSCREEN_CODE_FILE for tests).
enum AccessCodeStore {
    static func defaultURL() -> URL {
        if let custom = ProcessInfo.processInfo.environment["SECONDSCREEN_CODE_FILE"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("SecondScreen", isDirectory: true)
            .appendingPathComponent("access-code.txt")
    }

    static func isValid(_ code: String) -> Bool {
        code.count >= 4 && code.count <= 64 && !code.contains(where: \.isWhitespace)
    }

    /// Returns the saved code if valid; otherwise saves `fallback` and returns it.
    /// If saving fails, still returns the fallback so the app keeps working for this
    /// launch and reports the error for logging.
    static func loadOrCreate(fallback: String) -> (code: String, saved: Bool, error: Error?) {
        loadOrCreate(fallback: fallback, url: defaultURL())
    }

    static func loadOrCreate(fallback: String, url: URL) -> (code: String, saved: Bool, error: Error?) {
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValid(trimmed) {
                return (trimmed, false, nil)
            }
        }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try (fallback + "\n").write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return (fallback, true, nil)
        } catch {
            return (fallback, false, error)
        }
    }
}
