// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GrokDesk",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GrokDeskCore", targets: ["GrokDeskCore"]),
        .executable(name: "GDesk", targets: ["GrokDeskApp"]),
    ],
    targets: [
        .target(
            name: "GrokDeskCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "GrokDeskApp",
            dependencies: ["GrokDeskCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "GrokDeskCoreTests",
            dependencies: ["GrokDeskCore"],
            exclude: ["acp_peer.py"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
