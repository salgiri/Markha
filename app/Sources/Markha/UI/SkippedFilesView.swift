import SwiftUI

/// The list behind "N skipped": every file that did not make it to the cloud,
/// what stopped it, and what to do about it. Shown in a popover from the cloud
/// detail view.
struct SkippedFilesView: View {
    let cloud: ProfileVM
    @ObservedObject var app: AppModel

    private var files: [SkippedFile] {
        // Held-out files first (they need a decision), then this run's failures;
        // newest first inside each group.
        cloud.skipped.sorted {
            $0.excluded == $1.excluded ? $0.lastSeenEpoch > $1.lastSeenEpoch : $0.excluded
        }
    }
    private var missingCount: Int {
        cloud.skipped.filter { !$0.existsLocally(root: cloud.localPath) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if files.isEmpty { emptyState } else { list }
            Divider()
            footer
        }
        .frame(width: 480)
        .frame(maxHeight: 460)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(files.isEmpty
                 ? "Nothing is being skipped"
                 : "\(files.count) file\(files.count == 1 ? "" : "s") not synced")
                .font(.headline)
            Text("Everything else in \(cloud.name) is up to date.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private var emptyState: some View {
        Label("All files are syncing normally.", systemImage: "checkmark.circle.fill")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(files) { file in
                    SkippedFileRow(file: file, root: cloud.localPath) { action in
                        app.perform(cloud.id, action)
                    }
                    if file.id != files.last?.id { Divider().padding(.leading, 44) }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if missingCount > 0 {
                Button {
                    app.perform(cloud.id, .forgetMissingSkipped)
                } label: {
                    Label("Clear \(missingCount) missing", systemImage: "trash")
                }
                .help("These files are no longer on this Mac — remove them from the list.")
            }
            Spacer()
            Button {
                app.perform(cloud.id, .retrySkipped(nil))
            } label: {
                Label("Retry all", systemImage: "arrow.uturn.left")
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.brand(cloud.provider))
            .disabled(files.isEmpty)
        }
        .padding(12)
    }
}

/// One skipped file: what it is, where it lives, why it stalled, what to do.
private struct SkippedFileRow: View {
    let file: SkippedFile
    let root: String
    let perform: (ProfileAction) -> Void

    private var missing: Bool { !file.existsLocally(root: root) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: missing ? "questionmark.folder" : file.reason.symbol)
                .font(.title3)
                .foregroundStyle(missing ? Color.secondary : Color.yellow)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                if !file.folder.isEmpty {
                    Text(file.folder)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text(missing ? "No longer on this Mac — renamed or deleted since it was skipped."
                             : file.reason.advice)
                    .font(.caption)
                    .foregroundStyle(missing ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    badge(file.reason.title)
                    if !file.excluded { badge("Retries automatically") }
                }
                .padding(.top, 1)
                if !file.detail.isEmpty {
                    Text(file.detail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 6)

            VStack(spacing: 6) {
                if !missing {
                    Button { perform(.revealSkipped([file.path])) } label: {
                        Image(systemName: "folder")
                    }
                    .help("Show in Finder")
                }
                Button { perform(.retrySkipped([file.path])) } label: {
                    Image(systemName: missing ? "trash" : "arrow.uturn.left")
                }
                .help(missing ? "Remove from the list" : "Try syncing this file again")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu {
            if !missing { Button("Show in Finder") { perform(.revealSkipped([file.path])) } }
            Button(missing ? "Remove from List" : "Retry This File") {
                perform(.retrySkipped([file.path]))
            }
            Divider()
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
    }
}
