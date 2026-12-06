import Foundation
import Darwin

enum SyncStatus: Equatable {
    case idle
    case syncing
    case error(String)
    case needsResync
    case blocked(Int)      // N files held out of sync; everything else is current
    case retrying(Date)    // last run failed; the next automatic attempt is at…
    case paused
}

/// Why a run failed, in terms the user can act on. Substring-matching rclone's
/// output happens exactly once, here, instead of being scattered through the
/// recovery paths.
enum SyncFailure: Equatable {
    case offline                 // DNS/socket failure — the Mac was asleep or off-network
    case invalidNames            // the cloud rejected one or more object names
    case remoteAPI(String)       // provider returned errors while listing/transferring
    case lockedByAnother         // another rclone holds the bisync lock
    case baselineLost            // bisync needs a --resync to rebuild its listings
    case cancelled               // we killed it (pause / quit) — not a failure at all
    case timedOut                // no output for too long; we terminated it
    case other(String)

    /// One sentence, written for the person looking at the menu bar.
    var userMessage: String {
        switch self {
        case .offline:            return "Cloud unreachable — check the connection"
        case .invalidNames:       return "The cloud rejected some file names"
        case .remoteAPI(let m):   return "The cloud returned errors (\(m))"
        case .lockedByAnother:    return "Another sync is already running"
        case .baselineLost:       return "Sync needs to re-check both sides"
        case .cancelled:          return "Sync stopped"
        case .timedOut:           return "The cloud stopped responding"
        case .other(let m):       return m
        }
    }
}

final class SyncEngine {
    private let configProvider: () -> Config
    private let executionQueue = DispatchQueue(label: "markha.engine.exec")
    private let stateLock = NSLock()

    private var _runningProcess: Process?
    private var _pendingRequest = false
    private var _pendingInitial = false
    private var _needsResync = false
    /// Set while we are deliberately killing a run (pause, quit, profile
    /// removal). Without it, our own SIGTERM looks exactly like a sync failure:
    /// false error banners, false skipped-file records, a warning icon.
    private var _cancelling = false
    /// Latched by `stop()`. Once set, no further run may start — otherwise a
    /// killed run simply re-enters the loop and spawns a fresh rclone against a
    /// folder the app is done with.
    private var _stopped = false

    /// Bounds the auto-recovery retries triggered by "invalid characters"
    /// errors so a truly unfixable name can never spin the engine forever.
    private var _invalidCharRetries = 0
    private static let maxInvalidCharRetries = 2
    /// Bounds auto-recovery from transient provider errors so a persistent
    /// outage backs off to a visible state instead of looping forever.
    private var _transientRetries = 0
    private static let maxTransientRetries = 3
    /// One-shot guard so an app-driven filters change auto-resyncs exactly once
    /// (rather than parking in needsResync waiting for a manual click).
    private var _filtersResyncAttempted = false

    /// Consecutive failed runs, and the earliest time an *automatic* trigger may
    /// start another one. A full `--resync` re-lists the entire remote and can
    /// take the better part of an hour; without a cool-off, a permanently
    /// failing profile spends all day doing it back to back.
    private var _consecutiveFailures = 0
    private var _nextAutoRunAfter: Date?
    /// Signature of the last failure, so a *different* failure gets a fresh
    /// retry budget instead of inheriting an exhausted one.
    private var _lastFailureSignature = ""
    /// Bumped on every failure so a superseded retry wake-up can identify itself
    /// as stale instead of lifting a newer cool-off.
    private var _retryGeneration = 0

    // Backing storage for observable state; guarded by `stateLock` so the menu
    // (main thread) never reads a half-written enum/date the engine wrote from
    // its background execution queue.
    private var _status: SyncStatus = .idle
    private var _lastSyncDate: Date?

    var status: SyncStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        return _status
    }
    var lastSyncDate: Date? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastSyncDate
    }

    var onStatusChange: ((SyncStatus) -> Void)?
    var onSyncingChange: ((Bool) -> Void)?
    /// Human-readable progress during a sync ("Listing… 15502", "Syncing… 42%")
    /// or nil when a run ends. Delivered on the main queue.
    var onProgress: ((String?) -> Void)?

    /// Profile name, kept current for log prefixing so a shared log stays legible
    /// across multiple accounts. Set at the start of each run.
    private var _label = ""
    private func tag(_ m: String) -> String { _label.isEmpty ? m : "[\(_label)] \(m)" }

    init(configProvider: @escaping () -> Config) {
        self.configProvider = configProvider
    }

    // MARK: - Requests

    /// - Parameters:
    ///   - initial: run with `--resync` (rebuild both listings).
    ///   - userInitiated: a person asked for this. User intent bypasses the
    ///     failure cool-off and grants a fresh retry budget; timers and the file
    ///     watcher do not.
    func syncNow(initial: Bool = false, userInitiated: Bool = false) {
        var shouldEnqueue = false
        stateLock.lock()
        if _stopped {
            stateLock.unlock()
            return
        }
        if userInitiated {
            _transientRetries = 0
            _invalidCharRetries = 0
            _consecutiveFailures = 0
            _nextAutoRunAfter = nil
            _filtersResyncAttempted = false
        }
        let blockedUntil = _nextAutoRunAfter
        let needsResync = _needsResync
        stateLock.unlock()

        if !userInitiated {
            // Cooling off after a failure: drop the request rather than queue it.
            // Deliberately do NOT publish a status here — a dropped request is a
            // non-event, and overwriting the current status would clobber a live
            // .syncing, or replace the real .error with a vaguer one and take
            // the Recover action out of the menu with it.
            if let until = blockedUntil, until > Date() {
                Logger.shared.info(tag("request dropped; cooling off until \(until)"))
                return
            }
            // A local file change must never kick off a full re-baseline; that
            // is a 100k-object operation and the change will be picked up by the
            // scheduled recovery run anyway.
            if needsResync && !initial {
                Logger.shared.info(tag("request dropped; a re-baseline is pending"))
                return
            }
        }

        stateLock.lock()
        if _runningProcess != nil {
            _pendingRequest = true
            if initial { _pendingInitial = true }
        } else {
            shouldEnqueue = true
        }
        stateLock.unlock()

        if shouldEnqueue {
            executionQueue.async { [weak self] in
                self?.runLoop(initial: initial)
            }
        }
    }

    func requestResync() {
        syncNow(initial: true, userInitiated: true)
    }

    /// Kill the running rclone, if any. Marks the kill as deliberate so the exit
    /// is not misread as a sync failure.
    func cancel() {
        let p: Process?
        stateLock.lock()
        _cancelling = true
        p = _runningProcess
        stateLock.unlock()

        guard let process = p, process.isRunning else {
            stateLock.lock(); _cancelling = false; stateLock.unlock()
            return
        }

        Logger.shared.warn("cancel: SIGTERM → rclone PID \(process.processIdentifier)")
        process.terminate()

        let termDeadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < termDeadline {
            Thread.sleep(forTimeInterval: 0.1)
        }

        if process.isRunning {
            Logger.shared.warn("cancel: SIGTERM ignored, SIGKILL → rclone PID \(process.processIdentifier)")
            kill(process.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        Logger.shared.info("cancel: rclone exited")
    }

    /// Permanent shutdown for this engine: kill the child, drop any queued
    /// request, and refuse every future run.
    func stop() {
        stateLock.lock()
        _stopped = true
        _pendingRequest = false
        _pendingInitial = false
        stateLock.unlock()
        cancel()
        // A resync killed mid-listing leaves a truncated .lst-new behind, which
        // guarantees the next run demands another --resync. Clear it.
        discardPartialListings()
    }

    // MARK: - Run loop

    private func runLoop(initial: Bool) {
        var runInitial = initial
        while true {
            stateLock.lock()
            if _stopped { stateLock.unlock(); return }
            _pendingRequest = false
            _pendingInitial = false
            stateLock.unlock()

            runOnce(initial: runInitial)

            stateLock.lock()
            let again = _pendingRequest && !_stopped
            let nextInitial = _pendingInitial
            stateLock.unlock()

            if !again { break }
            runInitial = nextInitial
        }
    }

    private func runOnce(initial: Bool) {
        stateLock.lock()
        if _stopped { stateLock.unlock(); return }
        stateLock.unlock()

        sweepDeadLocks()

        let cfg = configProvider()
        _label = cfg.name
        if cfg.paused {
            setStatus(.paused)
            return
        }

        try? FileManager.default.createDirectory(
            atPath: cfg.localPath, withIntermediateDirectories: true)

        // Repair decomposed names BEFORE the run rather than after it fails:
        // this is the single most common cause of a wedged bisync, and fixing it
        // up front costs one directory walk.
        PathSanitizer.normalizeTree(root: cfg.localPath)
        cfg.writeFiltersFile()

        stateLock.lock()
        let shouldResync = initial || _needsResync
        _cancelling = false
        stateLock.unlock()

        let rclone = Self.rclonePath()
        guard FileManager.default.isExecutableFile(atPath: rclone) else {
            fail(.other("rclone is not installed — run: brew install rclone"), cfg: cfg)
            return
        }

        let remote = "\(cfg.remoteName):\(cfg.remotePath)"
        var args = [
            "bisync", cfg.localPath, remote,
            "--filters-file", cfg.filtersURL.path,
            "--recover", "--resilient",
            "--max-lock", "2m",
            "--conflict-resolve", "newer",
            "--conflict-loser", "num",
            "--create-empty-src-dirs",
            // Pace requests so the provider doesn't throttle us, and ride out
            // transient per-object errors instead of failing the whole march.
            "--tpslimit", "12", "--tpslimit-burst", "12",
            "--transfers", "4", "--checkers", "8",
            "--low-level-retries", "10", "--retries", "3",
            "--stats", "3s",
            "--log-level", "INFO"
        ]
        if cfg.bwlimitKBps > 0 {
            args.append(contentsOf: ["--bwlimit", "\(cfg.bwlimitKBps)K"])
        }
        if shouldResync {
            // `--resync` alone means "path1 wins", i.e. the local copy silently
            // overwrites the remote for every file that differs. After a long
            // outage both sides have moved on, so keep the NEWER copy — the same
            // policy --conflict-resolve already applies to ordinary runs.
            args.append(contentsOf: ["--resync", "--resync-mode", "newer"])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: rclone)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        Logger.shared.info(tag("rclone \(args.joined(separator: " "))"))

        // Re-check under the lock immediately before launching: everything above
        // (the tree walk, the filters write) takes real time, and a stop() that
        // landed during it must not be followed by a brand-new rclone against a
        // folder the app is finished with — or one the user just deleted.
        stateLock.lock()
        if _stopped {
            stateLock.unlock()
            Logger.shared.info(tag("run aborted before launch: engine stopped"))
            return
        }
        _runningProcess = process
        stateLock.unlock()

        setStatus(.syncing)
        onSyncingChange?(true)

        // Capture is appended from the pipe's private queue and read from this
        // queue after the process exits — guard it, and cap it so a multi-hour
        // INFO-level run can't grow the string without bound. Error signatures
        // are kept in a separate, never-truncated buffer so trimming the
        // progress firehose can never discard the reason a run failed.
        let captureLock = NSLock()
        var capturedOutput = ""
        var errorLines = ""
        let maxCapture = 1_000_000
        let maxErrorCapture = 200_000
        // Progress state (mutated only on the pipe's serial handler queue).
        var pListed = 0
        var pPct = -1
        var pLastEmitted = ""
        var lastOutput = Date()
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            captureLock.lock()
            lastOutput = Date()
            capturedOutput += chunk
            if capturedOutput.utf8.count > maxCapture {
                capturedOutput = String(capturedOutput.suffix(maxCapture / 2))
            }
            captureLock.unlock()
            for line in chunk.split(separator: "\n") {
                let s = String(line)
                if s.contains("ERROR") || s.contains("NOTICE") || s.contains("CRITICAL") {
                    captureLock.lock()
                    if errorLines.utf8.count < maxErrorCapture { errorLines += s + "\n" }
                    captureLock.unlock()
                }
                Logger.shared.info(self?.tag("rclone: \(s)") ?? "rclone: \(s)")
                Self.updateProgress(from: s, listed: &pListed, pct: &pPct)
            }
            let summary = Self.progressSummary(listed: pListed, pct: pPct)
            if summary != pLastEmitted {
                pLastEmitted = summary
                DispatchQueue.main.async { self?.onProgress?(summary) }
            }
        }

        do {
            try process.run()
        } catch {
            Logger.shared.error("failed to start rclone: \(error)")
            stateLock.lock()
            _runningProcess = nil
            stateLock.unlock()
            reader.readabilityHandler = nil
            try? reader.close()
            onSyncingChange?(false)
            fail(.other("could not start rclone"), cfg: cfg)
            return
        }

        // Watchdog: rclone emits --stats every 3s, so a long silence means the
        // process is wedged. Without this a hung run blocks the profile forever.
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        var timedOut = false
        watchdog.schedule(deadline: .now() + 60, repeating: 60)
        watchdog.setEventHandler { [weak self] in
            captureLock.lock(); let quiet = Date().timeIntervalSince(lastOutput); captureLock.unlock()
            guard quiet > Self.inactivityTimeout, process.isRunning else { return }
            timedOut = true
            Logger.shared.error("rclone produced no output for \(Int(quiet))s — terminating")
            self?.cancel()
        }
        watchdog.resume()

        process.waitUntilExit()
        watchdog.cancel()
        reader.readabilityHandler = nil
        // Drain anything buffered after the handler was detached so error
        // signatures at the very tail of the run aren't lost.
        if let tail = try? reader.readToEnd(), let s = String(data: tail, encoding: .utf8), !s.isEmpty {
            captureLock.lock()
            capturedOutput += s
            if errorLines.utf8.count < maxErrorCapture {
                for line in s.split(separator: "\n") where line.contains("ERROR") || line.contains("NOTICE") {
                    errorLines += line + "\n"
                }
            }
            captureLock.unlock()
            for line in s.split(separator: "\n") { Logger.shared.info(tag("rclone: \(line)")) }
        }
        try? reader.close()
        let code = process.terminationStatus
        captureLock.lock(); let output = capturedOutput + "\n" + errorLines; captureLock.unlock()

        stateLock.lock()
        _runningProcess = nil
        let wasCancelled = _cancelling
        _cancelling = false
        let stopped = _stopped
        stateLock.unlock()

        onSyncingChange?(false)
        DispatchQueue.main.async { [weak self] in self?.onProgress?(nil) }

        if stopped { return }

        if wasCancelled || timedOut {
            // Our own kill, or our watchdog's. Not a provider failure: don't
            // record skipped files, don't notify, don't burn the retry budget.
            discardPartialListings()
            if timedOut {
                fail(.timedOut, cfg: cfg)
            } else {
                Logger.shared.info(tag("sync cancelled"))
                setStatus(configProvider().paused ? .paused : .idle)
            }
            return
        }

        if code == 0 {
            stateLock.lock()
            _needsResync = false
            _invalidCharRetries = 0
            _transientRetries = 0
            _filtersResyncAttempted = false
            _consecutiveFailures = 0
            _nextAutoRunAfter = nil
            _lastFailureSignature = ""
            _lastSyncDate = Date()
            stateLock.unlock()
            // Nothing failed this run, so the transient per-file failures from
            // earlier runs are history. Excluded files stay listed.
            cfg.clearTransientSkipped()
            let held = cfg.loadQuarantine().count
            // Only now — after an actually successful run — may the UI claim
            // "everything else is fine".
            setStatus(held > 0 ? .blocked(held) : .idle)
            Logger.shared.info(tag("sync ok\(held > 0 ? " (\(held) file(s) held out)" : "")"))
            return
        }

        recordFileFailures(output: output, cfg: cfg)
        handleNonZeroExit(code: code, output: output, wasResync: shouldResync, cfg: cfg)
    }

    private static let inactivityTimeout: TimeInterval = 900   // 15 minutes of silence

    // MARK: - Failure handling

    private func handleNonZeroExit(code: Int32, output: String, wasResync: Bool, cfg: Config) {
        let lower = output.lowercased()
        Logger.shared.error(tag("rclone exit \(code)"))

        // Offline is not a sync problem and must never consume the invalid-name
        // or transient budget — the Mac was simply asleep or off the network.
        if lower.contains("no such host") || lower.contains("dial tcp")
            || lower.contains("network is unreachable") || lower.contains("no route to host")
            || lower.contains("connection refused") {
            fail(.offline, cfg: cfg)
            return
        }

        if code == 1 && lower.contains("prior lock file") {
            handleLockContention(cfg: cfg)
            return
        }

        // Poison-file class: the provider rejects a name (classically a macOS
        // NFD/decomposed name). bisync treats it as a critical error and demands
        // --resync, so it wedges forever unless the underlying name is fixed.
        if lower.contains("invalid characters in object name") {
            handleInvalidCharacters(output: output, cfg: cfg)
            return
        }

        // We generate the filters file ourselves, so a filters-related abort is
        // expected after we add or remove a quarantine entry — auto-resync once
        // instead of parking and waiting for a manual Recover click.
        if lower.contains("filters file") && lower.contains("resync") {
            stateLock.lock()
            let firstTime = !_filtersResyncAttempted
            _filtersResyncAttempted = true
            if firstTime { _needsResync = true }
            stateLock.unlock()
            if firstTime && !wasResync {
                Logger.shared.warn("filters changed; auto --resync to re-baseline")
                setStatus(.syncing)
                executionQueue.async { [weak self] in self?.runOnce(initial: true) }
                return
            }
        }

        if lower.contains("march failed")
            || lower.contains("error reading source directory")
            || lower.contains("error reading destination directory") {
            handleTransient(wasResync: wasResync, output: output, cfg: cfg)
            return
        }

        if (code == 2 || code == 7) &&
            (lower.contains("cannot find prior") ||
             lower.contains("must run --resync") ||
             lower.contains("path1 listing") ||
             lower.contains("path2 listing")) {
            stateLock.lock()
            _needsResync = true
            stateLock.unlock()
            if !wasResync {
                fail(.baselineLost, cfg: cfg, status: .needsResync)
                return
            }
        }

        fail(.other("rclone exited with code \(code)"), cfg: cfg)
    }

    /// Another rclone holds the bisync lock. Deleting it — which this code used
    /// to do unconditionally — lets two bisyncs write the same listing files and
    /// is exactly how a baseline gets destroyed. Only genuinely dead locks go.
    private func handleLockContention(cfg: Config) {
        let removed = sweepDeadLocks()
        if removed > 0 {
            Logger.shared.warn("cleared \(removed) dead lock(s); retrying once")
            executionQueue.async { [weak self] in self?.runOnce(initial: false) }
            return
        }
        Logger.shared.error("bisync lock is held by a LIVE process; not touching it")
        fail(.lockedByAnother, cfg: cfg)
    }

    private func handleTransient(wasResync: Bool, output: String, cfg: Config) {
        let detail = Self.apiErrorSummary(output) ?? "listing errors"
        // Signature must be in the SAME value space fail() uses, or the two
        // disagree on every run: _consecutiveFailures resets each time and the
        // escalating cool-off is stuck at its first step forever.
        let signature = Self.signature(for: .remoteAPI(detail))
        stateLock.lock()
        if _lastFailureSignature != signature {
            // A different failure than last time gets its own budget.
            _transientRetries = 0
            _lastFailureSignature = signature
        }
        _transientRetries += 1
        let attempt = _transientRetries
        // A failed march leaves listings incomplete, so recovery needs --resync.
        _needsResync = true
        stateLock.unlock()

        guard attempt <= Self.maxTransientRetries else {
            Logger.shared.error("transient errors persisted after \(attempt - 1) retries; backing off")
            fail(.remoteAPI(detail), cfg: cfg)
            return
        }

        let delay = Double(attempt) * 20.0
        Logger.shared.warn("transient provider errors; backing off \(Int(delay))s then --resync (attempt \(attempt)/\(Self.maxTransientRetries))")
        setStatus(.syncing)
        executionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); let stopped = self._stopped; self.stateLock.unlock()
            if !stopped { self.runOnce(initial: true) }
        }
    }

    /// Note every file rclone named in this run, so the user can see *what*
    /// failed and *why* instead of a bare count. These are transient records
    /// (not excluded from sync); a clean run clears them.
    private func recordFileFailures(output: String, cfg: Config) {
        let failures = PathSanitizer.failures(fromRcloneOutput: output)
        guard !failures.isEmpty else { return }
        cfg.addSkipped(failures.map { Self.skipped(from: $0, excluded: false) })
    }

    private static func skipped(from f: PathSanitizer.Failure, excluded: Bool) -> SkippedFile {
        let reason: SkipReason = f.message.lowercased().contains("invalid characters in object name")
            ? .invalidName : .transferFailed
        return SkippedFile(path: f.path, reason: reason, detail: f.message, excluded: excluded)
    }

    private func handleInvalidCharacters(output: String, cfg: Config) {
        let failures = PathSanitizer.failures(fromRcloneOutput: output)
            .filter { $0.message.lowercased().contains("invalid characters in object name") }
        let offending = failures.map { $0.path }

        // rclone frequently reports only "Bisync critical error: invalid
        // characters in object name" with no path at all. Rather than guess,
        // ask the filesystem which names are actually decomposed — that is the
        // set the provider rejects, and now we can name them to the user.
        let decomposed = PathSanitizer.decomposedEntries(root: cfg.localPath)
        Logger.shared.warn("invalid-char error; rclone named \(offending.count) path(s), disk holds \(decomposed.count) decomposed name(s)")

        var fixed = PathSanitizer.normalize(relPaths: offending, root: cfg.localPath)
        if fixed == 0 && !decomposed.isEmpty {
            fixed = PathSanitizer.normalizeTree(root: cfg.localPath)
        }

        // Whatever is still decomposed after a rename attempt cannot be repaired
        // automatically (permissions, a read-only volume, a name whose NFC form
        // is still decomposed). Hold those out of sync BY NAME so one file stops
        // wedging the entire profile, and tell the user exactly which.
        let stillDecomposed = PathSanitizer.decomposedEntries(root: cfg.localPath)
        let root = cfg.localPath.hasSuffix("/") ? cfg.localPath : cfg.localPath + "/"
        var unrepairable = stillDecomposed.map { entry -> SkippedFile in
            let rel = entry.path.hasPrefix(root) ? String(entry.path.dropFirst(root.count)) : entry.path
            return SkippedFile(path: rel, reason: .invalidName,
                               detail: "The cloud rejects this name and it could not be rewritten automatically. Rename it (plain letters, no combining marks) and retry.",
                               excluded: true)
        }
        // Plus anything rclone named that normalization did not resolve.
        if fixed == 0 {
            unrepairable += failures
                .filter { !PathSanitizer.pathHasDecomposedComponent($0.path) }
                .map { Self.skipped(from: $0, excluded: true) }
        }
        // The provider rejected a name but neither named it nor left anything
        // decomposed on disk. Rather than wedge silently — the state this app
        // sat in for three weeks — name the plausible suspects to the user.
        // Recorded as transient (never auto-excluded): excluding a file on a
        // guess would be worse than reporting one.
        if offending.isEmpty && stillDecomposed.isEmpty {
            let suspects = PathSanitizer.suspiciousEntries(root: cfg.localPath)
            if suspects.isEmpty {
                Logger.shared.error("invalid-char error with nothing identifiable on disk — see the rclone lines above")
            } else {
                Logger.shared.error("invalid-char error; \(suspects.count) name(s) look rejectable: " +
                                    suspects.prefix(5).map { $0.path }.joined(separator: ", "))
                cfg.addSkipped(suspects.map { entry in
                    let rel = entry.path.hasPrefix(root) ? String(entry.path.dropFirst(root.count)) : entry.path
                    return SkippedFile(path: rel, reason: .invalidName,
                                       detail: PathSanitizer.suspicionReason(entry.name) +
                                               " The cloud rejected a name this run; rename it and sync again.",
                                       excluded: false)
                })
            }
        }

        let newlyQuarantined = unrepairable.isEmpty ? [] : cfg.addSkipped(unrepairable)
        if !newlyQuarantined.isEmpty {
            cfg.writeFiltersFile()
            Logger.shared.error("holding \(newlyQuarantined.count) unsyncable name(s) out of sync: " +
                                newlyQuarantined.map { $0.path }.joined(separator: ", "))
        }

        stateLock.lock()
        _invalidCharRetries += 1
        let retries = _invalidCharRetries
        let madeProgress = fixed > 0 || !newlyQuarantined.isEmpty
        if madeProgress { _needsResync = true }
        stateLock.unlock()

        if madeProgress && retries <= Self.maxInvalidCharRetries {
            Logger.shared.warn("invalid-char recovery: renamed=\(fixed) held=\(newlyQuarantined.count); re-running --resync (attempt \(retries))")
            executionQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock(); let stopped = self._stopped; self.stateLock.unlock()
                if !stopped { self.runOnce(initial: true) }
            }
            return
        }

        fail(.invalidNames, cfg: cfg)
    }

    /// Single exit point for every failure: records the reason, schedules the
    /// cool-off, and publishes a status the user can actually read.
    private static func signature(for reason: SyncFailure) -> String { "\(reason)" }

    private func fail(_ reason: SyncFailure, cfg: Config, status: SyncStatus? = nil) {
        let signature = Self.signature(for: reason)
        stateLock.lock()
        if _lastFailureSignature != signature {
            _consecutiveFailures = 0
            _lastFailureSignature = signature
        }
        _consecutiveFailures += 1
        let n = _consecutiveFailures
        let backoff = Self.coolOff(afterFailures: n)
        let until = Date().addingTimeInterval(backoff)
        _nextAutoRunAfter = until
        _retryGeneration += 1
        let generation = _retryGeneration
        stateLock.unlock()

        Logger.shared.error(tag("run failed (\(reason)); next automatic attempt in \(Int(backoff / 60)) min"))
        if let status {
            setStatus(status)
        } else if case .baselineLost = reason {
            setStatus(.needsResync)
        } else {
            setStatus(.error(reason.userMessage))
        }
        scheduleRetry(at: until, generation: generation)
    }

    /// Wake this profile up once the cool-off expires. The periodic timer alone
    /// is not enough: its request is *dropped* while cooling off (and dropped
    /// again whenever a re-baseline is pending), so without an explicit retry a
    /// failed profile would sit idle until a person clicked something.
    private func scheduleRetry(at when: Date, generation: Int) {
        let delay = max(1, when.timeIntervalSinceNow)
        executionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stopped = self._stopped
            let running = self._runningProcess != nil
            let needsResync = self._needsResync
            // Ignore a wake-up superseded by a later failure: without this, an
            // old timer clears the *new* cool-off and starts a full --resync
            // early, which is exactly what the backoff exists to prevent.
            let current = generation == self._retryGeneration
            // Only this scheduled wake-up may lift the cool-off gate; it IS the
            // cool-off expiring.
            if current && !stopped && !running { self._nextAutoRunAfter = nil }
            self.stateLock.unlock()
            guard current, !stopped, !running else { return }
            if self.configProvider().paused { return }
            Logger.shared.info(self.tag("cool-off elapsed; retrying"))
            self.syncNow(initial: needsResync)
        }
    }

    /// 5 min, 15, 45, then 2 h. A full `--resync` re-lists the entire remote, so
    /// retrying a permanently broken profile every few minutes accomplishes
    /// nothing except saturating the provider's API limits.
    private static func coolOff(afterFailures n: Int) -> TimeInterval {
        switch n {
        case ..<2:  return 300
        case 2:     return 900
        case 3:     return 2700
        default:    return 7200
        }
    }

    /// Pull a short, quotable reason out of the provider's error lines.
    private static func apiErrorSummary(_ output: String) -> String? {
        for raw in output.split(separator: "\n").reversed() {
            let line = String(raw)
            guard line.contains("ERROR") else { continue }
            if let r = line.range(of: "file error ") {
                let code = line[r.upperBound...].prefix { $0.isNumber }
                if !code.isEmpty { return "error \(code)" }
            }
            for marker in ["429", "403 ", "500 ", "502 ", "503 ", "507 "] where line.contains(marker) {
                return "HTTP \(marker.trimmingCharacters(in: .whitespaces))"
            }
        }
        return nil
    }

    private func setStatus(_ s: SyncStatus) {
        stateLock.lock()
        _status = s
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?(s)
        }
    }

    // MARK: - bisync workdir

    private static let bisyncWorkdir: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/rclone/bisync")
    }()

    /// Remove only locks whose owning process is gone or whose lease expired.
    /// There is deliberately no "force" mode: deleting a live lock is how two
    /// bisyncs end up writing the same listing files.
    @discardableResult
    func sweepDeadLocks() -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: Self.bisyncWorkdir, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for entry in entries where entry.pathExtension == "lck" {
            guard isStaleLock(at: entry) else { continue }
            do {
                try fm.removeItem(at: entry)
                removed += 1
                Logger.shared.warn("removed stale lock: \(entry.lastPathComponent)")
            } catch {
                Logger.shared.error("failed to remove \(entry.lastPathComponent): \(error)")
            }
        }
        return removed
    }

    /// A run we killed leaves a half-written `.lst-new`; leaving it in place
    /// guarantees the next run demands another full --resync.
    ///
    /// The bisync workdir is shared by every profile, so this is scoped to this
    /// profile's own session prefix — deleting another profile's in-flight
    /// listing would break the very thing this is trying to protect.
    private func discardPartialListings() {
        let cfg = configProvider()
        let prefix = Self.sessionPrefix(localPath: cfg.localPath)
        guard !prefix.isEmpty else { return }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: Self.bisyncWorkdir, includingPropertiesForKeys: nil) else { return }
        // rclone joins the two sides with "..", so requiring that separator stops
        // "/Users/me/Cloud" from also matching "/Users/me/Cloud2"'s listings.
        let scoped = prefix + ".."
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasSuffix(".lst-new"), name.hasPrefix(scoped) else { continue }
            try? fm.removeItem(at: entry)
            Logger.shared.info(tag("discarded partial listing \(name)"))
        }
    }

    /// rclone names its workdir files after the two paths with separators
    /// replaced by underscores, e.g. `/Users/me/Cloud` -> `Users_me_Cloud`.
    private static func sessionPrefix(localPath: String) -> String {
        let trimmed = localPath.hasPrefix("/") ? String(localPath.dropFirst()) : localPath
        guard !trimmed.isEmpty else { return "" }
        return trimmed.replacingOccurrences(of: "/", with: "_")
    }

    private func isStaleLock(at url: URL) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs?[.size] as? Int, size == 0 { return true }

        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return true }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }

        let pidStr = (json["PID"] as? String) ?? ""
        if pidStr.isEmpty || pidStr == "0" { return true }
        if let pid = pid_t(pidStr) {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            // The PID is alive — never touch the lock, even if the lease looks
            // expired: it may simply be a slow listing that keeps renewing.
            return false
        }

        if let exp = json["TimeExpires"] as? String {
            if exp.hasPrefix("0001-") { return true }
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let expDate = fmt.date(from: exp) ?? ISO8601DateFormatter().date(from: exp)
            if let d = expDate, d < Date() { return true }
        }

        return false
    }

    // MARK: - Progress parsing (rclone --stats block lines)

    /// Update running progress state from one rclone output line.
    /// - "Checks: … Listed 15502"            → objects listed so far
    /// - "… 15 MiB / 32 MiB, 50%, … ETA 10s" → transfer percentage
    private static func updateProgress(from line: String, listed: inout Int, pct: inout Int) {
        if let r = line.range(of: "Listed ") {
            let digits = line[r.upperBound...].prefix { $0.isNumber }
            if let n = Int(digits) { listed = n }
        }
        // A real transfer line carries both a numeric ETA and a percentage; the
        // idle "0 B / 0 B, -, … ETA -" line has neither, so key off "ETA ".
        if line.contains("ETA "), let p = percentToken(in: line) {
            pct = p
        }
    }

    private static func percentToken(in line: String) -> Int? {
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            if chars[i] == "%" {
                var j = i - 1, num = ""
                while j >= 0, chars[j].isNumber { num = String(chars[j]) + num; j -= 1 }
                if let v = Int(num) { return v }
            }
            i += 1
        }
        return nil
    }

    private static func progressSummary(listed: Int, pct: Int) -> String {
        if pct > 0 { return "Syncing… \(pct)%" }
        if listed > 0 { return "Listing… \(listed)" }
        return "Syncing…"
    }

    private static func rclonePath() -> String {
        for p in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return "/opt/homebrew/bin/rclone"
    }
}
