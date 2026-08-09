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
            name: "XM5Latency",
            dependencies: ["RTPrimitives", "XM5Render"]
        ),
        .executableTarget(
            name: "xm5-latency",
            dependencies: ["XM5Latency", "XM5Render", "RTPrimitives"]
        ),
        .testTarget(
            name: "XM5LatencyTests",
            dependencies: ["XM5Latency", "XM5Render", "RTPrimitives"]
        ),
        .testTarget(
            name: "XM5RenderTests",
            dependencies: ["XM5Render", "RTPrimitives"]
        ),
    ]
)
