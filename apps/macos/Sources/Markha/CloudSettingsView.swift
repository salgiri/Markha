import AppKit
import MarkhaBridge
import SwiftUI

/// A cloud's settings, edited in place and saved together.
struct CloudSettingsView: View {
    let cloud: Cloud
    @Environment(EngineStore.self) private var store
    @State private var draft: CloudSettings
    @State private var newFolderName = ""
    @State private var newExcludedName = ""
    @State private var newPassword = ""
    @State private var passwordNote: String?
    @State private var changingPassword = false
    @State private var confirmRemove = false

    init(cloud: Cloud) {
        self.cloud = cloud
        _draft = State(initialValue: cloud.settings)
    }

    private static let intervals: [(String, Int64)] =
        [("15 minutes", 900), ("1 hour", 3600), ("6 hours", 21600), ("1 day", 86400)]
    private static let speeds: [(String, Int64)] =
        [("No limit", 0), ("1 MB/s", 1024), ("5 MB/s", 5120), ("10 MB/s", 10240)]

    var body: some View {
        form
            // A rename from the sidebar shows here too, unless this name was already being edited.
            .onChange(of: cloud.settings.name) { old, new in
                if draft.name == old { draft.name = new }
            }
    }

    private var form: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Folder on this Mac") {
                    HStack {
                        Text(Format.path(draft.localPath)).lineLimit(1).truncationMode(.middle)
                        Button("Change…", action: chooseFolder)
                    }
                }
            }
            Section("Sync") {
                Picker("Also sync every", selection: $draft.syncIntervalSeconds) {
                    ForEach(Self.options(Self.intervals, current: draft.syncIntervalSeconds), id: \.1) {
                        Text($0.0).tag($0.1)
                    }
                }
                Picker("Speed limit", selection: $draft.bandwidthKbps) {
                    ForEach(Self.options(Self.speeds, current: draft.bandwidthKbps), id: \.1) {
                        Text($0.0).tag($0.1)
                    }
                }
            }
            Section {
                EditableList(items: $draft.excludeFolders, newItem: $newFolderName, placeholder: "Folder name")
            } header: {
                Text("Folders left out")
            } footer: {
                Text("Top-level folders in this cloud that stay out of sync on both sides.")
            }
            Section {
                EditableList(items: $draft.excludeNames, newItem: $newExcludedName, placeholder: "File or folder name")
            } header: {
                Text("Names left out everywhere")
            } footer: {
                Text("Files and folders with these exact names are never synced, at any depth.")
            }
            if case .password(_, let label, _, _)? = provider?.signIn {
                Section("Account") {
                    HStack {
                        SecureField("New \(label.lowercased())", text: $newPassword)
                        Button(changingPassword ? "Checking…" : "Change", action: changePassword)
                            .disabled(newPassword.isEmpty || changingPassword)
                    }
                    if let passwordNote { Text(passwordNote).foregroundStyle(.secondary) }
                }
            }
            Section {
                Button("Remove from Markha…", role: .destructive) { confirmRemove = true }
            } footer: {
                Text("Markha stops syncing this cloud. Files on this Mac and in the cloud stay as they are.")
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            if draft != cloud.settings {
                HStack {
                    Spacer()
                    Button("Revert") { draft = cloud.settings }
                    Button("Save") { store.update(cloud.id, settings: draft) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s")
                }
                .padding(16)
                .background(.bar)
            }
        }
        .confirmationDialog("Remove \(cloud.name) from Markha?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { Task { await store.remove(cloud.id) } }
        } message: {
            Text("Files stay where they are. Adding the cloud again later starts with a full comparison.")
        }
    }

    private var provider: ProviderInfo? { providers().first { $0.id == cloud.provider } }

    /// The presets, plus the current value when it is not one of them.
    private static func options(_ presets: [(String, Int64)], current: Int64) -> [(String, Int64)] {
        presets.contains { $0.1 == current } ? presets : presets + [("\(current)", current)]
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(filePath: draft.localPath).deletingLastPathComponent()
        panel.prompt = "Use this folder"
        if panel.runModal() == .OK, let url = panel.url { draft.localPath = url.path }
    }

    private func changePassword() {
        changingPassword = true
        passwordNote = nil
        let password = newPassword
        Task {
            let failure = await store.changePassword(cloud.id, password: password)
            changingPassword = false
            if let failure {
                passwordNote = failure
            } else {
                newPassword = ""
                passwordNote = "Password changed."
            }
        }
    }
}

/// A short list of names with a field to add one and a button to remove each.
private struct EditableList: View {
    @Binding var items: [String]
    @Binding var newItem: String
    let placeholder: String

    var body: some View {
        ForEach(items, id: \.self) { item in
            HStack {
                Text(item)
                Spacer()
                Button("Remove", systemImage: "minus.circle") { items.removeAll { $0 == item } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Remove \(item)")
            }
        }
        HStack {
            TextField(placeholder, text: $newItem).onSubmit(add)
            Button("Add", action: add).disabled(newItem.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func add() {
        let name = newItem.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !items.contains(name) else { return }
        items.append(name)
        newItem = ""
    }
}
