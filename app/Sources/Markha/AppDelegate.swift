import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var runners: [ProfileRunner] = []
    private var configWatcher: FileWatcher!
    private var menu: MenuBarController!
    private var appModel: AppModel!
    private lazy var logWindow = LogWindowController(logURL: Logger.shared.logFileURL)
    private lazy var mainWindow = MainWindowController(app: appModel)
    private var prefsWindow: PreferencesWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appConfig = AppConfig.load()
        Logger.shared.info("Markha starting with \(appConfig.profiles.count) profile(s)")

        appModel = AppModel()
        appModel.profilesProvider = { [weak self] in self?.vmList() ?? [] }
        appModel.perform = { [weak self] id, action in self?.handleProfileAction(id, action) }
        appModel.applyProfile = { [weak self] cfg in self?.applyProfile(cfg) }
        appModel.snapshotProfile = { [weak self] id in self?.runner(id: id)?.snapshot() }
        appModel.addCloud = { [weak self] cfg in self?.addCloud(cfg) }
        appModel.removeCloud = { [weak self] id, del in self?.removeCloud(id: id, deleteLocal: del) }

        menu = MenuBarController()
        menu.profilesProvider = { [weak self] in self?.vmList() ?? [] }
        menu.onProfileAction = { [weak self] id, action in self?.handleProfileAction(id, action) }
        menu.onGlobalAction  = { [weak self] action in self?.handleGlobalAction(action) }

        for profile in appConfig.profiles { addRunner(profile) }
        persistAppConfig()   // normalize config.json to profiles[] (incl. migration)
        appModel.reload()
        menu.refresh()

        // Hot-reload external edits to config.json.
        configWatcher = FileWatcher(path: Config.configBaseDir.path, debounce: 1.0) { [weak self] in
            self?.reloadConfigFromDisk()
        }
        configWatcher.start()

        // First run (no clouds yet) → open the window so the user lands in
        // onboarding instead of an invisible menu-bar-only app.
        if appConfig.profiles.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.mainWindow.present() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Logger.shared.info("Markha stopping (graceful)")
        configWatcher?.stop()
        runners.forEach { $0.stop() }
        Logger.shared.info("Markha stopped cleanly")
    }

    // MARK: - View models

    private func vmList() -> [ProfileVM] {
        runners.map { r in
            let cfg = r.snapshot()
            return ProfileVM(id: r.id, name: r.name, provider: cfg.providerID, localPath: r.localPath,
                             status: r.status, lastSync: r.lastSync, paused: r.paused,
                             nextSyncDate: r.nextSyncDate, progress: r.progress)
        }
    }

    private func refreshUI() {
        menu.refresh()
        appModel.reload()
    }

    // MARK: - Runner management

    private func addRunner(_ profile: Config) {
        let r = ProfileRunner(config: profile)
        r.onChanged = { [weak self] in self?.refreshUI() }
        r.persistHook = { [weak self] in self?.persistAppConfig() }
        runners.append(r)
        r.start()
    }

    private func runner(id: String) -> ProfileRunner? { runners.first { $0.id == id } }

    private func currentAppConfig() -> AppConfig {
        AppConfig(profiles: runners.map { $0.snapshot() })
    }

    private func persistAppConfig() { currentAppConfig().save() }

    /// Add a freshly-created cloud in-process (do not round-trip through the
    /// debounced config-file watcher).
    private func addCloud(_ cfg: Config) {
        var c = cfg
        let ids = Set(runners.map { $0.id })
        if ids.contains(c.id) { c.id = "\(c.id)-\(runners.count + 1)" }
        Logger.shared.info("adding cloud \(c.name) [\(c.providerID.rawValue)] remote=\(c.remoteName)")
        addRunner(c)
        persistAppConfig()
        refreshUI()
        appModel.selection = c.id
    }

    /// Stop and forget a cloud. Local files (and the rclone remote) are left in
    /// place unless `deleteLocal` is set.
    private func removeCloud(id: String, deleteLocal: Bool) {
        guard let r = runner(id: id) else { return }
        let cfg = r.snapshot()
        Logger.shared.info("removing cloud \(cfg.name)")
        r.stop()
        runners.removeAll { $0.id == id }
        if deleteLocal { try? FileManager.default.removeItem(atPath: cfg.localPath) }
        persistAppConfig()
        if appModel.selection == id { appModel.selection = nil }
        refreshUI()
    }

    private func applyProfile(_ cfg: Config) {
        runner(id: cfg.id)?.applyProfile(cfg)
        persistAppConfig()
        refreshUI()
    }

    /// Reconcile the running set with an external `config.json` edit.
    private func reconcile(profiles: [Config]) {
        let newIds = Set(profiles.map { $0.id })
        for r in runners where !newIds.contains(r.id) {
            Logger.shared.info("removing profile \(r.name)")
            r.stop()
        }
        runners.removeAll { !newIds.contains($0.id) }
        for p in profiles {
            if let r = runner(id: p.id) { r.applyProfile(p) }
            else { Logger.shared.info("adding profile \(p.name)"); addRunner(p) }
        }
        runners.sort { a, b in
            (profiles.firstIndex { $0.id == a.id } ?? 0) < (profiles.firstIndex { $0.id == b.id } ?? 0)
        }
        persistAppConfig()
        refreshUI()
    }

    private func reloadConfigFromDisk() {
        let disk = AppConfig.load()
        guard disk != currentAppConfig() else { return }
        Logger.shared.info("config.json changed externally; reconciling profiles")
        reconcile(profiles: disk.profiles)
    }

    // MARK: - Actions

    private func handleProfileAction(_ id: String, _ action: ProfileAction) {
        Logger.shared.info("UI action \(action) on \(id)")
        guard let r = runner(id: id) else { return }
        switch action {
        case .syncNow:        r.syncNow()
        case .openFolder:     r.openFolder()
        case .togglePause:    r.togglePause()
        case .pauseFor(let s): r.pauseFor(s)
        case .recover:        r.requestResync()
        case .revealSkipped:  r.revealSkipped()
        case .retrySkipped:   r.retrySkipped()
        }
    }

    private func handleGlobalAction(_ action: GlobalAction) {
        switch action {
        case .syncAll:         runners.forEach { $0.syncNow() }
        case .openWindow:      mainWindow.present()
        case .openPreferences: openPreferences()
        case .showLog:         logWindow.show()
        case .quit:            NSApp.terminate(nil)
        }
    }

    private func openPreferences() {
        let profiles = runners.map { $0.snapshot() }
        if prefsWindow == nil {
            let w = PreferencesWindowController(profiles: profiles)
            w.onSave = { [weak self] newProfiles in
                self?.reconcile(profiles: AppConfig(profiles: newProfiles).normalized().profiles)
            }
            prefsWindow = w
        }
        prefsWindow?.show(profiles: profiles)
    }
}
