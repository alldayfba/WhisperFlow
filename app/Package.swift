// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WhisperShell",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "WhisperShell",
            path: "Sources/WhisperShell",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"), // kVK_ virtual keycodes
            ]
        )
    ]
)
