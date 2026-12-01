#!/bin/bash

set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
revision=$(git -C "$repo_root" rev-parse HEAD)
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

# SwiftPM can clone this standalone repository even when invoked from a linked worktree.
git clone --quiet --no-checkout "$repo_root" "$work_dir/UnzipKit"
mkdir "$work_dir/Consumer"
cd "$work_dir/Consumer"
git -C "$repo_root" archive "$revision" Tests/SwiftPackageTests | tar -x

cat > Package.swift <<EOF
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Consumer",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [.package(url: "../UnzipKit", revision: "$revision")],
    targets: [
        .testTarget(
            name: "SwiftPackageTests",
            dependencies: [.product(name: "UnzipKit", package: "UnzipKit")],
            resources: [.copy("Greeting.zip")]
        )
    ]
)
EOF

echo "Validating SwiftPM checkout at $revision"
swift test -Xswiftc -warnings-as-errors -Xcc -Werror -Xlinker -fatal_warnings
ios_destination=${IOS_TEST_DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro,OS=latest}
xcodebuild -scheme Consumer-Package \
    -destination "$ios_destination" \
    -derivedDataPath "$work_dir/DerivedData" \
    GCC_TREAT_WARNINGS_AS_ERRORS=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES \
    'OTHER_LDFLAGS=$(inherited) -Xlinker -fatal_warnings' LM_SKIP_METADATA_EXTRACTION=YES test
