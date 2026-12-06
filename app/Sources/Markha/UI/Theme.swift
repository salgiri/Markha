import SwiftUI

/// Single source of truth for status → words/symbol/color and provider brand,
/// so the menu, sidebar, and detail all speak the same visual language.
enum Theme {
    struct StatusInfo { let label: String; let symbol: String; let color: Color; let detail: String? }

    static func status(_ s: SyncStatus, progress: String?) -> StatusInfo {
        switch s {
        case .idle:
            return .init(label: "Up to date", symbol: "checkmark.circle.fill", color: .green, detail: nil)
        case .syncing:
            return .init(label: progress ?? "Syncing…", symbol: "arrow.triangle.2.circlepath", color: .accentColor, detail: nil)
        case .paused:
            return .init(label: "Paused", symbol: "pause.circle.fill", color: .secondary, detail: nil)
        case .needsResync:
            return .init(label: "Needs recovery", symbol: "arrow.clockwise.circle.fill", color: .orange, detail: "Markha lost track of what matched. Click Recover to re-check both sides; nothing is deleted.")
        case .blocked(let n):
            return .init(label: "\(n) skipped", symbol: "exclamationmark.triangle.fill", color: .yellow, detail: "The rest synced fine.")
        case .retrying(let when):
            let f = DateFormatter(); f.timeStyle = .short
            return .init(label: "Retrying at \(f.string(from: when))",
                         symbol: "clock.arrow.circlepath", color: .orange,
                         detail: "The last attempt failed. Markha will try again on its own — or click Sync now.")
        case .error(let m):
            return .init(label: "Sync error", symbol: "xmark.octagon.fill", color: .red, detail: m)
        }
    }

    static func brand(_ p: ProviderID) -> Color { ProviderRegistry[p].brandColor }

    static let cardRadius: CGFloat = 16
    static let tileRadius: CGFloat = 16
    static let cardGap: CGFloat = 12
}

/// Provider icon chip. Renders the bundled brand logo (`<id>.pdf`, vector,
/// resolution-independent, with an optional `<id>-dark.pdf`) on a neutral chip;
/// falls back to the provider's SF Symbol on a brand-tinted chip when no logo is
/// bundled — so the app looks right with or without art present.
struct ProviderIcon: View {
    let id: ProviderID
    var size: CGFloat = 40
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = ProviderRegistry[id]
        let radius = size * 0.28
        Group {
            if let img = Self.brandImage(id.rawValue, scheme: scheme) {
                Image(nsImage: img)
                    .resizable().interpolation(.high).scaledToFit()
                    .padding(size * 0.2)
                    .frame(width: size, height: size)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: radius))
                    .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(.separator.opacity(0.5)))
            } else {
                Image(systemName: p.symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(p.brandColor)
                    .frame(width: size, height: size)
                    .background(p.brandColor.opacity(0.12), in: RoundedRectangle(cornerRadius: radius))
                    .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(p.brandColor.opacity(0.25)))
            }
        }
    }

    private static var cache: [String: NSImage] = [:]
    static func brandImage(_ name: String, scheme: ColorScheme) -> NSImage? {
        let candidates = scheme == .dark ? ["\(name)-dark", name] : [name]
        for n in candidates {
            if let hit = cache[n] { return hit }
            // PDF preferred (vector); PNG fallback for logos whose SVG uses masks
            // that render blank as a PDF in NSImage (e.g. Google Drive).
            for ext in ["pdf", "png"] {
                if let url = AppResources.url(forResource: n, withExtension: ext),
                   let img = NSImage(contentsOf: url) {
                    cache[n] = img
                    return img
                }
            }
        }
        return nil
    }
}

extension SyncStatus {
    var isSyncing: Bool { if case .syncing = self { return true }; return false }
    var isProblem: Bool {
        switch self { case .error, .needsResync, .blocked, .retrying: return true; default: return false }
    }
}
