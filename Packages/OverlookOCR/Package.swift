// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookOCR",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(name: "OverlookOCR", targets: ["OverlookOCR"]),
    ],
    targets: [
        .target(name: "OverlookOCR"),
    ]
)
