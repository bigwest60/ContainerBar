// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ContainerBar",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "ContainerBar",
            path: "Sources/ContainerBar"
        ),
        .testTarget(
            name: "ContainerBarTests",
            dependencies: ["ContainerBar"],
            path: "Tests/ContainerBarTests"
        )
    ]
)
