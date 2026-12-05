// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CastKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CastKit", targets: ["CastKit"]),
        .executable(name: "egolite-capture", targets: ["egolite-capture"]),
    ],
    targets: [
        .target(
            name: "CastKit",
            path: "Sources/CastKit",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .executableTarget(
            name: "egolite-capture",
            dependencies: ["CastKit"],
            path: "Sources/egolite-capture",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
    ]
)
