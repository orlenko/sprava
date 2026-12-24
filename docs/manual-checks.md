# Manual checks

Checks that need a person at the Mac, because they register background work, show system prompts or need
a real sleep. Each names the spike it settles (architecture 13, item 39; mvp.md section 5). Use invented
binders only, for example copies of `Tests/SpravaCoreTests/Fixtures/*.json` in folders named after their
`meta.name`.

## Increment 2: the runtime

Run `./scripts/restart-app.sh` to build, install in `/Applications` and open the app (also after updates).
Alternatively, build with `./scripts/build-app.sh`, copy `build/Sprava.app` to `/Applications`, and open it.

### Signing

macOS keeps its record of Sprava's background jobs, launch constraint included, under the app's signer. An ad-hoc
signature changes with every build, so an updated ad-hoc build is refused at launch ("Launch Constraint
Violation") and background work stops. `build-app.sh` therefore signs the app and every helper with one
Apple-issued identity:

- With exactly one Developer ID Application or Apple Development identity in the keychain, it is used.
- Otherwise name one: `SPRAVA_SIGN_IDENTITY=<SHA-1 or name> ./scripts/build-app.sh`; `security find-identity -v -p
  codesigning` lists them. Never commit an identity, a team id or a fingerprint.
- The keychain that holds the identity must be unlocked: being listed by `security find-identity` does not mean
  `codesign` can use it, and a locked one fails with `errSecInternalComponent`.
- `SPRAVA_SIGN_IDENTITY=-` signs ad-hoc, for development only.
- Local development builds sign offline. Official releases request a secure timestamp and require notarization before publication.

On a Mac without an identity, install a bundle built and signed on one that has it, without building:
`./scripts/restart-app.sh --install <path to Sprava.app> --team <team id>`. The team id comes from the person who
signed it, not from the bundle. The script checks the copy where it is and again on the install volume: Sprava's
bundle identifier, a valid deep signature, an Apple-issued identity of that team, and the same team on every
executable. Then it asks Sprava to quit and installs it as an update does.

Both ways install only a team-signed app. Over an ad-hoc one, that is the intended move to stable signing; check
afterwards that Health shows the runtime running and that `runtime/watch.json` gets a new `ran_at` at the next
quarter hour. Over a team-signed one, the team must be the same: a move to ad-hoc or to another team is refused.

#### Moving a local development bundle to another Mac

For an official release, download the ZIP from GitHub Releases and open the extracted app normally.

1. On the signing Mac, after `codesign --verify --deep --strict build/<dir>/Sprava.app` passes, pack it with
   `ditto -c -k --keepParent build/<dir>/Sprava.app Sprava-<sha>.zip` (ditto keeps the signature and extended
   attributes; `zip` does not) and record `shasum -a 256 Sprava-<sha>.zip`. Send the zip, for example with
   `tailscale file cp Sprava-<sha>.zip <target>:`, and the checksum by a separate channel.
2. On the target Mac, receive it into an empty folder (`tailscale file get <folder>`), compare `shasum -a 256`
   with the recorded checksum, and unpack with `ditto -x -k Sprava-<sha>.zip <folder>`.
3. Check before trusting it: `codesign --verify --deep --strict <folder>/Sprava.app` passes, and `codesign -dv
   <folder>/Sprava.app` shows `TeamIdentifier=<team id>`. `spctl` rejects it as "Unnotarized Developer ID"; that
   is expected for a local development build.
4. Only when both checks pass, clear the download quarantine. `xattr -dr com.apple.quarantine` stops with
   "Permission denied" on `Contents/MacOS/restic`, which is read-only (0555), and leaves it quarantined, so clear
   that file on its own and restore its mode:

   ```sh
   app=<folder>/Sprava.app
   xattr -dr com.apple.quarantine "$app"            # fails on restic only
   chmod u+w "$app/Contents/MacOS/restic"
   xattr -d com.apple.quarantine "$app/Contents/MacOS/restic"
   chmod 0555 "$app/Contents/MacOS/restic"
   xattr -lr "$app" | grep -c quarantine            # 0
   codesign --verify --deep --strict "$app"         # still valid: modes and xattrs are not signed
   ```

5. Install with `./scripts/restart-app.sh --install <folder>/Sprava.app --team <team id>` from a checkout of the
   same main or later. Over a build of the same team the runtime restarts at once. Over an ad-hoc build it fails
   one launch on the old constraint and comes back within about 30 seconds, registered under the team.

The first move from ad-hoc to team-signed leaves the outside watcher behind for a while: macOS reuses its old
record, which still names the ad-hoc build, so its next run is refused and launchd's own repair fails. While Sprava
is open, Health registers the watcher again once it has missed two runs under a live runtime (issue #523), and the
run after that succeeds. To repair it at once instead:

1. `launchctl kickstart gui/$(id -u)/ca.orlenko.sprava.watch` twice. The first run is refused with a
   launch constraint violation; the second exits 78, after launchd has asked for a repair and macOS has dropped the
   watcher's record.
2. Quit Sprava normally (`osascript -e 'tell application id "ca.orlenko.sprava" to quit'`; unsaved drafts get their
   prompt), then `open /Applications/Sprava.app --args --refresh-background-registration`.
3. `launchctl print gui/$(id -u)/ca.orlenko.sprava.watch` shows `team-identifier` in its constraint. One more
   plain `kickstart` exits 0 and `runtime/watch.json` gets a new `ran_at`; so does the next quarter-hour run.

Later updates signed by the same team keep the constraint and need only step 5 above.

1. **Registration (spike c).** Open Sprava with neither job registered. It registers its background work
   without a prompt (decisions.md A19); within a minute Health shows "Runtime running". If macOS wants approval
   instead, Health and the binder page show one line with Open Login Items, and nothing opens by itself.
   Record whether one approval covers both the runtime and the outside watcher.
2. **Disk image refusal (spike c).** Open Sprava from the build folder mounted as a disk image, or from a
   quarantined copy in Downloads: Health must say "Move Sprava to Applications first", with a Restart button.
3. **Duplicate start.** Run `/Applications/Sprava.app/Contents/MacOS/sprava-runtime` in Terminal. It must
   exit at once; Health shows "duplicate starts refused 1".
4. **Freeze drill (M3 part 4).** `kill -STOP <pid>` (the pid is on the Health page). Within 5 minutes Health
   turns red, "Runtime not answering". `kill -CONT <pid>` and it recovers.
5. **Stop drill.** `kill -9 <pid>`. launchd restarts it within about 10 seconds; restarts today goes up.
6. **Restart (spike b).** With the runtime frozen (step 4), press Restart. Record whether `launchctl
   kickstart -k` restarted it, or the unregister and register fallback was needed.
7. **Notifications (spike h).** Allow notifications when asked. Health must show "Notifications allowed".
   Then turn them off in System Settings: within an hour Health shows "Alerts are off" in red. Record
   whether a notification posted by `sprava-runtime` appears under Sprava's name.
8. **Sleep and wake (spike i).** Sleep the Mac for 10 minutes. On wake Health shows "Waking up", then
   green; `runtime/jobs.log` has a `wake` line and a sentinel run right after it.
9. **Daily summary.** With an invented binder that has an item due today, the summary notification at 08:00
   says only counts, such as "1 due today".
10. **Outside watcher.** With background work on, quit the app, then stop the runtime's job by hand with
    `launchctl bootout gui/$(id -u)/ca.orlenko.sprava.runtime` while the watcher stays registered: within 15
    minutes one notification says background work stopped. `runtime/watch.json` records each run.
11. **Start at launch.** Quit the app, stop the runtime's job by hand as in step 10, then open the app: without
    a prompt, Health goes from "Starting background work…" to "Runtime running" within a minute. Health has no
    Turn Off.
12. **Update a running copy.** With background work approved, run `./scripts/restart-app.sh`. The replacement
    app renews its background registration before starting the new runtime. Check Health for a working
    connection and verify that the update did not produce a runtime launch-constraint crash.

## Releasing

From the release Mac, on a clean checkout of main that holds the new version number:

1. `./scripts/release.sh`. It checks that the whole suite passed on this commit, builds, signs, notarizes, and uploads
   the ZIP and update feed as a draft release. A draft is visible only to people who can write to the repository.
2. Smoke check that exact build: `./scripts/restart-app.sh --install build/Sprava.app --team <team id>` installs it as
   an update does. Health shows the runtime running and the new version, a binder opens, and what this release
   changed works. The update dialog itself cannot be tried before the release is public.
3. Type the build's commit at the prompt, as **Sprava → About** shows it after the dot. The script tags the commit
   and makes the release public. Any other answer leaves the draft.

An agent, or any run without a terminal, stops after step 1. Whoever did the smoke check then runs
`./scripts/release.sh publish --smoke-passed <commit>`. Main may have moved on by then; what is published is still
the prepared build. If the smoke check fails, merge the fix and run step 1 again: it replaces the draft under the
same version, and only a smoke check of the new build counts.

### Withdraw a bad release

A published version cannot be taken back from a Mac that installed it. Sparkle never installs an older build over
a newer one, and nothing can remove or disable a copy remotely.

1. **Stop offering it.** `gh release edit v<previous> -R orlenko/sprava --latest`. The feed address follows the release
   marked latest, so Macs on the previous version are told they are up to date, older ones are offered the previous
   version, and the download link gives it too. A Mac that already downloaded the update may still install it.
2. **Say so.** Put a line at the top of the bad release's notes. Leave its tag and files: the tag records what was
   shipped.
3. **Ship a higher version.** Revert or fix the change, bump the version and release again. This is the only way to
   repair Macs that already updated; they get it at their next daily check.

Someone who cannot wait can quit Sprava and replace it by hand with the previous ZIP. That is safe only if the bad
release did not change how Sprava stores its data; check that first. Never reuse the version number: `release.sh`
refuses one that is published, or whose tag names another commit.

## Increment 5: the capture inbox and the intake cards

Use an invented binder adopted in the installed app (never a live one).

1. **A typed note, no binder.** Inbox › type two lines › Save Note with "Not sure". Within a few seconds the
   Inbox shows one card, "Add 2 items from a note", from sprava, with no "unverified source" mark.
   `capture/journal.ndjson` has `ingested` and `unfiled` lines with ids only, never the text.
2. **A typed note into a binder.** Pick the invented binder and save. The card appears on that binder's page
   under "Waiting for your OK"; approve it and the items show in Someday (no deadline).
3. **A note from the terminal.** `sprava note "Invented line"` with no app involved: the card lands in the
   Inbox marked "unverified source", even with `--binder`.
4. **File it from the Inbox.** Choose a binder on an Inbox card and press File: the card moves to that
   binder's page.
5. **The one-minute measure.** In `runtime/jobs.log`, each `capture` line's `slowest_s` stays under 60.
6. **An intake file.** Copy an invented PDF into the binder's `intake/`. Within a minute a card "File … from
   intake" shows the name, date, size and digest. Change the folder field to `letters`, approve: the file is
   now in `letters/`, gone from `intake/`, and Recent changes lists the filing.
7. **A file that changes.** Copy a file into `intake/`, wait for its card, then overwrite the file. Approving
   the old card is refused; within a minute a new card replaces it.
8. **Files left alone.** `.DS_Store`, `intake/_converted/`, links in `intake/`, and a mail monitor's
   `intake/mail/.env` and `state.json` never get a card.

## Increment 7: reading intake

Use an invented binder adopted in the installed app, with invented documents only.

1. **A letter is read.** Copy an invented one-page PDF notice into `intake/`. Within a minute or two its card
   shows "begins: …", the dates and amounts code found, and "How did it reach you?". Within a few more
   minutes (the clerk runs in the background) the card is replaced by "File “<title>” and add N items",
   with the clerk's summary and dated items.
2. **A scan.** Photograph an invented printed page and drop the JPEG in `intake/`: the card says "read from a
   scan" and shows the text's first words.
3. **An email from a mail monitor.** Write `intake/mail/2026-10-01_1_test.md` with front matter (`subject`,
   `from`, `date`) and a body, plus `intake/mail/2026-10-01_1_test attachments/` with an invented PDF. One
   card files both; it does not ask how the message came.
4. **A file that cannot be read.** Drop a file of random bytes named `x.pdf`: a card "Held: … was not read"
   says why.
5. **The channel answer.** File a card with "on paper, scanned" picked: the document in `catalog.json` has
   `provenance.obtained.channel: paper`.
6. **A careful reading.** An invented by-law appears under Inbox › "Worth a careful reading". No brain gets
   intake documents until the person can mark one as not private (issue #283). With an invented legacy client
   fixture that has document access and a binder at full disclosure, ask it to look at the documents waiting. `list_readings` lists none, and the by-law stays in the Inbox for the person. With "May read
   documents" off, `read_document` is refused for that reason.
7. **Logs.** `runtime/jobs.log` has `intake carded=… held=…` and `clerk document outcome=… class=…` lines
   with counts only: no names, titles or text.

## After a Claude Code update: does a session still start

Claude Code updates itself, and a version that renames a tool or an option would stop every binder's turn at its
start. One test starts the installed program with Sprava's whole launch (arguments, environment, sandbox profile,
Sprava's own tools) and checks that Sprava's reader accepts the session's start, for a binder's session, one with
the person's skills, one with a plugin and an MCP server of theirs (invented ones; the server needs
`/usr/bin/python3`), one kept inside its binder, and the tool-free one of the sign-in check. It asks nothing of a
model and needs no sign-in:

    SPRAVA_REAL_CLAUDE=~/.local/bin/claude ./scripts/test.sh --filter RealCLIStartTests

Without the variable the test is skipped, so the hooks never run it. It passed with 2.1.332 on 2026-11-29.

A second suite goes on through real turns, which do ask a model, on an invented binder. One turn runs a command,
edits a file, writes outside the binder, calls an MCP server and a skill of the person's (invented ones), one of
Sprava's own tools, a subagent and a site through Sprava's proxy; the next turn resumes that session; another leaves
a command running after its reply; another is stopped while a command runs. It needs a Claude Code configuration
folder that is signed in, and spends a little of that account:

    SPRAVA_REAL_CLAUDE=~/.local/bin/claude SPRAVA_REAL_CLAUDE_SIGNED_IN=~/.claude ./scripts/test.sh --filter RealCLITurnTests

`SPRAVA_REAL_CLAUDE_MODEL=opus` runs it with another model than haiku. When a turn fails, `SPRAVA_REAL_CLAUDE_FRAMES=1`
reads the first turn frame by frame and fails with the kinds of the frames, the last being where Sprava's reader
stopped. Three things differ from the app, all for the sign-in: the session uses the named configuration folder, the
person's home and their user name, where the app gives it a folder and a home of its own and hands it Sprava's token
on a pipe. So this does not check the sign-in Sprava keeps, nor the person's real plugins and servers. It passed with
2.1.332, haiku and opus, on 2026-11-30.

`RealAppToolsTurnTests`, with the same two variables, runs one real turn with every one of Sprava's own tools and
the session's rules as the app writes them, on an adopted invented binder, and checks that a to-do the turn adds
arrives in the binder. The model's service checks each tool's description and schema before it answers, so a tool
it refuses shows here and not as a failed turn in every binder. It passed with haiku and opus on 2026-11-30.

A third starts a session with what this Mac's person really keeps: their folders, installed plugins and MCP servers,
and the environment their shell exports. It asks nothing of a model, but it starts their servers, as each of their
terminal sessions does, so it has a switch of its own. Its invented folder names one more server in a `.mcp.json`,
whose program is no server: the session has to list it. It fails when Sprava's reader refuses the start, a server
of the person's did not connect or the folder's server is not listed, and prints how many plugins, skills and tools
the session listed and each server's state:

    SPRAVA_REAL_CLAUDE=~/.local/bin/claude SPRAVA_REAL_PERSON_SETUP=1 ./scripts/test.sh --filter RealPersonSetupTests

With `SPRAVA_REAL_CLAUDE_SIGNED_IN` and a line of your own in `SPRAVA_REAL_PERSON_LINE`, the same suite also runs
one whole turn with that setup in an invented folder and prints the reply, which is how to find out whether one of
your servers or a plugin's skill works in a binder's session before a build is installed. On 2026-11-30 this found
that a browser could not start inside the session's sandbox, which an open session no longer has (decisions.md D58).
`SPRAVA_REAL_PERSON_EXPECT` names text the reply has to contain. With an invented server:

    SPRAVA_REAL_CLAUDE=~/.local/bin/claude SPRAVA_REAL_PERSON_SETUP=1 SPRAVA_REAL_CLAUDE_SIGNED_IN=~/.claude \
        SPRAVA_REAL_PERSON_LINE='Call the tool of the server named notes and answer with what it returned.' \
        SPRAVA_REAL_PERSON_EXPECT=bittern ./scripts/test.sh --filter RealPersonSetupTests

A fourth runs Sprava's launch through the person's account router (decisions.md D61), with nothing changed for the
test: a session without tools, whose second turn has to remember the first, and a binder's session whose second
turn asks the router for another account and has to remember the first. It spends a little of whichever account
the router picks, and removes both sessions' records from the person's Claude Code folder afterwards. Run it after a change to
the launch, an update of the router or of Claude Code:

    SPRAVA_REAL_AIQ=~/.local/bin/aiq ./scripts/test.sh --filter RealRouterTurnTests

`RealRouterDriverTests`, with the same switch, asks the one question Sprava asks before it turns the router on,
through the driver the app uses. Both passed with aiq 0.9.2 and CLI 2.1.336 on 2026-12-04.

`RealRouterCodexTests`, with the same switch, runs a Codex session through the router (decisions.md D62): its
first turn has to take Sprava's instructions and call a tool Sprava serves, its second asks the router for another
account and has to remember the first. It removes the thread's record from the person's Codex folder afterwards.
`RealRouterCodexDriverTests`, with the same switch, runs one turn through the driver the runtime uses, with Sprava's
instructions for a Codex session as they are: the reply has to be the one object Sprava reads, and its content has
to come from a to-do tool served as Sprava's are. All passed with aiq 0.9.2 and codex-cli 0.174.0 on 2026-12-04.

## Unfinished work

Use invented text in an Inbox note, a binder note, a To-do draft, an item edit, a review-card edit, a filing answer,
the binder's instruction line, the conversation composer and an edited task suggestion.

1. Visit another page and return: every draft is still present.
2. Close the window or quit: **Keep Working** leaves the words in place; closing without saving takes
   a separate explicit choice. Opening an editor without changing it does not prompt.
3. Save an edit or note, then immediately try to quit: the app refuses to close until the runtime acknowledges it.
   A failed save keeps the draft. A successful save no longer needs the unfinished-work prompt.
4. With two windows, quitting checks both. Closing one checks that window, and preserves the other.

## The weekly fault drill (mvp.md 1.2, M3 part 4)

1. **Freeze.** `kill -STOP <pid>`: within five minutes Health shows red "runtime not answering"; `kill -CONT <pid>`.
2. **Stopped.** Add `{"drill_exit_at_start": true}` to `developer.json` in Sprava's folder and press Restart on
   Health: the runtime exits at every start before its lease, launchd keeps restarting it, and within five
   minutes Health shows red with a rising restart count. Remove the setting afterwards.

## Retired external Claude Code setup (D29)

Use invented support state only; never test this against a personal Claude profile. The automated fixtures are
`BrainsModelTests` and `ExternalRegistrationRetirementTests`.

1. A fresh **Settings › Assistant** offers private Claude setup and no external-client registration or document grant.
2. An invented legacy `claude-code-1` record is revoked when Assistant opens. Its token stops working; another
   invented client remains unchanged and has only Disconnect. Reopen Assistant: the profile-cleanup explanation
   remains. A failed withdrawal is shown even after access has ended.
3. Personal config files are never opened or changed. The old installer recorded no profile destination,
   so remove a leftover entry manually only after checking its command points into Sprava's `sprava-mcp`
   helper and its arguments are `--client claude-code-1`. A shared entry name is insufficient evidence.
4. Claude setup and binder connections inside Sprava still work. The retired `claude-mcp-probe.sh`, which
   launched personal Claude sessions, is gone; it is not a test of the in-app agent's attested MCP tools.
