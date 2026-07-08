import AppKit

/// A lightweight live "tail -f" window for the app log, so the user can glance
/// at recent activity without leaving for Console.app. Reads only the tail of
/// the file and refreshes on a timer while visible.
final class LogWindowController: NSWindowController, NSWindowDelegate {
    private let logURL: URL
    private let textView = NSTextView()
    private var refreshTimer: Timer?
    private let tailBytes = 128 * 1024
    private let maxLines = 800

    init(logURL: URL) {
        self.logURL = logURL
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "Markha Log"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildUI() {
        guard let window = window else { return }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.autoresizingMask = [.width]
        scroll.documentView = textView

        let revealButton = NSButton(title: "Reveal in Finder", target: self, action: #selector(revealInFinder))
        revealButton.bezelStyle = .rounded
        revealButton.translatesAutoresizingMaskIntoConstraints = false

        let bottomBar = NSStackView(views: [NSView(), revealButton])
        bottomBar.orientation = .horizontal
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(scroll)
        container.addSubview(bottomBar)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomBar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            bottomBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            bottomBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            bottomBar.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        window.contentView = container
    }

    /// Bring the window forward (accessory apps need an explicit activate).
    func show() {
        reload(scrollToEnd: true)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        startTimer()
    }

    private func startTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.reload(scrollToEnd: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func reload(scrollToEnd: Bool) {
        let text = Self.tail(of: logURL, maxBytes: tailBytes, maxLines: maxLines)
        // Preserve the user's scroll position unless we're pinned to the bottom.
        let scroll = textView.enclosingScrollView
        let wasAtBottom = scroll.map { sv -> Bool in
            let visible = sv.contentView.bounds
            return visible.maxY >= (textView.frame.height - visible.height - 4)
        } ?? true

        textView.string = text
        if scrollToEnd || wasAtBottom {
            textView.scrollToEndOfDocument(nil)
        }
    }

    @objc private func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    private static func tail(of url: URL, maxBytes: Int, maxLines: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "(log unavailable)" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Strip ANSI color codes rclone leaves in the captured output.
        text = text.replacingOccurrences(
            of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > maxLines {
            return lines.suffix(maxLines).joined(separator: "\n")
        }
        return text
    }
}
