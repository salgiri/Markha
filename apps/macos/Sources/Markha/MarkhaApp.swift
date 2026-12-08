import AppKit
import SwiftUI

@main
struct MarkhaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = EngineStore.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView().environment(store)
        } label: {
            MenuBarIcon().environment(store)
        }
        .menuBarExtraStyle(.window)

        Window("Markha", id: MainWindow.id) {
            MainWindow().environment(store)
        }
        .defaultSize(width: 880, height: 580)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            AppSettingsView().environment(store)
        }
    }
}

/// The menu bar icon: Markha's cloud, with "!" while something needs the person.
struct MenuBarIcon: View {
    @Environment(EngineStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(nsImage: store.needsAttention ? MenuBarArt.attention : MenuBarArt.logo)
            .onAppear {
                store.setWindowOpener { openWindow(id: MainWindow.id) }
                // Demo mode only: open on Settings, for screenshots.
                if store.demoPane == "appsettings" { openSettings() }
            }
            .accessibilityLabel(store.needsAttention ? "Markha needs attention" : "Markha")
    }
}

/// The owner's logo (logo/*.svg, made into PDFs by scripts/make-icons-macos.sh) as template
/// images, so macOS tints them for a light or dark menu bar.
@MainActor
enum MenuBarArt {
    static let logo = image("MenuBarLogo", fallback: "icloud")
    static let attention = image("MenuBarAttention", fallback: "exclamationmark.icloud")

    private static func image(_ name: String, fallback: String) -> NSImage {
        let url = Bundle.main.url(forResource: name, withExtension: "pdf")
        guard let image = url.flatMap(NSImage.init(contentsOf:)) else {
            return NSImage(systemSymbolName: fallback, accessibilityDescription: nil) ?? NSImage()
        }
        // 16 pt tall like other menu bar icons; the drawing is 2293 × 1487.
        image.size = NSSize(width: (CGFloat(16 * 2293) / 1487).rounded(), height: 16)
        image.isTemplate = true
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var openedByPerson = true
    private var sigterm: DispatchSourceSignal?

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppLog.start()
        // Started at login, Markha stays in the menu bar; opened by a person, it shows its window.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        openedByPerson = !atLogin
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOnSIGTERM()
        Notifications.shared.setUp()
        EngineStore.shared.start()
        Updates.shared.start()
        LoginItem.enableOnFirstLaunch()
        if openedByPerson { EngineStore.shared.showMainWindow(nil) }
    }

    /// Opening Markha again while it runs (Finder, Spotlight) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { EngineStore.shared.showMainWindow(nil) }
        return true
    }

    /// Quit waits for running syncs to stop cleanly (rclone gets a few seconds).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let store = EngineStore.shared
        guard store.isRunning else { return .terminateNow }
        Task {
            await store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// `kill` and uninstall scripts send SIGTERM, whose default ends Markha on the spot and leaves its
    /// rclone running on. Treated as Quit instead, so syncs stop cleanly first.
    private func quitOnSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            AppLog.note("SIGTERM received; quitting")
            // Not from inside this main-queue block: Quit waits for the syncs to stop, and that
            // wait needs the main queue, so calling it here would hang for good.
            RunLoop.main.perform {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
        source.resume()
        sigterm = source
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
