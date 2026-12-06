import Foundation
import Darwin

final class Logger {
    static let shared = Logger()

    private let queue = DispatchQueue(label: "markha.logger")
    /// Raw descriptor rather than FileHandle: it is opened O_APPEND so every
    /// write is atomically positioned at end-of-file by the kernel. A cached
    /// write offset (what FileHandle keeps) silently overwrites another
    /// writer's bytes — and rotation makes the same handle write into an
    /// already-unlinked inode.
    private var fd: Int32 = -1
    let logFileURL: URL

    // Rotation: keep the live log bounded and one previous generation.
    private let maxBytes: UInt64 = 5 * 1024 * 1024
    private let rotateCheckInterval = 200
    private var writesSinceCheck = 0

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
        logFileURL = dir.appendingPathComponent("markha.log")
        openLog()
        Self.tightenSiblingLogs(in: dir)
    }

    /// Warnings and errors also go to stderr, which launchd redirects into
    /// `launchd.err.log` — a file launchd creates 0644. Everything in this
    /// directory is rclone output about the user's private cloud, so lock the
    /// whole directory down on every launch, not just our own file.
    private static func tightenSiblingLogs(in dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasSuffix(".log") {
            chmod(dir.appendingPathComponent(name).path, 0o600)
        }
    }

    /// 0600: the log carries rclone output, which can include API URLs with
    /// credentials. Even with redaction it is not world-readable material.
    private func openLog() {
        fd = open(logFileURL.path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
        if fd >= 0 {
            // Tighten an existing log that a previous version created 0644.
            chmod(logFileURL.path, 0o600)
        }
    }

    func log(_ message: String, level: String = "INFO") {
        let ts = tsFormatter.string(from: Date())
        let line = "[\(ts)] [\(level)] \(Self.redact(message))\n"
        queue.async { [weak self] in
            guard let self, let data = line.data(using: .utf8) else { return }
            // Surface warnings/errors on stderr (→ launchd.err.log) but keep the
            // firehose of INFO lines out of it so that file stays small.
            if level != "INFO" {
                data.withUnsafeBytes { _ = write(2, $0.baseAddress, $0.count) }
            }
            self.rotateIfNeeded()
            if self.fd < 0 { self.openLog() }
            guard self.fd >= 0 else { return }
            data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = write(self.fd, buf.baseAddress!.advanced(by: off), buf.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
        }
    }

    func info(_ m: String)  { log(m, level: "INFO") }
    func warn(_ m: String)  { log(m, level: "WARN") }
    func error(_ m: String) { log(m, level: "ERROR") }

    // MARK: - Credential redaction

    /// rclone logs full API URLs, which for Mail.ru embed a live `access_token`.
    /// Those lines are forwarded here verbatim and also end up in skipped.json
    /// and the Skipped Files UI, so scrub at the single choke point.
    private static let secretKeys = ["access_token", "refresh_token", "client_secret",
                                     "token", "password", "pass", "api_key", "apikey"]

    static func redact(_ s: String) -> String {
        guard s.contains("=") || s.contains(":") else { return s }
        var out = s
        for key in secretKeys {
            for separator in ["=", "\":\"", "\": \""] {
                let needle = key + separator
                var searchFrom = out.startIndex
                while let r = out.range(of: needle, options: .caseInsensitive, range: searchFrom..<out.endIndex) {
                    // The secret runs until the next delimiter that cannot be
                    // part of a token value.
                    let valueStart = r.upperBound
                    let stop = CharacterSet(charactersIn: "&\"' ,}\n\t")
                    var valueEnd = valueStart
                    while valueEnd < out.endIndex,
                          let scalar = out[valueEnd].unicodeScalars.first,
                          !stop.contains(scalar) {
                        valueEnd = out.index(after: valueEnd)
                    }
                    if valueEnd > valueStart {
                        out.replaceSubrange(valueStart..<valueEnd, with: "REDACTED")
                        searchFrom = out.range(of: "REDACTED", range: valueStart..<out.endIndex)?.upperBound ?? out.endIndex
                    } else {
                        searchFrom = valueStart
                    }
                    if searchFrom >= out.endIndex { break }
                }
            }
        }
        return out
    }

    // MARK: - Rotation (must run on `queue`)

    /// Size is read from the filesystem rather than a per-process counter: a
    /// counter is wrong the moment anything else appends to the same file.
    private func rotateIfNeeded() {
        writesSinceCheck += 1
        guard writesSinceCheck >= rotateCheckInterval || fd < 0 else { return }
        writesSinceCheck = 0

        var st = stat()
        guard fd >= 0, fstat(fd, &st) == 0, UInt64(st.st_size) >= maxBytes else { return }

        let fm = FileManager.default
        let rotated = logFileURL.deletingPathExtension().appendingPathExtension("1.log")
        // Serialize rotation across processes so two Markhas (or a future
        // helper) can't rotate the same file twice and lose a generation.
        let gate = open(logFileURL.path + ".rotate", O_CREAT | O_RDWR, 0o600)
        if gate >= 0 { flock(gate, LOCK_EX) }
        defer { if gate >= 0 { flock(gate, LOCK_UN); close(gate) } }

        // Re-check under the lock: another process may have just rotated.
        var recheck = stat()
        if stat(logFileURL.path, &recheck) == 0, UInt64(recheck.st_size) < maxBytes {
            reopen()
            return
        }
        try? fm.removeItem(at: rotated)
        try? fm.moveItem(at: logFileURL, to: rotated)
        reopen()
    }

    private func reopen() {
        if fd >= 0 { close(fd); fd = -1 }
        openLog()
    }
}
