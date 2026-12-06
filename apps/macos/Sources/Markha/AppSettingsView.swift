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
                // A closure, not `set: setOpenAtLogin`: Xcode 26's default Swift crashes in IR generation on
                // that method reference (found by CI; newer Swift compiles it).
                Toggle("Open Markha at login", isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) }))
                if let loginFailure {
                    Text(loginFailure).foregroundStyle(.red)
                }
            } footer: {
                Text("Clouds sync only while Markha is open.")
            }
            Section {
                LabeledContent("Notifications") {
                    HStack(spacing: 12) {
                        Text(notificationText)
                        Button("Change in System Settings") {
                            let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
                            if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
                        }
                    }
                }
            } footer: {
                Text("Markha tells you when a cloud stops syncing and when it recovers.")
            }
            Section {
                LabeledContent("Log") {
                    Button("Show in Finder") { AppLog.showInFinder() }
                        .disabled(AppLog.file == nil)
                }
                LabeledContent("Something not working?") {
                    Button("Report a problem") { AppLog.reportProblem() }
                }
            } footer: {
                Text("The log lists file and folder names, never passwords. Look it over before you attach it.")
            }
            Section {
                Toggle(
                    "Check for new versions",
                    isOn: Binding(get: { updates.checkAutomatically }, set: { updates.setCheckAutomatically($0) })
                )
                LabeledContent(updateText) {
                    HStack(spacing: 12) {
                        if let new = updates.newVersion {
                            Button("Download") { NSWorkspace.shared.open(new.page) }
                        }
                        Button("Check now") { Task { await updates.check() } }
                            .disabled(updates.state == .checking)
                    }
                }
            } footer: {
                Text("Once a day Markha asks GitHub for its latest version. Nothing about your files or clouds is sent.")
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

    private var updates: Updates { .shared }

    private var updateText: String {
        switch updates.state {
        case .notChecked: "Not checked yet"
        case .checking: "Checking"
        case .upToDate: "This is the latest version"
        case .available(let version, _): "Markha \(version) is available"
        case .failed(let reason): "Couldn't check: \(reason)"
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
