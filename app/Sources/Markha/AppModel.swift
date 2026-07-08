import SwiftUI

/// Bridge between the AppKit `ProfileRunner`s (source of truth) and the SwiftUI
/// window. `AppDelegate` injects the closures and calls `reload()` whenever a
/// runner reports a change. All access happens on the main thread (AppKit
/// callbacks + SwiftUI), so this deliberately isn't `@MainActor` to avoid actor
/// friction with the non-isolated `AppDelegate`.
final class AppModel: ObservableObject {
    @Published var clouds: [ProfileVM] = []
    @Published var selection: String?          // cloud id, nil = overview/empty
    @Published var showingAddCloud = false

    // Injected by AppDelegate:
    var profilesProvider: () -> [ProfileVM] = { [] }
    var perform: (String, ProfileAction) -> Void = { _, _ in }
    var applyProfile: (Config) -> Void = { _ in }
    var snapshotProfile: (String) -> Config? = { _ in nil }
    var addCloud: (Config) -> Void = { _ in }
    var removeCloud: (_ id: String, _ deleteLocal: Bool) -> Void = { _, _ in }

    func reload() {
        clouds = profilesProvider()
        // Keep a valid selection.
        if let sel = selection, !clouds.contains(where: { $0.id == sel }) { selection = nil }
        if selection == nil, clouds.count == 1 { selection = clouds.first?.id }
    }

    var selectedCloud: ProfileVM? {
        guard let sel = selection else { return nil }
        return clouds.first { $0.id == sel }
    }
}
