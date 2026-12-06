// swift-tools-version: 6.0
// Command-line build and test entry point (`swift build`, `swift test`).
// The app itself is built with Netfang.xcodeproj, which uses the same sources.
import PackageDescription

let package = Package(
    name: "Netfang",
    defaultLocalization: "en",
    platforms: [.macOS("27.2")],
    targets: [
        .executableTarget(
            name: "Netfang",
            path: "Netfang",
            exclude: ["Resources"],
            swiftSettings: [.define("SWIFT_PACKAGE_BUILD")]
        ),
        .testTarget(
            name: "NetfangTests",
            dependencies: ["Netfang"],
            path: "NetfangTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
