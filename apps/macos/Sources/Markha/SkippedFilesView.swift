import AppKit
import MarkhaBridge
import SwiftUI

/// Files the cloud refused or that failed to copy, with the reason and a way
/// to try again.
struct SkippedFilesView: View {
    let cloud: Cloud
    @Environment(EngineStore.self) private var store

    var body: some View {
        if cloud.skipped.isEmpty {
            VStack(spacing: 8) {
                Text("No skipped files").font(.headline)
                Text("If the cloud refuses a file, it shows up here with the reason.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(summary).foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget missing files") { store.forgetMissingSkipped(cloud.id) }
                        .help("Remove files that no longer exist on this Mac from the list")
                    Button("Retry all") { store.retrySkipped(cloud.id) }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                List(cloud.skipped, id: \.path) { item in
                    SkippedRow(item: item, root: cloud.settings.localPath) {
                        store.retrySkipped(cloud.id, paths: [item.path])
                    }
                }
            }
        }
    }

    private var summary: String {
        let held = cloud.skipped.filter(\.heldOut).count
        return held == 0
            ? "These files failed once. Markha tries them again with every sync."
            : "Markha keeps these files out of sync until you retry them. The rest syncs as usual."
    }
}

private struct SkippedRow: View {
    let item: SkippedItem
    let root: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.path).lineLimit(1).truncationMode(.middle)
                Text(item.heldOut ? "\(item.reason). Held out until you retry." : "\(item.reason).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: root).appending(path: item.path)])
            }
            .buttonStyle(.link)
            Button("Retry", action: retry)
        }
        .padding(.vertical, 4)
    }
}
