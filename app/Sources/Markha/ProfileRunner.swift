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

    /// Tear this profile down for good. `engine.stop()` latches a flag the run
    /// loop checks, so a killed run cannot re-enter and spawn a fresh rclone
    /// against a folder we are done with (or one the user just deleted).
    func stop() {
        watcher?.stop()
        timer?.invalidate(); timer = nil
        resumeTimer?.invalidate(); resumeTimer = nil
        engine?.stop()
    }

    /// Stop without blocking the main thread, for app shutdown: `stop()` waits
    /// up to ~7s per running rclone, and launchd's ExitTimeOut is 20s total.
    func stopAsync(completion: @escaping () -> Void) {
        watcher?.stop()
        timer?.invalidate(); timer = nil
        resumeTimer?.invalidate(); resumeTimer = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.engine?.stop()
            completion()
        }
    }

    private func rescheduleTimer(interval: Int) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval), repeats: true) { [weak self] _ in
            self?.engine.syncNow()   // automatic: subject to the failure cool-off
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
        case .retrying(let when):
            // Already reported the underlying failure; don't notify again for
            // the scheduled retry, just stop claiming everything is fine.
            hadProblemSinceIdle = true
            Logger.shared.info("[\(n)] next automatic attempt at \(when)")
        case .syncing, .paused:
            break
        }
    }

    // MARK: - Actions

    /// A person clicked Sync Now: fresh retry budget, ignores the cool-off.
    func syncNow() { engine.syncNow(userInitiated: true) }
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
            // Resuming is an explicit act: it must not be swallowed by a
            // cool-off left over from before the pause.
            engine.syncNow(userInitiated: true)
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
        engine.syncNow(userInitiated: true)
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

    // MARK: - Skipped files

    /// Everything this profile could not sync, with reasons. Cheap to call —
    /// backed by an mtime-cached read.
    func skippedFiles() -> [SkippedFile] { snapshot().loadSkipped() }

    /// How many files are currently held out of sync (what the status shows).
    var skippedCount: Int { skippedFiles().count }

    /// Reveal the given paths in Finder — or every skipped file when `paths` is
    /// nil. Entries whose file is gone are dropped first: Finder silently
    /// ignores missing URLs, which used to look like "it only shows one file".
    func revealSkipped(paths: [String]? = nil) {
        let cfg = snapshot()
        let wanted = paths ?? skippedFiles().map { $0.path }
        let urls = wanted
            .map { URL(fileURLWithPath: cfg.localPath).appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if urls.isEmpty {
            Logger.shared.warn("[\(name)] reveal: none of the \(wanted.count) skipped file(s) still exist; opening the folder")
            NSWorkspace.shared.open(URL(fileURLWithPath: cfg.localPath))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    /// Put files back in play: drop them from the skip list, rewrite the filters
    /// and re-baseline. `paths == nil` retries everything.
    func retrySkipped(paths: [String]? = nil) {
        let cfg = snapshot()
        if let paths {
            cfg.removeSkipped(paths: paths)
            Logger.shared.info("[\(name)] retrying \(paths.count) skipped file(s)")
        } else {
            cfg.clearQuarantine()
            Logger.shared.info("[\(name)] retrying all skipped files")
        }
        // A stale entry can only come back if the name that broke it is fixed,
        // so give normalization another go before re-baselining.
        DispatchQueue.global(qos: .utility).async { PathSanitizer.normalizeTree(root: cfg.localPath) }
        cfg.writeFiltersFile()
        engine.requestResync()
    }

    /// Forget entries whose file no longer exists locally (renamed or deleted).
    func forgetMissingSkipped() {
        let cfg = snapshot()
        let gone = skippedFiles().filter { !$0.existsLocally(root: cfg.localPath) }.map { $0.path }
        guard !gone.isEmpty else { return }
        Logger.shared.info("[\(name)] forgetting \(gone.count) skipped entr\(gone.count == 1 ? "y" : "ies") whose file is gone")
        cfg.removeSkipped(paths: gone)
        cfg.writeFiltersFile()
        onChanged?()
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
