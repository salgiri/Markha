import Foundation

/// Locates bundled resources without ever touching SwiftPM's generated
/// `Bundle.module`.
///
/// That accessor is a landmine in a shipped .app. It probes
/// `Bundle.main.bundleURL/Markha_Markha.bundle` — which is NOT where
/// `scripts/build.sh` puts the bundle (it goes in `Contents/Resources/`) — and
/// then falls back to an absolute path baked in at compile time:
///
///     /Users/<builder>/Documents/Projects/Markha/app/.build/.../Markha_Markha.bundle
///
/// For a launchd-started app that path lives under a TCC-protected folder, so
/// the `open()` behind `Bundle(path:)` **blocks the calling thread indefinitely**
/// instead of failing. The menu-bar icon is fetched on the main thread during
/// every menu rebuild, so the whole app wedges: no syncs, no file-watcher
/// events, no log output. (And if TCC denies rather than stalls, the accessor
/// calls `fatalError`, which KeepAlive turns into a respawn loop.)
///
/// Everything here stays inside the running bundle, and every lookup is
/// memoized so a miss cannot be retried on every menu rebuild.
enum AppResources {
    private static let lock = NSLock()
    private static var cache: [String: URL?] = [:]

    /// Bundles to search, in order, covering both the assembled .app and a
    /// plain `swift run` during development.
    private static let searchBundles: [Bundle] = {
        var out: [Bundle] = []
        let name = "Markha_Markha.bundle"
        // 1. Contents/Resources/Markha_Markha.bundle — where build.sh puts it.
        if let res = Bundle.main.resourceURL,
           let b = Bundle(url: res.appendingPathComponent(name)) { out.append(b) }
        // 2. Next to the executable — the layout `swift run` produces.
        if let b = Bundle(url: Bundle.main.bundleURL.appendingPathComponent(name)) { out.append(b) }
        // 3. The main bundle itself, for loose resources.
        out.append(Bundle.main)
        return out
    }()

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        let key = "\(name).\(ext)"
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()

        var found: URL?
        for bundle in searchBundles {
            if let u = bundle.url(forResource: name, withExtension: ext) { found = u; break }
        }
        lock.lock()
        cache[key] = found
        lock.unlock()
        return found
    }
}
