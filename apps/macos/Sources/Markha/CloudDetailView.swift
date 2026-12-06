import AppKit
import MarkhaBridge
import SwiftUI

/// One cloud: how it is doing, what it holds out, and its settings.
struct CloudDetailView: View {
    let cloud: Cloud
    @Environment(EngineStore.self) private var store
    @State private var pane: Pane

    init(cloud: Cloud) {
        self.cloud = cloud
        let demo = EngineStore.shared.demoPane
        _pane = State(initialValue: demo == "skipped" ? .skipped : demo == "settings" ? .settings : .status)
    }

    enum Pane: Hashable { case status, skipped, settings }

    var body: some View {
        Group {
            switch pane {
            case .status: StatusPane(cloud: cloud, showSkipped: { pane = .skipped })
            case .skipped: SkippedFilesView(cloud: cloud)
            case .settings: CloudSettingsView(cloud: cloud)
            }
        }
        .navigationTitle(cloud.name)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $pane) {
                    Text("Status").tag(Pane.status)
                    // Short, so a count still leaves room for Pause and Sync at the default width.
                    Text(cloud.skipped.isEmpty ? "Skipped" : "Skipped (\(cloud.skipped.count))")
                        .tag(Pane.skipped)
                    Text("Settings").tag(Pane.settings)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem(placement: .primaryAction) {
                if cloud.paused {
                    Button("Resume", systemImage: "play") { store.resume(cloud.id) }
                } else {
                    Menu {
                        Button("For 1 hour") { store.pause(cloud.id, until: .now.addingTimeInterval(3600)) }
                        Button("Until tomorrow") { store.pause(cloud.id, until: Self.tomorrowMorning) }
                        Button("Until I resume") { store.pause(cloud.id, until: nil) }
                    } label: {
                        Image(nsImage: PauseMenuFace.image).accessibilityLabel("Pause")
                    }
                    .menuIndicator(.hidden)
                    .help("Pause")
                }
            }
            // Pause opens a menu and Sync acts at once: two separate buttons, not one group.
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button("Sync now", systemImage: "arrow.clockwise") { store.syncNow(cloud.id) }
                    .disabled(cloud.isSyncing || cloud.paused)
            }
        }
    }

    private static var tomorrowMorning: Date {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: .now) ?? .now
        return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }
}

/// The Pause menu's face as one image: the pause symbol in the middle, the arrow that says "this
/// opens a menu" at the right edge. The toolbar shows only a menu's image, and its own arrow would
/// push the symbol off centre.
@MainActor
private enum PauseMenuFace {
    static let image: NSImage = {
        let pause = symbol("pause", NSImage.SymbolConfiguration(pointSize: 15, weight: .regular))
        let arrow = symbol("chevron.down", NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        let size = NSSize(width: 40, height: max(pause.size.height, arrow.size.height))
        let image = NSImage(size: size, flipped: false) { rect in
            pause.draw(in: NSRect(origin: NSPoint(x: (rect.width - pause.size.width) / 2,
                                                  y: (rect.height - pause.size.height) / 2), size: pause.size))
            arrow.draw(in: NSRect(origin: NSPoint(x: rect.width - arrow.size.width,
                                                  y: (rect.height - arrow.size.height) / 2), size: arrow.size))
            return true
        }
        image.isTemplate = true
        return image
    }()

    private static func symbol(_ name: String, _ config: NSImage.SymbolConfiguration) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
    }
}

private struct StatusPane: View {
    let cloud: Cloud
    let showSkipped: () -> Void
    @Environment(EngineStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                state
                places
                changes
            }
            .padding(28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var state: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(cloud.headline)
            } icon: {
                Image(systemName: cloud.symbol).foregroundStyle(cloud.tint)
            }
            .font(.title2.weight(.semibold))
            .foregroundStyle(cloud.needsAttention ? cloud.tint : .primary)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(cloud.detail(now: context.date))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if cloud.isSyncing {
                ProgressView(value: cloud.fraction).padding(.top, 4)
                ForEach(cloud.progress?.currentFiles.prefix(3) ?? [], id: \.self) { file in
                    Text(file)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            action.padding(.top, 6)
        }
    }

    @ViewBuilder private var action: some View {
        switch cloud.state {
        case .error:
            Button("Try again now") { store.syncNow(cloud.id) }.buttonStyle(.borderedProminent)
        case .needsRecheck:
            Button("Compare everything now") { store.recheck(cloud.id) }.buttonStyle(.borderedProminent)
        case .filesSkipped:
            Button("See the files held out", action: showSkipped)
        default:
            EmptyView()
        }
    }

    private var places: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("On this Mac").foregroundStyle(.secondary)
                HStack {
                    Text(Format.path(cloud.settings.localPath)).lineLimit(1).truncationMode(.middle)
                    Button("Show in Finder") {
                        NSWorkspace.shared.open(URL(filePath: cloud.settings.localPath))
                    }
                    .buttonStyle(.link)
                }
            }
            GridRow {
                Text("In the cloud").foregroundStyle(.secondary)
                Text(cloud.cloudPlace).lineLimit(1).truncationMode(.middle)
            }
            GridRow {
                Text("Syncs").foregroundStyle(.secondary)
                Text("When files change on this Mac, and every \(Format.every(cloud.settings.syncIntervalSeconds))")
                    .help("Changes in the cloud arrive with these regular syncs")
            }
        }
    }

    @ViewBuilder private var changes: some View {
        if let list = store.lastChanges[cloud.id] {
            VStack(alignment: .leading, spacing: 8) {
                Text("Last sync").font(.headline)
                if list.isEmpty {
                    Text("Nothing needed copying.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(list.prefix(100).enumerated()), id: \.offset) { _, change in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(change.actionWords)
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            Text(change.path).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if list.count > 100 {
                        Text("and \(list.count - 100) more").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
