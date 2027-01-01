// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookUI",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(
            name: "OverlookUI",
            targets: ["OverlookUI"]
        ),
    ],
    dependencies: [
        .package(path: "../OverlookFoundation"),
        .package(path: "../OverlookDevice"),
        .package(path: "../OverlookInput"),
        .package(path: "../OverlookOCR"),
        .package(path: "../OverlookStreaming"),
    ],
    targets: [
        .target(
            name: "OverlookUI",
            dependencies: [
                "OverlookFoundation",
                "OverlookDevice",
                "OverlookInput",
                "OverlookOCR",
                "OverlookStreaming",
            ]
        ),
        .testTarget(
            name: "OverlookUITests",
            dependencies: ["OverlookUI"]
        ),
    ]
)
