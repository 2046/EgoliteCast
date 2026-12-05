// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "appcast-capture",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "appcast-capture",
            path: "Sources/AppCastCapture",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
            ]
        )
    ]
)
