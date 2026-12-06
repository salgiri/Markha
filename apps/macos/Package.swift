// swift-tools-version: 6.2
// Markha for macOS: a SwiftUI app on the Rust core (core/crates/markha-ffi).
// Build with scripts/build-macos-app.sh, which makes build/MarkhaFFI.xcframework
// and Generated/markha_ffi.swift first; neither is committed.

import PackageDescription

let package = Package(
    name: "Markha",
    platforms: [.macOS(.v26)],
    targets: [
        // The Rust core: a static library plus the C header UniFFI generates.
        .binaryTarget(name: "MarkhaFFI", path: "build/MarkhaFFI.xcframework"),
        // UniFFI's Swift side of the bridge, generated and never edited.
        .target(
            name: "MarkhaBridge",
            dependencies: ["MarkhaFFI"],
            path: "Generated",
            exclude: ["markha_ffiFFI.h", "markha_ffiFFI.modulemap"],
            sources: ["markha_ffi.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // What the core's folder watcher (FSEvents) and process handling need.
                .linkedFramework("CoreServices"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(name: "Markha", dependencies: ["MarkhaBridge"], path: "Sources/Markha"),
    ]
)
