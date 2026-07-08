import AppKit

/// Owns the entire runtime for one sync profile: its SyncEngine, folder watcher,
/// periodic timer, timed-pause bookkeeping, status and notifications. The app
/// holds one ProfileRunner per account, all independent.
final class ProfileRunner {
    let id: String

    private let configLock = NSLock()
    private var _config: Config

    private var engine: SyncEngine!
    private var watcher: FileWatcher!
    private var timer: Timer?
    private var resumeTimer: Timer?

    private var previousStatus: SyncStatus = .idle
    private var hadProblemSinceIdle = false
    private(set) var progress: String?

    /// Fired (on main) whenever anything the menu shows changes.
    var onChanged: (() -> Void)?

    init(config: Config) {
        self.id = config.id
        self._config = config
    }

    // MARK: - Snapshots

    func snapshot() -> Config {
        configLock.lock(); defer { configLock.unlock() }
        return _config
    }
    private func mutate(_ body: (inout Config) -> Void) {
        configLock.lock(); body(&_config); configLock.unlock()
    }

    var name: String { snapshot().name }
    var localPath: String { snapshot().localPath }
    var paused: Bool { snapshot().paused }
    var status: SyncStatus { engine?.status ?? .idle }
    var lastSync: Date? { engine?.lastSyncDate }
    var nextSyncDate: Date? { timer?.fireDate }

    // MARK: - Lifecycle

    func start() {
        let cfg = snapshot()
        Logger.shared.info("[\(cfg.name)] starting, local=\(cfg.localPath) remote=\(cfg.remote)")

        DispatchQueue.global(qos: .utility).async { PathSanitizer.normalizeTree(root: cfg.localPath) }

        engine = SyncEngine(configProvider: { [weak self] in self?.snapshot() ?? cfg })
        engine.onStatusChange = { [weak self] status in self?.handleStatus(status) }
        engine.onSyncingChange = { [weak self] syncing in self?.watcher?.setPaused(syncing) }
        engine.onProgress = { [weak self] p in
            self?.progress = p
            self?.onChanged?()
        }

        watcher = FileWatcher(path: cfg.localPath, debounce: cfg.debounceSeconds) { [weak self] in
            Logger.shared.info("[\(self?.name ?? "?")] local change → enqueue sync")
            self?.engine.syncNow()
        }
        watcher.start()

        rescheduleTimer(interval: cfg.syncIntervalSeconds)

        // Defer the first sync if a recent one already ran: re-listing the whole
        // remote is expensive, and nothing meaningful changes across a quick
        // restart. If the last sync is older than the interval, sync right away.
        let sinceLast = Date().timeIntervalSince1970 - cfg.lastSyncEpoch
        let interval = Double(cfg.syncIntervalSeconds)
        let firstDelay = (cfg.lastSyncEpoch > 0 && sinceLast < interval)
            ? max(2, interval - sinceLast) : 2
        if firstDelay > 2 {
            Logger.shared.info("[\(cfg.name)] last sync \(Int(sinceLast))s ago — deferring first sync \(Int(firstDelay))s")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + firstDelay) { [weak self] in self?.engine.syncNow() }
        restoreTimedPauseIfNeeded()
    }

    func stop() {
        watcher?.stop()
        timer?.invalidate(); timer = nil
        resumeTimer?.invalidate(); resumeTimer = nil
        engine?.cancel()
    }

    private func rescheduleTimer(interval: Int) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval), repeats: true) { [weak self] _ in
            self?.engine.syncNow()
        }
    }

    // MARK: - Status + notifications

    private func handleStatus(_ status: SyncStatus) {
        // Persist the successful-sync timestamp so a restart can skip the re-list.
        if case .idle = status, let last = engine?.lastSyncDate {
            let epoch = last.timeIntervalSince1970
            if abs(snapshot().lastSyncEpoch - epoch) > 1 {
                mutate { $0.lastSyncEpoch = epoch }
                persist()
            }
        }
        notifyOnTransition(to: status)
        onChanged?()
    }

    private func notifyOnTransition(to status: SyncStatus) {
        defer { previousStatus = status }
        guard status != previousStatus else { return }
        let n = name
        switch status {
        case .error(let m):
            hadProblemSinceIdle = true
            Notifier.shared.notify(title: "\(n) — sync error", body: m, key: "\(id):error:\(m)")
        case .needsResync:
            hadProblemSinceIdle = true
            Notifier.shared.notify(title: "\(n) needs recovery",
                                   body: "Open the menu and click Recover.", key: "\(id):needsResync")
        case .blocked(let c):
            hadProblemSinceIdle = true
            Notifier.shared.notify(title: "\(n) — \(c) file\(c == 1 ? "" : "s") skipped",
                                   body: "Unsyncable names. Use “Retry Skipped Files”.", key: "\(id):blocked:\(c)")
        case .idle:
            if hadProblemSinceIdle {
                Notifier.shared.notify(title: "\(n) recovered", body: "Sync is back to normal.",
                                       key: "\(id):recovered")
            }
            hadProblemSinceIdle = false
            Notifier.shared.reset(prefix: "\(id):")
        case .syncing, .paused:
            break
        }
    }

    // MARK: - Actions

    func syncNow() { engine.syncNow() }
    func requestResync() { engine.requestResync() }
    func openFolder() { NSWorkspace.shared.open(URL(fileURLWithPath: localPath)) }

    func togglePause() {
        var nowPaused = false
        mutate { $0.paused.toggle(); $0.pauseUntilEpoch = 0; nowPaused = $0.paused }
        persist()
        resumeTimer?.invalidate(); resumeTimer = nil
        if nowPaused {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.engine.cancel() }
        } else {
            engine.syncNow()
        }
        onChanged?()
    }

    func pauseFor(_ interval: TimeInterval) {
        mutate { $0.paused = true; $0.pauseUntilEpoch = Date().timeIntervalSince1970 + interval }
        persist()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.engine.cancel() }
        scheduleResume(after: interval)
        Logger.shared.info("[\(name)] paused for \(Int(interval))s")
        onChanged?()
    }

    private func scheduleResume(after interval: TimeInterval) {
        resumeTimer?.invalidate()
        resumeTimer = Timer.scheduledTimer(withTimeInterval: max(1, interval), repeats: false) { [weak self] _ in
            self?.resumeFromPause()
        }
    }

    private func resumeFromPause() {
        resumeTimer?.invalidate(); resumeTimer = nil
        mutate { $0.paused = false; $0.pauseUntilEpoch = 0 }
        persist()
        Logger.shared.info("[\(name)] auto-resumed from timed pause")
        engine.syncNow()
        onChanged?()
    }

    private func restoreTimedPauseIfNeeded() {
        let cfg = snapshot()
        guard cfg.paused, cfg.pauseUntilEpoch > 0 else { return }
        let remaining = cfg.pauseUntilEpoch - Date().timeIntervalSince1970
        if remaining <= 0 { resumeFromPause() }
        else {
            scheduleResume(after: remaining)
            Logger.shared.info("[\(name)] restored timed pause, \(Int(remaining))s remaining")
        }
    }

    func revealSkipped() {
        let cfg = snapshot()
        let urls = cfg.loadQuarantine().map { URL(fileURLWithPath: cfg.localPath).appendingPathComponent($0) }
        if urls.isEmpty { NSWorkspace.shared.open(URL(fileURLWithPath: cfg.localPath)) }
        else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func retrySkipped() {
        let cfg = snapshot()
        cfg.clearQuarantine()
        cfg.writeFiltersFile()
        engine.requestResync()
    }

    /// Apply edited settings live. Returns nothing; the app persists AppConfig.
    func applyProfile(_ new: Config) {
        let old = snapshot()
        mutate { $0 = new }
        if new.syncIntervalSeconds != old.syncIntervalSeconds { rescheduleTimer(interval: new.syncIntervalSeconds) }
        if new.debounceSeconds != old.debounceSeconds || new.localPath != old.localPath {
            watcher?.stop()
            watcher = FileWatcher(path: new.localPath, debounce: new.debounceSeconds) { [weak self] in
                self?.engine.syncNow()
            }
            watcher.start()
        }
        if new.excludeFolders != old.excludeFolders || new.excludeNames != old.excludeNames {
            new.writeFiltersFile()
            engine.syncNow()
        }
        onChanged?()
    }

    // Persisting a single profile writes the whole AppConfig; the app owns that,
    // so it injects a persist hook.
    var persistHook: (() -> Void)?
    private func persist() { persistHook?() }
}
