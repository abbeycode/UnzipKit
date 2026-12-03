#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"

export CIRCLE_TAG=1.0 CIRCLE_PROJECT_USERNAME=fixture CIRCLE_PROJECT_REPONAME=UnzipKit
git init --quiet
git -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
    -c core.hooksPath=/dev/null commit --quiet --allow-empty -m Fixture
git -c user.name=Fixture -c user.email=fixture@example.invalid -c tag.gpgsign=false \
    tag -a "$CIRCLE_TAG" -m "Fixture release" -m "UnzipKit-Build: 1"
ln -s "$repo_root/Scripts" Scripts

mkdir bin release
archive=release/UnzipKit.xcframework.zip
cp "$repo_root/Tests/SwiftPackageTests/Greeting.zip" "$archive"
echo "Different archive contents" > extra.txt

cat > bin/gh <<'EOF'
#!/bin/sh
case "$1 $2" in
    'release view') test -f release.json && cat release.json ;;
    'release download') cat remote.zip ;;
    'release edit'|'release create')
        action=$2
        while [ "$#" -gt 0 ] && [ "$1" != --notes-file ]; do shift; done
        [ "$#" -gt 1 ] && [ "$(cat "$2")" = "Fixture release" ] || exit 1
        touch "$action" ;;
    *) echo "Unexpected gh invocation: $*" >&2; exit 1 ;;
esac
EOF
chmod +x bin/gh
export PATH="$fixture/bin:$PATH"

check_asset() {
    local draft=$1 source=$2 expected=$3 digest=""
    if [[ "$source" == digest ]]; then
        digest="sha256:$(shasum -a 256 remote.zip | awk '{print $1}')"
    fi
    jq -n --argjson draft "$draft" --arg digest "$digest" '{
        isDraft: $draft,
        assets: [{name: "UnzipKit.xcframework.zip", state: "uploaded",
                  digest: (if $digest == "" then null else $digest end)}]
    }' > release.json
    rm -f edit
    if Scripts/push-output.sh github > publish.log 2>&1; then
        if [[ "$expected" != match ]]; then
            echo "Accepted a mismatched $source on isDraft=$draft" >&2
            exit 1
        fi
    elif [[ "$expected" != mismatch ]] || ! grep -Fq 'contains a different UnzipKit.xcframework.zip' publish.log; then
        cat publish.log >&2
        exit 1
    fi
    if [[ "$draft" == true && "$expected" == match ]]; then
        test -f edit
    else
        test ! -e edit
    fi
}

for draft in false true; do
    for source in digest download; do
        cp "$archive" remote.zip
        check_asset "$draft" "$source" match
        zip -q remote.zip extra.txt
        check_asset "$draft" "$source" mismatch
    done
done
rm release.json
Scripts/push-output.sh github
test -f create
echo "Verified matching and mismatched assets on published and draft releases."
