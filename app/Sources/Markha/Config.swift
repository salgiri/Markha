import Foundation

/// One sync account/profile: a remote↔local mirror with its own settings, filter
/// file and quarantine list. The app runs one independent sync loop per profile.
struct Config: Codable, Equatable {
    /// Stable, filesystem-safe identifier; also the per-profile config subfolder.
    var id: String
    /// Human-readable name shown in the menu / settings.
    var name: String
    var remoteName: String
    var remotePath: String
    var localPath: String
    var syncIntervalSeconds: Int
    var debounceSeconds: Double
    var paused: Bool
    /// If paused with a timer, the Unix time to auto-resume at (0 = indefinite).
    var pauseUntilEpoch: Double
    /// Top-level folders excluded from sync (anchored: `- /Name/**`).
    var excludeFolders: [String]
    /// Directory/file *names* excluded at ANY depth (e.g. `node_modules`, `.git`).
    var excludeNames: [String]
    /// Upload/download rate cap in KB/s (`--bwlimit`). 0 = unlimited.
    var bwlimitKBps: Int
    /// Cloud provider id (raw value of `ProviderID`). Empty for pre-multicloud
    /// profiles; resolves to `.mailru` (the only such profile is the Mail.ru one).
    var provider: String
    /// Unix time of the last successful sync, persisted so a restart can defer
    /// the (expensive) startup re-list when a recent sync already ran.
    var lastSyncEpoch: Double

    static let defaultExcludeNames = ["node_modules", ".git", ".DS_Store"]

    /// Which cloud service this profile belongs to (drives icon/brand/auth UI).
    var providerID: ProviderID { ProviderID(rawValue: provider) ?? .mailru }

    // Resilient decoding: a config written by an older build is missing newer
    // fields; decode each if present, else fall back — so adding a field never
    // wipes a profile back to defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config.fallback
        remoteName          = try c.decodeIfPresent(String.self, forKey: .remoteName) ?? d.remoteName
        remotePath          = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? d.remotePath
        localPath           = try c.decodeIfPresent(String.self, forKey: .localPath) ?? d.localPath
        syncIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .syncIntervalSeconds) ?? d.syncIntervalSeconds
        debounceSeconds     = try c.decodeIfPresent(Double.self, forKey: .debounceSeconds) ?? d.debounceSeconds
        paused              = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? d.paused
        pauseUntilEpoch     = try c.decodeIfPresent(Double.self, forKey: .pauseUntilEpoch) ?? d.pauseUntilEpoch
        excludeFolders      = try c.decodeIfPresent([String].self, forKey: .excludeFolders) ?? d.excludeFolders
        excludeNames        = try c.decodeIfPresent([String].self, forKey: .excludeNames) ?? d.excludeNames
        bwlimitKBps         = try c.decodeIfPresent(Int.self, forKey: .bwlimitKBps) ?? d.bwlimitKBps
        provider            = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        lastSyncEpoch       = try c.decodeIfPresent(Double.self, forKey: .lastSyncEpoch) ?? 0
        // id/name may be absent in a migrated flat config; fill them in later
        // via AppConfig.normalized(). Default name to the remote for readability.
        id                  = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name                = try c.decodeIfPresent(String.self, forKey: .name) ?? remoteName
    }

    init(id: String, name: String, remoteName: String, remotePath: String, localPath: String,
         syncIntervalSeconds: Int, debounceSeconds: Double, paused: Bool,
         pauseUntilEpoch: Double, excludeFolders: [String], excludeNames: [String],
         bwlimitKBps: Int, provider: String = "", lastSyncEpoch: Double = 0) {
        self.id = id
        self.name = name
        self.remoteName = remoteName
        self.remotePath = remotePath
        self.localPath = localPath
        self.syncIntervalSeconds = syncIntervalSeconds
        self.debounceSeconds = debounceSeconds
        self.paused = paused
        self.pauseUntilEpoch = pauseUntilEpoch
        self.excludeFolders = excludeFolders
        self.excludeNames = excludeNames
        self.bwlimitKBps = bwlimitKBps
        self.provider = provider
        self.lastSyncEpoch = lastSyncEpoch
    }

    /// Neutral per-field defaults for resilient decoding of an existing profile.
    /// Not used as a seed profile — a fresh install starts with zero clouds.
    static let fallback = Config(
        id: "", name: "",
        remoteName: "", remotePath: "/",
        localPath: (NSString("~/Markha").expandingTildeInPath as String),
        syncIntervalSeconds: 21600, debounceSeconds: 5,
        paused: false, pauseUntilEpoch: 0,
        excludeFolders: [], excludeNames: defaultExcludeNames, bwlimitKBps: 0,
        provider: ""
    )

    /// A brand-new profile with sensible defaults (for the "Add cloud" flow).
    static func newProfile(name: String, remoteName: String, localPath: String,
                           provider: String) -> Config {
        Config(id: slug(name.isEmpty ? remoteName : name), name: name.isEmpty ? remoteName : name,
               remoteName: remoteName, remotePath: "/", localPath: localPath,
               syncIntervalSeconds: 21600, debounceSeconds: 5,
               paused: false, pauseUntilEpoch: 0,
               excludeFolders: [], excludeNames: defaultExcludeNames, bwlimitKBps: 0,
               provider: provider)
    }

    // MARK: - Shared + per-profile paths

    static let configBaseDir: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/markha")
    }()

    /// The single shared settings file (holds all profiles).
    static let configURL: URL = configBaseDir.appendingPathComponent("config.json")

    var profileDir: URL {
        Self.configBaseDir.appendingPathComponent("profiles/\(id.isEmpty ? "default" : id)")
    }
    var filtersURL: URL { profileDir.appendingPathComponent("filters.txt") }
    /// Legacy plain-text quarantine (paths only). Migrated into `skippedURL` on
    /// first read and then removed.
    var quarantineURL: URL { profileDir.appendingPathComponent("quarantine.txt") }
    /// Skipped files with their reasons.
    var skippedURL: URL { profileDir.appendingPathComponent("skipped.json") }

    var remote: String { "\(remoteName):\(remotePath)" }

    // MARK: - Filters

    func writeFiltersFile() {
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        // rclone bisync stores a hash of this file and aborts if it changes, so
        // keep it byte-stable when nothing is quarantined.
        var lines: [String] = []
        for folder in excludeFolders where !folder.isEmpty {
            lines.append("- /\(Self.escapeGlob(folder))/**")
        }
        for nm in excludeNames where !nm.isEmpty {
            let e = Self.escapeGlob(nm)
            lines.append("- \(e)/**")
            lines.append("- \(e)")
        }
        for path in loadQuarantine() {
            // Emit the stored spelling AND its NFC form. The pre-run repair
            // rewrites decomposed names on disk, so an entry recorded under the
            // old spelling would silently stop matching and let the poison file
            // back into the sync. Glob matching is byte-based; canonical
            // equivalence buys nothing here.
            var spellings = [path]
            let nfc = path.precomposedStringWithCanonicalMapping
            if !nfc.unicodeScalars.elementsEqual(path.unicodeScalars) { spellings.append(nfc) }
            for spelling in spellings {
                let e = Self.escapeGlob(spelling)
                // Both forms: the entry itself, and — when it is a directory —
                // its contents. rclone descends into an excluded folder
                // otherwise, and a quarantined poison *folder* would wedge every
                // run forever.
                lines.append("- /\(e)")
                lines.append("- /\(e)/**")
            }
        }
        lines.append("+ **")
        let content = lines.joined(separator: "\n") + "\n"
        try? content.write(to: filtersURL, atomically: true, encoding: .utf8)
    }

    /// Escape rclone-glob metacharacters so a literal name is matched literally.
    static func escapeGlob(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "*?[]{}\\".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Filesystem-safe slug for a profile id.
    static func slug(_ s: String) -> String {
        let mapped = s.lowercased().map { ch -> Character in
            (ch.isLetter || ch.isNumber) ? ch : "-"
        }
        let collapsed = String(mapped).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "profile" : collapsed
    }

    // MARK: - Skipped files (per-profile)

    /// Every file the sync could not carry across, newest last.
    func loadSkipped() -> [SkippedFile] {
        migrateLegacyQuarantineIfNeeded()
        return SkipStore.shared.entries(at: skippedURL)
    }

    /// Just the paths excluded from sync — what the filters file is built from.
    func loadQuarantine() -> [String] {
        loadSkipped().filter { $0.excluded }.map { $0.path }
    }

    /// Record files as skipped. Existing paths are refreshed (reason, detail,
    /// `lastSeen`) rather than duplicated. Returns only the genuinely new ones,
    /// so callers can tell "found something new" from "saw the same thing again".
    /// Every mutation goes through `SkipStore.mutate`, which holds its lock
    /// across the read AND the write. Doing load-then-write as two locked calls
    /// loses updates: the engine queue records failures while the main thread
    /// removes entries from the same list, and whichever writes second silently
    /// reinstates what the other just changed — which for `excluded` entries
    /// means re-quarantining a file the user asked to retry.
    ///
    /// Migration runs first, outside the lock: it mutates the store itself, and
    /// `NSLock` is not recursive.
    @discardableResult
    func addSkipped(_ entries: [SkippedFile]) -> [SkippedFile] {
        guard !entries.isEmpty else { return [] }
        migrateLegacyQuarantineIfNeeded()
        var fresh: [SkippedFile] = []
        SkipStore.shared.mutate(at: skippedURL) { list in
            var list = list
            var index = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.path, $0) })
            for var entry in entries where !entry.path.isEmpty {
                if let i = index[entry.path] {
                    let existing = list[i]
                    entry.firstSeenEpoch = existing.firstSeenEpoch
                    // Never demote an excluded entry back to a transient one.
                    entry.excluded = existing.excluded || entry.excluded
                    list[i] = entry
                } else {
                    index[entry.path] = list.count
                    list.append(entry)
                    fresh.append(entry)
                }
            }
            return list
        }
        return fresh
    }

    /// Drop specific paths from the skip list (per-file "Retry").
    func removeSkipped(paths: [String]) {
        guard !paths.isEmpty else { return }
        migrateLegacyQuarantineIfNeeded()
        let drop = Set(paths)
        SkipStore.shared.mutate(at: skippedURL) { $0.filter { !drop.contains($0.path) } }
    }

    /// Forget the transient (non-excluded) failures — called after a clean run.
    func clearTransientSkipped() {
        migrateLegacyQuarantineIfNeeded()
        SkipStore.shared.mutate(at: skippedURL) { list in
            list.contains { !$0.excluded } ? list.filter { $0.excluded } : list
        }
    }

    func clearQuarantine() {
        SkipStore.shared.write([], to: skippedURL)
        try? FileManager.default.removeItem(at: quarantineURL)
    }

    /// One-shot upgrade of the old paths-only `quarantine.txt`. Entry order is
    /// preserved so the regenerated filters file stays byte-identical and bisync
    /// doesn't demand a --resync over the migration alone.
    private func migrateLegacyQuarantineIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: quarantineURL.path) else { return }
        defer { try? fm.removeItem(at: quarantineURL) }
        guard let text = try? String(contentsOf: quarantineURL, encoding: .utf8) else { return }
        let paths = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !paths.isEmpty else { return }

        var list = SkipStore.shared.entries(at: skippedURL)
        let known = Set(list.map { $0.path })
        let stamp = ((try? fm.attributesOfItem(atPath: quarantineURL.path))?[.modificationDate] as? Date)
            ?? Date()
        for path in paths where !known.contains(path) {
            list.append(SkippedFile(
                path: path, reason: .invalidName,
                detail: "Quarantined by an earlier version of Markha — the cloud rejected this name.",
                excluded: true,
                firstSeenEpoch: stamp.timeIntervalSince1970,
                lastSeenEpoch: stamp.timeIntervalSince1970))
        }
        SkipStore.shared.write(list, to: skippedURL)
        Logger.shared.info("migrated \(paths.count) quarantined path(s) → skipped.json")
    }
}

/// Top-level persisted state: the list of sync profiles. Handles migration from
/// the historical flat single-profile `config.json`.
struct AppConfig: Codable, Equatable {
    var profiles: [Config]

    /// Why a load produced no profiles. "The file isn't there" and "the file is
    /// there but I couldn't parse it" must never be conflated: treating a
    /// half-written or corrupt config as "user has zero clouds" and persisting
    /// that back erases every profile the user owns.
    enum LoadOutcome: Equatable {
        case loaded(AppConfig)
        case absent
        case unreadable(String)
    }

    static func loadOutcome() -> LoadOutcome {
        let url = Config.configURL
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url) else {
            return .unreadable("config.json exists but could not be read")
        }
        if data.isEmpty { return .unreadable("config.json is empty") }
        // New format: { "profiles": [ … ] }
        if let ac = try? JSONDecoder().decode(AppConfig.self, from: data) {
            return .loaded(ac.normalized())
        }
        // Legacy flat single-profile format → wrap it.
        if let one = try? JSONDecoder().decode(Config.self, from: data) {
            Logger.shared.info("migrating flat config.json → profiles[]")
            return .loaded(AppConfig(profiles: [one]).normalized())
        }
        return .unreadable("config.json did not decode as JSON")
    }

    /// Convenience for the cold-start path, where "absent" legitimately means a
    /// fresh install. Callers that reconcile a *running* set must use
    /// `loadOutcome()` and refuse to act on `.unreadable`.
    static func load() -> AppConfig {
        switch loadOutcome() {
        case .loaded(let ac): return ac
        case .absent:         return AppConfig(profiles: [])
        case .unreadable(let why):
            Logger.shared.error("config.json unreadable (\(why)); starting with no profiles rather than overwriting it")
            return AppConfig(profiles: [])
        }
    }

    /// Atomic: a torn write is exactly how a config gets "corrupted", and the
    /// other side of that race is a reader that decodes garbage.
    func save() {
        try? FileManager.default.createDirectory(at: Config.configBaseDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        do {
            try data.write(to: Config.configURL, options: .atomic)
        } catch {
            Logger.shared.error("failed to save config.json: \(error)")
        }
    }

    /// Keep one generation of the last known-good config so a corrupt file is
    /// recoverable by hand rather than only by re-adding every cloud.
    func backup() {
        guard !profiles.isEmpty else { return }
        let dst = Config.configBaseDir.appendingPathComponent("config.backup.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: dst, options: .atomic) }
    }

    /// Ensure every profile has a non-empty, unique id and a name.
    func normalized() -> AppConfig {
        var seen = Set<String>()
        var out: [Config] = []
        for var p in profiles {
            if p.name.isEmpty { p.name = p.remoteName }
            if p.id.isEmpty { p.id = Config.slug(p.name) }
            var uid = p.id, n = 2
            while seen.contains(uid) { uid = "\(p.id)-\(n)"; n += 1 }
            p.id = uid
            seen.insert(uid)
            out.append(p)
        }
        return AppConfig(profiles: out)
    }
}
