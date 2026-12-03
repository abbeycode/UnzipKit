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
"$repo/Scripts/release-version.py" settings ${CIRCLE_TAG:+"$CIRCLE_TAG"} > "$validation_dir/Version.xcconfig"
cd "$validation_dir"

# Carthage caches Git refs by project name. Expose just the tested revision,
# including detached PR commits, without importing fixture tags into that cache.
git init --quiet --bare --initial-branch=validation UnzipKit-validation
git -C UnzipKit-validation fetch --quiet --no-tags "$repo" "$commit:refs/heads/validation"
printf 'git "%s/UnzipKit-validation" "%s"\n' "$PWD" "$commit" > Cartfile
cat > Validation.xcconfig <<'EOF'
#include "Version.xcconfig"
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

source ./Version.xcconfig
python3 "$repo/Scripts/verify-carthage-xcframework.py" "$framework" \
    "$UNZIPKIT_RELEASE_VERSION" "$MARKETING_VERSION" "$CURRENT_PROJECT_VERSION"

if [[ -n "$archive" ]]; then
    mv UnzipKit.xcframework.zip "$archive"
fi
