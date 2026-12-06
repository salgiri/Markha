import MarkhaBridge
import SwiftUI

/// The one place a cloud's state becomes words, a symbol and a colour. Status
/// is always said in words; the symbol and colour only repeat it.
extension Cloud {
    var name: String { settings.name }

    var headline: String {
        switch state {
        case .idle: "Up to date"
        case .syncing: progress?.recheck == true ? "Comparing everything" : "Syncing"
        case .error: "Not syncing"
        case .needsRecheck: "Needs a full check"
        case .filesSkipped(let count): count == 1 ? "1 file held out" : "\(count) files held out"
        case .paused: "Paused"
        }
    }

    /// One line under the headline: when, how far, or what to do.
    func detail(now: Date = .now) -> String {
        switch state {
        case .idle:
            return lastSyncEpoch.map { "Synced \(Format.relative($0, now: now))" } ?? "Not synced yet"
        case .syncing:
            return progress.map(Format.progressLine) ?? "Starting"
        case .error(let message):
            guard let retry = nextRetryEpoch else { return message }
            return "\(message) Markha tries again \(Format.relative(retry, now: now))."
        case .needsRecheck:
            return "The next sync compares this Mac and the cloud in full."
        case .filesSkipped:
            return "Everything else is up to date."
        case .paused:
            return pauseUntilEpoch.map { "Until \(Format.time($0))" } ?? "Until you resume"
        }
    }

    var symbol: String {
        switch state {
        case .idle: "checkmark.icloud"
        case .syncing: "arrow.triangle.2.circlepath"
        case .error, .filesSkipped: "exclamationmark.icloud"
        case .needsRecheck: "arrow.clockwise.icloud"
        case .paused: "pause.circle"
        }
    }

    /// Green when all is well, orange when something is off, red when it stopped. Paused is grey:
    /// neither working nor a problem.
    var tint: Color {
        switch state {
        case .idle, .syncing: .green
        case .filesSkipped, .needsRecheck: .orange
        case .error: .red
        case .paused: .secondary
        }
    }

    var isSyncing: Bool { state == .syncing }

    /// Where the files live in the cloud, in words.
    var cloudPlace: String {
        let folder = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let service = providers().first(where: { $0.id == provider })?.name else {
            return Format.path(remotePath)
        }
        return folder.isEmpty ? "All of \(service)" : "\(service), folder \(folder)"
    }

    /// 0…1 when the size of the work is known.
    var fraction: Double? {
        guard let p = progress, p.totalBytes > 0 else { return nil }
        return min(1, Double(p.bytes) / Double(p.totalBytes))
    }

    /// Something only the person can sort out. A full check is not: Markha runs it by itself.
    var needsAttention: Bool {
        switch state {
        case .error, .filesSkipped: true
        case .idle, .syncing, .needsRecheck, .paused: false
        }
    }
}

extension EngineStore {
    /// The menu bar shows the attention mark while any cloud, or Markha itself, needs the person.
    var needsAttention: Bool {
        switch phase {
        case .starting: false
        case .running: clouds.contains(where: \.needsAttention)
        case .otherCopyRunning, .configUnreadable, .failed: true
        }
    }
}

extension SkippedItem {
    var reason: String {
        switch kind {
        case .nameRejected: "The cloud doesn't accept this name"
        case .transferFailed: "Couldn't be copied"
        case .unknown: "Skipped"
        }
    }
}

extension FileChange {
    /// rclone's phrase in plain words.
    var actionWords: String {
        switch action {
        case let a where a.hasPrefix("Copied (new)"): "Added"
        case let a where a.hasPrefix("Copied (replaced"), let a where a.hasPrefix("Updated"): "Updated"
        case let a where a.hasPrefix("Deleted"): "Deleted"
        case let a where a.hasPrefix("Moved"), let a where a.hasPrefix("Renamed"): "Moved"
        default: action
        }
    }
}

enum Format {
    static func relative(_ epoch: Double, now: Date = .now) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        if abs(date.timeIntervalSince(now)) < 60 { return date < now ? "just now" : "in a moment" }
        return date.formatted(.relative(presentation: .named, unitsStyle: .wide))
    }

    static func time(_ epoch: Double) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        let sameDay = Calendar.current.isDateInToday(date)
        return sameDay
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    static func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .file))
    }

    static func progressLine(_ p: CloudProgress) -> String {
        if p.filesTotal == 0 {
            return p.listed == 0 ? "Looking for changes" : "Looking for changes, \(p.listed.formatted()) checked"
        }
        var parts = ["\(p.filesDone.formatted()) of \(p.filesTotal.formatted()) files"]
        if p.bytesPerSecond > 0 { parts.append("\(bytes(UInt64(p.bytesPerSecond)))/s") }
        if let left = p.secondsLeft, left > 0 { parts.append("about \(duration(left)) left") }
        return parts.joined(separator: ", ")
    }

    static func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    /// For "every …": "hour", "6 hours", "day", "2 days".
    static func every(_ seconds: Int64) -> String {
        switch seconds {
        case 3600: "hour"
        case 86400: "day"
        case let s where s > 86400 && s % 86400 == 0: "\(s / 86400) days"
        default: duration(Double(seconds))
        }
    }

    /// A path with the home folder shown as `~`.
    static func path(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
