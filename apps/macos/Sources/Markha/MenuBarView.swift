import AppKit
import MarkhaBridge
import SwiftUI

/// The menu bar popover: every cloud in one line each, and the way into the window.
struct MenuBarView: View {
    @Environment(EngineStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch store.phase {
            case .running where store.clouds.isEmpty:
                Text("No clouds yet").font(.headline)
                Button("Connect a cloud") {
                    store.selection = .addCloud
                    store.showMainWindow(nil)
                }
                .buttonStyle(.borderedProminent)
            case .running:
                ForEach(store.clouds, id: \.id) { cloud in
                    MenuCloudRow(cloud: cloud)
                }
            case .starting:
                Text("Starting")
            default:
                Text("Markha isn't syncing").font(.headline)
                Text("Open Markha to see why.").foregroundStyle(.secondary)
            }
            if let new = Updates.shared.newVersion {
                Divider()
                HStack {
                    Text("Markha \(new.version) is available")
                    Spacer()
                    Button("Download") { NSWorkspace.shared.open(new.page) }
                }
            }
            Divider()
            HStack {
                Button("Open Markha") { store.showMainWindow(nil) }
                Spacer()
                Button("Quit Markha") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 330)
    }
}

private struct MenuCloudRow: View {
    let cloud: Cloud
    @Environment(EngineStore.self) private var store

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: cloud.symbol)
                .foregroundStyle(cloud.tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(cloud.name).font(.headline)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text("\(cloud.headline). \(cloud.detail(now: context.date))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(2)
                }
                if cloud.isSyncing {
                    ProgressView(value: cloud.fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 4)
            Button("Sync now", systemImage: "arrow.clockwise") { store.syncNow(cloud.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(cloud.isSyncing || cloud.paused)
                .help("Sync now")
        }
        .contentShape(.rect)
        .onTapGesture { store.showMainWindow(cloud.id) }
    }
}
