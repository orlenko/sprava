# sprava

Life projects organized, one self-maintaining folder at a time.

Sprava keeps one binder per episode of a person's life and keeps it current, locally, on a Mac.
The plan is in [docs/](docs/): start with [docs/kickoff-summary.md](docs/kickoff-summary.md), then
[docs/mvp.md](docs/mvp.md). Decisions are logged in [docs/decisions.md](docs/decisions.md).

## Status

The MVP increments of docs/mvp.md section 5 are built. They reach `main` as a stack of pull requests: the
design docs and git hooks first, then the code, one layer at a time. Until the whole stack is merged, `main`
may hold only the docs, and the commands under "Build and test" need the code layers. The increments:

1. The Shelf and each binder's Now page, read-only.
2. The runtime: a LaunchAgent with a heartbeat, watchdog, breakers, the deadline sentinel and the daily
   summary, plus the outside watcher (docs/manual-checks.md lists the checks that need a person).
3. Adoption in place, the op log with the transaction guard, review cards, undo, the hub lane, the
   DASHBOARD.md switch, the manual addendum and the doctor.
4. MCP server and proposal tools; external-client registration is retired (D29). Assistant connects Claude inside Sprava.
5. The capture inbox: notes, however their text was produced, become code-built cards within a minute;
   files in a binder's `intake/` become filing cards.
6. The clerk: Apple's on-device model splits, dates and files notes, checked by code.
7. Reading intake: every file in a binder's `intake/`, and every message a mail monitor writes to
   `intake/mail/`, is read in a sandboxed helper (OCR included), then by the clerk; documents worth a careful
   reading wait for a connected brain (docs/adaptation-layer.md).
8. Templates for new binders (blank, tax year), and encrypted backup with offload (docs/backup.md).

Nothing touches a live binder until you adopt it in the app.

## Releases and updates

Download the signed Sprava app from [GitHub Releases](https://github.com/orlenko/sprava/releases/latest). Extract the ZIP, move Sprava to Applications and open it. Starting with 0.1.2, Sprava checks for updates automatically and asks before installing one. Choose **Sprava → Check for Updates…** for a manual check. Earlier versions need one manual installation to acquire the updater.

To publish from the release Mac, bump `CFBundleShortVersionString` in `Resources/App-Info.plist` and merge the release changes. Run `./scripts/release.sh` from that commit on main. It builds with Developer ID, signs the archive and update feed, and uploads both as a draft release that nobody is offered. Try that build, then type the commit that Sprava → About shows for it: the script tags the commit as `v<version>` and makes the release public. It refuses if no pass of the whole test suite is recorded for the commit. [Releasing](docs/manual-checks.md#releasing) has the steps for a run without a terminal, the smoke check, and what to do about a bad release. The Sparkle signing key lives in the release Mac’s Keychain under the account `ca.orlenko.sprava.updates`. Official releases use the release Mac’s `voiceislocal-notary` Keychain profile by default. Set `SPRAVA_NOTARY_PROFILE` to use another stored notarytool profile. Publication requires Apple’s acceptance, a valid stapled ticket, and a successful Gatekeeper check on the app extracted from the final ZIP.

After publishing, check the open to-dos in **Improvements** against the shipped version. Use **Mark Done** for each suggestion whose requested behavior you verified. Leave partial fixes and workarounds open. Keep the suggestions and any examples from binders out of public release notes.

## Build and test

Requires macOS 27, Swift 6.4 and Xcode (27.2 or later) selected with `xcode-select`. Command Line Tools alone
do not build the package.

```sh
./scripts/test.sh              # Swift Testing suites, on invented fixtures only
swift build
$(swift build --show-bin-path)/sprava shelf
$(swift build --show-bin-path)/sprava now ~/binders/kitchen-reno
./scripts/build-app.sh         # build/Sprava.app, signed (docs/manual-checks.md, "Signing"), not launched; replaced only when the build succeeds
./scripts/test-build-app.sh    # tests build-app.sh with stand-in tools
./scripts/fetch-restic.sh      # build/restic/restic, the pinned restic build-app.sh bundles; kept once fetched
./scripts/build-llm.sh         # build/llm/sprava-llm, the pinned llama-server build-app.sh bundles; kept once built
./scripts/restart-app.sh       # build, install in /Applications, restart background work and open
./scripts/make-app-icon.sh     # Resources/AppIcon: AppIcon.icns, and with Xcode Assets.car, from the sketches; run when they change
```

For a fresh machine, install Xcode from the App Store, open it once to accept its licence and install its components,
and select it (`sudo xcode-select -s /Applications/Xcode.app`; `xcode-select -p` then prints
`/Applications/Xcode.app/Contents/Developer`). Then install restic
(`brew install restic`, or set `SPRAVA_RESTIC` to its executable) for the tests (the app bundles the release that
`scripts/fetch-restic.sh` pins) and cmake (`brew install cmake`, which `scripts/build-llm.sh` needs to build
the pinned llama.cpp of the local model helper once), clone this repository, and run `./scripts/restart-app.sh`. The machine needs macOS 27, Swift 6.4 and Xcode. In the app, use
Health › Set Up Background Work and approve Sprava in Login Items, then create a binder with invented
notes and documents. Each machine has its own app state and background-work approval.

Run the same script after pulling changes; SwiftPM options pass through (`./scripts/restart-app.sh -c release`).
The build finishes before Sprava quits. If the app is open, a dialog lets you save unfinished notes and
wait for saves to finish before choosing Quit and Update; Cancel leaves the installed app running.
A failed build leaves the installed app running; a successful
update asks the new app to refresh already registered background work before starting it. Set `SPRAVA_INSTALL_DIR` to another writable
Applications folder if needed (for example `SPRAVA_INSTALL_DIR="$HOME/Applications"`). Run without sudo.

Developer commands (invented data only; `sprava dev` refuses any folder in lifeproj's registry):

```sh
sprava note "Call the notary by Friday"      # a typed note, as the app writes one
sprava clerk "Pay the plumber 625 dollars next week" --binder "rental=Rental on Elm Street"
sprava clerk-gate Tests/ClerkGate/fixtures.json   # the clerk's release gate
sprava dashboard <folder>                    # the DASHBOARD.md Sprava would write
sprava measures --days 30                    # the shadow run's measures (mvp.md 1.2)
```

The shelf lists binders made with New Binder and folders added with `sprava shelf add <folder>` or
File › Add Folder… in the app. Older binders come in one at a time that way. lifeproj's registry
(`$CMIRROR_CONFIG` or `~/.config/cmirror/config.toml`) is listed too, read-only, only when
`"showRegistry": true` is set in Sprava's `shelf.json`.
Sprava's own state lives in `~/Library/Application Support/Sprava` (`$SPRAVA_SUPPORT_DIR` overrides it).
