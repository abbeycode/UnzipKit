#!/bin/bash
set -euo pipefail

# CocoaPods evaluates a published podspec before checking out its sources.
spec_dir=$(mktemp -d)
trap 'rm -rf "$spec_dir"' EXIT
cp UnzipKit.podspec "$spec_dir"
(cd "$spec_dir" && pod ipc spec UnzipKit.podspec > /dev/null)

# CocoaPods can label linker warnings from the test bundle as lint notes.
pod lib lint UnzipKit.podspec "$@" 2>&1 | tee "$spec_dir/lint.log"
if grep -Eq '(^|[[:space:]])warning: ' "$spec_dir/lint.log"; then
    echo "CocoaPods validation produced Xcode warnings" >&2
    exit 1
fi
