// swift-tools-version: 6.0
import PackageDescription
import Foundation

let captureInfoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Config/CaptureInfo.plist").path

let package = Package(
    name: "AgentCapture",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "agent-capture", targets: ["AgentCaptureCLI"]),
        .executable(name: "AgentScreenStudio", targets: ["AgentScreenStudioApp"])
    ],
    targets: [
        .executableTarget(
            name: "AgentCaptureCLI",
            path: "Sources/AgentCaptureCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist", "-Xlinker", captureInfoPlist]),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "AgentScreenStudioApp",
            path: "Sources/AgentScreenStudioApp",
            resources: [.copy("Resources/StudioIcon.png")],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Network")
            ]
        )
    ]
)
