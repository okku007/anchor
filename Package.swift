// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "xm5-latency",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "RTPrimitives",
            publicHeadersPath: "include"
        ),
        .target(
            name: "XM5Render",
            dependencies: ["RTPrimitives"],
            resources: [.copy("Resources")]
        ),
        .target(
            name: "XM5Tracking",
            dependencies: ["XM5Render"]
        ),
        .target(
            name: "XM5Session",
            dependencies: ["XM5Latency", "XM5Render", "XM5Tracking"]
        ),
        .target(
            name: "XM5Latency",
            dependencies: ["RTPrimitives", "XM5Render"]
        ),
        .executableTarget(
            name: "xm5-latency",
            dependencies: ["XM5Latency", "XM5Render", "XM5Tracking", "XM5Session", "RTPrimitives"]
        ),
        .executableTarget(
            name: "XM5App",
            dependencies: ["XM5Session", "XM5Latency", "XM5Render", "XM5Tracking"],
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "XM5LatencyTests",
            dependencies: ["XM5Latency", "XM5Render", "RTPrimitives"]
        ),
        .testTarget(
            name: "XM5RenderTests",
            dependencies: ["XM5Render", "RTPrimitives"]
        ),
        .testTarget(
            name: "XM5TrackingTests",
            dependencies: ["XM5Tracking", "XM5Render"]
        ),
        .testTarget(
            name: "XM5SessionTests",
            dependencies: ["XM5Session", "XM5Latency", "XM5Render", "XM5Tracking"]
        ),
    ]
)
