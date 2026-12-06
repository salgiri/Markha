import AppKit
import MarkhaBridge
import SwiftUI

/// Adding a cloud, in the window's right side: no sheet, nothing to dismiss.
struct AddCloudView: View {
    @Environment(EngineStore.self) private var store
    @State private var model = AddCloudModel()

    var body: some View {
        Group {
            switch model.step {
            case .choose: choose
            case .signIn(let provider): signIn(provider)
            case .folder(let provider, let remote): folder(provider, remote: remote)
            }
        }
        .navigationTitle("Add a cloud")
    }

    // MARK: Choose

    private var choose: some View {
        Form {
            Section {
                ForEach(providers(), id: \.id) { provider in
                    Button { model.choose(provider) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.name)
                                Text(provider.signIn == .browser ? "Sign in through your browser" : "Email and app password")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text(store.clouds.isEmpty ? "Connect your first cloud" : "Which service?")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
            } footer: {
                Text("Markha keeps a folder on this Mac and your cloud the same, in both directions.")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Sign in

    private func signIn(_ provider: ProviderInfo) -> some View {
        Form {
            if case .password(let userLabel, let passwordLabel, let hint, let helpUrl) = provider.signIn {
                Section {
                    Text(hint).fixedSize(horizontal: false, vertical: true)
                    if let url = URL(string: helpUrl) {
                        Link("Open \(provider.name) app passwords", destination: url)
                    }
                } header: {
                    Text("Sign in to \(provider.name)")
                }
                Section {
                    TextField("Name in Markha", text: $model.name)
                    TextField(userLabel, text: $model.user).textContentType(.username)
                    SecureField(passwordLabel, text: $model.password).onSubmit { connect(provider) }
                }
            } else {
                Section {
                    TextField("Name in Markha", text: $model.name)
                } header: {
                    Text("Sign in to \(provider.name)")
                } footer: {
                    Text("Markha opens \(provider.name) in your browser. Sign in there and allow access; "
                        + "Markha never sees your password.")
                }
                if model.working != nil, let link = model.signInLink {
                    Section {
                        Link("The browser didn't open? Open the sign-in page", destination: link)
                    }
                }
            }
            failureSection
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            bottomBar {
                if model.working != nil, provider.signIn == .browser {
                    Button("Cancel") { model.cancelSignIn(store) }
                } else {
                    Button("Back") { model.back(store) }
                }
            } primary: {
                Button(provider.signIn == .browser ? "Sign in with \(provider.name)" : "Connect") { connect(provider) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.working != nil || !ready(provider))
            }
        }
    }

    private func ready(_ provider: ProviderInfo) -> Bool {
        guard case .password = provider.signIn else { return true }
        return !model.user.trimmingCharacters(in: .whitespaces).isEmpty && !model.password.isEmpty
    }

    private func connect(_ provider: ProviderInfo) {
        guard model.working == nil, ready(provider) else { return }
        Task {
            if provider.signIn == .browser {
                await model.connectInBrowser(provider, store)
            } else {
                await model.connectWithPassword(provider, store)
            }
        }
    }

    // MARK: Folder

    private func folder(_ provider: ProviderInfo, remote: String) -> some View {
        Form {
            Section {
                LabeledContent("Folder on this Mac") {
                    HStack {
                        Text(Format.path(model.folder)).lineLimit(1).truncationMode(.middle)
                        Button("Choose…", action: chooseFolder)
                    }
                }
            } header: {
                Text("Signed in to \(provider.name). Where should its files live?")
            } footer: {
                Text("Markha creates the folder if it isn't there. If it already holds files, they're merged "
                    + "with the cloud: nothing is deleted, and where both sides have the same file the newer "
                    + "copy wins.")
            }
            failureSection
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            bottomBar {
                Button("Back") { model.back(store) }
            } primary: {
                Button("Start syncing") {
                    if let id = model.finish(provider, remote: remote, store) { store.selection = .cloud(id) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.prompt = "Use this folder"
        if panel.runModal() == .OK, let url = panel.url { model.folder = url.path }
    }

    // MARK: Parts

    @ViewBuilder private var failureSection: some View {
        if let failure = model.failure {
            Section {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func bottomBar(
        @ViewBuilder secondary: () -> some View,
        @ViewBuilder primary: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            secondary()
            Spacer()
            if let working = model.working {
                ProgressView().controlSize(.small)
                Text(working).foregroundStyle(.secondary)
            }
            primary()
        }
        .padding(16)
        .background(.bar)
    }
}
