#!/bin/bash

set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"
revision=$(git -C "$repo_root" rev-parse HEAD)
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

# Resolve release tags the way a version-pinned client does. A branch run exercises
# an untagged revision, even if this commit has since been tagged.
"$repo_root/Scripts/release-version.py" settings ${CIRCLE_TAG:+"$CIRCLE_TAG"} > "$work_dir/Version.xcconfig"
source "$work_dir/Version.xcconfig"
if [[ -n "${CIRCLE_TAG:-}" ]]; then
    version=$MARKETING_VERSION
    [[ "$CIRCLE_TAG" != *-* ]] || version+="-${CIRCLE_TAG#*-}"
    requirement="exact: \"$version\""
    git clone --quiet --no-checkout "$repo_root" "$work_dir/UnzipKit"
else
    requirement="revision: \"$revision\""
    git clone --quiet --no-checkout --no-tags "$repo_root" "$work_dir/UnzipKit"
fi
git -C "$work_dir/UnzipKit" checkout --quiet --detach "$revision"

# Link a client at the advertised deployment targets independently of XCTest.
minimum_consumer="$work_dir/UnzipKit/Tests/MinimumDeploymentConsumer"
swift_warnings=(-Xswiftc -warnings-as-errors -Xcc -Werror -Xlinker -fatal_warnings)
echo "Building the macOS 12, iOS 15, and visionOS 1.0 consumers at $revision"
swift build --package-path "$minimum_consumer" "${swift_warnings[@]}"
swift build --package-path "$minimum_consumer" "${swift_warnings[@]}" \
    --triple arm64-apple-ios --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"
swift build --package-path "$minimum_consumer" "${swift_warnings[@]}" \
    --triple arm64-apple-xros --sdk "$(xcrun --sdk xros --show-sdk-path)"

mkdir -p "$work_dir/Consumer/Tests"
cd "$work_dir/Consumer"
cp -R "$work_dir/UnzipKit/Tests/SwiftPackageTests" Tests/
mkdir -p Sources
cp -R "$work_dir/UnzipKit/Tests/VersionConsumer" Sources/
cat > Tests/SwiftPackageTests/VersionTests.swift <<EOF
import VersionConsumer
import XCTest

final class VersionTests: XCTestCase {
    func testLinkedVersion() {
        XCTAssertEqual(String(cString: linkedVersionString()), "$UNZIPKIT_RELEASE_VERSION")
        XCTAssertEqual(linkedVersionNumber(), $CURRENT_PROJECT_VERSION)
    }
}
EOF

cat > Package.swift <<EOF
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Consumer",
    platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
    dependencies: [.package(url: "../UnzipKit", $requirement)],
    targets: [
        .target(
            name: "VersionConsumer",
            dependencies: [.product(name: "UnzipKit", package: "UnzipKit")]
        ),
        .testTarget(
            name: "SwiftPackageTests",
            dependencies: ["VersionConsumer", .product(name: "UnzipKit", package: "UnzipKit")],
            resources: [.copy("Greeting.zip")]
        )
    ]
)
EOF

echo "Validating SwiftPM checkout at $revision"
swift test "${swift_warnings[@]}"
ios_destination=${IOS_TEST_DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro,OS=latest}
visionos_destination=$(python3 "$repo_root/Scripts/visionos-test-destination.py")
for destination in "$ios_destination" "$visionos_destination"; do
    xcodebuild -scheme Consumer-Package \
        -destination "$destination" \
        -derivedDataPath "$work_dir/DerivedData" \
        GCC_TREAT_WARNINGS_AS_ERRORS=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES \
        'OTHER_LDFLAGS=$(inherited) -Xlinker -fatal_warnings' LM_SKIP_METADATA_EXTRACTION=YES test
done
