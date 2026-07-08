import SwiftUI

struct SidebarView: View {
    @ObservedObject var app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                cloudList
                if app.showingAddCloud {
                    AddCloudView(app: app)
                        .transition(.move(edge: .bottom))
                        .zIndex(1)
                }
            }
            footerBar
        }
    }

    private var cloudList: some View {
        List(selection: $app.selection) {
            if app.clouds.count > 1 {
                Section {
                    AggregateRow(clouds: app.clouds)
                        .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 8, trailing: 6))
                        .selectionDisabled()
                }
            }
            Section("Clouds") {
                ForEach(app.clouds) { cloud in
                    CloudRow(cloud: cloud).tag(cloud.id)
                }
            }
        }
    }

    private var footerBar: some View {
        Button {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                app.showingAddCloud.toggle()
            }
        } label: {
            Label(app.showingAddCloud ? "Close" : "Add Cloud",
                  systemImage: app.showingAddCloud ? "xmark" : "plus")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(app.showingAddCloud ? Color.secondary : Color.accentColor)
        .padding(10)
        .background(.bar)
    }
}

private struct CloudRow: View {
    let cloud: ProfileVM
    var body: some View {
        let s = Theme.status(cloud.status, progress: cloud.progress)
        HStack(spacing: 10) {
            ProviderIcon(id: cloud.provider, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(cloud.name).font(.body).lineLimit(1)
                Text(cloud.paused ? "Paused" : s.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if cloud.status.isSyncing {
                    ProgressView().progressViewStyle(.linear).controlSize(.mini)
                }
            }
            Spacer()
            Image(systemName: cloud.paused ? "pause.circle.fill" : s.symbol)
                .foregroundStyle(cloud.paused ? Color.secondary : s.color)
                .symbolEffect(.rotate, options: .repeating, isActive: cloud.status.isSyncing)
        }
        .padding(.vertical, 3)
    }
}

private struct AggregateRow: View {
    let clouds: [ProfileVM]
    var body: some View {
        let syncing = clouds.filter { $0.status.isSyncing }.count
        let problems = clouds.filter { $0.status.isProblem }.count
        VStack(alignment: .leading, spacing: 4) {
            Text("ALL CLOUDS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Label("\(clouds.count)", systemImage: "cloud.fill")
                if syncing > 0 { Label("\(syncing)", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.blue) }
                if problems > 0 { Label("\(problems)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            .font(.callout)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .markhaGlass(RoundedRectangle(cornerRadius: 12))
    }
}
