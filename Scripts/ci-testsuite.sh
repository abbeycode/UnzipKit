#!/bin/bash
set -euo pipefail

mode=$1
suite=$2
scheme=UnzipKit
container=(-workspace UnzipKit.xcworkspace)
target=UnzipKitTests
export TEST_RUNNER_OS_ACTIVITY_MODE=disable
platform=${suite%%-*}
case "$platform" in
    macOS) destination='platform=macOS,arch=arm64' ;;
    visionOS) destination=$(python3 Scripts/visionos-test-destination.py) ;;
    iOS|Demo)
        destination=${IOS_TEST_DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro,OS=latest}
        if [[ "$suite" == Demo ]]; then
            scheme=UnzipKitDemo
            container=(-project UnzipKitDemo/UnzipKitDemo.xcodeproj)
            target=UnzipKitDemoUITests
        fi
        ;;
    *) echo "Unknown suite: $suite" >&2; exit 2 ;;
esac
xcode_args=("${container[@]}" -scheme "$scheme" -destination "$destination")
case "$suite" in
    macOS|iOS|visionOS) xcode_args+=(-testPlan Complete) ;;
    Demo) ;;
    macOS-ASan|iOS-ASan) xcode_args+=(-testPlan Rigorous -only-test-configuration 'Address Sanitizer') ;;
    macOS-TSan-UBSan|iOS-TSan-UBSan) xcode_args+=(-testPlan Rigorous -only-test-configuration 'Thread and Undefined Behavior Sanitizers') ;;
    macOS-GuardMalloc|iOS-GuardMalloc) xcode_args+=(-testPlan Rigorous -only-test-configuration 'Guard Malloc') ;;
    *) echo "Unknown suite: $suite" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ -n "${CIRCLE_TAG:-}" ]]; then
    export XCODE_XCCONFIG_FILE="$work/Release.xcconfig"
    Scripts/release-version.py settings "$CIRCLE_TAG" > "$XCODE_XCCONFIG_FILE"
fi

case "$mode" in
    discover)
        # Ask Xcode which tests this scheme actually includes on this platform.
        Scripts/ci-analyze.sh "${xcode_args[@]}" \
            -quiet test -enumerate-tests -test-enumeration-style flat \
            -test-enumeration-format text -test-enumeration-output-path "$work/tests" >&2
        awk -F/ -v target="$target" '
            {sub(/^[[:space:]]+/, "", $1)}
            $1 == target && NF == 3 {print $2; found=1}
            END {
                if (!found) {
                    print "No XCTest classes found for " target > "/dev/stderr"
                    exit 1
                }
            }' "$work/tests" | sort -u
        ;;
    run)
        junit=$3
        filters=()
        while IFS= read -r class || [[ -n "$class" ]]; do
            [[ -z "$class" ]] || filters+=("-only-testing:$target/$class")
        done
        # An unfiltered xcodebuild would run every test on an empty shard.
        if (( ${#filters[@]} == 0 )); then
            printf '<testsuites tests="0"/>\n' > "$junit"
            exit 0
        fi

        status=0
        xcodebuild "${xcode_args[@]}" -configuration Release -resultBundlePath "$work/Test.xcresult" \
            test-without-building "${filters[@]}" || status=$?
        xcresultparser -o junit "$work/Test.xcresult" > "$junit"
        exit "$status"
        ;;
    *) echo "Unknown testsuite command: $mode" >&2; exit 2 ;;
esac
