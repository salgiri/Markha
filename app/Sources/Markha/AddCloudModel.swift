import Foundation

/// Drives the Add-Cloud flow: pick service → authenticate (password for Mail.ru,
/// OAuth browser for the rest) → confirm. Talks to rclone via RcloneService /
/// RcloneAuthorizer; on success emits a ready-to-run `Config`. Credentials are
/// never stored by Markha — only handed to rclone, which writes rclone.conf.
final class AddCloudModel: ObservableObject {
    enum Step: Equatable { case picker, auth(ProviderID), confirm(ProviderID) }
    enum Phase: Equatable { case editing, working(String), failed(String) }

    @Published var step: Step = .picker
    @Published var selected: ProviderID?
    @Published var phase: Phase = .editing

    // Form
    @Published var email = ""
    @Published var appPassword = ""
    @Published var displayName = ""
    @Published var localPath = ""
    @Published var syncIntervalSeconds = 21600
    @Published var authURL: String?

    private var createdRemote: String?
    private let authorizer = RcloneAuthorizer()
    private var existingIds: Set<String> = []

    var onFinished: ((Config) -> Void)?
    var onClose: (() -> Void)?

    func configure(existingRemoteIds: Set<String>) { existingIds = existingRemoteIds }

    var selectedProvider: Provider? { selected.map { ProviderRegistry[$0] } }

    // MARK: - Navigation

    func pick(_ id: ProviderID) {
        selected = id
        if displayName.isEmpty { displayName = ProviderRegistry[id].displayName }
        if localPath.isEmpty { localPath = Self.defaultLocalPath(for: id) }
        phase = .editing
        authURL = nil
        step = .auth(id)
    }

    func back() {
        cleanupRemote()
        selected = nil
        phase = .editing
        authURL = nil
        step = .picker
    }

    // MARK: - Auth

    func connectPassword() {
        guard let id = selected else { return }
        let p = ProviderRegistry[id]
        let user = email.trimmingCharacters(in: .whitespaces)
        let pw = appPassword
        guard !user.isEmpty, !pw.isEmpty else { phase = .failed("Enter your email and app password."); return }
        phase = .working("Checking your account…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let name = self.uniqueRemoteName(for: id)
            do {
                try RcloneService.createPasswordRemote(name: name, backend: p.backend,
                                                       user: user, appPassword: pw, extraKeys: p.createExtraKeys)
                if RcloneService.validate(name) {
                    self.onMain { self.appPassword = ""; self.createdRemote = name; self.phase = .editing; self.step = .confirm(id) }
                } else {
                    RcloneService.deleteRemote(name)
                    self.onMain { self.phase = .failed("Couldn't sign in. Check the email and app password.") }
                }
            } catch {
                RcloneService.deleteRemote(name)
                self.onMain { self.phase = .failed(error.localizedDescription) }
            }
        }
    }

    func signInOAuth() {
        guard let id = selected else { return }
        let p = ProviderRegistry[id]
        phase = .working("Opening browser…")
        authorizer.authorize(backend: p.backend, timeout: 180,
            onWaiting: { [weak self] url in
                self?.onMain {
                    self?.authURL = url
                    if url != nil { self?.phase = .working("Waiting for browser sign-in…") }
                }
            },
            completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let err):
                    self.onMain { self.phase = .failed(self.friendly(err)) }
                case .success(let token):
                    DispatchQueue.global(qos: .userInitiated).async {
                        let name = self.uniqueRemoteName(for: id)
                        var extra = p.createExtraKeys
                        if p.needsDriveFollowup, let tok = Self.accessToken(from: token),
                           let d = RcloneService.graphDrive(accessToken: tok) {
                            extra += ["drive_id=\(d.id)", "drive_type=\(d.type)"]
                        }
                        do {
                            try RcloneService.createOAuthRemote(name: name, backend: p.backend, tokenJSON: token, extraKeys: extra)
                            if RcloneService.validate(name) {
                                self.onMain { self.createdRemote = name; self.phase = .editing; self.step = .confirm(id) }
                            } else {
                                RcloneService.deleteRemote(name)
                                self.onMain { self.phase = .failed("Connected, but couldn't read the drive.") }
                            }
                        } catch {
                            RcloneService.deleteRemote(name)
                            self.onMain { self.phase = .failed(error.localizedDescription) }
                        }
                    }
                }
            })
    }

    // MARK: - Finish / cancel

    func finish() {
        guard let id = selected, let remote = createdRemote else { return }
        var cfg = Config.newProfile(
            name: displayName.isEmpty ? ProviderRegistry[id].displayName : displayName,
            remoteName: remote,
            localPath: Self.expand(localPath),
            provider: id.rawValue)
        cfg.syncIntervalSeconds = syncIntervalSeconds
        createdRemote = nil          // committed → keep the remote
        onFinished?(cfg)
        onClose?()
    }

    func cancel() {
        authorizer.cancel()
        cleanupRemote()
        onClose?()
    }

    private func cleanupRemote() {
        if let r = createdRemote { RcloneService.deleteRemote(r); createdRemote = nil }
    }

    // MARK: - Helpers

    private func onMain(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    private func uniqueRemoteName(for id: ProviderID) -> String {
        let base = Config.slug(displayName.isEmpty ? ProviderRegistry[id].displayName : displayName)
        let taken = Set(RcloneService.existingRemoteNames()).union(existingIds)
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base)\(n)") { n += 1 }
        return "\(base)\(n)"
    }

    private func friendly(_ err: Error) -> String {
        let m = err.localizedDescription
        if m.contains("did not complete") || m.isEmpty { return "Didn't hear back from the browser — try again." }
        return m
    }

    static func defaultLocalPath(for id: ProviderID) -> String {
        expand("~/Clouds/\(ProviderRegistry[id].displayName)")
    }
    static func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }

    static func accessToken(from tokenJSON: String) -> String? {
        guard let data = tokenJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["access_token"] as? String
    }
}
