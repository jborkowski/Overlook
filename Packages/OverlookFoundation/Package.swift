// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookFoundation",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(
            name: "OverlookFoundation",
            targets: ["OverlookFoundation"]
        ),
    ],
    targets: [
        .target(
            name: "OverlookFoundation"
        ),
        .testTarget(
            name: "OverlookFoundationTests",
            dependencies: ["OverlookFoundation"]
        ),
    ]
)
