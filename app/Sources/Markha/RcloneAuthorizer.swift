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

        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = String(decoding: h.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            stdoutBuf += chunk
            if let json = Self.extractToken(stdoutBuf) { finish(.success(json)) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = String(decoding: h.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            stderrBuf += chunk
            if let url = Self.extractAuthURL(stderrBuf) { onWaiting(url) }
        }

        p.terminationHandler = { proc in
            if let json = Self.extractToken(stdoutBuf) { finish(.success(json)) }
            else {
                finish(.failure(NSError(domain: "rclone.authorize", code: Int(proc.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: stderrBuf.isEmpty ? "Sign-in did not complete." : stderrBuf])))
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
