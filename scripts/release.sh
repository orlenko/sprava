#!/bin/bash
# Release Sprava from the release Mac (docs/manual-checks.md, "Releasing"):
#   ./scripts/release.sh            both steps: prepare, then ask whoever tried the build to type its commit
#   ./scripts/release.sh prepare    build, sign, notarize and upload a draft; nobody is offered it
#   ./scripts/release.sh publish --smoke-passed <commit>    make that draft the current release
# The commit is the short one that Sprava > About shows, so a confirmation counts only for the build that was tried.
# Without a terminal to ask in, the first form stops at the draft. A retry of prepare replaces an unpublished draft.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { echo "usage: scripts/release.sh [prepare | publish [--smoke-passed <commit>]]" >&2; exit 2; }
step=${1:-both}
smoke_passed=
case "$step" in
    both | prepare) [[ $# -le 1 ]] || usage ;;
    publish) [[ $# -eq 1 || ($# -eq 3 && $2 == --smoke-passed) ]] || usage; smoke_passed=${3:-} ;;
    *) usage ;;
esac
repo=orlenko/sprava
version=$(plutil -extract CFBundleShortVersionString raw Resources/App-Info.plist)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid release version" >&2; exit 1; }
tag="v$version"
zip="Sprava-$version.zip"
fail() { echo "release: $*" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/sprava-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
# Serialize publishers on the signing Mac, including runs in different worktrees.
source scripts/git-hooks/lock.sh
source scripts/git-hooks/suites.sh
common=$(git rev-parse --path-format=absolute --git-common-dir)
hold_lock "$common/sprava-release.lock" release
# What prepare uploaded for this version: the commit, then a "<sha256>  <asset>" line for each asset.
prepared="$common/sprava-release/$tag"

# Sets $draft: true, false (published) or none. A GitHub that cannot be asked stops the script; it is never "none".
read_draft() {
    if draft=$(gh release view "$tag" -R "$repo" --json isDraft --jq .isDraft 2>"$work/gh.err"); then return; fi
    grep -q "release not found" "$work/gh.err" || fail "Cannot read $tag on GitHub: $(cat "$work/gh.err")"
    draft=none
}
require_unpublished() {
    read_draft
    [[ $draft != false ]] || fail "$tag is already published. Bump the app version for a new release."
}
check_source() {
    [[ $(git rev-parse HEAD) == "$commit" ]] && git diff-index --quiet HEAD -- &&
        [[ -z $(git ls-files --others --exclude-standard -- Sources Resources scripts Package.swift) ]] ||
        fail "Release inputs changed. Build from a clean commit."
}
# Other work may land on main between the steps; the release commit only has to stay part of it.
require_on_main() {
    case $(gh api "repos/$repo/compare/$commit...main" --jq .status) in
        ahead | identical) ;;
        *) fail "${commit:0:7} is not on main on GitHub." ;;
    esac
}
# The gate records each pass of the whole suite under the sources it ran on (git-hooks/suites.sh).
require_suite() {
    local source
    passed_before swift "$(swift_key "$commit")" && return
    source=$(git log -1 --first-parent --format=%h "$commit" -- \
        Sources Tests Resources Package.swift Package.resolved scripts/test.sh)
    fail "No pass of the whole suite is recorded for ${commit:0:7}. Run:
SPRAVA_FULL_SUITE=1 ./scripts/git-hooks/test-tree.sh $source"
}
# Compares the draft's assets on GitHub with the "<sha256>  <asset>" lines on standard input.
check_uploaded() {
    local expected asset uploaded
    gh release view "$tag" -R "$repo" --json assets > "$work/uploaded.json"
    while read -r expected asset; do
        uploaded=$(jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest' "$work/uploaded.json")
        [[ $uploaded == "sha256:$expected" ]] || fail "The draft's $asset is not the one that was prepared."
    done
}

prepare() {
    commit=$(git rev-parse HEAD)
    check_source
    [[ $(gh api "repos/$repo/commits/main" --jq .sha) == "$commit" ]] || fail "HEAD must match main on GitHub."
    [[ $(gh repo view --json nameWithOwner --jq .nameWithOwner) == "$repo" ]] || fail "Unexpected repository."
    require_unpublished
    tagged=$(git ls-remote origin "refs/tags/$tag" | cut -f1)
    [[ -z $tagged || $tagged == "$commit" ]] || fail "$tag already names another commit. Bump the app version."
    require_suite
    rm -f "$prepared"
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
    ./scripts/notarize-release.sh "$app" "$work" "$work/assets/$zip"
    "$tools_dir/bin/generate_appcast" --account "$account" --maximum-deltas 0 \
        --download-url-prefix "https://github.com/$repo/releases/download/$tag/" "$work/assets"
    feed="$work/assets/appcast.xml"
    "$tools_dir/bin/sign_update" --account "$account" --verify "$feed"
    signature=$(xmllint --xpath 'string(/rss/channel/item/enclosure/@*[local-name()="edSignature"])' "$feed")
    [[ -n $signature ]] || fail "The appcast lacks an archive signature."
    "$tools_dir/bin/sign_update" --account "$account" --verify "$work/assets/$zip" "$signature"
    check_source
    require_on_main

    # The draft names the commit; publish creates the tag, so a draft that fails its smoke check uses up no version.
    read_draft
    if [[ $draft == none || $(gh release view "$tag" -R "$repo" --json targetCommitish --jq .targetCommitish) != "$commit" ]]; then
        gh api "repos/$repo/releases/generate-notes" -f tag_name="$tag" -f target_commitish="$commit" --template '{{.body}}' |
            sed -E -f scripts/release-notes.sed > "$work/notes.md"
        if [[ $draft == none ]]; then action=create; else action=edit; fi
        gh release "$action" "$tag" -R "$repo" --draft --target "$commit" --title "Sprava $version" --notes-file "$work/notes.md"
    fi
    read_draft
    [[ $draft == true ]] || fail "$tag is not a draft on GitHub."
    gh release upload "$tag" -R "$repo" "$work/assets/$zip" "$feed" --clobber
    (cd "$work/assets" && shasum -a 256 "$zip" appcast.xml) > "$work/digests"
    check_uploaded < "$work/digests"
    mkdir -p "$(dirname "$prepared")"
    { echo "$commit"; cat "$work/digests"; } > "$prepared"
    echo "Sprava $version is a draft on GitHub; nobody is offered it yet."
    echo "Smoke check this build (docs/manual-checks.md, \"Releasing\"): $app"
}

# Someone who tried the build says so: by typing its commit here, or with --smoke-passed <commit>.
confirm_smoke() {
    local tried=${commit:0:7}
    if [[ -z $smoke_passed && -t 0 ]]; then
        printf 'Once the smoke check of %s has passed, type %s to publish it: ' "$version" "$tried"
        read -r smoke_passed || true
    fi
    [[ -n $smoke_passed ]] || fail "No smoke check confirmed. Try the build, then pass --smoke-passed $tried."
    [[ $smoke_passed == "$tried" ]] ||
        fail "The confirmation reads \"$smoke_passed\"; the draft of $version is $tried. Nothing was published; the draft stays."
}

publish() {
    require_unpublished
    [[ -f $prepared && $draft == true ]] ||
        fail "No draft of $tag, this checkout's version, was prepared on this Mac. Run ./scripts/release.sh prepare."
    commit=$(head -1 "$prepared")
    require_suite
    confirm_smoke
    require_on_main
    check_uploaded < <(tail -n +2 "$prepared")
    # A non-forced tag push binds the release to precisely the commit that produced the signed binary.
    git push origin "$commit:refs/tags/$tag"
    # The tag now names the commit. The target goes back to main: GitHub refuses, as "not found", to edit a release whose
    # target is an older commit once main's workflow files differ from it. That would also block a later withdrawal.
    gh release edit "$tag" -R "$repo" --draft=false --latest --target main
}

[[ $step == publish ]] || prepare
if [[ $step == publish || ($step == both && -t 0) ]]; then
    publish
else
    echo "Then publish it: ./scripts/release.sh publish --smoke-passed ${commit:0:7}"
fi
