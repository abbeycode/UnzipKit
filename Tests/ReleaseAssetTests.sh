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
git -c tag.gpgsign=false tag "$CIRCLE_TAG"
ln -s "$repo_root/Scripts" Scripts
printf '## 1.0\n\nFixture release\n\n## 0.9\n' > CHANGELOG.md

mkdir bin release
archive=release/UnzipKit.xcframework.zip
cp "$repo_root/Tests/SwiftPackageTests/Greeting.zip" "$archive"
echo "Different archive contents" > extra.txt

cat > bin/gh <<'EOF'
#!/bin/sh
case "$1 $2" in
    'release view') cat release.json ;;
    'release download') cat remote.zip ;;
    'release edit') touch promoted ;;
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
    rm -f promoted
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
        test -f promoted
    else
        test ! -e promoted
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
echo "Verified matching and mismatched assets on published and draft releases."
