// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookDevice",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(
            name: "OverlookDevice",
            targets: ["OverlookDevice"]
        ),
    ],
    dependencies: [
        .package(path: "../OverlookFoundation"),
    ],
    targets: [
        .target(
            name: "OverlookDevice",
            dependencies: ["OverlookFoundation"]
        ),
        .testTarget(
            name: "OverlookDeviceTests",
            dependencies: ["OverlookDevice", "OverlookFoundation"]
        ),
    ]
)
