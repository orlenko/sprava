#!/bin/bash
# Package a Developer ID signed app in an empty staging directory owned by release.sh.
set -euo pipefail
app=$1
work=$2
archive=$3
profile=${SPRAVA_NOTARY_PROFILE:-voiceislocal-notary}
ditto -c -k --keepParent "$app" "$work/submission.zip"
result="$work/notary.json"
if ! xcrun notarytool submit "$work/submission.zip" --keychain-profile "$profile" --wait --output-format json > "$result" ||
    [[ $(plutil -extract status raw "$result") != Accepted ]]; then
    id=$(plutil -extract id raw "$result" 2>/dev/null) || id=unavailable
    echo "Apple did not accept the release. Submission ID: $id" >&2
    exit 1
fi
xcrun stapler staple "$app"
ditto -c -k --keepParent "$app" "$archive"
ditto -x -k "$archive" "$work/assessment"
packaged="$work/assessment/$(basename "$app")"
xcrun stapler validate "$packaged"
spctl --assess --type execute --verbose "$packaged"
