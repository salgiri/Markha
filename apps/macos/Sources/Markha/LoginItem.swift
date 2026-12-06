import Foundation
import ServiceManagement

/// Opening Markha at login, as a real login item (System Settings → General →
/// Login Items), not a hand-written LaunchAgent: launched that way macOS knows
/// Markha as an app, which is what lets its notifications through.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// A sync app should run from login on. Done once, and only for a copy in
    /// an Applications folder: a login item pointing into a build folder would
    /// break as soon as the folder moves.
    static func enableOnFirstLaunch() {
        let key = "v2.loginItemSetUp"
        let installed = Bundle.main.bundlePath.contains("/Applications/")
        guard installed, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        do {
            try set(true)
        } catch {
            AppLog.note("login item not set up: \(error.localizedDescription)")
        }
    }
}
