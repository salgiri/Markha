import AppKit
import MarkhaBridge
import Observation

/// What the window shows on the right.
enum Selection: Hashable {
    case cloud(String)
    case addCloud
}

/// The app's one view of the engine. Every screen reads from here and acts
/// through here; the engine's own state lives in the Rust core.
@MainActor @Observable
final class EngineStore {
    static let shared = EngineStore()

    enum Phase: Equatable {
        case starting
        case running
        /// Another Markha holds the instance lock (v1, or a second copy).
        case otherCopyRunning(pid: UInt32?)
        /// config.json exists but cannot be read; Markha never overwrites it.
        case configUnreadable(String)
        case failed(String)
    }

    private(set) var phase: Phase = .starting
    private(set) var clouds: [Cloud] = []
    /// What each cloud's last finished sync changed, newest run only.
    private(set) var lastChanges: [String: [FileChange]] = [:]
    /// A failed action in the person's words, shown until dismissed.
    var actionError: String?
    var selection: Selection?

    @ObservationIgnored private(set) var engine: MarkhaEngine?
    /// Opens the main window; set once the menu bar icon is on screen.
    @ObservationIgnored private var openWindow: (() -> Void)?
    @ObservationIgnored private var windowWanted = false

    var isRunning: Bool { engine != nil }

    /// A demo or test folder in place of the real setup (`MARKHA_SANDBOX`).
    var sandboxRoot: String? { ProcessInfo.processInfo.environment["MARKHA_SANDBOX"] }

    /// Demo mode only: the pane to open on (`MARKHA_DEMO_PANE`: skipped, settings, add, rename,
    /// appsettings), for screenshots and reviews.
    var demoPane: String? {
        sandboxRoot == nil ? nil : ProcessInfo.processInfo.environment["MARKHA_DEMO_PANE"]
    }

    func start() {
        guard engine == nil else { return }
        let options = EngineOptions(bundledRclone: Bundle.main.bundledRclone?.path, sandboxRoot: sandboxRoot)
        do {
            let engine = try MarkhaEngine.start(options: options, observer: Relay(store: self))
            self.engine = engine
            clouds = engine.clouds().sorted(by: Self.byName)
            phase = .running
            if demoPane == "add" { selection = .addCloud }
            if sandboxRoot != nil, let id = ProcessInfo.processInfo.environment["MARKHA_DEMO_CLOUD"] {
                selection = .cloud(id)
            }
            if clouds.isEmpty { showMainWindow(nil) }
        } catch MarkhaError.AlreadyRunning(let pid) {
            phase = .otherCopyRunning(pid: pid)
            showMainWindow(nil)
        } catch MarkhaError.ConfigUnreadable(let reason) {
            phase = .configUnreadable(reason)
            showMainWindow(nil)
        } catch {
            phase = .failed(String(describing: error))
            showMainWindow(nil)
        }
    }

    /// Stop every cloud and release the instance lock. Waits for rclone.
    func shutdown() async {
        guard let engine else { return }
        await engine.shutdown()
        self.engine = nil
    }

    func cloud(_ id: String) -> Cloud? { clouds.first { $0.id == id } }

    // MARK: - Window

    func setWindowOpener(_ open: @escaping () -> Void) {
        openWindow = open
        if windowWanted { showMainWindow(nil) }
    }

    func showMainWindow(_ cloudId: String?) {
        if let cloudId { selection = .cloud(cloudId) }
        guard let openWindow else {
            windowWanted = true
            return
        }
        windowWanted = false
        openWindow()
        NSApp.activate()
    }

    // MARK: - Actions

    func syncNow(_ id: String) { perform { try $0.syncNow(cloudId: id) } }
    func recheck(_ id: String) { perform { try $0.recheck(cloudId: id) } }
    func resume(_ id: String) { perform { try $0.resume(cloudId: id) } }
    func pause(_ id: String, until: Date?) {
        perform { try $0.pause(cloudId: id, untilEpoch: until?.timeIntervalSince1970) }
    }
    func retrySkipped(_ id: String, paths: [String]? = nil) {
        perform { try $0.retrySkipped(cloudId: id, paths: paths) }
    }
    func forgetMissingSkipped(_ id: String) { perform { try $0.forgetMissingSkipped(cloudId: id) } }
    func update(_ id: String, settings: CloudSettings) {
        perform { try $0.updateSettings(cloudId: id, settings: settings) }
    }

    /// Stop syncing a cloud and forget it. Its files stay where they are.
    func remove(_ id: String) async {
        guard let engine else { return }
        do {
            try await engine.removeCloud(cloudId: id)
            if selection == .cloud(id) { selection = clouds.first.map { .cloud($0.id) } }
        } catch {
            actionError = Self.describe(error)
        }
    }

    private func perform(_ action: (MarkhaEngine) throws -> Void) {
        guard let engine else { return }
        do { try action(engine) } catch { actionError = Self.describe(error) }
    }

    // MARK: - Engine events (main thread, in order)

    fileprivate func apply(_ cloud: Cloud) {
        if let i = clouds.firstIndex(where: { $0.id == cloud.id }) {
            let renamed = clouds[i].settings.name != cloud.settings.name
            clouds[i] = cloud
            if renamed { clouds.sort(by: Self.byName) }
        } else {
            clouds.append(cloud)
            clouds.sort(by: Self.byName)
        }
    }

    fileprivate func removed(_ id: String) {
        clouds.removeAll { $0.id == id }
        lastChanges[id] = nil
    }

    fileprivate func finished(_ id: String, changes: [FileChange]) {
        lastChanges[id] = changes
    }

    private static func byName(_ a: Cloud, _ b: Cloud) -> Bool {
        a.settings.name.localizedStandardCompare(b.settings.name) == .orderedAscending
    }

    /// An engine error in the person's words, with what to do next.
    static func describe(_ error: Error) -> String {
        guard let error = error as? MarkhaError else { return String(describing: error) }
        switch error {
        case .SignInRejected(let reason):
            return "The service didn't accept the sign-in. Check the details and try again. (\(reason))"
        case .Offline:
            return "Markha couldn't reach the service. Check the internet connection and try again."
        case .SignInBusy:
            return "Another sign-in is still open in the browser. Finish it or cancel it first."
        case .TimedOut:
            return "That took too long. Try again."
        case .Cancelled:
            return "Cancelled."
        case .UnknownCloud:
            return "That cloud is no longer in Markha."
        case .Stopped:
            return "Markha is quitting."
        case .AlreadyRunning:
            return "Another copy of Markha is running. Quit it first."
        case .ConfigUnreadable(let reason), .InvalidCloud(let reason), .Io(let reason):
            return reason.prefix(1).uppercased() + reason.dropFirst()
        }
    }
}

/// Hands engine events to the main thread in the order they happened.
final class Relay: EngineObserver {
    private let store: EngineStore

    init(store: EngineStore) { self.store = store }

    func cloudChanged(cloud: Cloud) { onMain { $0.apply(cloud) } }
    func cloudRemoved(cloudId: String) { onMain { $0.removed(cloudId) } }
    func alert(alert: CloudAlert) { onMain { _ in Notifications.shared.post(alert) } }
    func syncFinished(cloudId: String, ok: Bool, changes: [FileChange]) {
        // A failed run's list is partial; the status already says it failed.
        guard ok else { return }
        onMain { $0.finished(cloudId, changes: changes) }
    }

    private func onMain(_ work: @escaping @MainActor @Sendable (EngineStore) -> Void) {
        let store = store
        DispatchQueue.main.async { MainActor.assumeIsolated { work(store) } }
    }
}

extension Bundle {
    /// The pinned rclone shipped in the app (absent when run unbundled).
    var bundledRclone: URL? {
        let url = bundleURL.appending(path: "Contents/Helpers/rclone")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
}
