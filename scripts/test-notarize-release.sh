#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tools" "$work/app/Sprava.app"
echo fixture > "$work/app/Sprava.app/binary"
export PATH="$work/tools:$PATH"
cat > "$work/tools/xcrun" <<'STUB'
#!/bin/bash
set -eu
case "$1 $2" in
    'notarytool submit')
        [[ $4 == --keychain-profile && $5 == "$EXPECTED_PROFILE" ]]
        printf '{"status":"%s","id":"invented"}\n' "$VERDICT" ;;
    'stapler staple') touch "$3/ticket" ;;
    'stapler validate') test -f "$3/ticket" ;;
    *) exit 1 ;;
esac
STUB
cat > "$work/tools/spctl" <<'STUB'
#!/bin/bash
set -eu
[[ $5 == */assessment/Sprava.app && -f $5/ticket && $GATEKEEPER == accept ]]
STUB
chmod +x "$work/tools/"*
run() {
    mkdir "$work/$1"
    ./scripts/notarize-release.sh "$work/app/Sprava.app" "$work/$1" "$work/$1/update.zip"
}
unset SPRAVA_NOTARY_PROFILE
export EXPECTED_PROFILE=voiceislocal-notary VERDICT=Accepted GATEKEEPER=accept
run default
export SPRAVA_NOTARY_PROFILE=alternate EXPECTED_PROFILE=alternate
run override
export VERDICT=Invalid
if run rejected; then exit 1; fi
test ! -e "$work/rejected/update.zip"
export VERDICT=Accepted GATEKEEPER=reject
if run gatekeeper-rejected; then exit 1; fi
