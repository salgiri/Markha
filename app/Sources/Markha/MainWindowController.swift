import AppKit
import SwiftUI

/// Hosts the SwiftUI `MarkhaRootView` in a single, reused AppKit window opened
/// from the menu-bar item. The app stays an accessory (no Dock icon), so it must
/// `activate(ignoringOtherApps:)` to bring the window forward and become key.
final class MainWindowController: NSWindowController {
    convenience init(app: AppModel) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.title = "Markha"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 860, height: 560)
        win.center()
        win.contentViewController = NSHostingController(rootView: MarkhaRootView(app: app))
        self.init(window: win)
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
