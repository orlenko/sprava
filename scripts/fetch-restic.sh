#!/bin/sh
# Fetch build/restic/restic, the backup engine build-app.sh bundles (docs/backup.md section 10): restic's own release for
# Apple silicon, at a pinned version and SHA-256, never the restic Homebrew happens to have. Also its licence, LICENSE.
# The hashes are GitHub's v<version> SHA256SUMS entry for the .bz2, and the LICENSE file at that tag. A download made
# by this same script is kept.
set -eu
cd "$(dirname "$0")/.."

version=0.19.1
sha256=7be0a144ccc377880f294204aa271d76e4b79554b42a751151d425ce6ebac143
license_sha256=6f08a01a9fab5b24e139a09f15cc24a73087c7bc09e3bacf099fdf2d767bf897
out="$PWD/build/restic"

key=$(shasum -a 256 < scripts/fetch-restic.sh | cut -d' ' -f1)
if [ -x "$out/restic" ] && [ -f "$out/LICENSE" ] && [ "$(cat "$out/stamp" 2>/dev/null)" = "$key" ]; then
    echo "fetch-restic: kept $out/restic (restic $version)"
    exit 0
fi
rm -rf "$out"
mkdir -p "$out"
fetch() {    # <url> <file> <SHA-256>
    curl -fsSL --proto '=https' --retry 3 -o "$2" "$1"
    got=$(shasum -a 256 "$2" | cut -d' ' -f1)
    if [ "$got" != "$3" ]; then
        rm -rf "$out"
        echo "fetch-restic: the SHA-256 of $1 is $got, not the pinned $3" >&2
        exit 1
    fi
}
fetch "https://github.com/restic/restic/releases/download/v$version/restic_${version}_darwin_arm64.bz2" "$out/restic.bz2" "$sha256"
fetch "https://raw.githubusercontent.com/restic/restic/v$version/LICENSE" "$out/LICENSE" "$license_sha256"
bunzip2 "$out/restic.bz2"
chmod 755 "$out/restic"
echo "$key" > "$out/stamp"
echo "fetch-restic: fetched $out/restic (restic $version)"
