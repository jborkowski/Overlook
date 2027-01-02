// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OverlookStreaming",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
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
        .package(url: "https://github.com/livekit/webrtc-xcframework", exact: "150.7871.10"),
    ],
    targets: [
        .target(
            name: "OverlookCodeVAD",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
            ]
        ),
        .target(
            name: "OverlookWebRTCBridge",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC", condition: .when(platforms: [.macOS])),
            ],
            publicHeadersPath: "include"
        ),
        .target(
            name: "OverlookStreaming",
            dependencies: [
                "OverlookFoundation",
                "OverlookDevice",
                "OverlookCodeVAD",
                .target(name: "OverlookWebRTCBridge", condition: .when(platforms: [.macOS])),
                .product(name: "WebRTC", package: "WebRTC", condition: .when(platforms: [.macOS, .iOS])),
                .product(name: "LiveKitWebRTC", package: "webrtc-xcframework", condition: .when(platforms: [.visionOS])),
            ],
            resources: [
                .copy("Video/VideoShaders.metal"),
            ]
        ),
        .executableTarget(
            name: "MetalVideoBenchmark",
            dependencies: [
                "OverlookStreaming",
                .product(name: "WebRTC", package: "WebRTC", condition: .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "AudioPipelineBenchmark",
            dependencies: [
                "OverlookStreaming",
                "OverlookDevice",
                .product(name: "WebRTC", package: "WebRTC", condition: .when(platforms: [.macOS])),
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
