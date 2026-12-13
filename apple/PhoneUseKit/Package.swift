// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhoneUseKit",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        // 100% App-Store-safe library for Vezir App Store builds & companion clients.
        .library(name: "PhoneUseCore", targets: ["PhoneUseCore"]),
        // 100% App-Store-safe ReplayKit + BLE/USB-C HID accessory layer.
        .library(name: "PhoneUseReplayKit", targets: ["PhoneUseReplayKit"]),
        // Sideload / GitHub-only on-device CoreDevice loopback coordinator.
        // NEVER link this product into an App Store target.
        .library(name: "PhoneUseLoopback", targets: ["PhoneUseLoopback"]),
        // macOS zero-install iPhone Mirroring adapter (CoreGraphics + Vision OCR).
        .executable(name: "continuity-adapter", targets: ["ContinuityAdapter"]),
    ],
    targets: [
        .target(
            name: "PhoneUseCore",
            path: "Sources/PhoneUseCore"
        ),
        .target(
            name: "PhoneUseReplayKit",
            dependencies: ["PhoneUseCore"],
            path: "Sources/PhoneUseReplayKit"
        ),
        .target(
            name: "PhoneUseLoopback",
            dependencies: ["PhoneUseCore"],
            path: "Sources/PhoneUseLoopback"
        ),
        .executableTarget(
            name: "ContinuityAdapter",
            dependencies: ["PhoneUseCore"],
            path: "Sources/ContinuityAdapter"
        ),
        .testTarget(
            name: "PhoneUseCoreTests",
            dependencies: ["PhoneUseCore", "PhoneUseReplayKit", "PhoneUseLoopback"],
            path: "Tests/PhoneUseCoreTests"
        ),
    ]
)
