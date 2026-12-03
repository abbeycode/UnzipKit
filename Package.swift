// swift-tools-version: 6.2
import Foundation
import PackageDescription

// SwiftPM's resolver can read a manifest before it materializes its checkout.
// A vendored snapshot may also inherit the enclosing project's Git context.
func releaseVersion() throws -> (name: String, build: Int) {
    let directory = URL(fileURLWithPath: Context.packageDirectory)
    let development = ("dev", 0)
    let dotGit = directory.appendingPathComponent(".git")
    guard let git = Context.gitInformation, !git.hasUncommittedChanges,
          FileManager.default.fileExists(atPath: dotGit.path) else { return development }

    // On updates SwiftPM may fetch the tag into its local mirror only. Its
    // working copy then borrows Git objects using an alternates file.
    let alternates = dotGit.appendingPathComponent("objects/info/alternates")
    guard git.currentTag != nil || FileManager.default.fileExists(atPath: alternates.path)
    else { return development }

    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    helper.currentDirectoryURL = directory
    helper.arguments = ["Scripts/release-version.py", "swiftpm-version"] + [git.currentTag].compactMap { $0 }
    // xcrun shims can report sandbox cache warnings on stderr even on success.
    // The helper prints the version and build on its final line after Git exits.
    let pipe = Pipe()
    helper.standardOutput = pipe
    helper.standardError = pipe
    try helper.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    helper.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
    let fields = output.split(separator: "\n").last?.split(separator: " ") ?? []
    guard helper.terminationStatus == 0, fields.count == 2, let build = Int(fields[1]) else {
        fatalError("Could not read the UnzipKit release metadata: \(output)")
    }
    return (String(fields[0]), build)
}

let version = try releaseVersion()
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
            sources: ["Source"],
            resources: [.process("Resources")],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("Source"),
                .headerSearchPath("MiniZip"),
                .define("UZK_BUILD_NUMBER", to: String(version.build)),
                .define("UZK_RELEASE_VERSION", to: version.name)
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
