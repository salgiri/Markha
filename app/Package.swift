// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Markha",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Markha",
            path: "Sources/Markha",
            resources: [ .process("Resources/Providers") ]
        )
    ]
)
