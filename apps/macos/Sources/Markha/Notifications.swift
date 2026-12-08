import AppKit
import MarkhaBridge
import UserNotifications

/// Markha's own notifications, from Markha with its icon. The engine decides
/// when to notify (once per problem, a reminder after hours); this posts them.
/// A banner's identifier is the problem's key, so a repeat replaces the old
/// banner instead of stacking, and banners group per cloud.
@MainActor
final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifications()

    /// Whether the person allows Markha's notifications; nil until known.
    private(set) var allowed: Bool?

    func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task {
            do {
                allowed = try await center.requestAuthorization(options: [.alert, .sound])
                AppLog.note(allowed == true ? "notifications allowed" : "notifications turned off in System Settings")
            } catch {
                allowed = false
                AppLog.note("notification permission failed: \(error.localizedDescription)")
            }
        }
    }

    func refreshPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    func post(_ alert: CloudAlert) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        // Its own thread: the "syncing again" banner clears the cloud's problem
        // banners, and this one reports something done, not a problem.
        content.threadIdentifier = alert.kind == .deletionsKept ? "\(alert.cloudId).deletions" : alert.cloudId
        content.userInfo = ["cloudId": alert.cloudId]
        if alert.kind != .recovered { content.sound = .default }
        let request = UNNotificationRequest(identifier: alert.key, content: content, trigger: nil)
        let cloudId = alert.cloudId
        let recovered = alert.kind == .recovered
        Task {
            let center = UNUserNotificationCenter.current()
            if recovered {
                // The problem is over: its banner should not linger.
                let stale = await center.deliveredNotifications()
                    .filter { $0.request.content.threadIdentifier == cloudId }
                    .map(\.request.identifier)
                center.removeDeliveredNotifications(withIdentifiers: stale)
            }
            do {
                try await center.add(request)
                AppLog.note("notification posted: \(request.identifier)")
            } catch {
                AppLog.note("notification not posted: \(error.localizedDescription)")
            }
        }
    }

    /// Once per version (`Updates` decides); a click opens the release page.
    func postNewVersion(_ version: String, page: URL) {
        let content = UNMutableNotificationContent()
        content.title = "Markha \(version) is available"
        content.body = "Download it from GitHub and put it in Applications in place of this one. Your clouds stay."
        content.userInfo = ["releasePage": page.absoluteString]
        let request = UNNotificationRequest(identifier: "new-version", content: content, trigger: nil)
        Task {
            do {
                try await UNUserNotificationCenter.current().add(request)
                AppLog.note("notification posted: new version \(version)")
            } catch {
                AppLog.note("notification not posted: \(error.localizedDescription)")
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// A click on a banner opens that cloud, or the release page of a new version.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        if let page = (info["releasePage"] as? String).flatMap(URL.init(string:)) {
            await MainActor.run { _ = NSWorkspace.shared.open(page) }
            return
        }
        let cloudId = info["cloudId"] as? String
        await MainActor.run { EngineStore.shared.showMainWindow(cloudId) }
    }
}
