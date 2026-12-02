#!/bin/bash
set -euo pipefail

carthage version
repo=$(git rev-parse --show-toplevel)
commit=$(git rev-parse HEAD)
archive=${1:-}
configuration=Debug
if [[ -n "$archive" ]]; then
    configuration=Release
    [[ "$archive" = /* ]] || archive="$PWD/$archive"
fi
validation_dir=$(mktemp -d "${TMPDIR:-/tmp}/unzipkit-carthage.XXXXXX")
trap 'rm -rf "$validation_dir"' EXIT
cd "$validation_dir"

# Consume the checkout as a dependency, including the merge commit on pull requests.
git clone --quiet --no-checkout "$repo" UnzipKit
printf 'git "%s/UnzipKit" "%s"\n' "$PWD" "$commit" > Cartfile
cat > Validation.xcconfig <<'EOF'
GCC_TREAT_WARNINGS_AS_ERRORS = YES
SWIFT_TREAT_WARNINGS_AS_ERRORS = YES
OTHER_LDFLAGS = $(inherited) -Xlinker -fatal_warnings
EOF
XCODE_XCCONFIG_FILE="$PWD/Validation.xcconfig" carthage bootstrap \
    --use-xcframeworks --no-use-binaries --configuration "$configuration"

framework=Carthage/Build/UnzipKit.xcframework
if [[ -n "$archive" ]]; then
    ditto --norsrc -c -k --keepParent "$framework" UnzipKit.xcframework.zip
    unzip -uo -qq UnzipKit.xcframework.zip -d extracted
    framework=extracted/UnzipKit.xcframework
fi

python3 "$repo/Scripts/verify-carthage-xcframework.py" "$framework"

if [[ -n "$archive" ]]; then
    mv UnzipKit.xcframework.zip "$archive"
fi
