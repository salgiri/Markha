import SwiftUI

struct CloudDetailView: View {
    let cloud: ProfileVM
    @ObservedObject var app: AppModel
    @State private var tab = 0
    @State private var editingName = false
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool

    private var s: Theme.StatusInfo { Theme.status(cloud.status, progress: cloud.progress) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            actionCluster
            if cloud.status.isSyncing { liveProgress }
            statStrip
            Picker("", selection: $tab) {
                Text("Overview").tag(0)
                Text("Settings").tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()

            Divider()

            if tab == 0 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let detail = s.detail {
                            Label(detail, systemImage: s.symbol)
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("Everything is mirrored between this Mac and \(ProviderRegistry[cloud.provider].displayName).")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            } else {
                CloudSettingsView(cloudId: cloud.id, app: app)
                    .id(cloud.id)   // reload the form when the selected cloud changes
            }
        }
        .padding(24)
        .navigationTitle(cloud.name)
    }

    private var header: some View {
        HStack(spacing: 14) {
            ProviderIcon(id: cloud.provider, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                nameField
                Text(cloud.localPath).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            statusPill
        }
    }

    /// Click the name to rename this cloud inline (handy with several clouds from
    /// the same provider). Commits on Return or when focus leaves.
    @ViewBuilder private var nameField: some View {
        if editingName {
            TextField("Name", text: $draftName)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .focused($nameFocused)
                .onSubmit { commitName() }
                .onChange(of: nameFocused) { _, focused in if !focused { commitName() } }
                .frame(maxWidth: 320)
        } else {
            Text(cloud.name)
                .font(.title2.weight(.semibold))
                .contentShape(Rectangle())
                .onTapGesture {
                    draftName = cloud.name
                    editingName = true
                    DispatchQueue.main.async { nameFocused = true }
                }
                .help("Click to rename")
        }
    }

    private func commitName() {
        guard editingName else { return }
        editingName = false
        let trimmed = draftName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != cloud.name, var cfg = app.snapshotProfile(cloud.id) else { return }
        cfg.name = trimmed
        app.applyProfile(cfg)
    }

    /// Short status word for the pill (the running count lives in LiveProgress,
    /// so the pill stays compact).
    private var pillLabel: String {
        if cloud.paused { return "Paused" }
        if cloud.status.isSyncing { return "Syncing" }
        return s.label
    }

    private var statusPill: some View {
        let color = cloud.paused ? Color.secondary : s.color
        return HStack(spacing: 6) {
            Image(systemName: cloud.paused ? "pause.circle.fill" : s.symbol)
                .symbolEffect(.pulse, isActive: { if case .error = cloud.status { return true }; return false }())
            Text(pillLabel)
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .markhaGlass(Capsule(), interactive: true)
        .overlay(Capsule().strokeBorder(color.opacity(0.4), lineWidth: 1))
    }

    private var actionCluster: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { app.perform(cloud.id, .syncNow) } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.glassProminent).tint(Theme.brand(cloud.provider))
                .disabled(cloud.status.isSyncing)

                Button { app.perform(cloud.id, .togglePause) } label: {
                    Label(cloud.paused ? "Resume" : "Pause", systemImage: cloud.paused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.glass)

                Button { app.perform(cloud.id, .openFolder) } label: {
                    Label("Open", systemImage: "folder")
                }
                .buttonStyle(.glass)

                if case .needsResync = cloud.status {
                    Button { app.perform(cloud.id, .recover) } label: {
                        Label("Recover", systemImage: "arrow.clockwise.circle")
                    }
                    .buttonStyle(.glassProminent).tint(.orange)
                }
                if case .blocked = cloud.status {
                    Button { app.perform(cloud.id, .revealSkipped) } label: {
                        Label("View skipped", systemImage: "eye")
                    }.buttonStyle(.glass)
                    Button { app.perform(cloud.id, .retrySkipped) } label: {
                        Label("Retry", systemImage: "arrow.uturn.left")
                    }.buttonStyle(.glass)
                }
                Spacer()
            }
        }
    }

    private var liveProgress: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView().progressViewStyle(.linear)
            Text(cloud.progress ?? "Syncing…").font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
    }

    private var statStrip: some View {
        HStack(spacing: Theme.cardGap) {
            statTile("Last sync", value: cloud.lastSync.map { relative($0) } ?? "never")
            statTile("Next sync", value: cloud.nextSyncDate.map { relative($0) } ?? "—")
            statTile("Provider", value: ProviderRegistry[cloud.provider].displayName)
        }
    }

    private func statTile(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.medium)).monospacedDigit().lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
    }

    private func relative(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated
        return f.localizedString(for: d, relativeTo: Date())
    }
}
