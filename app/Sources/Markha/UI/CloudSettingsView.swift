import SwiftUI

/// Per-cloud settings, embedded in the detail pane. Loads the full `Config`
/// snapshot, edits a local copy, and applies via `AppModel.applyProfile` on Save
/// (so exclude changes trigger exactly one re-baseline, not one per keystroke).
struct CloudSettingsView: View {
    let cloudId: String
    @ObservedObject var app: AppModel

    @State private var cfg: Config?
    @State private var foldersText = ""
    @State private var namesText = ""
    @State private var bwlimit = ""
    @State private var confirmRemove = false
    @State private var saved = false

    private let intervals: [(String, Int)] = [
        ("15 min", 900), ("30 min", 1800), ("1 hour", 3600),
        ("3 hours", 10800), ("6 hours", 21600), ("12 hours", 43200),
    ]

    var body: some View {
        Form {
            if cfg != nil {
                Section("Sync") {
                    Picker("Automatic sync", selection: intervalBinding) {
                        ForEach(intervals, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    HStack {
                        Text("Bandwidth limit")
                        Spacer()
                        TextField("0", text: $bwlimit).frame(width: 70).multilineTextAlignment(.trailing)
                        Text("KB/s (0 = ∞)").foregroundStyle(.secondary)
                    }
                }
                Section("Exclude") {
                    LabeledContent("Top-level folders") {
                        TextEditor(text: $foldersText).frame(height: 54).font(.system(.callout, design: .monospaced))
                    }
                    LabeledContent("Names (any depth)") {
                        TextEditor(text: $namesText).frame(height: 54).font(.system(.callout, design: .monospaced))
                    }
                }
                Section {
                    HStack {
                        Button("Save changes") { save() }.buttonStyle(.borderedProminent)
                        if saved { Label("Saved", systemImage: "checkmark").foregroundStyle(.green).font(.caption).transition(.opacity) }
                        Spacer()
                    }
                }
                Section {
                    Button("Remove Cloud…", role: .destructive) { confirmRemove = true }
                } footer: {
                    Text("Stops syncing this cloud. Local and cloud files are left untouched.")
                }
            } else {
                ProgressView()
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .confirmationDialog("Remove this cloud?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Cloud", role: .destructive) { app.removeCloud(cloudId, false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Markha will stop syncing it. Your files stay where they are.")
        }
    }

    private var intervalBinding: Binding<Int> {
        Binding(get: { cfg?.syncIntervalSeconds ?? 21600 },
                set: { cfg?.syncIntervalSeconds = $0 })
    }

    private func load() {
        guard let c = app.snapshotProfile(cloudId) else { return }
        cfg = c
        foldersText = c.excludeFolders.joined(separator: "\n")
        namesText = c.excludeNames.joined(separator: "\n")
        bwlimit = String(c.bwlimitKBps)
    }

    private func save() {
        guard let edited = cfg else { return }
        // Start from the CURRENT profile, not the snapshot taken when this view
        // appeared: applyProfile assigns the whole struct, so writing back a
        // stale copy silently reverts anything that changed meanwhile — a pause
        // the user just toggled, a timed-pause deadline, the last-sync stamp.
        guard var c = app.snapshotProfile(cloudId) else { return }
        c.syncIntervalSeconds = edited.syncIntervalSeconds
        c.excludeFolders = lines(foldersText)
        c.excludeNames = lines(namesText)
        c.bwlimitKBps = max(0, Int(bwlimit) ?? 0)
        app.applyProfile(c)
        withAnimation { saved = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation { saved = false } }
    }

    private func lines(_ s: String) -> [String] {
        s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
