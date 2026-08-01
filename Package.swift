// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StreamCap",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "StreamCap",
            path: "Sources/StreamCap",
            exclude: [
                "Info.plist",
                // The app bundle script copies this independently of SwiftPM resources.
                "Resources",
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Accelerate"),
                .linkedFramework("VideoToolbox"),
                // RegisterEventHotKey — global shortcuts without an Accessibility grant.
                .linkedFramework("Carbon"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/StreamCap/Info.plist",
                ]),
            ]
        )
    ]
)
