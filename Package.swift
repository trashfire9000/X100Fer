// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "X100Fer",
    platforms: [
        .iOS(.v16),
        .macOS(.v12),
    ],
    products: [
        .library(
            name: "FujiPTP",
            targets: ["FujiPTP"]
        ),
        .executable(
            name: "x100fer-cli",
            targets: ["x100fer-cli"]
        ),
    ],
    targets: [
        .target(
            name: "FujiPTP",
            path: "Sources/FujiPTP"
        ),
        .executableTarget(
            name: "x100fer-cli",
            dependencies: ["FujiPTP"],
            path: "Sources/x100fer-cli"
        ),
        .testTarget(
            name: "FujiPTPTests",
            dependencies: ["FujiPTP"],
            path: "Tests/FujiPTPTests"
        ),
    ]
)
