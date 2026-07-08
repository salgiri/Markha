import AppKit

/// Settings window that manages the list of sync profiles: pick an account from
/// the popup, edit its fields, add or remove accounts. On Save it hands the full
/// profile list back to the app.
final class PreferencesWindowController: NSWindowController {
    var onSave: (([Config]) -> Void)?

    private var profiles: [Config]
    private var selected = 0

    private let accountPopup = NSPopUpButton()
    private let nameField = NSTextField()
    private let remoteNameField = NSTextField()
    private let remotePathField = NSTextField()
    private let localPathField = NSTextField()
    private let intervalPopup = NSPopUpButton()
    private let debounceField = NSTextField()
    private let bwlimitField = NSTextField()
    private let foldersView = NSTextView()
    private let namesView = NSTextView()

    private static let intervalPresets: [(String, Int)] = [
        ("Every 3 minutes", 180), ("Every 15 minutes", 900), ("Every 30 minutes", 1800),
        ("Every hour", 3600), ("Every 3 hours", 10800), ("Every 6 hours", 21600),
        ("Every 12 hours", 43200),
    ]

    init(profiles: [Config]) {
        self.profiles = profiles.isEmpty ? [Config.fallback] : profiles
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Markha Settings"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(profiles: [Config]) {
        self.profiles = profiles.isEmpty ? [Config.fallback] : profiles
        self.selected = 0
        reloadAccountPopup()
        populate()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - UI

    private func buildUI() {
        guard let window = window else { return }
        for f in [nameField, remoteNameField, remotePathField, localPathField, debounceField, bwlimitField] {
            f.translatesAutoresizingMaskIntoConstraints = false
        }
        debounceField.formatter = Self.intFormatter()
        bwlimitField.formatter = Self.intFormatter()
        for (label, _) in Self.intervalPresets { intervalPopup.addItem(withTitle: label) }
        accountPopup.target = self
        accountPopup.action = #selector(accountChanged)

        let addBtn = NSButton(title: "Add Account…", target: self, action: #selector(addAccount))
        addBtn.bezelStyle = .rounded
        let removeBtn = NSButton(title: "Remove", target: self, action: #selector(removeAccount))
        removeBtn.bezelStyle = .rounded
        let accountRow = NSStackView(views: [accountPopup, addBtn, removeBtn])
        accountRow.orientation = .horizontal
        accountRow.spacing = 8
        accountRow.translatesAutoresizingMaskIntoConstraints = false

        let chooseBtn = NSButton(title: "Choose…", target: self, action: #selector(chooseLocal))
        chooseBtn.bezelStyle = .rounded
        let localRow = NSStackView(views: [localPathField, chooseBtn])
        localRow.orientation = .horizontal
        localRow.spacing = 8

        let grid = NSGridView(views: [
            [caption("Display name:"), nameField],
            [caption("rclone remote:"), remoteNameField],
            [caption("Remote subpath:"), remotePathField],
            [caption("Local folder:"), localRow],
            [caption("Automatic sync:"), intervalPopup],
            [caption("Debounce (seconds):"), debounceField],
            [caption("Bandwidth (KB/s, 0 = ∞):"), bwlimitField],
            [caption("Excluded folders\n(top-level, one per line):"), scrollBox(foldersView, 72)],
            [caption("Excluded names\n(any depth):"), scrollBox(namesView, 72)],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.columnSpacing = 12; grid.rowSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.column(at: 1).width = 360

        let saveBtn = NSButton(title: "Save", target: self, action: #selector(save))
        saveBtn.keyEquivalent = "\r"; saveBtn.bezelStyle = .rounded
        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelBtn.keyEquivalent = "\u{1b}"; cancelBtn.bezelStyle = .rounded
        let buttons = NSStackView(views: [NSView(), cancelBtn, saveBtn])
        buttons.orientation = .horizontal; buttons.spacing = 10
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        [accountRow, grid, buttons].forEach { content.addSubview($0) }
        NSLayoutConstraint.activate([
            accountRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            accountRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            accountRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            grid.topAnchor.constraint(equalTo: accountRow.bottomAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(greaterThanOrEqualTo: grid.bottomAnchor, constant: 18),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
        reloadAccountPopup()
        populate()
    }

    private func caption(_ s: String) -> NSTextField {
        let f = NSTextField(labelWithString: s)
        f.alignment = .right; f.textColor = .secondaryLabelColor
        return f
    }

    private func scrollBox(_ tv: NSTextView, _ height: CGFloat) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true; sv.borderType = .bezelBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        tv.isRichText = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.isVerticallyResizable = true; tv.autoresizingMask = [.width]
        sv.documentView = tv
        sv.heightAnchor.constraint(equalToConstant: height).isActive = true
        return sv
    }

    // MARK: - Data <-> form

    private func reloadAccountPopup() {
        accountPopup.removeAllItems()
        accountPopup.addItems(withTitles: profiles.map { $0.name })
        if selected < profiles.count { accountPopup.selectItem(at: selected) }
    }

    private func populate() {
        guard selected < profiles.count else { return }
        let p = profiles[selected]
        nameField.stringValue = p.name
        remoteNameField.stringValue = p.remoteName
        remotePathField.stringValue = p.remotePath
        localPathField.stringValue = p.localPath
        debounceField.stringValue = String(Int(p.debounceSeconds))
        bwlimitField.stringValue = String(p.bwlimitKBps)
        foldersView.string = p.excludeFolders.joined(separator: "\n")
        namesView.string = p.excludeNames.joined(separator: "\n")

        while intervalPopup.numberOfItems > Self.intervalPresets.count {
            intervalPopup.removeItem(at: intervalPopup.numberOfItems - 1)
        }
        if let idx = Self.intervalPresets.firstIndex(where: { $0.1 == p.syncIntervalSeconds }) {
            intervalPopup.selectItem(at: idx)
        } else {
            intervalPopup.addItem(withTitle: "Custom (\(p.syncIntervalSeconds)s)")
            intervalPopup.selectItem(at: intervalPopup.numberOfItems - 1)
        }
    }

    /// Read the form back into the selected profile.
    private func captureForm() {
        guard selected < profiles.count else { return }
        var p = profiles[selected]
        p.name = nameField.stringValue.isEmpty ? p.remoteName : nameField.stringValue
        p.remoteName = remoteNameField.stringValue
        p.remotePath = remotePathField.stringValue.isEmpty ? "/" : remotePathField.stringValue
        p.localPath = localPathField.stringValue
        if let d = Int(debounceField.stringValue) { p.debounceSeconds = Double(max(0, d)) }
        if let b = Int(bwlimitField.stringValue) { p.bwlimitKBps = max(0, b) }
        p.excludeFolders = Self.lines(foldersView.string)
        p.excludeNames = Self.lines(namesView.string)
        let idx = intervalPopup.indexOfSelectedItem
        if idx < Self.intervalPresets.count { p.syncIntervalSeconds = Self.intervalPresets[idx].1 }
        profiles[selected] = p
    }

    // MARK: - Actions

    @objc private func accountChanged() {
        captureForm()
        selected = accountPopup.indexOfSelectedItem
        populate()
    }

    @objc private func addAccount() {
        captureForm()
        let alert = NSAlert()
        alert.messageText = "Add account"
        alert.informativeText = "Display name, rclone remote name, and local folder."
        let stack = NSStackView()
        stack.orientation = .vertical; stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 90)
        let nameF = NSTextField(string: ""); nameF.placeholderString = "Name (e.g. Mail.ru #1)"
        let remoteF = NSTextField(string: ""); remoteF.placeholderString = "rclone remote (e.g. mailru1)"
        let localF = NSTextField(string: NSString("~/MailRuCloud1").expandingTildeInPath)
        for f in [nameF, remoteF, localF] { f.frame = NSRect(x: 0, y: 0, width: 320, height: 24) }
        stack.setViews([nameF, remoteF, localF], in: .leading)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let remote = remoteF.stringValue.trimmingCharacters(in: .whitespaces)
        guard !remote.isEmpty else { return }
        var np = Config.newProfile(name: nameF.stringValue.trimmingCharacters(in: .whitespaces),
                                   remoteName: remote,
                                   localPath: localF.stringValue.trimmingCharacters(in: .whitespaces),
                                   provider: ProviderRegistry.byBackend(RcloneService.backendType(ofRemote: remote) ?? "")?.rawValue ?? "")
        // Ensure unique id vs existing.
        let ids = Set(profiles.map { $0.id })
        if ids.contains(np.id) { np.id = "\(np.id)-\(profiles.count + 1)" }
        profiles.append(np)
        selected = profiles.count - 1
        reloadAccountPopup()
        populate()
    }

    @objc private func removeAccount() {
        guard profiles.count > 1 else {
            let a = NSAlert(); a.messageText = "Can't remove the last account."
            a.runModal(); return
        }
        let a = NSAlert()
        a.messageText = "Remove “\(profiles[selected].name)”?"
        a.informativeText = "This stops syncing this account. Local and cloud files are left untouched."
        a.addButton(withTitle: "Remove"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        profiles.remove(at: selected)
        selected = max(0, selected - 1)
        reloadAccountPopup()
        populate()
    }

    @objc private func chooseLocal() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            localPathField.stringValue = url.path
        }
    }

    @objc private func save() {
        captureForm()
        onSave?(profiles)
        window?.close()
    }

    @objc private func cancel() { window?.close() }

    private static func lines(_ s: String) -> [String] {
        s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func intFormatter() -> NumberFormatter {
        let f = NumberFormatter(); f.numberStyle = .none; f.minimum = 0; f.allowsFloats = false
        return f
    }
}
