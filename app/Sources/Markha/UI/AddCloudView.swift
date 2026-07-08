import SwiftUI
import AppKit

/// The Add-Cloud flow, rendered as a panel that slides up inside the sidebar
/// (not a modal). Steps: pick a service → authenticate (password for Mail.ru,
/// browser OAuth for the rest) → confirm. Narrow-width friendly.
struct AddCloudView: View {
    @ObservedObject var app: AppModel
    @StateObject private var model = AddCloudModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch model.step {
                case .picker:          pickerStep
                case .auth(let id):    authStep(id)
                case .confirm(let id): confirmStep(id)
                }
            }
            .transition(.opacity)
        }
        .animation(.smooth(duration: 0.25), value: model.step)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)          // covers the cloud list behind it
        .onAppear {
            model.configure(existingRemoteIds: Set(app.clouds.map { $0.id }))
            model.onFinished = { cfg in app.addCloud(cfg) }
            model.onClose = { withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { app.showingAddCloud = false } }
        }
        .onDisappear { model.cancel() }        // clean up a half-created remote if closed mid-flow
    }

    // MARK: - Step 1: pick a service (vertical list, fits the narrow sidebar)

    private var pickerStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a cloud").font(.headline)
            Text("Choose a service").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 7) {
                    ForEach(ProviderRegistry.all) { p in
                        Button { model.pick(p.id) } label: { providerRow(p) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
    }

    private func providerRow(_ p: Provider) -> some View {
        HStack(spacing: 10) {
            ProviderIcon(id: p.id, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(p.displayName).font(.callout.weight(.medium)).foregroundStyle(.primary)
                Text(p.authHint == "password" ? "sign in" : "browser")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(9)
        .frame(maxWidth: .infinity)
        .background(p.brandColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(p.brandColor.opacity(0.4), lineWidth: 1))
        .contentShape(Rectangle())
    }

    // MARK: - Step 2: authenticate

    @ViewBuilder private func authStep(_ id: ProviderID) -> some View {
        let p = ProviderRegistry[id]
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Button { model.back() } label: { Image(systemName: "chevron.left") }.buttonStyle(.borderless)
                    ProviderIcon(id: id, size: 30)
                    Text(p.displayName).font(.headline)
                    Spacer()
                }

                if p.authKind == .password {
                    field("Email", text: $model.email, secure: false, placeholder: "you@\(p.backend).ru")
                    field(p.passwordLabel ?? "Password", text: $model.appPassword, secure: true, placeholder: "app password")
                    if let help = p.helpURL {
                        Link("Where's my app password?", destination: help).font(.caption)
                    }
                    folderRow
                    phaseView
                    Button("Connect") { model.connectPassword() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .frame(maxWidth: .infinity).tint(p.brandColor)
                        .disabled(isWorking)
                } else {
                    Text("Sign in to \(p.displayName) in your browser. Markha never sees your password.")
                        .font(.callout).foregroundStyle(.secondary)
                    folderRow
                    phaseView
                    Button {
                        model.signInOAuth()
                    } label: {
                        Label("Sign in with browser", systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(p.brandColor)
                    .disabled(isWorking)
                }
            }
            .padding(12)
        }
    }

    // MARK: - Step 3: confirm

    @ViewBuilder private func confirmStep(_ id: ProviderID) -> some View {
        let p = ProviderRegistry[id]
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ProviderIcon(id: id, size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.displayName).font(.headline)
                        Label("Signed in", systemImage: "checkmark.circle.fill").font(.caption2).foregroundStyle(.green)
                    }
                    Spacer()
                }
                field("Name", text: $model.displayName, secure: false, placeholder: p.displayName)
                folderRow
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sync every").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $model.syncIntervalSeconds) {
                        Text("15 min").tag(900); Text("30 min").tag(1800)
                        Text("1 hour").tag(3600); Text("6 hours").tag(21600); Text("12 hours").tag(43200)
                    }.labelsHidden()
                }
                Button("Add Cloud") { model.finish() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .frame(maxWidth: .infinity).tint(p.brandColor)
            }
            .padding(12)
        }
    }

    // MARK: - Shared

    private var isWorking: Bool { if case .working = model.phase { return true }; return false }

    private func field(_ label: String, text: Binding<String>, secure: Bool, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Group {
                if secure { SecureField(placeholder, text: text) }
                else { TextField(placeholder, text: text) }
            }
            .textFieldStyle(.roundedBorder)
        }
    }

    private var folderRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Local folder").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("~/Clouds/…", text: $model.localPath).textFieldStyle(.roundedBorder)
                Button("…") { chooseFolder() }
            }
        }
    }

    @ViewBuilder private var phaseView: some View {
        switch model.phase {
        case .editing: EmptyView()
        case .working(let msg):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(msg).font(.caption).foregroundStyle(.secondary)
            }
            if let url = model.authURL {
                Button("Reopen browser") { NSWorkspace.shared.open(URL(string: url)!) }
                    .font(.caption).buttonStyle(.link)
            }
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.red)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { model.localPath = url.path }
    }
}
