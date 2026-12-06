import AppKit
import MarkhaBridge

/// Markha's log file, written by the core: what each sync did and why, plus the app's own notes.
/// It is what a person attaches to a bug report.
@MainActor
enum AppLog {
    /// `~/Library/Logs/Markha/markha.log` (the demo folder's own in demo mode); nil when it can't
    /// be written.
    private(set) static var file: URL?

    static let reportProblemURL = URL(string: "https://github.com/salgiri/Markha/issues/new")

    /// First thing at launch, so even a start that fails is on record.
    static func start() {
        let path = startLog(sandboxRoot: EngineStore.shared.sandboxRoot, appVersion: Bundle.main.version)
        file = path.map { URL(filePath: $0) }
    }

    nonisolated static func note(_ text: String) {
        logNote(text: text)
    }

    static func showInFinder() {
        guard let file else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    static func reportProblem() {
        if let reportProblemURL { NSWorkspace.shared.open(reportProblemURL) }
    }
}
