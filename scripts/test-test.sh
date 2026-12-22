#!/bin/sh
# Checks that test.sh fails, rather than skips the backup tests, when there is no restic. `swift` and `xcrun` are
# stand-ins; nothing is built. Run: ./scripts/test-test.sh
set -eu
scripts=$(cd "$(dirname "$0")" && pwd -P)
root=$(mktemp -d "${TMPDIR:-/tmp}/sprava-test-tests.XXXXXX")
trap 'rm -rf "$root"' EXIT
unset SPRAVA_RESTIC
mkdir "$root/bin" "$root/with-restic"
printf '#!/bin/sh\necho "restic: $SPRAVA_RESTIC"\necho "Test run with 2 tests in 1 suite passed"\n' > "$root/bin/swift"
printf '#!/bin/sh\necho "$0"\n' > "$root/bin/xcrun"
printf '#!/bin/sh\n' > "$root/with-restic/restic"
chmod +x "$root/bin/swift" "$root/bin/xcrun" "$root/with-restic/restic"
fail() { echo "FAIL - $1"; cat "$root/out"; exit 1; }

PATH="$root/bin:/usr/bin:/bin" "$scripts/test.sh" > "$root/out" 2>&1 && fail "no restic: the run passed"
grep -q "restic not found" "$root/out" || fail "no restic: the message does not name it"
if grep -q "Test run with" "$root/out"; then fail "no restic: tests ran"; fi
SPRAVA_RESTIC="$root/gone" PATH="$root/bin:$root/with-restic:/usr/bin:/bin" "$scripts/test.sh" > "$root/out" 2>&1 \
    && fail "SPRAVA_RESTIC names a missing file: the run passed"
PATH="$root/bin:$root/with-restic:/usr/bin:/bin" "$scripts/test.sh" > "$root/out" 2>&1 || fail "with restic: the run failed"
grep -q "restic: $root/with-restic/restic" "$root/out" || fail "with restic: the tests are not told which"
grep -q "^All test runs passed: 2 tests" "$root/out" || fail "with restic: no summary"
echo "ok   - test.sh needs restic"
