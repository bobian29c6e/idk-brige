// swift-tools-version:5.9
import PackageDescription

// Native menu-bar app that replaces the old Python `bridge/`. It reads the
// local Claude Code / Codex CLI session logs and serves a /status JSON endpoint
// the ESP32-S3 display polls. Uses only system frameworks (AppKit, Network,
// Foundation) so there are no dependencies to fetch or vendor.
let package = Package(
    name: "AIClockBridge",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(
            name: "AIClockBridge",
            path: "Sources/AIClockBridge",
            exclude: ["Resources/AppIcon.icns", "Resources/codex-logo.png", "Resources/happy-mac.png"],
            resources: [.copy("Resources/OTA.html")]
        ),
        .testTarget(
            name: "AIClockBridgeTests",
            dependencies: ["AIClockBridge"],
            path: "Tests/AIClockBridgeTests"
        ),
    ]
)
