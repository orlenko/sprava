# Remote access: the binders from another device

Status: decided 2026-12-03 (decisions.md D60); the first step (section 4) is built. Examples are invented.

## 1. What it is for

Sprava runs on the person's Mac at home, where the binders are, and most of what feeds a binder already arrives
there by itself (mail, the watched folders, the phone's notes). The person is often elsewhere, with another
computer or only a phone. Remote access is a web page, reachable from the person's own devices over their private
network, in which they see their binders and talk to a binder's Claude as they do in the app. The case it is built
to: on the road with a phone, the person tells a binder "prepare a brief for tonight's meeting", and reads the
answer.

It is not the companion (`docs/companion.md`). The companion is a to-do list that works offline and through a relay
on the public internet, so nothing on that route can read it and the phone can only do a few things. Remote access
reaches the Mac directly, works only while the Mac is on and the device is on the private network, and does what
the app does. Both stay.

## 2. The route

```
phone or laptop ── the private network (Tailscale) ──> `tailscale serve` on the Mac ──> 127.0.0.1:<port>, the runtime
```

- The runtime listens on the Mac's loopback address only, and only when the person turned remote access on in
  Settings. It never listens on another address, and Sprava opens nothing to the public internet.
- The person's Tailscale publishes that port inside their tailnet with `tailscale serve`, which also provides
  HTTPS and the name. Sprava shows the command to run; it does not drive Tailscale. When the person asks, Settings
  fills in the Mac's name and the login from `tailscale status`, which changes nothing. Tailscale Funnel, which
  publishes to the internet, is not used: a request that arrives without a tailnet identity is refused (section 3).
- The listener is in the runtime, next to the door the app uses, because every request needs the routing that door
  has: the mail connection, then the conversation, then the single writer (`XPCService.handle`). The server's code
  is in `Services`; `sprava-runtime` starts it.
- The pages are static files shipped inside the app and served by the same listener. No third-party script, no
  analytics, a strict content security policy, `Referrer-Policy: no-referrer`, and `Cache-Control: no-store` on
  every answer that carries a binder's content.
- The server is small and its own: HTTP/1.1 over a loopback `NWListener`, one request per connection. Before
  anything is parsed as a request it holds to limits: 16 KiB of headers, 5 MiB of body (the conversation's own
  limit), 16 connections at once, 30 seconds to send a request. A request that fails a check of section 3 is
  refused there and never reaches a queue. The new reads of section 4 run off the single writer's queue, so a
  phone that reloads its list does not hold up the app or a job; the commands that write join that queue in turn,
  as the app's do.
- State: whether remote access is on, the port, the name and the login are Sprava's settings, changed from the app;
  the runtime starts and stops the listener when they change. The devices let in are a file of their own in the
  support folder, written by the runtime only: the app adds and removes a device through a command.

## 3. Who is let in

`GET` serves the static pages and nothing else. Everything that reads or changes a binder is a `POST` with a JSON
body (a part of a file, section 4, is a `POST` of its bytes), and must pass all of these; a request that fails one gets a bare refusal that says nothing more.

1. **The name.** `Host` is the tailnet name the person entered in Settings. This stops a web page elsewhere from
   reaching the port through a name of its own (DNS rebinding).
2. **The tailnet identity.** `tailscale serve` adds `Tailscale-User-Login` and removes any copy a client sent. It
   must equal the login the person entered in Settings, compared as plain ASCII without regard to case; a value
   in any other form (Tailscale may encode one that is not ASCII) is refused. A tagged device or Funnel traffic
   has no such header and is refused. Someone the Mac was shared with does get one, their own, and is refused by
   the comparison.
3. **The device.** Settings › Remote shows a link with a one-time key, also as a QR code. The key is in the
   link's fragment, which a browser never sends to a server and which no preview or prefetch can use up: the page
   reads it, removes it from the address bar, and sends it in a `POST` that passes checks 1, 2 and 4. A key works
   once and for ten minutes, and Sprava keeps only its hash. The key is a code of ten letters and digits (50
   random bits), shown beside the QR code too: a device with no camera opens the page, which asks a device
   without a cookie for the code, and its person types it. A guess must pass checks 1, 2 and 4 first, so it comes
   from the person's own tailnet identity or from another account on the Mac, and ten minutes at the listener's
   16 connections do not find one code in 2^50. (A program that reads the support folder could search a key's
   hash within its ten minutes; such a program already runs as the person.) A device that is signed in can ask for a key for one more
   (`new_device`), so the laptop at work is signed in from the phone with nobody at the Mac: that device can
   already do what the person can. The answer sets a cookie (`__Host-` prefixed,
   `HttpOnly`, `Secure`, `SameSite=Strict`, 128 random bits), valid until the person removes that device in
   Settings; Sprava keeps only its SHA-256, so its state holds nothing that signs a device in. The header of
   item 2 alone is not enough, because another account on the Mac can reach the loopback port and write that
   header itself.
4. **The origin.** `Origin` is exactly `https://` and the same name, on every `POST`. The cookie alone does not
   tell this page from another service on the same Mac or tailnet, since cookies ignore ports and other machines
   of the tailnet count as the same site; `Origin` does. There is no cross-origin access at all.

The pages send every request with `fetch` in its default mode. With the `no-referrer` policy the door sets, a
form's `POST` would name its origin as `null` and be refused by check 4; `fetch` names the real one.

There is no password and no account. Settings shows each device with its name and when it was last used, and
removing one stops its cookie at once. Removal is done at the Mac. From the road, the remedy for a lost phone is
Tailscale's own admin console: a device taken out of the tailnet cannot reach the Mac at all. Until then a
signed-in device can do what the person can: through a binder's Claude that is anything the person can do on the
Mac (D52), so the device's own lock is what protects it, as it protects the person's mail.

## 4. What the first step carries

A page that works at phone width, with:

- what is open in every binder, in one list, which is the page that opens first: the groups of the app's To-dos
  page (Overdue, Today, Next 7 days, Waiting, Later, No deadline), a search, "high only", the place the person is at
  ("Where am I"), check off, drop, and a row that adds a to-do to a binder the person picks;
- the briefs of every binder, the newest first, with a search: a brief is a document whose kind says so ("brief",
  "meeting brief") or one kept under `briefs/`, in Markdown or plain text. A binder's Claude writes a brief the
  person asks for there and files it so. Current are the briefs dated today or later, or written today or
  yesterday; the rest are listed as earlier. The app lists the same briefs, by the same rule, on its own Briefs
  page in the sidebar, under Today: the list beside the brief that is picked, shown as text, with buttons to open
  its file in another program or show it in Finder;
- the list of binders, each with links to its to-dos, its conversation, its cards and its documents;
- a binder's to-dos by bucket: check off, drop, add;
- its conversation: read what was said, write, watch a turn run, stop it, undo it;
- the cards that wait: read, approve, reject;
- a binder's documents: the list of its records, and the text of one that is Markdown or plain text, shown as
  text. Any other document (a PDF, a scan, a photo) is listed and read at the Mac;
- files for a binder (built 2026-12-28): dropped anywhere on its pages, picked with **Add Files**, or pasted, they
  go to its `intake/` as a drop on the app does (below);
- a code that signs in one more device of the person's.

The conversation and the cards use the commands the app already sends: `chat_history`, `chat_send`, `chat_poll`,
`chat_stop`, `chat_undo`, `chat_site_answer` (a binder whose person turned on asking about sites) and
`claude_binder` (why a binder cannot talk now); `proposals`, `approve`, `reject`, `accept_rule` and
`send_suggestion` (the cards that `approve` does not take); `apply`, `undo` and `history` (what Undo names after a
reload). A turn is polled, as the app polls it; no stream is added. The list of binders, one binder's state,
every binder's open to-dos (`todos`), the briefs (`briefs`), a binder's document records (`documents`) and one
document's text (`document`) are new reads: the app takes them from disk in its own process today. `new_device` is
answered by the door itself.

- **A document is named by a reference, never by its path or its id.** The reference is made from the record's id
  (sixteen hex digits of its SHA-256), so a page's address holds nothing of a binder's naming. The file a record
  names is opened from the binder's folder down with no symbolic link on the way and no dot folder in its path,
  only when its name ends as Markdown or plain text does, and only up to 1 MiB. Anything else is refused with one
  fixed line.

- **A file is sent in parts.** A file may be 512 MB and a request at most 5 MiB, and a phone's connection drops, so
  a page asks `upload_start` (an id of its own for the file, the binder, the name, the size), sends the bytes in parts of 64 KiB to 4 MiB to
  `/api/part`, and asks `upload_finish`. Every step may be sent again when its answer was lost: a part already here is
  not added twice, and the last step is done once. A name that is a key file's, a size over the limit and a full disk
  are refused before any of it is sent. The parts are kept in `remote/uploads/` in the support folder until the file
  is whole; then the runtime copies it into `intake/` with the command the app's drop uses (conversation.md 5.1), so
  what is refused, how a taken name is numbered, and the card that follows are the same. What was kept is removed
  then, when the person stops it, after an hour with nothing sent once another file is started, and at the
  runtime's start. At most 16 files are on their way at once.
- **What a page takes, as the app does:** up to 200 files and 2 GB in one drop; a folder's plain files, one level
  deep; text dragged from another window, as one `.html` or `.txt` file; a pasted file or picture. A file dropped or
  pasted on the message box, or picked with **Attach** beside it, is also named in the message, by its path in the
  binder. Pasted text with formatting is kept as a file when the person is not writing; plain text is not, since a
  browser does not say when a password manager put it there. Sending goes on while the person looks at another page
  of the door, and stops when the browser closes the tab.

- **A binder is named by an id, never by a path.** The app's requests name a binder by its folder's absolute path,
  and most commands take any path. The list of binders gives each one the id Sprava already keeps for it; a
  remote request carries that id, and the runtime resolves it against the binders on the shelf at that moment.
  So a remote request reaches a binder on the shelf or nothing, and no folder path goes into a page's address, a
  phone's history or its synced tabs.
- **Only the commands the pages use are answered**; every other command is refused by name. Through `apply`, only
  the to-do ops the pages send: `add_item`, `edit_item`, `update_item`, `set_status`, `complete`, `drop`,
  `reopen`. What a binder discloses to the hub, its settings and its documents are not changed from a page in
  this step, except by undoing a change that was made (`undo`, `chat_undo`), as Undo does in the app.
- Commands that carry one of Sprava's stored secrets (the Claude sign-in, the mail password, the backup key) are
  never on that list, at any step.
- A command's own error text is passed on as the app shows it; a refusal by the server itself is a fixed line.

Left out of the first step, and done at the Mac or through macOS Screen Sharing meanwhile: reading a document
that is not text (the app has no viewer of its own either), Health, settings, backup, the phone list's settings,
sign-ins. One known gap: a turn in which Claude uses the binder's built-in browser needs the app's window; with no
window open that tool call is told so after 20 seconds and the turn goes on without it.

## 5. What leaves the Mac, and what does not

This is a new way for Sprava's own code to send a binder's content off the Mac: to a device the person signed in,
inside their tailnet, over the HTTPS that Tailscale provides. The author decided it (D60). Nothing else changes:
the hub, the companion relay, offsite storage and outside MCP clients get what they got before.

- The log line for a remote request is the command's name, whether it succeeded and how long it took, as for the
  app's requests. A part of a file has a line only when it was not taken. The name is one from the list of section 4 or the word `other`, never text taken from the
  request. Never a path, a query, a body or an address.
- A refused request is logged as a reason code only (`host`, `login`, `device`, `origin`, `limit`), never with the
  name or the login it offered, and at most a few lines a minute.
- A device's name, as the person typed it in Settings, stays in Sprava's state.
- Off by default: until the person turns it on, nothing listens. This is a door into the Mac for the person, not a
  restriction on a binder's agent, so D52 does not ask for it to be open.

## 6. Order of work

1. The listener and its checks (section 3), with a health answer only. `Services`, tested in-process.
2. The two new reads: the binders, and one binder's state.
3. The listed commands through the app's routing in the runtime.
4. Settings › Remote in the app: on and off, the name and login, the command for `tailscale serve`, devices.
5. The pages: binders, to-dos, conversation, cards.
6. Later, each when daily use asks for it: documents that are not text, Health. Dropping a file is built (section 4).

## 7. Open

- Tailscale's documentation on HTTPS certificates says a machine's name and the tailnet's DNS name are published
  in the public certificate ledger. The name becomes public and nothing behind it does; Settings says so where
  the person enters the name, so a Mac named after its owner can be renamed first.
- What `tailscale serve` puts in the identity header for a request made on the Mac itself is not stated in its
  documentation. The design does not depend on it: such a request still needs a device's cookie.
- Whether the phone list should later be reachable this way too, without a relay. Not planned: the companion works
  without the private network and offline.
