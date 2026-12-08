import AppKit
import MarkhaBridge
import Observation

/// Whether a newer Markha is out. Markha can't update itself (that needs a paid Apple developer
/// account), so once a day it asks GitHub for its latest release and, when that is newer, says so:
/// in the menu, in Settings, and once in a notification. The core reads GitHub's answer.
@MainActor
@Observable
final class Updates {
    static let shared = Updates()

    enum State: Equatable {
        case notChecked
        case checking
        case upToDate
        case available(version: String, page: URL)
        case failed(String)
    }

    private(set) var state = State.notChecked
    /// Settings › Check for new versions; on unless the person turns it off.
    private(set) var checkAutomatically: Bool

    private enum Keys {
        static let automatic = "checkForNewVersions"
        static let notified = "newVersionNotified"
    }

    private static let firstCheckDelay = Duration.seconds(30)
    private static let interval = Duration.seconds(24 * 60 * 60)
    private static let retryAfterFailure = Duration.seconds(60 * 60)
    /// A demo copy shares the real app's preferences, so it never writes them or notifies.
    private let demo = EngineStore.shared.sandboxRoot != nil
    private var loop: Task<Void, Never>?

    private init() {
        checkAutomatically = UserDefaults.standard.object(forKey: Keys.automatic) as? Bool ?? true
    }

    var newVersion: (version: String, page: URL)? {
        if case .available(let version, let page) = state { (version, page) } else { nil }
    }

    func start() {
        // Demo mode: MARKHA_DEMO_NEWER pretends a release is out, for screenshots and reviews.
        if demo, let version = ProcessInfo.processInfo.environment["MARKHA_DEMO_NEWER"],
            let page = URL(string: "https://github.com/salgiri/Markha/releases/latest")
        {
            state = .available(version: version, page: page)
            return
        }
        loop = Task {
            // Not at the very start: at login the network may not be up yet.
            try? await Task.sleep(for: demo ? .seconds(3) : Self.firstCheckDelay)
            while !Task.isCancelled {
                if checkAutomatically { await check() }
                let failed = if case .failed = state { true } else { false }
                try? await Task.sleep(for: failed ? Self.retryAfterFailure : Self.interval)
            }
        }
    }

    func setCheckAutomatically(_ on: Bool) {
        checkAutomatically = on
        if !demo { UserDefaults.standard.set(on, forKey: Keys.automatic) }
    }

    func check() async {
        guard state != .checking, let url = URL(string: latestReleaseApi()) else { return }
        state = .checking
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Markha/\(Bundle.main.version)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: read(String(decoding: data, as: UTF8.self))
            case 404: state = .upToDate  // nothing published yet
            case let status: fail("GitHub answered \(status)")
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func read(_ json: String) {
        switch readUpdateAnswer(githubJson: json, currentVersion: Bundle.main.version) {
        case .upToDate:
            state = .upToDate
        case .newer(let version, let page):
            guard let url = URL(string: page) else { return fail("unreadable release page") }
            state = .available(version: version, page: url)
            AppLog.note("Markha \(version) is available")
            // One notification per version; the menu and Settings keep saying it after that.
            if !demo, UserDefaults.standard.string(forKey: Keys.notified) != version {
                UserDefaults.standard.set(version, forKey: Keys.notified)
                Notifications.shared.postNewVersion(version, page: url)
            }
        case .unreadable(let reason):
            fail(reason)
        }
    }

    private func fail(_ reason: String) {
        state = .failed(reason)
        AppLog.note("could not check for a new version: \(reason)")
    }
}
