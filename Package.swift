// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TokenJuice",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TokenJuiceCore", targets: ["TokenJuiceCore"]),
        .executable(name: "TokenJuice", targets: ["TokenJuice"])
    ],
    targets: [
        .target(
            name: "TokenJuiceCore",
            path: "Sources/TokenJuiceCore"
        ),
        .executableTarget(
            name: "TokenJuice",
            dependencies: ["TokenJuiceCore"],
            path: "Sources/TokenJuice",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "TokenJuiceCoreTests",
            dependencies: ["TokenJuiceCore"],
            path: "Tests/TokenJuiceCoreTests",
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
