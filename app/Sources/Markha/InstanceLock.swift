import Foundation
import Darwin

/// Guarantees exactly one live Markha process per user account.
///
/// macOS only deduplicates app launches that go through LaunchServices, and the
/// LaunchAgent `execve`s `Contents/MacOS/Markha` directly — so a Finder launch
/// and the agent launch happily coexist, each driving its own `rclone bisync`
/// over the same folders and destroying each other's bisync baseline.
///
/// `flock` is held on the open file description, so the kernel drops it when the
/// process dies for ANY reason (including SIGKILL and panic). That rules out the
/// classic pidfile failure where a crash leaves a stale lock that blocks every
/// future launch.
enum InstanceLock {
    /// Sent by a losing instance so the incumbent can surface its window —
    /// the user double-clicked the app and deserves to see something happen.
    static let showWindowNotification = Notification.Name("app.markha.Markha.showWindow")

    private(set) static var fd: Int32 = -1

    static var lockURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Markha/instance.lock")
    }

    /// Try to become THE instance. Returns false if another one already is.
    /// The descriptor is deliberately never closed: it must outlive every scope
    /// and is reclaimed only when the process exits.
    static func acquire() -> Bool {
        let url = lockURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let handle = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard handle >= 0 else {
            // Can't even open the lock file — fail open rather than refuse to
            // start, since a broken lock must not brick the app entirely.
            Logger.shared.error("instance lock: cannot open \(url.path): \(String(cString: strerror(errno)))")
            return true
        }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            return false
        }
        fd = handle
        ftruncate(handle, 0)
        let stamp = "\(getpid())\n"
        _ = stamp.withCString { write(handle, $0, strlen($0)) }
        return true
    }

    /// PID of the instance currently holding the lock, for a useful log line.
    static func holderPID() -> Int32? {
        guard let text = try? String(contentsOf: lockURL, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
