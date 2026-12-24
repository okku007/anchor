// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "anchor",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "RTPrimitives",
            publicHeadersPath: "include"
        ),
        .target(
            name: "AnchorRender",
            dependencies: ["RTPrimitives"],
            resources: [.copy("Resources")]
        ),
        .target(
            name: "AnchorTracking",
            dependencies: ["AnchorRender"]
        ),
        .target(
            name: "AnchorSession",
            dependencies: ["AnchorLatency", "AnchorRender", "AnchorTracking"]
        ),
        .target(
            name: "AnchorLatency",
            dependencies: ["RTPrimitives", "AnchorRender"]
        ),
        .executableTarget(
            name: "anchor",
            dependencies: ["AnchorLatency", "AnchorRender", "AnchorTracking", "AnchorSession", "RTPrimitives"]
        ),
        .executableTarget(
            name: "AnchorApp",
            dependencies: ["AnchorSession", "AnchorLatency", "AnchorRender", "AnchorTracking"],
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "AnchorLatencyTests",
            dependencies: ["AnchorLatency", "AnchorRender", "RTPrimitives"]
        ),
        .testTarget(
            name: "AnchorRenderTests",
            dependencies: ["AnchorRender", "RTPrimitives"]
        ),
        .testTarget(
            name: "AnchorTrackingTests",
            dependencies: ["AnchorTracking", "AnchorRender"]
        ),
        .testTarget(
            name: "AnchorSessionTests",
            dependencies: ["AnchorSession", "AnchorLatency", "AnchorRender", "AnchorTracking"]
        ),
    ]
)
