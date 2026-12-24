// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentDocQuickStart",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "AgentDocDemo", targets: ["AgentDocDemo"])],
    dependencies: [.package(name: "AgentDocCore", path: "../..")],
    targets: [
        .executableTarget(
            name: "AgentDocDemo",
            dependencies: [.product(name: "AgentDocCore", package: "AgentDocCore")],
            path: ".",
            exclude: ["preview.png"],
            sources: ["QuickStartApp.swift", "ContentView.swift"]
        )
    ]
)
