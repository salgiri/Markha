import Foundation
import Darwin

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
///
/// Two Darwin traps make the obvious implementation silently do nothing, and
/// both are avoided here:
///
/// 1. `String` equality is defined on Unicode *canonical equivalence*, so
///    `nfd == nfc` is `true`. Detection must compare unicode scalars.
/// 2. Foundation converts Swift strings to the file-system representation in
///    DECOMPOSED form. `FileManager.moveItem(at:to:)` therefore writes an NFD
///    name no matter what you hand it, and reports success. Renaming must go
///    through `rename(2)` with explicit UTF-8 bytes.
enum PathSanitizer {

    /// True when `name` is stored decomposed, i.e. rewriting it as NFC would
    /// actually change the bytes on disk.
    static func isDecomposed(_ name: String) -> Bool {
        !name.precomposedStringWithCanonicalMapping.unicodeScalars
            .elementsEqual(name.unicodeScalars)
    }

    /// True when any component of a `/`-separated relative path is decomposed —
    /// a file with a perfectly fine name still fails to upload if one of its
    /// parent folders is NFD.
    static func pathHasDecomposedComponent(_ relPath: String) -> Bool {
        relPath.split(separator: "/").contains { isDecomposed(String($0)) }
    }

    // MARK: - Enumeration (raw, byte-accurate)

    /// One on-disk entry, with the name exactly as the filesystem stores it.
    struct Entry {
        let path: String      // absolute
        let name: String      // last component, raw bytes
        let isDirectory: Bool
    }

    /// List one directory through `readdir`. Foundation's directory APIs are
    /// avoided here for the same reason as the rename: they round-trip names
    /// through a normalizing conversion, which is precisely the property under
    /// test.
    static func rawContents(of dir: String) -> [Entry] {
        guard let dp = opendir(dir) else { return [] }
        defer { closedir(dp) }
        var out: [Entry] = []
        while let e = readdir(dp) {
            var ent = e.pointee
            let name = withUnsafePointer(to: &ent.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            if name.hasPrefix(".mrs-nfc-") { continue }   // our own rename scratch
            out.append(Entry(path: dir + "/" + name, name: name,
                             isDirectory: ent.d_type == UInt8(DT_DIR)))
        }
        return out
    }

    /// Every decomposed entry under `root`, deepest path first. Symlinks are
    /// listed but never descended into.
    static func decomposedEntries(root: String) -> [Entry] {
        var found: [Entry] = []
        var stack = [root]
        while let dir = stack.popLast() {
            for entry in rawContents(of: dir) {
                if isDecomposed(entry.name) { found.append(entry) }
                if entry.isDirectory { stack.append(entry.path) }
            }
        }
        // Deepest first: renaming a parent invalidates the child paths.
        found.sort { $0.path.count > $1.path.count }
        return found
    }

    // MARK: - Normalization

    /// Walk the whole local tree once and rename every decomposed name to its
    /// NFC form. Returns the number of entries actually renamed — verified by
    /// re-reading the directory, not by trusting the syscall's return value.
    @discardableResult
    static func normalizeTree(root: String) -> Int {
        let targets = decomposedEntries(root: root)
        guard !targets.isEmpty else { return 0 }
        var fixed = 0
        for entry in targets where renameToNFC(entry) { fixed += 1 }
        if fixed > 0 {
            Logger.shared.warn("PathSanitizer: normalized \(fixed) NFD name(s) to NFC")
        }
        if fixed < targets.count {
            let stuck = targets.count - fixed
            Logger.shared.error("PathSanitizer: \(stuck) name(s) could NOT be normalized: " +
                                targets.filter { isDecomposed(($0.path as NSString).lastPathComponent) }
                                       .prefix(5).map { $0.path }.joined(separator: ", "))
        }
        return fixed
    }

    /// Targeted variant: normalize just the paths rclone complained about —
    /// including their *parent folders*, since one NFD folder makes every file
    /// under it unsyncable. `relPaths` are slash-separated paths relative to
    /// `root` (as rclone logs them). Returns the number of entries renamed.
    @discardableResult
    static func normalize(relPaths: [String], root: String) -> Int {
        var fixed = 0
        // Longest path first so children are handled before their parents get
        // renamed out from under them.
        for rel in relPaths.sorted(by: { $0.count > $1.count }) {
            let components = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            // Deepest component first, for the same reason.
            for depth in stride(from: components.count, through: 1, by: -1) {
                let sub = Array(components[0..<depth])
                guard let entry = resolveOnDisk(components: sub, root: root) else { continue }
                if isDecomposed(entry.name), renameToNFC(entry) { fixed += 1 }
            }
        }
        if fixed > 0 {
            Logger.shared.warn("PathSanitizer: normalized \(fixed) offending name(s) to NFC")
        }
        return fixed
    }

    /// Walk `components` down from `root`, replacing each with the *actual* name
    /// stored on disk. rclone may report a path in a different normalization
    /// than the filesystem holds, and APFS lookup is normalization-insensitive,
    /// so building a URL from rclone's spelling would hand back rclone's bytes.
    private static func resolveOnDisk(components: [String], root: String) -> Entry? {
        var dir = root
        var last: Entry?
        for comp in components {
            // `==` on String is canonical equivalence, which is exactly the
            // match we want: same name, possibly different normalization.
            guard let hit = rawContents(of: dir).first(where: { $0.name == comp }) else { return nil }
            last = hit
            dir = hit.path
        }
        return last
    }

    // MARK: - Private

    /// Rename an entry to the NFC form of its own name, and verify it landed.
    ///
    /// Uses `rename(2)` with explicit UTF-8 bytes: passing a Swift string to
    /// FileManager/URL re-decomposes it, so the "renamed" file keeps exactly the
    /// NFD name we were trying to remove — reported as success, forever.
    /// A temporary ASCII intermediate is still required because APFS lookup is
    /// normalization-*insensitive*, so a direct NFD→NFC rename resolves to the
    /// same directory entry and is a no-op.
    @discardableResult
    private static func renameToNFC(_ entry: Entry) -> Bool {
        let dir = (entry.path as NSString).deletingLastPathComponent
        let nfcName = entry.name.precomposedStringWithCanonicalMapping
        guard nfcName != "" else { return false }
        let tmpName = ".mrs-nfc-\(ProcessInfo.processInfo.globallyUniqueString)"

        guard posixRename(dir: dir, from: entry.name, to: tmpName) else {
            Logger.shared.error("PathSanitizer: cannot stage \(entry.path): \(String(cString: strerror(errno)))")
            return false
        }
        guard posixRename(dir: dir, from: tmpName, to: nfcName) else {
            Logger.shared.error("PathSanitizer: cannot finish \(entry.path): \(String(cString: strerror(errno)))")
            _ = posixRename(dir: dir, from: tmpName, to: entry.name)   // roll back
            return false
        }
        // Verify against the filesystem: this whole class of bug was a rename
        // that reported success while leaving the old bytes in place.
        let landed = rawContents(of: dir).contains { !isDecomposed($0.name) && $0.name == nfcName }
        if !landed {
            Logger.shared.error("PathSanitizer: rename of \(entry.path) did not take effect on disk")
        }
        return landed
    }

    /// `rename(2)` on raw UTF-8 paths — no Foundation conversion in the way.
    private static func posixRename(dir: String, from: String, to: String) -> Bool {
        (dir + "/" + from).withCString { src in
            (dir + "/" + to).withCString { dst in
                rename(src, dst) == 0
            }
        }
    }

    /// Names that cloud backends commonly reject even though they are perfectly
    /// legal on macOS. Used only to NAME suspects to the user when the provider
    /// rejects a name it did not identify — never to exclude a file on a guess.
    static func suspiciousEntries(root: String) -> [Entry] {
        var found: [Entry] = []
        var stack = [root]
        while let dir = stack.popLast() {
            for entry in rawContents(of: dir) {
                if isSuspiciousName(entry.name) { found.append(entry) }
                if entry.isDirectory { stack.append(entry.path) }
            }
        }
        return found
    }

    /// Deliberately narrow: only shapes that are invalid more or less everywhere.
    ///
    /// The tempting Windows-style rules (trailing dot or space, leading space,
    /// `\\ : * ? " < > |`) were measured against the live Mail.ru backend and it
    /// accepts every one of them — flagging those would have pointed the user at
    /// nine perfectly healthy files. Decomposition, the one rejection that IS
    /// reproducible, is handled separately and is not repeated here.
    static func isSuspiciousName(_ name: String) -> Bool {
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return true }
        if name.utf8.count > 255 { return true }
        return false
    }

    /// Why one name is suspect, for the message the user reads.
    static func suspicionReason(_ name: String) -> String {
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "The name contains an invisible control character."
        }
        return "The name is longer than 255 bytes, which most storage backends refuse."
    }

    // MARK: - rclone output parsing

    /// One per-file failure rclone reported, with the message verbatim.
    struct Failure: Equatable {
        /// Path relative to the sync root, as rclone logs it.
        let path: String
        /// e.g. "Failed to copy: invalid characters in object name".
        let message: String
    }

    /// Parse every attributable per-object error out of an rclone run.
    ///
    /// Three shapes appear in practice and all three are handled:
    ///   `ERROR : Dir/file.svg: Failed to copy: invalid characters in object name`
    ///   `ERROR : Dir: Failed to mkdir: invalid characters in object name`
    ///   `ERROR : Dir/sub: error reading destination directory: file error 400 ()`
    /// Unattributable lines ("Bisync critical error: …") carry no path and are
    /// skipped. First message per path wins; order of first appearance is kept.
    static func failures(fromRcloneOutput output: String) -> [Failure] {
        // Longest marker first: a line matching several must be split at the
        // one that actually terminates the path.
        let markers = [": Failed to ", ": error reading source directory: ",
                       ": error reading destination directory: "]
        var seen = Set<String>()
        var out: [Failure] = []
        for rawLine in output.split(separator: "\n") {
            let line = stripANSI(String(rawLine))
            guard let errRange = line.range(of: "ERROR : ") else { continue }
            let afterErr = String(line[errRange.upperBound...])
            // Pick the EARLIEST marker: the path is whatever precedes it.
            var best: Range<String.Index>?
            for m in markers {
                if let r = afterErr.range(of: m), best == nil || r.lowerBound < best!.lowerBound {
                    best = r
                }
            }
            guard let markerRange = best else { continue }
            let path = String(afterErr[..<markerRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty, !seen.contains(path) else { continue }
            seen.insert(path)
            let message = String(afterErr[markerRange.lowerBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
            out.append(Failure(path: path, message: Logger.redact(message)))
        }
        return out
    }

    /// The subset of `failures` the cloud rejected on name grounds.
    static func offendingPaths(fromRcloneOutput output: String) -> [String] {
        failures(fromRcloneOutput: output)
            .filter { $0.message.lowercased().contains("invalid characters in object name") }
            .map { $0.path }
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
}
