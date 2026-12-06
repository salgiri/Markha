import Foundation

/// Posts banner notifications when a sync enters a problem state and when it
/// recovers, deduplicated per key so a repeating error notifies only once.
/// Keys are namespaced per profile by the caller.
///
/// Delivery uses `osascript "display notification"` rather than
/// UserNotifications: a fully-unsigned / ad-hoc-signed launchd app is not
/// registered with the macOS notification center, so UNUserNotificationCenter
/// silently drops everything. (Move to UNUserNotifications once the app is
/// Developer-ID signed + notarized for richer, actionable notifications.)
final class Notifier {
    static let shared = Notifier()

    private let queue = DispatchQueue(label: "markha.notifier")
    private let lock = NSLock()
    private var postedKeys: [String: Date] = [:]
    /// A problem that is still happening hours later deserves a reminder. Without
    /// this, one banner is the only warning the user ever gets — even if sync
    /// stays broken for weeks.
    private static let repeatAfter: TimeInterval = 6 * 3600

    func requestAuthorization() {}

    /// Post a notification unless the same `key` fired recently.
    func notify(title: String, body: String, key: String) {
        lock.lock()
        if let last = postedKeys[key], Date().timeIntervalSince(last) < Self.repeatAfter {
            lock.unlock()
            return
        }
        postedKeys[key] = Date()
        lock.unlock()
        let script = "display notification \(Self.q(body)) with title \(Self.q(title)) sound name \"default\""
        queue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            do { try p.run(); p.waitUntilExit() }
            catch { Logger.shared.error("notify failed: \(error)") }
        }
    }

    /// Forget all keys with this prefix so the next problem re-notifies. Called
    /// when a profile returns to a healthy state.
    func reset(prefix: String) {
        lock.lock(); defer { lock.unlock() }
        postedKeys = postedKeys.filter { !$0.key.hasPrefix(prefix) }
    }

    private static func q(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
