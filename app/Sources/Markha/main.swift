import AppKit

// Exactly one Markha per user. A second launch (Finder double-click while the
// LaunchAgent copy runs, or vice versa) hands the window to the incumbent and
// exits cleanly — two instances would drive two rclone bisyncs over the same
// folders and shred each other's sync baseline.
if !InstanceLock.acquire() {
    let holder = InstanceLock.holderPID().map(String.init) ?? "unknown"
    Logger.shared.warn("another Markha instance (pid \(holder)) is already running; handing over and exiting")
    DistributedNotificationCenter.default().postNotificationName(
        InstanceLock.showWindowNotification, object: nil, userInfo: nil, deliverImmediately: true)
    // exit(0), not a crash: the LaunchAgent's KeepAlive is configured to leave a
    // clean exit alone, so this cannot become a respawn loop.
    exit(0)
}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.setActivationPolicy(.accessory)

signal(SIGTERM, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler {
    NSApp.terminate(nil)
}
sigtermSource.resume()

app.run()
