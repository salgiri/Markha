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
    var quarantineURL: URL { profileDir.appendingPathComponent("quarantine.txt") }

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
            lines.append("- /\(Self.escapeGlob(path))")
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

    // MARK: - Quarantine (per-profile)

    func loadQuarantine() -> [String] {
        guard let text = try? String(contentsOf: quarantineURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    @discardableResult
    func addToQuarantine(_ paths: [String]) -> [String] {
        var existing = loadQuarantine()
        let known = Set(existing)
        let fresh = paths.filter { !$0.isEmpty && !known.contains($0) }
        guard !fresh.isEmpty else { return [] }
        existing.append(contentsOf: fresh)
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        try? (existing.joined(separator: "\n") + "\n").write(to: quarantineURL, atomically: true, encoding: .utf8)
        return fresh
    }

    func clearQuarantine() {
        try? FileManager.default.removeItem(at: quarantineURL)
    }
}

/// Top-level persisted state: the list of sync profiles. Handles migration from
/// the historical flat single-profile `config.json`.
struct AppConfig: Codable, Equatable {
    var profiles: [Config]

    static func load() -> AppConfig {
        // Fresh install (no config yet) → no clouds → onboarding empty state.
        guard let data = try? Data(contentsOf: Config.configURL) else {
            return AppConfig(profiles: [])
        }
        // New format: { "profiles": [ … ] }
        if let ac = try? JSONDecoder().decode(AppConfig.self, from: data) {
            return ac.normalized()
        }
        // Legacy flat single-profile format → wrap it.
        if let one = try? JSONDecoder().decode(Config.self, from: data) {
            Logger.shared.info("migrating flat config.json → profiles[]")
            return AppConfig(profiles: [one]).normalized()
        }
        return AppConfig(profiles: [])
    }

    func save() {
        try? FileManager.default.createDirectory(at: Config.configBaseDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: Config.configURL)
        }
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
