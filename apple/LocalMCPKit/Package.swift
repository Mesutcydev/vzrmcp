// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "LocalMCPKit",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "LocalMCPKit",
            targets: ["LocalMCPKit"]
        ),
    ],
    targets: [
        .target(
            name: "LocalMCPKit"
        ),
        .testTarget(
            name: "LocalMCPKitTests",
            dependencies: ["LocalMCPKit"]
        ),
    ]
)
