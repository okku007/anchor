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
            name: "XM5Latency",
            dependencies: ["RTPrimitives"]
        ),
        .executableTarget(
            name: "xm5-latency",
            dependencies: ["XM5Latency"]
        ),
        .testTarget(
            name: "XM5LatencyTests",
            dependencies: ["XM5Latency", "RTPrimitives"]
        ),
    ]
)
