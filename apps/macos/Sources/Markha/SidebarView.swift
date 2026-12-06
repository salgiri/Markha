import MarkhaBridge
import SwiftUI

/// The window's left side: every cloud, its state in colour and words, and the way to add one.
struct SidebarView: View {
    @Environment(EngineStore.self) private var store
    /// The cloud whose name is being edited in place.
    @State private var renaming: String?

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selection) {
            ForEach(store.clouds, id: \.id) { cloud in
                SidebarRow(cloud: cloud, renaming: $renaming)
                    .tag(Selection.cloud(cloud.id))
            }
        }
        // As in Finder: double-click (or Return) renames, and so does the context menu.
        .contextMenu(forSelectionType: Selection.self) { items in
            if let id = Self.single(items) {
                Button("Rename") { renaming = id }
            }
        } primaryAction: { items in
            if let id = Self.single(items) { renaming = id }
        }
        .onAppear {
            // Demo mode only: open on a cloud's name being edited, for screenshots.
            if store.demoPane == "rename", case .cloud(let id)? = store.selection { renaming = id }
        }
        .safeAreaInset(edge: .bottom) {
            Button("Add a cloud", systemImage: "plus") { store.selection = .addCloud }
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    private static func single(_ items: Set<Selection>) -> String? {
        guard items.count == 1, case .cloud(let id)? = items.first else { return nil }
        return id
    }
}

private struct SidebarRow: View {
    let cloud: Cloud
    @Binding var renaming: String?
    @Environment(EngineStore.self) private var store
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        // The symbol sits 8 pt in from the row's edge; its 20 pt frame adds 2 pt and the name's side
        // bearing 0.5 pt, so a spacing of 5.5 leaves the same visible 8 pt between symbol and name.
        HStack(spacing: 5.5) {
            Image(systemName: cloud.symbol)
                .foregroundStyle(cloud.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                if renaming == cloud.id {
                    nameField
                } else {
                    Text(cloud.name).lineLimit(1)
                }
                Text(cloud.headline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }

    private var nameField: some View {
        TextField("Name", text: $draft)
            .labelsHidden()
            .focused($focused)
            .onSubmit(commit)
            .onExitCommand { renaming = nil }
            .onChange(of: focused) { if !focused { commit() } }
            .onAppear {
                draft = cloud.name
                // The field has to be on screen before it can take focus.
                DispatchQueue.main.async { focused = true }
            }
    }

    /// Saves a changed, non-empty name; Escape or an unchanged name leaves it as it was.
    private func commit() {
        guard renaming == cloud.id else { return }
        renaming = nil
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != cloud.name else { return }
        var settings = cloud.settings
        settings.name = name
        store.update(cloud.id, settings: settings)
    }
}
