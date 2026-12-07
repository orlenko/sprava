#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
formatted=$(sed -E -f scripts/release-notes.sed <<'NOTES'
* Mention @orlenko in a title by @orlenko in https://github.com/orlenko/sprava/pull/12
* Another contributor by @example in https://github.com/orlenko/sprava/pull/13
* @orlenko made their first contribution in https://github.com/orlenko/sprava/pull/12
NOTES
)
test "$formatted" = '* Mention @orlenko in a title https://github.com/orlenko/sprava/pull/12
* Another contributor by @example in https://github.com/orlenko/sprava/pull/13
* @orlenko made their first contribution in https://github.com/orlenko/sprava/pull/12'
