import Foundation

final class Logger {
    static let shared = Logger()

    private let queue = DispatchQueue(label: "markha.logger")
    private var handle: FileHandle?
    let logFileURL: URL

    // Rotation: keep the live log bounded and one previous generation.
    private let maxBytes: UInt64 = 5 * 1024 * 1024
    private var bytesWritten: UInt64 = 0

    // Reused instead of allocating a formatter per line.
    private let tsFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Markha")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("markha.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        self.logFileURL = url
        let h = try? FileHandle(forWritingTo: url)
        self.handle = h
        self.bytesWritten = (h.flatMap { try? $0.seekToEnd() }) ?? 0
    }

    func log(_ message: String, level: String = "INFO") {
        let ts = tsFormatter.string(from: Date())
        let line = "[\(ts)] [\(level)] \(message)\n"
        queue.async { [weak self] in
            guard let self, let data = line.data(using: .utf8) else { return }
            // Surface warnings/errors on stderr (→ launchd.err.log) but keep the
            // firehose of INFO lines out of it so that file stays small.
            if level != "INFO" {
                try? FileHandle.standardError.write(contentsOf: data)
            }
            self.rotateIfNeeded()
            do {
                try self.handle?.write(contentsOf: data)
                self.bytesWritten += UInt64(data.count)
            } catch {
                // Disk full / handle invalidated — reopen once, best-effort.
                self.reopen()
            }
        }
    }

    func info(_ m: String)  { log(m, level: "INFO") }
    func warn(_ m: String)  { log(m, level: "WARN") }
    func error(_ m: String) { log(m, level: "ERROR") }

    // MARK: - Rotation (must run on `queue`)

    private func rotateIfNeeded() {
        guard bytesWritten >= maxBytes else { return }
        let fm = FileManager.default
        let rotated = logFileURL.deletingPathExtension().appendingPathExtension("1.log")
        try? handle?.close()
        try? fm.removeItem(at: rotated)
        try? fm.moveItem(at: logFileURL, to: rotated)
        fm.createFile(atPath: logFileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: logFileURL)
        bytesWritten = 0
    }

    private func reopen() {
        try? handle?.close()
        handle = try? FileHandle(forWritingTo: logFileURL)
        _ = try? handle?.seekToEnd()
    }
}
