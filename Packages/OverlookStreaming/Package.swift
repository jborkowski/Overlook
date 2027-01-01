// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookStreaming",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
    ],
    products: [
        .library(
            name: "OverlookStreaming",
            targets: ["OverlookStreaming"]
        ),
    ],
    dependencies: [
        .package(path: "../OverlookFoundation"),
        .package(path: "../OverlookDevice"),
        .package(path: "../OverlookInput"),
        .package(url: "https://github.com/stasel/WebRTC", from: "159.0.0"),
    ],
    targets: [
        .target(
            name: "OverlookWebRTCBridge",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC"),
            ],
            publicHeadersPath: "include"
        ),
        .target(
            name: "OverlookStreaming",
            dependencies: [
                "OverlookFoundation",
                "OverlookDevice",
                "OverlookWebRTCBridge",
                .product(name: "WebRTC", package: "WebRTC"),
            ],
            resources: [
                .copy("Video/VideoShaders.metal"),
            ]
        ),
        .executableTarget(
            name: "MetalVideoBenchmark",
            dependencies: [
                "OverlookStreaming",
                .product(name: "WebRTC", package: "WebRTC"),
            ]
        ),
        .testTarget(
            name: "OverlookStreamingTests",
            dependencies: [
                "OverlookStreaming",
                "OverlookInput",
                "OverlookDevice",
                "OverlookFoundation",
            ]
        ),
    ]
)
