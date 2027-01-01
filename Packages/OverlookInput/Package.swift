// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookInput",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(
            name: "OverlookInput",
            targets: ["OverlookInput"]
        ),
    ],
    dependencies: [
        .package(path: "../OverlookFoundation"),
        .package(path: "../OverlookDevice"),
    ],
    targets: [
        .target(
            name: "OverlookInput",
            dependencies: ["OverlookFoundation", "OverlookDevice"]
        ),
        .testTarget(
            name: "OverlookInputTests",
            dependencies: ["OverlookInput", "OverlookDevice", "OverlookFoundation"]
        ),
    ]
)
