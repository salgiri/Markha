import Foundation
import MarkhaBridge
import Observation

/// Connecting a cloud: choose the service, sign in, choose the folder. The
/// sign-in is checked with the service before anything is saved; backing out
/// after it deletes the connection again.
@MainActor @Observable
final class AddCloudModel {
    enum Step: Equatable {
        case choose
        case signIn(ProviderInfo)
        case folder(ProviderInfo, remote: String)
    }

    var step: Step = .choose
    var name = ""
    var user = ""
    var password = ""
    var folder = ""
    /// What Markha is doing right now, in words; nil when idle.
    private(set) var working: String?
    var failure: String?
    private(set) var signInLink: URL?

    func choose(_ provider: ProviderInfo) {
        name = provider.name
        failure = nil
        step = .signIn(provider)
    }

    func back(_ store: EngineStore) {
        if case .folder(_, let remote) = step { discard(remote, store) }
        failure = nil
        password = ""
        step = .choose
    }

    func connectWithPassword(_ provider: ProviderInfo, _ store: EngineStore) async {
        guard let engine = store.engine else { return }
        working = "Checking with \(provider.name)"
        failure = nil
        defer { working = nil }
        do {
            let remote = try await engine.connectWithPassword(
                providerId: provider.id,
                displayName: name,
                user: user.trimmingCharacters(in: .whitespaces),
                password: password)
            password = ""
            toFolder(provider, remote)
        } catch {
            failure = EngineStore.describe(error)
        }
    }

    func connectInBrowser(_ provider: ProviderInfo, _ store: EngineStore) async {
        guard let engine = store.engine else { return }
        working = "Waiting for you to sign in to \(provider.name) in the browser"
        failure = nil
        let catcher = LinkCatcher { [weak self] url in
            Task { @MainActor in self?.signInLink = URL(string: url) }
        }
        defer {
            working = nil
            signInLink = nil
        }
        do {
            let remote = try await engine.connectInBrowser(providerId: provider.id, displayName: name, observer: catcher)
            toFolder(provider, remote)
        } catch MarkhaError.Cancelled {
            // The person backed out; nothing to say.
        } catch {
            failure = EngineStore.describe(error)
        }
    }

    func cancelSignIn(_ store: EngineStore) {
        store.engine?.cancelSignIn()
    }

    /// Make the folder if needed and start syncing. Returns the new cloud's id.
    func finish(_ provider: ProviderInfo, remote: String, _ store: EngineStore) -> String? {
        guard let engine = store.engine else { return nil }
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let id = try engine.addCloud(
                name: name, provider: provider.id, remoteName: remote, remotePath: "", localPath: folder)
            step = .choose
            return id
        } catch let error as MarkhaError {
            failure = EngineStore.describe(error)
        } catch {
            failure = "Markha couldn't create the folder: \(error.localizedDescription)"
        }
        return nil
    }

    private func toFolder(_ provider: ProviderInfo, _ remote: String) {
        folder = Self.suggestedFolder(for: name.isEmpty ? provider.name : name)
        step = .folder(provider, remote: remote)
    }

    private func discard(_ remote: String, _ store: EngineStore) {
        guard let engine = store.engine else { return }
        Task { try? await engine.discardConnection(remoteName: remote) }
    }

    /// `~/<name>`, or `~/<name> 2` and so on when that is taken.
    static func suggestedFolder(for name: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        var candidate = home.appending(path: base.isEmpty ? "Cloud" : base)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = home.appending(path: "\(base) \(n)")
            n += 1
        }
        return candidate.path
    }
}

/// Passes the sign-in page's address from the engine to the flow.
final class LinkCatcher: SignInObserver {
    private let onLink: @Sendable (String) -> Void

    init(onLink: @escaping @Sendable (String) -> Void) { self.onLink = onLink }

    func signInLink(url: String) { onLink(url) }
}

extension EngineStore {
    /// nil when changed; otherwise what went wrong, in words.
    func changePassword(_ cloudId: String, password: String) async -> String? {
        guard let engine else { return "Markha is quitting." }
        do {
            try await engine.changePassword(cloudId: cloudId, password: password)
            return nil
        } catch {
            return Self.describe(error)
        }
    }
}
