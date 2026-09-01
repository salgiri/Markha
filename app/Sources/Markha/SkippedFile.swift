import Foundation

/// Why one file could not be synced. Stored by raw value so a `skipped.json`
/// written by an older build still decodes once new cases appear.
enum SkipReason: String, Codable {
    /// The cloud rejected the object name (Mail.ru and decomposed Unicode).
    case invalidName
    /// rclone could not transfer this object (server error, permissions, size…).
    case transferFailed
    /// Recorded without a recognizable cause.
    case unknown

    init(rawValueOrUnknown raw: String) { self = SkipReason(rawValue: raw) ?? .unknown }

    /// Short headline shown next to the file.
    var title: String {
        switch self {
        case .invalidName:    return "Name rejected by the cloud"
        case .transferFailed: return "Upload failed"
        case .unknown:        return "Skipped"
        }
    }

    /// One line telling the user what to actually do about it.
    var advice: String {
        switch self {
        case .invalidName:
            return "The cloud refuses this name. Rename the file (or its folder) — plain letters, no unusual marks — then retry."
        case .transferFailed:
            return "The cloud refused the transfer. Retrying usually clears it; if it keeps failing, check the file size and your connection."
        case .unknown:
            return "Retry the file; if it stays here, check the log for details."
        }
    }

    var symbol: String {
        switch self {
        case .invalidName:    return "textformat.abc.dottedunderline"
        case .transferFailed: return "arrow.up.circle.badge.xmark"
        case .unknown:        return "questionmark.circle"
        }
    }
}

/// One file the sync could not carry across, with the reason it was skipped.
///
/// `excluded == true` means the path is also written into the rclone filters
/// file, so bisync stops tripping over it — that is the state the UI calls
/// "skipped". `excluded == false` entries are transient per-run failures kept
/// only so the user can see *what* failed; they are cleared on a clean run.
struct SkippedFile: Codable, Equatable, Identifiable {
    /// Path relative to the profile's local folder, as rclone reports it.
    var path: String
    var reason: SkipReason
    /// The raw rclone message, kept verbatim for the "details" line.
    var detail: String
    var excluded: Bool
    var firstSeenEpoch: Double
    var lastSeenEpoch: Double

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    /// Parent folder, relative to the sync root ("" when at the top level).
    var folder: String { (path as NSString).deletingLastPathComponent }
    var firstSeen: Date { Date(timeIntervalSince1970: firstSeenEpoch) }
    var lastSeen: Date { Date(timeIntervalSince1970: lastSeenEpoch) }

    init(path: String, reason: SkipReason, detail: String, excluded: Bool,
         firstSeenEpoch: Double = Date().timeIntervalSince1970,
         lastSeenEpoch: Double = Date().timeIntervalSince1970) {
        self.path = path
        self.reason = reason
        self.detail = detail
        self.excluded = excluded
        self.firstSeenEpoch = firstSeenEpoch
        self.lastSeenEpoch = lastSeenEpoch
    }

    // Resilient decoding: every field falls back, so a partially-written or
    // older record never fails the whole list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path     = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        detail   = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        excluded = try c.decodeIfPresent(Bool.self, forKey: .excluded) ?? true
        let raw  = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        reason   = SkipReason(rawValueOrUnknown: raw)
        let now  = Date().timeIntervalSince1970
        firstSeenEpoch = try c.decodeIfPresent(Double.self, forKey: .firstSeenEpoch) ?? now
        lastSeenEpoch  = try c.decodeIfPresent(Double.self, forKey: .lastSeenEpoch) ?? firstSeenEpoch
    }

    /// Does the file still exist locally? A skipped entry whose file was since
    /// renamed or deleted is stale — the UI says so instead of silently failing
    /// to reveal it in Finder.
    func existsLocally(root: String) -> Bool {
        FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(path))
    }

    func localURL(root: String) -> URL {
        URL(fileURLWithPath: root).appendingPathComponent(path)
    }
}

/// Reads/writes the per-profile `skipped.json`, caching by file modification
/// date. The menu and the window rebuild their view models on every status tick,
/// so this must not hit the disk each time.
final class SkipStore {
    static let shared = SkipStore()

    private let lock = NSLock()
    private var cache: [String: (stamp: Date, size: Int, entries: [SkippedFile])] = [:]
    /// Hard cap so a pathological run can't grow the file without bound.
    private static let maxEntries = 500

    private init() {}

    /// Read-modify-write under a single lock acquisition.
    ///
    /// `body` must not call back into SkipStore — the lock is not recursive.
    func mutate(at url: URL, _ body: ([SkippedFile]) -> [SkippedFile]) {
        lock.lock(); defer { lock.unlock() }
        let updated = body(readLocked(url))
        writeLocked(updated, to: url)
    }

    func entries(at url: URL) -> [SkippedFile] {
        lock.lock(); defer { lock.unlock() }
        return readLocked(url)
    }

    func write(_ entries: [SkippedFile], to url: URL) {
        lock.lock(); defer { lock.unlock() }
        writeLocked(entries, to: url)
    }

    // MARK: - Locked internals (caller holds `lock`)

    private func readLocked(_ url: URL) -> [SkippedFile] {
        let key = url.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: key)
        let stamp = (attrs?[.modificationDate] as? Date) ?? .distantPast
        let size = (attrs?[.size] as? Int) ?? -1

        if let hit = cache[key], hit.stamp == stamp, hit.size == size {
            return hit.entries
        }

        let decoded: [SkippedFile]
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([SkippedFile].self, from: data) {
            decoded = list.filter { !$0.path.isEmpty }
        } else {
            decoded = []
        }

        cache[key] = (stamp, size, decoded)
        return decoded
    }

    private func writeLocked(_ entries: [SkippedFile], to url: URL) {
        // Trim only the transient diagnostics. `excluded` entries ARE the rclone
        // filters file: dropping one silently puts a poison file back in the
        // sync path and wedges the profile again.
        var trimmed = entries
        if trimmed.count > Self.maxEntries {
            let held = trimmed.filter { $0.excluded }
            let transient = trimmed.filter { !$0.excluded }
            let room = max(0, Self.maxEntries - held.count)
            trimmed = held + transient.suffix(room)
            let dropped = entries.count - trimmed.count
            if dropped > 0 {
                Logger.shared.warn("skip list: dropped \(dropped) transient record(s) over the \(Self.maxEntries) cap")
            }
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? enc.encode(trimmed) {
            try? data.write(to: url, options: .atomic)
        }
        // Re-stat after writing so the next read sees the fresh entries.
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        cache[url.path] = ((attrs?[.modificationDate] as? Date) ?? .distantPast,
                           (attrs?[.size] as? Int) ?? -1, trimmed)
    }
}
