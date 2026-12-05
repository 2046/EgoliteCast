// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EgoliteCast",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../capture"),
    ],
    targets: [
        .executableTarget(
            name: "EgoliteCast",
            dependencies: [.product(name: "CastKit", package: "capture")],
            path: "Sources/EgoliteCast",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
    ]
)
