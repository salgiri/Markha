import Foundation

struct RcloneResult { let code: Int32; let stdout: String; let stderr: String }

/// Thin, shell-free driver over the rclone binary. All invocations pass an argv
/// array — nothing ever hits `/bin/sh`, so remote names / paths / credentials
/// can't be shell-injected. Credentials are passed to rclone in-flight only;
/// rclone stores them (obscured) in ~/.config/rclone/rclone.conf — Markha keeps
/// no second copy.
enum RcloneService {
    static let binaryPath: String = {
        for p in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"]
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return "/opt/homebrew/bin/rclone"
    }()

    @discardableResult
    static func run(_ args: [String], stdin: String? = nil) -> RcloneResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binaryPath)
        p.arguments = args
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = inp
        do { try p.run() } catch {
            return RcloneResult(code: -1, stdout: "", stderr: "\(error)")
        }
        if let s = stdin { inp.fileHandleForWriting.write(Data(s.utf8)) }
        inp.fileHandleForWriting.closeFile()
        // Drain both pipes concurrently. Reading stdout to EOF first blocks
        // forever if the child fills the 64 KB stderr buffer while we wait.
        var o = Data(), e = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            o = out.fileHandleForReading.readDataToEndOfFile(); group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            e = err.fileHandleForReading.readDataToEndOfFile(); group.leave()
        }
        group.wait()
        p.waitUntilExit()
        return RcloneResult(code: p.terminationStatus,
                            stdout: String(decoding: o, as: UTF8.self),
                            stderr: String(decoding: e, as: UTF8.self))
    }

    /// Plaintext → obscured, keeping the plaintext off argv (passed via stdin).
    static func obscure(_ plaintext: String) throws -> String {
        let r = run(["obscure", "-"], stdin: plaintext + "\n")
        guard r.code == 0 else { throw err(r) }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Remote creation

    /// Note on argv: rclone's own `config create` API takes the obscured secret
    /// as an argument, so it is briefly visible in this process's argv. On macOS
    /// argv is readable only by the same user (or root), and the value is
    /// obscured rather than plaintext — but it is why the plaintext itself is
    /// piped through stdin to `obscure` above and never placed on a command line.
    static func createPasswordRemote(name: String, backend: String,
                                     user: String, appPassword: String,
                                     extraKeys: [String]) throws {
        let obs = try obscure(appPassword)
        var args = ["config", "create", name, backend, "user", user, "pass", obs, "--no-obscure"]
        args += extraKeys
        let r = run(args)
        guard r.code == 0 else { throw err(r) }
    }

    static func createOAuthRemote(name: String, backend: String,
                                  tokenJSON: String, extraKeys: [String]) throws {
        var args = ["config", "create", name, backend, "config_is_local=false", "config_token", tokenJSON]
        args += extraKeys
        let r = run(args)
        guard r.code == 0 else { throw err(r) }
    }

    // MARK: - Queries

    static func validate(_ name: String) -> Bool { run(["lsd", "\(name):"]).code == 0 }

    static func deleteRemote(_ name: String) { _ = run(["config", "delete", name]) }

    static func existingRemoteNames() -> [String] {
        run(["listremotes"]).stdout.split(separator: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ": \n")) }
            .filter { !$0.isEmpty }
    }

    static func backendType(ofRemote name: String) -> String? {
        let r = run(["config", "show", name])
        return r.stdout.split(separator: "\n").first { $0.hasPrefix("type") }?
            .split(separator: "=").last?.trimmingCharacters(in: .whitespaces)
    }

    /// OneDrive follow-up: read the user's default drive id/type via Graph.
    static func graphDrive(accessToken: String) -> (id: String, type: String)? {
        guard let url = URL(string: "https://graph.microsoft.com/v1.0/me/drive") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var result: (String, String)?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = json["id"] as? String else { return }
            let type = (json["driveType"] as? String) ?? "personal"
            result = (id, type)
        }.resume()
        _ = sem.wait(timeout: .now() + 20)
        return result
    }

    private static func err(_ r: RcloneResult) -> NSError {
        NSError(domain: "rclone", code: Int(r.code),
                userInfo: [NSLocalizedDescriptionKey: r.stderr.isEmpty ? r.stdout : r.stderr])
    }
}
