// Drives the Rust engine from Swift through the generated bindings, inside a
// scratch folder with the real rclone: proves the Mac app can link the core.
// Usage: smoke <scratch-folder>

import Foundation

final class Observer: EngineObserver, @unchecked Sendable {
    let lock = NSLock()
    var latest: [String: Cloud] = [:]
    var finished = 0

    func cloudChanged(cloud: Cloud) {
        lock.lock(); latest[cloud.id] = cloud; lock.unlock()
        print("cloud \(cloud.id): \(cloud.state)\(cloud.progress.map { " listed \($0.listed)" } ?? "")")
    }
    func cloudRemoved(cloudId: String) { print("removed \(cloudId)") }
    func alert(alert: CloudAlert) { print("alert: \(alert.title) / \(alert.body)") }
    func syncFinished(cloudId: String, ok: Bool, changes: [FileChange]) {
        lock.lock(); finished += 1; lock.unlock()
        print("finished \(cloudId) ok=\(ok): " + changes.map { "\($0.action) \($0.path)" }.joined(separator: ", "))
    }
}

@main
struct Smoke {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let local = root.appendingPathComponent("Local folder")
        let remote = root.appendingPathComponent("Cloud side")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try "Салам".write(to: local.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)

        let observer = Observer()
        let engine = try MarkhaEngine.start(
            options: EngineOptions(bundledRclone: nil, sandboxRoot: root.path), observer: observer)
        do {
            _ = try MarkhaEngine.start(options: EngineOptions(bundledRclone: nil, sandboxRoot: root.path), observer: observer)
            print("FAIL: a second engine started")
        } catch MarkhaError.AlreadyRunning(let pid) {
            print("second engine refused, held by \(pid.map(String.init) ?? "?")")
        }

        var problems: [String] = []
        if case .password(_, let label, _, _)? = providers().first(where: { $0.id == "mailru" })?.signIn {
            print("providers: \(providers().map(\.name).joined(separator: ", ")); Mail.ru asks for an \(label)")
        } else {
            problems.append("Mail.ru should sign in with a password")
        }

        let id = try engine.addCloud(name: "Smoke test", provider: "local", remoteName: ":local",
                                     remotePath: remote.path, localPath: local.path)
        do {
            try await engine.discardConnection(remoteName: ":local")
            problems.append("a connection in use was discarded")
        } catch MarkhaError.InvalidCloud(let reason) {
            print("connection in use kept: \(reason)")
        }
        try engine.syncNow(cloudId: id)
        for _ in 0..<200 where observer.lock.withLock({ observer.finished }) == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let cloud = engine.clouds().first
        print("final: \(String(describing: cloud?.state)), last sync \(cloud?.lastSyncEpoch ?? 0)")
        let copied = (try? String(contentsOf: remote.appendingPathComponent("hello.txt"), encoding: .utf8)) ?? "missing"
        print("cloud side has hello.txt: \(copied)")
        await engine.shutdown()
        print(copied == "Салам" && cloud?.state == .idle && problems.isEmpty ? "SMOKE OK" : "SMOKE FAILED \(problems)")
    }
}
