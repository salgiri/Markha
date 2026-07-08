import SwiftUI

/// A cloud service Markha can connect. A "cloud" the user adds is a `Config`
/// profile whose `remoteName` points at an rclone remote of this backend.
enum ProviderID: String, CaseIterable, Codable, Identifiable {
    case gdrive, mailru, yandex, dropbox, onedrive, box
    var id: String { rawValue }
}

enum AuthKind { case password, oauth }

struct Provider: Identifiable {
    let id: ProviderID
    let displayName: String
    let backend: String            // rclone backend name
    let authKind: AuthKind
    let brandColor: Color
    let symbol: String             // SF Symbol used for the icon chip (until brand art is bundled)
    let authHint: String           // "browser" | "password" — shown on the tile
    let createExtraKeys: [String]  // appended to `rclone config create`
    let passwordLabel: String?     // e.g. "App password"
    let helpURL: URL?
    let needsDriveFollowup: Bool   // OneDrive Graph /me/drive
}

enum ProviderRegistry {
    static let all: [Provider] = [
        Provider(id: .gdrive, displayName: "Google Drive", backend: "drive",
                 authKind: .oauth, brandColor: Color(red: 0.20, green: 0.66, blue: 0.33),
                 symbol: "cloud.fill", authHint: "browser", createExtraKeys: ["scope=drive"],
                 passwordLabel: nil, helpURL: nil, needsDriveFollowup: false),
        Provider(id: .mailru, displayName: "Mail.ru", backend: "mailru",
                 authKind: .password, brandColor: Color(red: 0.04, green: 0.49, blue: 1.0),
                 symbol: "envelope.fill", authHint: "password", createExtraKeys: [],
                 passwordLabel: "App password",
                 helpURL: URL(string: "https://account.mail.ru/user/2-step-auth/passwords"),
                 needsDriveFollowup: false),
        Provider(id: .yandex, displayName: "Yandex Disk", backend: "yandex",
                 authKind: .oauth, brandColor: Color(red: 0.99, green: 0.25, blue: 0.11),
                 symbol: "externaldrive.fill", authHint: "browser", createExtraKeys: [],
                 passwordLabel: nil, helpURL: nil, needsDriveFollowup: false),
        Provider(id: .dropbox, displayName: "Dropbox", backend: "dropbox",
                 authKind: .oauth, brandColor: Color(red: 0.0, green: 0.38, blue: 1.0),
                 symbol: "shippingbox.fill", authHint: "browser", createExtraKeys: [],
                 passwordLabel: nil, helpURL: nil, needsDriveFollowup: false),
        Provider(id: .onedrive, displayName: "OneDrive", backend: "onedrive",
                 authKind: .oauth, brandColor: Color(red: 0.01, green: 0.39, blue: 0.72),
                 symbol: "cloud.fill", authHint: "browser", createExtraKeys: [],
                 passwordLabel: nil, helpURL: nil, needsDriveFollowup: true),
        Provider(id: .box, displayName: "Box", backend: "box",
                 authKind: .oauth, brandColor: Color(red: 0.0, green: 0.38, blue: 0.84),
                 symbol: "archivebox.fill", authHint: "browser", createExtraKeys: ["box_sub_type=user"],
                 passwordLabel: nil, helpURL: nil, needsDriveFollowup: false),
    ]

    static subscript(_ id: ProviderID) -> Provider { all.first { $0.id == id }! }
    static func byBackend(_ backend: String) -> ProviderID? { all.first { $0.backend == backend }?.id }
}
