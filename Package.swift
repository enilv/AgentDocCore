// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentDocCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "AgentDocCore", targets: ["AgentDocCore"]),
    ],
    targets: [
        .target(name: "AgentDocCore"),
        .testTarget(
            name: "AgentDocCoreTests",
            dependencies: ["AgentDocCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
