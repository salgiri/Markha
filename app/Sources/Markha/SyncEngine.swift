import Foundation
import Darwin

enum SyncStatus: Equatable {
    case idle
    case syncing
    case error(String)
    case needsResync
    case blocked(Int)   // N files quarantined (unsyncable names), rest syncs fine
    case paused
}

final class SyncEngine {
    private let configProvider: () -> Config
    private let executionQueue = DispatchQueue(label: "markha.engine.exec")
    private let stateLock = NSLock()

    private var _runningProcess: Process?
    private var _pendingRequest = false
    private var _pendingInitial = false
    private var _needsResync = false
    /// Bounds the auto-recovery retries triggered by "invalid characters"
    /// errors so a truly unfixable name can never spin the engine forever.
    private var _invalidCharRetries = 0
    private static let maxInvalidCharRetries = 2
    /// Bounds auto-recovery from transient Mail.ru throttling / server errors
    /// (403/400, "march failed") so a persistent outage backs off to a visible
    /// state instead of looping forever.
    private var _transientRetries = 0
    private static let maxTransientRetries = 3
    /// One-shot guard so an app-driven filters change auto-resyncs exactly once
    /// (rather than parking in needsResync waiting for a manual click).
    private var _filtersResyncAttempted = false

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

    func syncNow(initial: Bool = false) {
        var shouldEnqueue = false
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
        syncNow(initial: true)
    }

    func cancel() {
        let p: Process?
        stateLock.lock()
        p = _runningProcess
        stateLock.unlock()

        guard let process = p, process.isRunning else { return }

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

    private func runLoop(initial: Bool) {
        var runInitial = initial
        while true {
            stateLock.lock()
            _pendingRequest = false
            _pendingInitial = false
            stateLock.unlock()

            runOnce(initial: runInitial)

            stateLock.lock()
            let again = _pendingRequest
            let nextInitial = _pendingInitial
            stateLock.unlock()

            if !again { break }
            runInitial = nextInitial
        }
    }

    private func runOnce(initial: Bool) {
        sweepStaleLocks(force: false)

        let cfg = configProvider()
        _label = cfg.name
        if cfg.paused {
            setStatus(.paused)
            return
        }

        try? FileManager.default.createDirectory(
            atPath: cfg.localPath, withIntermediateDirectories: true)
        cfg.writeFiltersFile()

        stateLock.lock()
        let shouldResync = initial || _needsResync
        stateLock.unlock()

        let rclone = Self.rclonePath()
        let remote = "\(cfg.remoteName):\(cfg.remotePath)"
        var args = [
            "bisync", cfg.localPath, remote,
            "--filters-file", cfg.filtersURL.path,
            "--recover", "--resilient",
            "--max-lock", "2m",
            "--conflict-resolve", "newer",
            "--conflict-loser", "num",
            "--create-empty-src-dirs",
            // Pace requests so Mail.ru doesn't throttle us with 403s, and ride
            // out transient per-object 400/500s instead of failing the march.
            "--tpslimit", "12", "--tpslimit-burst", "12",
            "--transfers", "4", "--checkers", "8",
            "--low-level-retries", "10", "--retries", "3",
            "--stats", "3s",
            "--log-level", "INFO"
        ]
        if cfg.bwlimitKBps > 0 {
            args.append(contentsOf: ["--bwlimit", "\(cfg.bwlimitKBps)K"])
        }
        if shouldResync { args.append("--resync") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: rclone)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        Logger.shared.info(tag("rclone \(args.joined(separator: " "))"))
        setStatus(.syncing)
        onSyncingChange?(true)

        stateLock.lock()
        _runningProcess = process
        stateLock.unlock()

        // Capture is appended from the pipe's private queue and read from this
        // queue after the process exits — guard it, and cap it so a multi-hour
        // INFO-level run can't grow the string without bound (we only need a
        // trailing window for error-signature matching + offending-path parsing).
        let captureLock = NSLock()
        var capturedOutput = ""
        let maxCapture = 1_000_000
        // Progress state (mutated only on the pipe's serial handler queue).
        var pListed = 0
        var pPct = -1
        var pLastEmitted = ""
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            captureLock.lock()
            capturedOutput += chunk
            if capturedOutput.utf8.count > maxCapture {
                capturedOutput = String(capturedOutput.suffix(maxCapture / 2))
            }
            captureLock.unlock()
            for line in chunk.split(separator: "\n") {
                let s = String(line)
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
            onSyncingChange?(false)
            setStatus(.error("spawn failed"))
            return
        }

        process.waitUntilExit()
        reader.readabilityHandler = nil
        // Drain anything buffered after the handler was detached so error
        // signatures at the very tail of the run aren't lost.
        if let tail = try? reader.readToEnd(), let s = String(data: tail, encoding: .utf8), !s.isEmpty {
            captureLock.lock(); capturedOutput += s; captureLock.unlock()
            for line in s.split(separator: "\n") { Logger.shared.info(tag("rclone: \(line)")) }
        }
        let code = process.terminationStatus
        captureLock.lock(); let output = capturedOutput; captureLock.unlock()

        stateLock.lock()
        _runningProcess = nil
        stateLock.unlock()

        onSyncingChange?(false)
        DispatchQueue.main.async { [weak self] in self?.onProgress?(nil) }

        if code == 0 {
            stateLock.lock()
            _needsResync = false
            _invalidCharRetries = 0
            _transientRetries = 0
            _filtersResyncAttempted = false
            _lastSyncDate = Date()
            stateLock.unlock()
            setStatus(.idle)
            Logger.shared.info(tag("sync ok"))
            return
        }

        handleNonZeroExit(code: code, output: output, wasResync: shouldResync)
    }

    private func handleNonZeroExit(code: Int32, output: String, wasResync: Bool) {
        let lower = output.lowercased()
        Logger.shared.error(tag("rclone exit \(code)"))

        if code == 1 && lower.contains("prior lock file") {
            Logger.shared.warn("lock-blocked; sweeping forcibly and retrying once")
            sweepStaleLocks(force: true)
            executionQueue.async { [weak self] in
                self?.runOnce(initial: false)
            }
            return
        }

        // Poison-file class: Mail.ru rejects a name (the classic case is a macOS
        // NFD/decomposed name with a combining mark). bisync treats it as a
        // critical error and demands --resync, so it wedges forever unless the
        // underlying name is fixed. Auto-fix by NFC-normalizing the offending
        // names; quarantine anything we still can't fix; then re-run --resync.
        if lower.contains("invalid characters in object name") {
            handleInvalidCharacters(output: output)
            return
        }

        // We generate the filters file ourselves, so a filters-related abort
        // ("filters file has changed" OR "filters file md5 hash not found" after
        // the file moves) is expected — auto-resync once instead of parking and
        // waiting for a manual Recover click.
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

        // Transient Mail.ru flakiness: the API throttles bulk deep listings
        // (HTTP 403 "user") or returns sporadic 400s, which bisync escalates to
        // "march failed → must run --resync". These usually clear on their own,
        // so back off and retry a bounded number of times before surfacing.
        if lower.contains("march failed")
            || lower.contains("error reading source directory")
            || lower.contains("error reading destination directory") {
            handleTransient(wasResync: wasResync)
            return
        }

        if (code == 2 || code == 7) &&
            (lower.contains("cannot find prior") ||
             lower.contains("must run --resync") ||
             lower.contains("path1 listing") ||
             lower.contains("path2 listing")) {
            if !wasResync {
                stateLock.lock()
                _needsResync = true
                stateLock.unlock()
                setStatus(.needsResync)
                Logger.shared.warn("bisync state lost; user can click Recover (--resync)")
                return
            }
        }

        setStatus(.error("exit \(code)"))
    }

    private func handleTransient(wasResync: Bool) {
        stateLock.lock()
        _transientRetries += 1
        let attempt = _transientRetries
        // A failed march leaves listings incomplete, so recovery needs --resync;
        // preserve an already-requested resync too.
        _needsResync = true
        stateLock.unlock()

        guard attempt <= Self.maxTransientRetries else {
            Logger.shared.error("transient errors persisted after \(attempt - 1) retries; parking in needsResync")
            setStatus(.needsResync)
            return
        }

        // Exponential-ish backoff to let Mail.ru's throttle window reset.
        let delay = Double(attempt) * 20.0
        Logger.shared.warn("transient Mail.ru errors; backing off \(Int(delay))s then --resync (attempt \(attempt)/\(Self.maxTransientRetries))")
        setStatus(.syncing)
        executionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.runOnce(initial: true)
        }
    }

    private func handleInvalidCharacters(output: String) {
        let cfg = configProvider()
        let offending = PathSanitizer.offendingPaths(fromRcloneOutput: output)
        Logger.shared.warn("invalid-char error; offending paths: \(offending.count)")

        // 1) Try to auto-fix by normalizing the reported names to NFC.
        var fixed = PathSanitizer.normalize(relPaths: offending, root: cfg.localPath)
        // If rclone didn't attribute paths we could parse, fall back to a full
        // tree scan (bounded, rare).
        if fixed == 0 && offending.isEmpty {
            fixed = PathSanitizer.normalizeTree(root: cfg.localPath)
        }

        // 2) Anything still denormalized-immune (a genuinely invalid name that
        //    survives NFC) gets quarantined so it can't wedge sync again.
        let stillBad = offending.filter { rel in
            let url = URL(fileURLWithPath: cfg.localPath).appendingPathComponent(rel)
            let name = url.lastPathComponent
            return name.precomposedStringWithCanonicalMapping == name
        }
        let newlyQuarantined = fixed > 0 ? [] : cfg.addToQuarantine(stillBad)
        if !newlyQuarantined.isEmpty {
            Logger.shared.error("quarantined \(newlyQuarantined.count) unsyncable name(s): \(newlyQuarantined.joined(separator: ", "))")
        }

        stateLock.lock()
        _invalidCharRetries += 1
        let retries = _invalidCharRetries
        let madeProgress = fixed > 0 || !newlyQuarantined.isEmpty
        if madeProgress { _needsResync = true }
        stateLock.unlock()

        if madeProgress && retries <= Self.maxInvalidCharRetries {
            Logger.shared.warn("invalid-char recovery: fixed=\(fixed) quarantined=\(newlyQuarantined.count); re-running --resync (attempt \(retries))")
            executionQueue.async { [weak self] in
                self?.runOnce(initial: true)
            }
            return
        }

        // Give up recovering automatically — surface a clear, actionable state.
        let quarantinedTotal = cfg.loadQuarantine().count
        if quarantinedTotal > 0 {
            setStatus(.blocked(quarantinedTotal))
        } else {
            setStatus(.error("bad filename — see log"))
        }
    }

    private func setStatus(_ s: SyncStatus) {
        stateLock.lock()
        _status = s
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?(s)
        }
    }

    private static let bisyncWorkdir: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/rclone/bisync")
    }()

    func sweepStaleLocks(force: Bool) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: Self.bisyncWorkdir, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension == "lck" {
            if force || isStaleLock(at: entry) {
                do {
                    try fm.removeItem(at: entry)
                    Logger.shared.warn("removed stale lock: \(entry.lastPathComponent)")
                } catch {
                    Logger.shared.error("failed to remove \(entry.lastPathComponent): \(error)")
                }
            }
        }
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
        // Find "<digits>%" and return the number.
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
