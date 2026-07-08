import SwiftUI

/// Shown when there are no clouds yet — a calm, centered hero with one CTA.
struct EmptyStateView: View {
    var onAdd: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "cloud.fill")
                .font(.system(size: 64, weight: .thin))
                .foregroundStyle(.tint)
            VStack(spacing: 6) {
                Text("Welcome to Markha").font(.largeTitle.weight(.semibold))
                Text("Keep your clouds mirrored to folders on this Mac.\nAdd your first cloud to begin.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(action: onAdd) {
                Label("Add Cloud", systemImage: "plus")
                    .font(.headline)
                    .padding(.horizontal, 8).padding(.vertical, 4)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .padding(.top, 6)
        }
        .padding(44)
        .markhaGlass(RoundedRectangle(cornerRadius: 28))
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}
