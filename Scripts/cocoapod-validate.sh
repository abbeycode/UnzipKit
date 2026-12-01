#!/bin/bash
set -euo pipefail

# CocoaPods evaluates a published podspec before checking out its sources.
spec_dir=$(mktemp -d)
trap 'rm -rf "$spec_dir"' EXIT
cp UnzipKit.podspec "$spec_dir"
(cd "$spec_dir" && pod ipc spec UnzipKit.podspec > /dev/null)

pod lib lint UnzipKit.podspec --verbose "$@"
