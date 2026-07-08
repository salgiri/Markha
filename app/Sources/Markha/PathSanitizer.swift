import Foundation

/// Mail.ru's cloud backend rejects object names that contain standalone Unicode
/// combining marks — the exact form macOS stores on disk (NFD / decomposed).
/// A single such name turns `rclone bisync` into a *critical* error (exit 7,
/// "Bisync aborted. Must run --resync to recover.") which wedges every future
/// sync until a human intervenes.
///
/// `PathSanitizer` removes that whole failure class by normalizing local names
/// to NFC (precomposed), which Mail.ru accepts and which is canonically
/// equivalent for macOS — so the user keeps their accented names and nothing
/// on disk semantically changes.
enum PathSanitizer {

    /// Walk the whole local tree once and rename every denormalized (NFD) name
    /// to its NFC form. Returns the number of entries renamed. Safe to call
    /// repeatedly; a no-op when everything is already NFC.
    ///
    /// Renames are applied deepest-first so a parent rename never invalidates a
    /// still-pending child path.
    @discardableResult
    static func normalizeTree(root: String) -> Int {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root)
        guard let en = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: [.producesRelativePathURLs]
        ) else { return 0 }

        var denormalized: [URL] = []
        for case let url as URL in en {
            let name = url.lastPathComponent
            if name.precomposedStringWithCanonicalMapping != name {
                denormalized.append(url)
            }
        }
        guard !denormalized.isEmpty else { return 0 }

        // Deepest path first.
        denormalized.sort { $0.path.count > $1.path.count }

        var fixed = 0
        for url in denormalized where renameToNFC(url) { fixed += 1 }
        if fixed > 0 {
            Logger.shared.warn("PathSanitizer: normalized \(fixed) NFD name(s) to NFC")
        }
        return fixed
    }

    /// Targeted variant: normalize just the paths rclone complained about.
    /// `relPaths` are slash-separated paths relative to `root` (as rclone logs
    /// them). Each path component is checked; the denormalized one is renamed.
    /// Returns the number of on-disk entries actually renamed.
    @discardableResult
    static func normalize(relPaths: [String], root: String) -> Int {
        let fm = FileManager.default
        var fixed = 0
        // Longest path first so children are handled before their parents get
        // renamed out from under them.
        for rel in relPaths.sorted(by: { $0.count > $1.count }) {
            var components: [String] = []
            for comp in rel.split(separator: "/", omittingEmptySubsequences: true) {
                components.append(String(comp))
            }
            // Rebuild the path deepest-denormalized-component first.
            for depth in stride(from: components.count, through: 1, by: -1) {
                let sub = components[0..<depth]
                var url = URL(fileURLWithPath: root)
                for c in sub { url.appendPathComponent(c) }
                let name = url.lastPathComponent
                if name.precomposedStringWithCanonicalMapping != name,
                   fm.fileExists(atPath: url.path),
                   renameToNFC(url) {
                    fixed += 1
                }
            }
        }
        if fixed > 0 {
            Logger.shared.warn("PathSanitizer: normalized \(fixed) offending name(s) to NFC")
        }
        return fixed
    }

    /// Parse the relative paths rclone reported as having invalid characters.
    /// Handles both the per-file form
    ///   `ERROR : Some/Dir/file.svg: Failed to copy: invalid characters in object name`
    /// and the directory form
    ///   `ERROR : Some/Dir: Failed to mkdir: invalid characters in object name`
    static func offendingPaths(fromRcloneOutput output: String) -> [String] {
        var paths = Set<String>()
        for rawLine in output.split(separator: "\n") {
            let line = stripANSI(String(rawLine))
            guard line.lowercased().contains("invalid characters in object name") else { continue }
            // Strip everything up to and including the "ERROR : " marker.
            guard let errRange = line.range(of: "ERROR : ") else { continue }
            let afterErr = String(line[errRange.upperBound...])
            // The path is the segment before ": Failed to " (copy | mkdir | ...).
            guard let failRange = afterErr.range(of: ": Failed to ") else { continue }
            let path = String(afterErr[..<failRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            if !path.isEmpty { paths.insert(path) }
        }
        return Array(paths)
    }

    /// Strip ANSI SGR color codes (ESC[…m) that rclone emits even to a pipe.
    private static func stripANSI(_ s: String) -> String {
        guard s.contains("\u{1B}") else { return s }
        var out = ""
        var it = s.makeIterator()
        while let ch = it.next() {
            if ch == "\u{1B}" {
                // Consume until the terminating letter of the escape sequence.
                while let c = it.next(), !(c.isLetter) { _ = c }
            } else {
                out.append(ch)
            }
        }
        return out
    }

    // MARK: - Private

    /// Rename an entry to the NFC form of its own name. Uses a temporary ASCII
    /// intermediate because APFS is normalization-*insensitive* for lookup, so a
    /// direct NFD→NFC rename can be treated as a no-op that leaves the old bytes
    /// in place.
    private static func renameToNFC(_ url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let nfcName = url.lastPathComponent.precomposedStringWithCanonicalMapping
        let nfcURL = dir.appendingPathComponent(nfcName)
        let tmpURL = dir.appendingPathComponent(".mrs-nfc-\(ProcessInfo.processInfo.globallyUniqueString)")
        do {
            try fm.moveItem(at: url, to: tmpURL)
            try fm.moveItem(at: tmpURL, to: nfcURL)
            return true
        } catch {
            // Best-effort rollback if we managed the first move but not the second.
            if fm.fileExists(atPath: tmpURL.path) {
                try? fm.moveItem(at: tmpURL, to: url)
            }
            Logger.shared.error("PathSanitizer: failed to normalize \(url.lastPathComponent): \(error)")
            return false
        }
    }
}
