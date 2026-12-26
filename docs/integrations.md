# Importers and exporters

Status: draft for the author, 2026-10-07 (decisions.md P17). It formalizes what binders do ad hoc today: a mail
monitor configured in a binder's `scripts/` folder, a work-tracking service an agent remembers to check, and
email drafts an agent writes when asked. Nothing here is built yet. Examples are invented.

## 1. The idea

An **integration** connects one binder to one outside system, in one direction.

- An **importer** brings material in: mail from one label, updates from one work-tracking account, files
  from one watched folder. It writes into the binder's `intake/`, and the adaptation layer reads what lands
  there like any other file (`docs/adaptation-layer.md`).
- An **exporter** takes approved instructions out: create an email draft, post an update, write a calendar
  file. It reads instructions from the binder's `outgoing/` and acts on them only after the person approved
  them.

Each integration is an instance of a **plugin**, a kind of integration Sprava knows how to run: the IMAP
importer, the monday.com importer, the IMAP draft exporter. The binder says which integrations it has and how
they are set; Sprava runs them. What an agent once had to remember becomes structure the binder carries.

Today's example, invented: a binder `rental-elm-street` reads the mail label `Labels/Elm-Street` with a
monitor configured in `scripts/mail/.env`, gets its building manager's updates from a work-tracking service
that the agent checks when it remembers, and has the agent write reply drafts when the person asks, using the
same `.env`. After this design: two importers and one exporter, each visible on the binder's page, each with
a health line, none relying on memory or hand instructions.

The hub lane is already such a pair, built in: the drain imports check-offs, the publish exports the agenda
slice (binder-v0 §8). It can be described as built-in integrations later without changing its behaviour.

## 2. Principles

1. **Configuration in the binder, secrets never.** What a binder is connected to (which label, which board,
   which draft folder) is part of the binder's knowledge and travels with it. Credentials never do: they live
   in the Keychain under an account entry, and the binder names the account. Today's `scripts/*/.env` files
   hold passwords in plain text inside the binder, where backups, terminal agents and any brain with shell
   access can read them.
2. **Plugins are installed in Sprava, never found in a binder.** Sprava runs no code that lives inside a
   binder (decisions.md F9). A binder can only name a plugin Sprava already has. Built-in plugins come
   first; outside plugins, if ever, are separate executables with a manifest, run sandboxed with the network
   hosts they declare.
3. **Importers only add to `intake/`.** They never touch the catalog. Everything they bring is read, carded
   and approved like any other intake file, and carries how it was obtained (P16): `channel` (`email`,
   `service`), `from`, and the integration's id.
4. **Exporters act only on approved instructions, and never send on the person's behalf.** The email
   exporter creates a draft; the person sends it from their mail app. Every external effect is recorded in
   the binder's history and counted in the inventory of what leaves the Mac (decisions.md A7).
5. **Each integration is a runtime job** with a time budget, a breaker and a Health line (architecture 3.4),
   and its cursor (the last message seen, the last update read) is kept in Sprava's own state, outside the
   binder.
6. **One account, many binders.** An IMAP account or a service account is set up once; each binder's
   integration names it and adds its own filter (a label, a board).

## 3. Where it lives

```
<binder>/
  intake/                     importers write here; the adaptation layer reads it
    mail/                     the IMAP importer's files (one message: the .eml and a folder of attachments)
  outgoing/                   instructions for exporters (visible, so agents and the person can write one)
    <id>.json                 an instruction waiting for approval
    done/<id>.json            an instruction carried out, with its result
  .sprava/integrations.json   which integrations this binder has, and their settings (no secrets)

Sprava's own state:
  accounts.json               account entries (kind, host, user name), each with a Keychain item for its secret
  integrations/<binder-id>/   each integration's cursor and last result
```

`.sprava/integrations.json`, invented:

```json
{
  "format_version": "0",
  "integrations": [
    {"id": "mail-in", "plugin": "imap-import", "account": "mail-1",
     "folder": "Labels/Elm-Street", "filter": {"since": "2026-10-01"}, "mark_read": false},
    {"id": "tracker-in", "plugin": "monday-import", "account": "tracker-1",
     "boards": ["1234567890"], "include": ["updates", "status_changes"]},
    {"id": "mail-drafts", "plugin": "imap-draft-export", "account": "mail-1", "drafts_folder": "Drafts"}
  ]
}
```

`outgoing/` is a binder folder. It is named so that it does not collide with the hub spool's `outbox/`
(binder-v0 §8), which lives outside every binder and is a different thing (decisions.md P18).

binder-v0 does not allow these writes yet. Before any integration is built, its folder table (§3.2) and its
write rule (§9.7) gain two entries: an importer may create new files in `intake/`; and `outgoing/` holds
instructions that people and agents write, which an implementation reads, and moves to `outgoing/done/` with
their result once carried out. It writes nothing else there. Until then an implementation leaves `outgoing/`
alone.

## 4. Importers

### 4.1 IMAP, with a filter (built in)

What `imap-extract` does today, kept: one folder or label per integration; IMAP IDLE for prompt arrival, with
a periodic sync as the guarantee; a UID cursor; a first run that starts from the newest message instead of
importing the whole history; mail left unread on the server unless the person asks otherwise; STARTTLS for a
local mail bridge.

What changes inside Sprava:

- The original message is kept as an `.eml` file, so nothing is lost to the Markdown conversion and the
  Message-ID survives for replies (4.4, 5.2). The adaptation layer's email adapter reads the `.eml`.
- Files are written atomically (a temporary name, then a rename), so the intake watcher never reads half a
  message, and a message's attachments are written before the message itself.
- A filter beyond the folder: sender, subject words, a date floor, all applied after fetching.
- A local mail bridge's self-signed certificate is pinned on first use instead of accepting every
  certificate.
- The password is read from the Keychain; nothing is read from `.env`.

Mail the person wrote (issue #594): what it asks is for others to do. The person's own addresses are the account
names of their email connections that are addresses, and the other addresses they list in a connection's setup
("Your other addresses"), across all binders. A message whose From is one of them, sent to someone else, is
read and filed as any other, but the clerk proposes no to-dos from it, adds no reply item and asks for no careful
reading; its card says "You wrote this to …, so no to-dos are proposed from it." A note the person mailed only to
themselves, or with no To, is read as before.

Implementation: a Swift port inside the runtime, reusing `imap-extract`'s logic and tests (about 800 lines of
Rust in `orlenko/homebrew-tap`), rather than running the binary as a subprocess. The binary writes in place,
drops the original message and keeps its own `.env` and `state.json`, all of which this design replaces.

### 4.2 monday.com (built in)

In a writable binder, open Settings → Scripts and Imports → Manage Actions → Add Monday.com.
Enter the numeric board ID (after `/boards/` in the board URL) and a personal API token that can read
that board and its updates. Save, then choose Run Now. Enable Run daily for a scheduled import on
this Mac. The action’s history shows the outcome, and Health lists a daily action whose last run failed
until a run works. Removing the action removes its saved token and
history and leaves imported files in place.

The runtime reads [board updates](https://developer.monday.com/api-reference/reference/updates) through
the Monday.com API. The first run imports the latest 25 top-level updates. Later runs page back to the
last imported update. Each update becomes a Markdown file in `intake/` with the board, item and update IDs,
author, timestamp and plain text. The importer leaves replies, attachments and status changes on Monday.com.
It never posts to a board.

The board setting, import position and schedule belong to this Mac. The token stays in the Mac’s Keychain.
Sprava sends the token and the board query to the Monday.com API directly and refuses redirects. No binder
text goes to Monday.com. Partial responses, an inaccessible board, a missing previous update, or more than
40 pages of backlog stop the import without advancing the position. In that case, check for missed updates
on the board before starting a new import. A conflicting intake file is never overwritten.

### 4.3 A watched folder (built in, later)

A folder outside the binder (a scanner's output, a downloads subfolder) whose new files are moved into the
binder's `intake/`, with `obtained.channel` set from the integration (`paper` for a scanner's folder).

### 4.4 What every importer records

Each imported file carries, in a sidecar the adaptation layer reads: the integration id, the outside system's
own id for the thing (a Message-ID, an update id), `obtained.channel`, `obtained.from`, and when it was
received. The outside id is what lets an exporter answer the right thing later, and what lets the importer
skip duplicates after a restore.

### 4.5 A calendar (built in)

In a writable binder, open Settings → Scripts and Imports → Manage Actions → Add Calendar. Paste the
calendar's iCalendar address, `https://` or `webcal://`: in Google Calendar, the "Secret address in iCal
format" of the calendar's settings; in Apple's Calendar, the link of a calendar shared as public. Save, then
choose Run Now. A new calendar runs daily unless you turn that off.

An import leaves one Markdown file in `intake/`, never one per event: every repeating event with its next
date, however far off, and any other event of the next 12 months, with its title, place and time. The first run lists them
all. A later run writes a file only when an event was added, changed, moved or removed; it says what changed
and lists everything again, so the newest file is enough to plan from. A date that went by is no change.
Descriptions, guests and alarms are not imported. An event whose date or repeat rule Sprava cannot read is
named in the file under "Look these up in the calendar".

Whoever has the address can read the calendar, so it stays in the Mac's Keychain (`org.sprava.calendar`), as
Monday.com's token does, and out of the binder, the run history and errors. Sprava only reads: it follows a
redirect to another https address and to no other. A file that is not a whole calendar, is over 16 MB, or has
more than 5,000 events coming up imports nothing and leaves what the last run knew as it was. Saving another
address starts over with a full list. Titles and next dates of the listed events are kept in Sprava's own
state, to compare the next run with.

## 5. Exporters

### 5.1 The outgoing folder

An instruction is a small JSON file in the binder's `outgoing/`. It can come from three places:

- an approved card: the clerk classifies an email as "action needed: reply" (P13), a smarter model drafts the
  reply, and the card offers "create this draft";
- a connected brain, through a new MCP tool that writes an instruction as a proposal;
- the person, or an agent working in the binder, writing the file directly.

Whatever its origin, an instruction in `outgoing/` is a request, never an order. The runtime turns it into a
card; only when the person approves the card does the exporter run. A file an agent wrote by hand is shown as
"not written by Sprava", as foreign proposal files are today. After the exporter runs, the instruction moves
to `outgoing/done/` with its result, and the binder's history gets one log entry ("draft created: subject").

A crash can come after the outside system acted and before the instruction moved. So every exporter is safe
to retry: before it acts, it records the instruction's id as started in Sprava's own state, and it marks
what it creates with that id. An instruction found started is first looked for at the destination; if it is
there, the result is recorded and nothing is created again.

An instruction, invented:

```json
{
  "format_version": "0",
  "exporter": "mail-drafts",
  "action": "create_draft",
  "to": ["manager@example.com"],
  "subject": "Re: Heater repair at Elm Street",
  "in_reply_to": "<message-id of the imported email>",
  "body_markdown": "Thank you, Thursday works. ...",
  "attachments": ["documents/heater-quote.pdf"]
}
```

### 5.2 IMAP draft (built in)

Builds a MIME message (plain text, and HTML from the Markdown), sets `In-Reply-To` and `References` from the
imported message so the draft threads in the person's mail app, attaches files only from the binder's own
document folders, and appends it to the account's drafts folder with the `\Draft` flag. It never sends: there
is no SMTP in Sprava. The result records the draft's UID and the folder. The draft's Message-ID is made from
the instruction's id, so a retry first searches the drafts folder for it (`UID SEARCH HEADER Message-ID`)
and appends only when it is not there.
Each draft is a card the person approves first, whether a command or the binder's conversation proposed it;
it may attach private documents, each marked private on the card, at most 18 MiB together before encoding
(decisions.md D41).

The message itself is written by `MailDraft` (`Sources/Capture/Mail/MailDraft.swift`), a pure value with no I/O
and, so far, no caller; it serves an IMAP append or an `.eml` file opened in Mail alike (`X-Unsent: 1`). Its
strings may come from a model or a document, so it refuses, with an error that names the field and never the
value: an address that is not exactly one well-formed ASCII address or holds `=?`, `%` or `!`, a display name
with `@`, a Message-ID, In-Reply-To or References
entry not shaped `<left@right>`, any control or line-breaking character in a header, and a file name with a
control or direction character (only its last path component is used). Every header line is ASCII: non-ASCII
subjects and names are UTF-8 encoded words, file names RFC 2231 with an ASCII fallback, folded at 78 columns.
The body is quoted-printable UTF-8 text, attachments base64 at 76 columns in `multipart/mixed`, under a boundary
that starts with `=_` and is checked against every part. Attachments over 18 MiB together (or another given
limit) are refused, never cut.

How a draft goes from a card to the server:

1. **The card.** A draft card holds the draft's fields: recipients, subject, plain-text body, the binder documents it
   attaches, each marked private when it is, and the message it answers, if any. Whoever proposes it, whether the
   person in the app or the binder's conversation (D41), only proposes: nothing is built or sent until the card is
   approved. The card shows each field as inert text (binder-v0 §3.4). Approving it applies one op to the binder: a
   log entry naming the recipients and subject, never the body.
2. **At approval.** The message is built then by `MailDraft`: the attachments read from the binder's own document
   folders through the safe reader, their sum at most 18 MiB, and a Message-ID made from the card's id. The bytes are
   kept in a private request in the support folder (`capture/draft-requests/`), so what is placed is exactly what was
   approved, even if a document changes later. The approval and the request are one step: a request is written
   only for an approved card, and a card whose message cannot be built is not approved and says why.
3. **Placing it.** A runtime job takes each waiting request and places it with `IMAPDraftAppend` over the binder's
   email connection, with its password from the Keychain, in the folder the server marks `\Drafts`, or in the one the
   person chose in the binder's email settings when the server marks none or several. That is the step that leaves the Mac (A7). A retry, after a
   failure or a restart, finds the earlier draft by its Message-ID and appends nothing. On success the request is
   removed and the binder's page says where the draft is ("In Drafts on mail.example.invalid"). On a failure that
   may pass (the server, the network, a usage limit) the request waits for the next run. On one that will not (the
   sign-in refused, no Drafts folder found, the connection removed) the page says so, with Try again and Discard, and Health
   counts it;
   discarding removes the request and leaves the log entry, which says the draft was approved, not placed.
4. **Never.** No SMTP, no send, no change to a message already on the server, and no draft for a binder with no
   email connection.

### 5.3 Later exporters

- monday.com: post an update on an item, after approval.
- Calendar (reading one is built, 4.5): write an `.ics` file for a deadline, for the person to open.
- Others when a binder needs them, each a plugin with a small instruction schema.

## 6. In the app

- **Accounts** (Settings): add an IMAP account or a monday.com token once; Sprava stores the secret in the
  Keychain and tests the connection.
- **Connections** (each binder's page): the binder's importers and exporters, each with its last run, its
  health colour, and buttons to pause or remove it; "Add connection" picks a plugin and an account and asks
  for its filter.
- **Moving from today's setup:** the adoption survey already counts credential files in a binder
  (binder-v0 §9.2). For a binder whose `scripts/` holds an IMAP `.env`, the Connections page offers to set up
  the same integration; the person enters the password again into Sprava, then stops the old monitor and may
  delete the `.env`. Sprava never reads the password out of the file.

## 7. Security and privacy

- Credentials only in the Keychain; never in a binder, a log, a card or an MCP answer.
- An exporter's output leaves the Mac: it is listed in the inventory of what leaves (A7) and counted on the
  Health page by integration, never by content.
- Importers bring other people's text into the binder, so everything they bring is private by default and
  is read by the clerk on the device; a smarter model sees it only as P13's escalation allows.
- An instruction can only attach files from the binder's own document folders, checked after resolving
  links, so a crafted instruction cannot mail out another binder's documents or a file elsewhere on the Mac.
- An exporter never runs without an approval from the app, by the same rule that guards every op
  (architecture 4.6).

## 8. Questions for the author

1. Is this in the MVP, or the first feature after it? The IMAP importer and the draft exporter would replace
   habits used daily; the monday.com importer replaces a habit that currently depends on an agent's memory.
2. Should integration settings live in the binder (`.sprava/integrations.json`, travels with backups and
   restores) as proposed, or only in Sprava's own state?
3. Answered 2026-10-07: the visible folder is `outgoing/`, not `outbox/`, so it does not collide with the
   hub spool's `outbox/` (decisions.md P18).
4. Port `imap-extract` to Swift inside Sprava (recommended), or extend the Rust tool and run it as a
   supervised subprocess?
