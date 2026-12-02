// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "UnzipKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v12), .iOS(.v15), .visionOS(.v1)],
    products: [.library(name: "UnzipKit", targets: ["UnzipKit"])],
    targets: [
        .target(
            name: "CMiniZip",
            path: "Lib",
            sources: ["MiniZip"],
            publicHeadersPath: ".",
            cSettings: [.disableWarning("deprecated-non-prototype")]
        ),
        .target(
            name: "UnzipKit",
            dependencies: ["CMiniZip"],
            exclude: ["Source/Info.plist", "Resources/UnzipKitResources-Info.plist"],
            sources: ["Source", "Version.m"],
            resources: [.process("Resources")],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("Source"),
                .headerSearchPath("MiniZip")
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(
            name: "SwiftPackageTests",
            dependencies: ["UnzipKit"],
            resources: [.copy("Greeting.zip")]
        )
    ],
    cLanguageStandard: .gnu11
)
