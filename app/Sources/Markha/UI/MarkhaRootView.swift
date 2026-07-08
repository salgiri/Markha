import SwiftUI

/// Root of the window: the canonical macOS sidebar + detail split. Adapts to the
/// number of clouds (empty → hero; otherwise split).
struct MarkhaRootView: View {
    @ObservedObject var app: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView(app: app)     // hosts the slide-up Add-Cloud panel itself
                .navigationSplitViewColumnWidth(min: 248, ideal: 300, max: 380)
        } detail: {
            detail
        }
        .frame(minWidth: 860, minHeight: 560)
    }

    @ViewBuilder private var detail: some View {
        if app.clouds.isEmpty {
            EmptyStateView { app.showingAddCloud = true }
        } else if let cloud = app.selectedCloud {
            CloudDetailView(cloud: cloud, app: app)
                .id(cloud.id)   // reset per-cloud view state (incl. name editing) on switch
        } else {
            ContentUnavailableView {
                Label("Select a cloud", systemImage: "cloud")
            } description: {
                Text("Choose an account from the sidebar, or add a new cloud.")
            } actions: {
                Button("Add Cloud") { app.showingAddCloud = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
