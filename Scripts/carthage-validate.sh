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
validation_dir=$(mktemp -d "${TMPDIR:-/tmp}/UnzipKit-validation-XXXXXX")
cd "$validation_dir"
dependency=${validation_dir##*/}
remote="$PWD/$dependency"
cache="$HOME/Library/Caches/org.carthage.CarthageKit/dependencies/$dependency"
cleanup() {
    if [[ -d "$cache" && "$(git --git-dir="$cache" config --get remote.origin.url)" == "$remote" ]]; then
        rm -rf "$cache"
    fi
    rm -rf "$validation_dir"
}
trap cleanup EXIT
(cd "$repo" && Scripts/release-version.py settings ${CIRCLE_TAG:+"$CIRCLE_TAG"}) > expected-version

# Expose only the tested revision and its release tag to a fresh Carthage consumer.
# Carthage keys its repository cache by name, so use a separate name for each run.
git init --quiet --bare --initial-branch=validation "$remote"
git -C "$remote" fetch --quiet --no-tags "$repo" "$commit:refs/heads/validation"
if [[ -n "${CIRCLE_TAG:-}" ]]; then
    git -C "$remote" fetch --quiet --no-tags "$repo" "refs/tags/${CIRCLE_TAG}:refs/tags/${CIRCLE_TAG}"
fi
printf 'git "%s" "%s"\n' "$remote" "${CIRCLE_TAG:-$commit}" > Cartfile
cat > Validation.xcconfig <<'EOF'
GCC_TREAT_WARNINGS_AS_ERRORS = YES
SWIFT_TREAT_WARNINGS_AS_ERRORS = YES
OTHER_LDFLAGS = $(inherited) -Xlinker -fatal_warnings
EOF
build_consumer() {
    env -u CIRCLE_TAG -u UNZIPKIT_RELEASE_VERSION -u MARKETING_VERSION -u CURRENT_PROJECT_VERSION \
        XCODE_XCCONFIG_FILE="$PWD/Validation.xcconfig" carthage "$@" \
        --use-xcframeworks --no-use-binaries --configuration "$configuration" --derived-data "$PWD/DerivedData"
}
build_consumer bootstrap

framework=Carthage/Build/UnzipKit.xcframework
if [[ -n "$archive" ]]; then
    ditto --norsrc -c -k --keepParent "$framework" UnzipKit.xcframework.zip
    unzip -uo -qq UnzipKit.xcframework.zip -d extracted
    framework=extracted/UnzipKit.xcframework
fi

(
    source ./expected-version
    python3 "$repo/Scripts/verify-carthage-xcframework.py" "$framework" \
        "$UNZIPKIT_RELEASE_VERSION" "$MARKETING_VERSION" "$CURRENT_PROJECT_VERSION"
)

if [[ -n "$archive" ]]; then
    mv UnzipKit.xcframework.zip "$archive"
elif [[ -z "${CIRCLE_TAG:-}" ]]; then
    # Exercise a release on branch CI, including a consumer that built this SHA
    # before it was tagged. The annotation's build deliberately differs from the beta suffix.
    fixture_tag=7.8-beta2
    git -C "$remote" -c user.name=Fixture -c user.email=fixture@example.invalid -c tag.gpgsign=false \
        tag -a "$fixture_tag" "$commit" -m 'Carthage test fixture' -m 'UnzipKit-Build: 13'
    printf 'git "%s" "%s"\n' "$remote" "$fixture_tag" > Cartfile
    build_consumer update --platform macOS
    python3 "$repo/Scripts/verify-carthage-xcframework.py" "$framework" "$fixture_tag" 7.8.0 13 --macos-only
fi
