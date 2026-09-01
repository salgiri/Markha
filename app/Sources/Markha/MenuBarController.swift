import AppKit

/// Retains a closure so it can back an NSMenuItem target/action (NSMenuItem
/// holds its target weakly, so these must be kept alive by the controller).
final class MenuAction: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() { handler() }
}

/// What the UI shows for one cloud/profile (raw values; formatting lives in the
/// menu and the SwiftUI Theme). Used by both the menu bar and the window.
struct ProfileVM: Identifiable {
    let id: String
    let name: String
    let provider: ProviderID
    let localPath: String
    let status: SyncStatus
    let lastSync: Date?
    let paused: Bool
    let nextSyncDate: Date?
    let progress: String?
    /// Files this profile could not sync, with the reason for each.
    let skipped: [SkippedFile]
}

enum ProfileAction {
    case syncNow, openFolder, togglePause, pauseFor(TimeInterval)
    case recover
    /// Reveal specific skipped files in Finder; nil = all of them.
    case revealSkipped([String]?)
    /// Drop files from the skip list and re-sync; nil = all of them.
    case retrySkipped([String]?)
    /// Drop entries whose file no longer exists locally.
    case forgetMissingSkipped
}
enum GlobalAction { case syncAll, openPreferences, openWindow, showLog, quit }

/// Menu-bar UI for N sync profiles. Rebuilds the menu from a data provider on
/// every change so profiles can be added/removed dynamically; the status-item
/// icon reflects an aggregate of all profiles.
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    var profilesProvider: (() -> [ProfileVM])?
    var onProfileAction: ((String, ProfileAction) -> Void)?
    var onGlobalAction: ((GlobalAction) -> Void)?

    private var actionTargets: [MenuAction] = []

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .full; return f
    }()

    override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        // Left-click opens the Markha window; right-click (or ctrl-click) shows
        // the quick status/control menu.
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        refresh()
    }

    @objc private func statusClicked() {
        let e = NSApp.currentEvent
        let isRight = e?.type == .rightMouseUp || (e?.modifierFlags.contains(.control) ?? false)
        if isRight {
            statusItem.menu = menu               // attach so the click pops it…
            statusItem.button?.performClick(nil)
            statusItem.menu = nil                // …then detach to keep left-click custom
        } else {
            onGlobalAction?(.openWindow)
        }
    }

    /// True while the menu is on screen. Rebuilding it then deallocates the
    /// MenuAction targets of the very items the user is clicking (NSMenuItem
    /// holds its target weakly), so a click during a sync-progress tick can land
    /// on nothing at all.
    private var menuIsOpen = false

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuild()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        // Catch up on everything that changed while it was open.
        refresh()
    }

    /// Rebuild the whole menu + icon from the current profile view-models.
    func refresh() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.menuIsOpen {
                // Still keep the status-item icon/tooltip current — that part is
                // not something the user can be mid-click on.
                self.refreshStatusItemOnly()
                return
            }
            self.rebuild()
        }
    }

    private func refreshStatusItemOnly() {
        guard let button = statusItem.button else { return }
        let profiles = profilesProvider?() ?? []
        button.image = Self.menuBarIcon(problem: profiles.contains { $0.status.isProblem })
        button.toolTip = "Markha — " + Self.aggregateSummary(profiles)
    }

    private func rebuild() {
        let profiles = profilesProvider?() ?? []
        menu.removeAllItems()
        actionTargets.removeAll()

        // Menu-bar icon: the Markha cloud normally, the warning cloud when any
        // account needs attention.
        if let button = statusItem.button {
            let hasProblem = profiles.contains { $0.status.isProblem }
            button.image = Self.menuBarIcon(problem: hasProblem)
            button.toolTip = "Markha — " + Self.aggregateSummary(profiles)
        }

        if profiles.isEmpty {
            let it = NSMenuItem(title: "No accounts — open Settings", action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        }

        for p in profiles {
            menu.addItem(profileMenuItem(p))
        }

        menu.addItem(.separator())
        addGlobal("Open Markha…", key: "o", action: .openWindow)
        if profiles.count > 1 {
            addGlobal("Sync All Now", key: "", action: .syncAll)
        }
        addGlobal("Show Log", key: "l", action: .showLog)
        menu.addItem(.separator())
        addGlobal("Quit Markha", key: "q", action: .quit)
    }

    private func profileMenuItem(_ p: ProfileVM) -> NSMenuItem {
        let (label, symbol) = Self.ui(for: p)
        let item = NSMenuItem(title: "\(p.name) — \(label)", action: nil, keyEquivalent: "")
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            img.isTemplate = true
            item.image = img
        }
        let sub = NSMenu()

        // Info rows.
        sub.addItem(disabled(lastSyncText(p)))
        if !p.paused, case .idle = p.status, let next = p.nextSyncDate, next > Date() {
            sub.addItem(disabled("Next sync: \(Self.countdown(until: next))"))
        }
        sub.addItem(.separator())

        addAction(to: sub, "Sync Now", p.id, .syncNow)
        addAction(to: sub, "Open Folder", p.id, .openFolder)
        addAction(to: sub, p.paused ? "Resume" : "Pause", p.id, .togglePause)

        let pauseFor = NSMenuItem(title: "Pause for…", action: nil, keyEquivalent: "")
        let pfSub = NSMenu()
        for (t, secs) in [("1 hour", 3600.0), ("4 hours", 14400.0), ("8 hours", 28800.0)] {
            let a = MenuAction { [weak self] in self?.onProfileAction?(p.id, .pauseFor(secs)) }
            actionTargets.append(a)
            let mi = NSMenuItem(title: t, action: #selector(MenuAction.fire), keyEquivalent: "")
            mi.target = a
            pfSub.addItem(mi)
        }
        pauseFor.submenu = pfSub
        sub.addItem(pauseFor)

        if case .needsResync = p.status {
            addAction(to: sub, "Recover (--resync)", p.id, .recover)
        }
        if !p.skipped.isEmpty {
            sub.addItem(.separator())
            sub.addItem(skippedMenuItem(p))
        }

        item.submenu = sub
        return item
    }

    /// "N files skipped ▸" — one row per file, each naming its reason, so the
    /// user can see *which* files are stuck without opening the window.
    private func skippedMenuItem(_ p: ProfileVM) -> NSMenuItem {
        let n = p.skipped.count
        let item = NSMenuItem(title: "\(n) File\(n == 1 ? "" : "s") Skipped", action: nil, keyEquivalent: "")
        if let img = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Skipped") {
            img.isTemplate = true
            item.image = img
        }
        let sub = NSMenu()
        for f in p.skipped.prefix(20) {
            let missing = !f.existsLocally(root: p.localPath)
            let row = NSMenuItem(title: f.name, action: nil, keyEquivalent: "")
            row.toolTip = "\(f.path)\n\(f.reason.title): \(f.detail)"
            let rowSub = NSMenu()
            rowSub.addItem(disabled(f.reason.title))
            if !f.folder.isEmpty { rowSub.addItem(disabled("in \(f.folder)")) }
            if missing { rowSub.addItem(disabled("No longer on this Mac")) }
            rowSub.addItem(.separator())
            if !missing {
                addAction(to: rowSub, "Reveal in Finder", p.id, .revealSkipped([f.path]))
            }
            addAction(to: rowSub, missing ? "Remove from List" : "Retry This File",
                      p.id, .retrySkipped([f.path]))
            row.submenu = rowSub
            sub.addItem(row)
        }
        if p.skipped.count > 20 {
            sub.addItem(disabled("+ \(p.skipped.count - 20) more — open Markha"))
        }
        sub.addItem(.separator())
        addAction(to: sub, "Reveal All in Finder", p.id, .revealSkipped(nil))
        addAction(to: sub, "Retry All", p.id, .retrySkipped(nil))
        if p.skipped.contains(where: { !$0.existsLocally(root: p.localPath) }) {
            addAction(to: sub, "Remove Files That Are Gone", p.id, .forgetMissingSkipped)
        }
        item.submenu = sub
        return item
    }

    // MARK: - Item builders

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    private func addAction(to menu: NSMenu, _ title: String, _ id: String, _ action: ProfileAction) {
        let a = MenuAction { [weak self] in self?.onProfileAction?(id, action) }
        actionTargets.append(a)
        let it = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        it.target = a
        menu.addItem(it)
    }

    private func addGlobal(_ title: String, key: String, action: GlobalAction) {
        let a = MenuAction { [weak self] in self?.onGlobalAction?(action) }
        actionTargets.append(a)
        let it = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: key)
        it.target = a
        menu.addItem(it)
    }

    // MARK: - Formatting

    private func lastSyncText(_ p: ProfileVM) -> String {
        guard let d = p.lastSync else { return "Last sync: never" }
        return "Last sync: \(Self.relativeFormatter.localizedString(for: d, relativeTo: Date()))"
    }

    private static func ui(for p: ProfileVM) -> (String, String) {
        if p.paused { return ("Paused", "pause.circle") }
        switch p.status {
        case .idle:
            // The rest synced, but held-out files shouldn't go silent.
            if !p.skipped.isEmpty { return ("Idle · \(p.skipped.count) skipped", "exclamationmark.circle") }
            return ("Idle", "checkmark.circle")
        case .syncing:       return (p.progress ?? "Syncing…", "arrow.triangle.2.circlepath")
        case .error(let m):  return ("Error: \(m)", "exclamationmark.triangle")
        case .needsResync:   return ("Needs Recover", "arrow.clockwise.circle")
        case .blocked(let n): return ("Synced · \(n) skipped", "exclamationmark.circle")
        case .retrying(let when):
            let f = DateFormatter(); f.timeStyle = .short
            return ("Retrying at \(f.string(from: when))", "clock.arrow.circlepath")
        case .paused:        return ("Paused", "pause.circle")
        }
    }

    private static var iconCache: [String: NSImage] = [:]
    /// The custom Markha menu-bar glyph (template PDF from the app bundle), or a
    /// system fallback if the asset is missing. Cloud = normal, warning = problem.
    static func menuBarIcon(problem: Bool) -> NSImage? {
        let name = problem ? "menubar-warning" : "menubar-normal"
        if let hit = iconCache[name] { return hit }
        if let url = AppResources.url(forResource: name, withExtension: "pdf"),
           let img = NSImage(contentsOf: url) {
            let h: CGFloat = 12.6   // ~30% smaller than the default 18pt
            let w = h * (img.size.width / max(img.size.height, 1))
            img.size = NSSize(width: w, height: h)
            img.isTemplate = true
            iconCache[name] = img
            return img
        }
        let fb = NSImage(systemSymbolName: problem ? "exclamationmark.triangle" : "cloud",
                         accessibilityDescription: "Markha")
        fb?.isTemplate = true
        return fb
    }

    private static func aggregateSummary(_ ps: [ProfileVM]) -> String {
        if ps.isEmpty { return "no accounts" }
        let syncing = ps.filter { if case .syncing = $0.status { return true }; return false }.count
        let problems = ps.filter { switch $0.status { case .error, .needsResync, .blocked: return true; default: return false } }.count
        if syncing > 0 { return "\(syncing) syncing" }
        if problems > 0 { return "\(problems) need attention" }
        return ps.count == 1 ? "idle" : "\(ps.count) accounts idle"
    }

    private static func countdown(until date: Date) -> String {
        let s = max(0, Int(date.timeIntervalSinceNow))
        let h = s / 3600, m = (s % 3600) / 60
        if h > 0 { return "in \(h)h \(m)m" }
        if m > 0 { return "in \(m)m" }
        return "in \(s % 60)s"
    }
}
