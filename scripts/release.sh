#!/bin/bash
# Publish an official build from the released main commit. A retry can complete an unpublished draft.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=orlenko/sprava
commit=$(git rev-parse HEAD)
version=$(plutil -extract CFBundleShortVersionString raw Resources/App-Info.plist)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid release version" >&2; exit 1; }
tag="v$version"
fail() { echo "release: $*" >&2; exit 1; }
check_source() {
    [[ $(git rev-parse HEAD) == "$commit" ]] && git diff-index --quiet HEAD -- &&
        [[ -z $(git ls-files --others --exclude-standard -- Sources Resources scripts Package.swift) ]] ||
        fail "Release inputs changed. Build from a clean commit."
    [[ $(gh api "repos/$repo/commits/main" --jq .sha) == "$commit" ]] || fail "HEAD must match main on GitHub."
}
# Serialize publishers on the signing Mac, including runs in different worktrees.
source scripts/git-hooks/lock.sh
hold_lock "$(git rev-parse --path-format=absolute --git-common-dir)/sprava-release.lock" release
check_source
[[ $(gh repo view --json nameWithOwner --jq .nameWithOwner) == "$repo" ]] || fail "Unexpected repository."
if [[ $(gh release view "$tag" -R "$repo" --json isDraft --jq .isDraft 2>/dev/null || true) == false ]]; then
    fail "$tag is already published. Bump the app version for a new release."
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/sprava-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$PWD/build/Sprava.app"
SPRAVA_APP_BUNDLE="$app" SPRAVA_DISTRIBUTION=1 ./scripts/build-app.sh -c release
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
[[ $(plutil -extract SpravaCommit raw "$app/Contents/Info.plist") == "$(git rev-parse --short=7 "$commit")" ]] ||
    fail "The signed app does not match the release commit."

# Get only Sparkle's pinned release tools. sign_update and generate_appcast use the local update signing key.
tools_version=2.10.1
archive="Sparkle-$tools_version.tar.xz"
gh release download "$tools_version" -R sparkle-project/Sparkle -p "$archive" -D "$work"
(cd "$work" && echo "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  $archive" | shasum -a 256 -c -)
tools_dir="$PWD/build/release-tools/$tools_version"
mkdir -p "$tools_dir"
tar -xf "$work/$archive" -C "$tools_dir" ./bin
account=ca.orlenko.sprava.updates
[[ $("$tools_dir/bin/generate_keys" --account "$account" -p) == "$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist")" ]] ||
    fail "The update signing key in this Mac's Keychain does not match Sprava."
mkdir "$work/assets"
zip="Sprava-$version.zip"
if [[ -n ${SPRAVA_NOTARY_PROFILE:-} ]]; then
    ditto -c -k --keepParent "$app" "$work/notarize.zip"
    xcrun notarytool submit "$work/notarize.zip" --keychain-profile "$SPRAVA_NOTARY_PROFILE" --wait -f json > "$work/notary.json"
    [[ $(plutil -extract status raw "$work/notary.json") == Accepted ]] || fail "Apple did not accept the notarization submission."
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
fi
ditto -c -k --keepParent "$app" "$work/assets/$zip"
"$tools_dir/bin/generate_appcast" --account "$account" --maximum-deltas 0 \
    --download-url-prefix "https://github.com/$repo/releases/download/$tag/" "$work/assets"
feed="$work/assets/appcast.xml"
"$tools_dir/bin/sign_update" --account "$account" --verify "$feed"
signature=$(xmllint --xpath 'string(/rss/channel/item/enclosure/@*[local-name()="edSignature"])' "$feed")
[[ -n $signature ]] || fail "The appcast lacks an archive signature."
"$tools_dir/bin/sign_update" --account "$account" --verify "$work/assets/$zip" "$signature"
check_source

# A non-forced tag push binds the release to precisely the commit that produced the signed binary.
git push origin "$commit:refs/tags/$tag"
if ! gh release view "$tag" -R "$repo" --json isDraft >/dev/null 2>&1; then
    gh api "repos/$repo/releases/generate-notes" -f tag_name="$tag" -f target_commitish="$commit" --template '{{.body}}' |
        sed -E -f scripts/release-notes.sed > "$work/notes.md"
    gh release create "$tag" -R "$repo" --verify-tag --draft --title "Sprava $version" --notes-file "$work/notes.md"
fi
[[ $(gh release view "$tag" -R "$repo" --json isDraft --jq .isDraft) == true ]] || fail "The release is already public."
gh release upload "$tag" -R "$repo" "$work/assets/$zip" "$feed" --clobber
# Verify the uploaded bytes before exposing this release through the stable feed URL.
gh release view "$tag" -R "$repo" --json assets > "$work/uploaded.json"
for asset in "$zip" appcast.xml; do
    uploaded=$(jq -er --arg name "$asset" '.assets[] | select(.name == $name) | .digest' "$work/uploaded.json")
    expected=$(shasum -a 256 "$work/assets/$asset" | cut -d' ' -f1)
    [[ $uploaded == "sha256:$expected" ]] || fail "Uploaded digest mismatch for $asset."
done
check_source
gh release edit "$tag" -R "$repo" --draft=false --latest
