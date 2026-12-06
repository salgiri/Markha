import Foundation

/// Drives `rclone authorize "<backend>"` for OAuth providers (Google Drive,
/// Yandex, Dropbox, OneDrive, Box). rclone spins up a loopback callback server
/// on 127.0.0.1:53682 and opens the system browser; on consent it prints a token
/// JSON blob between two markers on stdout. We capture just that blob and hand it
/// to `RcloneService.createOAuthRemote`. The token never persists in Markha —
/// rclone writes the only copy into rclone.conf.
final class RcloneAuthorizer {
    private var process: Process?

    func authorize(backend: String,
                   timeout: TimeInterval = 180,
                   onWaiting: @escaping (_ authURL: String?) -> Void,
                   completion: @escaping (Result<String, Error>) -> Void) {

        let p = Process()
        p.executableURL = URL(fileURLWithPath: RcloneService.binaryPath)
        p.arguments = ["authorize", backend]
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        self.process = p

        var stdoutBuf = "", stderrBuf = ""
        var finished = false
        let lock = NSLock()
        func finish(_ r: Result<String, Error>) {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            completion(r)
        }

        // Both pipes deliver on their own private queues and terminationHandler
        // on a third, so every touch of these buffers goes through `lock` — the
        // lock previously guarded only `finished`.
        func appendOut(_ chunk: String) -> String {
            lock.lock(); defer { lock.unlock() }
            stdoutBuf += chunk
            return stdoutBuf
        }
        func appendErr(_ chunk: String) -> String {
            lock.lock(); defer { lock.unlock() }
            stderrBuf += chunk
            return stderrBuf
        }
        func snapshot() -> (String, String) {
            lock.lock(); defer { lock.unlock() }
            return (stdoutBuf, stderrBuf)
        }

        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = String(decoding: h.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            let buf = appendOut(chunk)
            if let json = Self.extractToken(buf) { finish(.success(json)) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = String(decoding: h.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            let buf = appendErr(chunk)
            if let url = Self.extractAuthURL(buf) { onWaiting(url) }
        }

        p.terminationHandler = { proc in
            let (out, errText) = snapshot()
            if let json = Self.extractToken(out) { finish(.success(json)) }
            else {
                finish(.failure(NSError(domain: "rclone.authorize", code: Int(proc.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "Sign-in did not complete." : errText])))
            }
        }

        do { try p.run(); onWaiting(nil) } catch { finish(.failure(error)); return }

        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            if p.isRunning { self?.cancel() }
        }
    }

    /// Cancel → terminate the process (frees port 53682 for the next attempt).
    func cancel() {
        guard let p = process, p.isRunning else { return }
        p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    static func extractToken(_ s: String) -> String? {
        guard let a = s.range(of: "Paste the following into your remote machine --->"),
              let b = s.range(of: "<---End paste") else { return nil }
        let json = s[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return json.isEmpty ? nil : json
    }

    static func extractAuthURL(_ s: String) -> String? {
        guard let r = s.range(of: "http://127.0.0.1:53682/auth") else { return nil }
        return String(s[r.lowerBound...].prefix { !$0.isWhitespace })
    }
}
