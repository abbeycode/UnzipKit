// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MinimumDeploymentConsumer",
    platforms: [.macOS(.v12), .iOS(.v15), .visionOS(.v1)],
    products: [
        .library(name: "MinimumDeploymentConsumer", type: .dynamic, targets: ["MinimumDeploymentConsumer"])
    ],
    dependencies: [.package(name: "UnzipKit", path: "../..")],
    targets: [
        .target(
            name: "MinimumDeploymentConsumer",
            dependencies: [.product(name: "UnzipKit", package: "UnzipKit")]
        )
    ]
)
