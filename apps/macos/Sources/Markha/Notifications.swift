import AppKit
import MarkhaBridge
import OSLog
import UserNotifications

let log = Logger(subsystem: "app.markha.Markha", category: "app")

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
                log.notice("notifications allowed: \(self.allowed == true, privacy: .public)")
            } catch {
                allowed = false
                log.error("notification permission failed: \(error.localizedDescription, privacy: .public)")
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
        content.threadIdentifier = alert.cloudId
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
                log.notice("notification posted: \(request.identifier, privacy: .public)")
            } catch {
                log.error("notification not posted: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// A click on a banner opens that cloud.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let cloudId = response.notification.request.content.userInfo["cloudId"] as? String
        await MainActor.run { EngineStore.shared.showMainWindow(cloudId) }
    }
}
