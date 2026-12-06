import AppKit
import MarkhaBridge
import SwiftUI

/// The main window: clouds on the left, the chosen one (or adding one) on the right.
struct MainWindow: View {
    static let id = "main"
    @Environment(EngineStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Group {
            switch store.phase {
            case .running:
                NavigationSplitView {
                    SidebarView()
                        .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
                } detail: {
                    detail
                }
            case .starting:
                ProgressView().controlSize(.small)
            case .otherCopyRunning, .configUnreadable, .failed:
                BlockedView(phase: store.phase)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear(perform: selectFirstCloud)
        .onChange(of: store.clouds.map(\.id)) { selectFirstCloud() }
        // A menu bar app shows in the Dock and app switcher only while its window is open.
        .onAppear { NSApp.setActivationPolicy(.regular) }
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
        .alert(
            "Markha couldn't do that",
            isPresented: Binding(get: { store.actionError != nil }, set: { if !$0 { store.actionError = nil } }),
            presenting: store.actionError
        ) { _ in
            Button("OK") {}
        } message: { message in
            Text(message)
        }
    }

    /// The sidebar always shows which cloud the right side belongs to.
    private func selectFirstCloud() {
        if store.selection == nil, let first = store.clouds.first { store.selection = .cloud(first.id) }
    }

    @ViewBuilder private var detail: some View {
        switch store.selection {
        case .cloud(let id):
            if let cloud = store.cloud(id) {
                CloudDetailView(cloud: cloud).id(id)
            } else {
                AddCloudView()
            }
        case .addCloud:
            AddCloudView()
        case nil:
            if let first = store.clouds.first {
                CloudDetailView(cloud: first).id(first.id)
            } else {
                AddCloudView()
            }
        }
    }
}

/// Why Markha isn't syncing at all, and the way out.
struct BlockedView: View {
    let phase: EngineStore.Phase
    @Environment(EngineStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold))
            Text(message)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                switch phase {
                case .otherCopyRunning:
                    Button("Try again") { store.start() }.buttonStyle(.borderedProminent)
                case .configUnreadable:
                    Button("Show the settings file") { revealConfig() }
                default:
                    EmptyView()
                }
                Button("Quit Markha") { NSApp.terminate(nil) }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        switch phase {
        case .otherCopyRunning: "Another Markha is running"
        case .configUnreadable: "Markha can't read its settings file"
        default: "Markha couldn't start"
        }
    }

    private var message: String {
        switch phase {
        case .otherCopyRunning:
            "Only one Markha can sync at a time, or the two would undo each other's work. Quit the "
                + "other copy from its menu bar icon, then choose Try again."
        case .configUnreadable(let reason):
            "\(reason). Your clouds are listed in config.json; Markha left it untouched and kept a copy "
                + "from the last good start in config.backup.json."
        case .failed(let reason):
            reason
        default:
            ""
        }
    }

    private func revealConfig() {
        let folder = store.sandboxRoot.map { URL(filePath: $0).appending(path: "config") }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/markha")
        NSWorkspace.shared.activateFileViewerSelecting([folder.appending(path: "config.json")])
    }
}
