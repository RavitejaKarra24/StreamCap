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
        ),
        // Covers the parts that are pure logic and need no camera, microphone, or
        // screen-recording grant: coordinate conversion, zoom planning, output
        // sizing, and the noise suppressor's signal maths.
        .testTarget(
            name: "StreamCapTests",
            dependencies: ["StreamCap"],
            path: "Tests/StreamCapTests"
        ),
    ]
)
