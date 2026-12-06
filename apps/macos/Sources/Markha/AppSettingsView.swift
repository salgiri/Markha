import AppKit
import SwiftUI

/// Markha › Settings: what applies to the whole app.
struct AppSettingsView: View {
    @Environment(EngineStore.self) private var store
    @State private var openAtLogin = LoginItem.isEnabled
    @State private var loginFailure: String?
    @State private var notificationsAllowed: Bool?

    var body: some View {
        Form {
            Section {
                Toggle("Open Markha at login", isOn: Binding(get: { openAtLogin }, set: setOpenAtLogin))
                if let loginFailure {
                    Text(loginFailure).foregroundStyle(.red)
                }
            } footer: {
                Text("Clouds sync only while Markha is open.")
            }
            Section {
                LabeledContent("Notifications") {
                    Text(notificationText)
                }
                Button("Open notification settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } footer: {
                Text("Markha tells you when a cloud stops syncing and when it recovers.")
            }
            Section {
                LabeledContent("Version", value: Bundle.main.version)
                LabeledContent("rclone", value: Bundle.main.bundledRclone == nil ? "Installed on this Mac" : "Built in")
                if let sandbox = store.sandboxRoot {
                    LabeledContent("Demo folder", value: sandbox)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            await Notifications.shared.refreshPermission()
            notificationsAllowed = Notifications.shared.allowed
        }
    }

    private var notificationText: String {
        switch notificationsAllowed {
        case true?: "On"
        case false?: "Off"
        case nil: "Checking"
        }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginFailure = nil
        } catch {
            loginFailure = "macOS didn't allow that: \(error.localizedDescription)"
        }
        openAtLogin = LoginItem.isEnabled
    }
}

extension Bundle {
    var version: String {
        (object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "development build"
    }
}
