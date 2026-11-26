import BinderFormat
import BinderStore
import Clerk
import Darwin
import Extract
import Foundation
import Shelf
import SpravaKit

/// The intake watcher (mvp.md feature 4; docs/adaptation-layer.md §4): each adopted binder's `intake/` folder,
/// top level, plus the messages a mail monitor writes to `intake/mail/`. A file that holds still between two scans
/// is read in the sandboxed helper (off the command queue, by `prepare`) and becomes a Tier 0 card proposing
/// `file_document`, with what code found in it; the clerk's document reading may then replace the card.
public struct IntakeWatcher: Sendable {
    public let support: URL

    public init(support: URL) { self.support = support }

    package var stateURL: URL { support.appendingPathComponent("capture/intake.json") }

    package struct Seen: Codable, Equatable {
        var size: Int
        var mtime: Double
        package var card: String?
        var firstSeen: Date
        /// The file has a card but its reading could not be written: `prepare` reads it again and `scan` keeps
        /// the reading then, so the document still reaches the clerk (adaptation-layer §4.2).
        package var readingMissing: Bool?
        /// A copy of a document already filed (its exact bytes, or the same email by its headers and body): no
        /// card, and no reading, until that stops being true.
        package var copy: Bool?
    }

    /// The cursor: empty only when `intake.json` does not exist. One that cannot be read or decoded throws, so it is
    /// never saved over: rebuilt, it would card again every file the person already rejected (capture-event-v0 §5.3).
    package func load() throws -> [String: [String: Seen]] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try StateFile.read([String: [String: Seen]].self, from: stateURL, decoder: decoder) ?? [:]
    }

    package func save(_ s: [String: [String: Seen]]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFile.makePrivateFolder(stateURL.deletingLastPathComponent())
        try AtomicFile.write(try encoder.encode(s), to: stateURL)
    }

    public struct ScanResult: Equatable, Sendable {
        public var carded = 0
        public var waiting = 0
        public var replaced = 0
        public var held = 0
        /// Key or credential files in some intake/ with nothing else to file: never carded, never read; shown on
        /// Health so the person can move them out.
        public var heldWithoutCard = 0
        /// Files that sat in some intake/ for more than 7 days without being filed (mvp.md 1.2, currency).
        public var stale = 0
        /// Files left out of review because a copy is already filed; shown on the binder's page.
        public var copies = 0
        /// The cursor could not be written: every file would look new on every scan, so the job reports it.
        public var cursorUnsaved = false
        /// The cursor exists but cannot be read: nothing was scanned, and nothing was written over it.
        public var cursorUnreadable = false
        /// Intake folders that exist but could not be listed: their cards and their cursor were kept as they are.
        public var unreadableFolders = 0
        /// The pass stopped at its time limit with files still to card or cards still to withdraw: they are as the
        /// cursor had them, for the next step.
        public var unfinished = false
        /// The cursor is not what it was before the pass: a step that stopped unfinished still got somewhere.
        public var changed = false

        package init() {}
    }

    /// One thing in `intake/` worth a card: a file, or a message with the files of its attachments folder.
    public struct Candidate: Sendable, Equatable {
        public var name: String              // relative to intake/
        public var size: Int                 // all its files together
        public var mtime: Double             // the latest of them
        public var attachments: [String] = []   // relative to intake/
        public var channel = "other"
    }

    /// A file's digest for the cursor and its card: its SHA-256, except for a key or credential file, which is never
    /// opened (binder-v0 §3.3) and is known by its size and modification time instead. Nil when it cannot be read.
    static func digest(of url: URL) -> String? {
        guard DocumentPaths.isKeyFile(url.lastPathComponent) else { return DocumentPaths.sha256(of: url) }
        return plainFile(url).map { "unread:\($0.size):\($0.mtime)" }
    }

    static func plainFile(_ url: URL) -> (size: Int, mtime: Double)? {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid() else { return nil }
        return (Int(s.st_size), Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
    }

    /// Whether anything is at `url` (a link, a file, a folder), seen without following it.
    static func exists(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0 || errno != ENOENT
    }

    static func folderTime(_ url: URL) -> Double? {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid() else { return nil }
        return Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9
    }

    /// The files of `intake/` worth a card: plain files of this user, not dot names, not `_converted/`; and in
    /// `mail/`, each message (`.md` from a mail monitor, or `.eml`) with its `<name> attachments/` folder.
    /// A mail monitor's `.env` and `state.json` are never read (binder-v0 §3.3). Empty when any folder cannot be listed.
    public static func candidates(in folder: URL) -> [Candidate] { (try? listCandidates(in: folder)) ?? [] }

    /// A folder of intake that exists but cannot be listed: not an empty one.
    struct UnlistedFolder: Error { let path: String }

    /// The contents of a folder that exists, or a throw when it cannot be listed.
    static func contents(_ url: URL) throws -> [String] {
        do { return try FileManager.default.contentsOfDirectory(atPath: url.path) } catch { throw UnlistedFolder(path: url.path) }
    }

    /// `candidates`, or a throw when `intake/`, `intake/mail/` or an attachments folder exists but cannot be listed, so
    /// a folder briefly out of reach never reads as one whose files all went.
    static func listCandidates(in folder: URL) throws -> [Candidate] {
        let intake = folder.appendingPathComponent("intake")
        // Only a folder that is not there is empty: one there but not a plain folder of this user is out of reach.
        guard folderTime(intake) != nil else { if exists(intake) { throw UnlistedFolder(path: intake.path) }; return [] }
        let names = try contents(intake)
        var out: [Candidate] = names.sorted().compactMap { name in
            guard !name.hasPrefix("."), !["_converted", "mail"].contains(name), DocumentPaths.isIntake("intake/" + name),
                  let f = plainFile(intake.appendingPathComponent(name)) else { return nil }
            return Candidate(name: name, size: f.size, mtime: f.mtime)
        }
        let mail = intake.appendingPathComponent("mail")
        guard folderTime(mail) != nil else { if exists(mail) { throw UnlistedFolder(path: mail.path) }; return out }
        let messages = try contents(mail)
        for name in messages.sorted() {
            let ext = (name as NSString).pathExtension.lowercased()
            guard ["md", "eml"].contains(ext), !name.hasPrefix("."), DocumentPaths.isIntake("intake/mail/" + name),
                  let f = plainFile(mail.appendingPathComponent(name)) else { continue }
            var c = Candidate(name: "mail/" + name, size: f.size, mtime: f.mtime, channel: "email")
            let stem = (name as NSString).deletingPathExtension
            for folderName in [stem + " attachments", name + " attachments"] {
                let dir = mail.appendingPathComponent(folderName)
                guard let t = folderTime(dir) else { continue }
                let files = try contents(dir)
                c.mtime = max(c.mtime, t)
                for file in files.sorted() where !file.hasPrefix(".") && DocumentPaths.isIntake("intake/mail/\(folderName)/\(file)") {
                    guard let a = plainFile(dir.appendingPathComponent(file)) else { continue }
                    c.size += a.size
                    c.mtime = max(c.mtime, a.mtime)
                    c.attachments.append("mail/\(folderName)/\(file)")
                }
                break
            }
            out.append(c)
        }
        return out
    }

    /// What `scan` needs that is slow: digests of every file and the readings, computed off the command queue.
    public struct Prepared: Sendable {
        public var digests: [String: String] = [:]
        /// By binder: what filed documents hold now, by digest, for those sized like a file in intake.
        public var filed: [String: [String: String]] = [:]
        /// By binder: the keys of the emails filed now (`messageKey`), read only when a message in intake has one.
        public var filedMessageKeys: [String: Set<String>] = [:]
        /// By file: the key of each message in intake (`messageFiles`) that has one.
        public var messageKeys: [String: String] = [:]
        public var readings: [String: IntakeReading] = [:]
        /// By file: what code finds in its reading (dates, amounts, references), for its card. Finding the dates in a
        /// long text takes a noticeable part of a second, so it is done here, off the command queue.
        public var facts: [String: Facts] = [:]
        public init() {}

        /// The facts of one reading, with the day its relative dates were resolved from.
        public struct Facts: Sendable {
            public var anchor: CalendarDate
            public var json: JSONValue
        }
    }

    /// The day a reading's dates are resolved from: the day its header gives, else today.
    static func anchor(_ reading: IntakeReading, now: Date) -> CalendarDate {
        IntakeReading.day(ofHeader: reading.date) ?? CalendarDate.today(now: now)
    }

    /// Reads the files the next scan would card: they held still since the last scan and have no card yet, or
    /// their card's reading could not be kept (read again once per call). At most `budget` seconds of reading per
    /// call; the rest wait for the next one. The runtime passes the located
    /// helper; a missing one holds each file with a card that says so.
    public func prepare(binders: [ShelfRow], deviceID: String, reader: ExtractHelper.Reader, read: Bool = true,
                        budget: TimeInterval = 240, now: Date = Date()) -> Prepared {
        // A cursor that cannot be read names no file as held still: nothing is read (scan reports it).
        guard let state = try? load() else { return Prepared() }
        let started = Date()
        var out = Prepared()
        for row in binders where row.teka.isAdopted && !row.teka.writesBlocked && Owner.device(of: row.folder) == deviceID {
            let seen = state[row.folder.standardizedFileURL.path] ?? [:]
            let candidates = (try? Self.listCandidates(in: row.folder)) ?? []
            out.filed[row.folder.path] = Self.filedDigests(row, candidates: candidates)
            // Every message's header, a waiting card's too, so one already filed is known whatever its bytes.
            var anyKey = false
            for c in candidates {
                for name in Self.messageFiles(of: c) {
                    let url = row.folder.appendingPathComponent("intake/" + name)
                    if let key = Self.messageKey(of: url) { out.messageKeys[url.path] = key; anyKey = true }
                }
            }
            if anyKey { out.filedMessageKeys[row.folder.path] = Self.filedMessageKeys(row) }
            for c in candidates {
                guard let e = seen[c.name], e.card == nil || e.readingMissing == true, e.size == c.size, e.mtime == c.mtime else { continue }
                // A known copy is only compared again: the words of a file left out of review are not read.
                if e.copy == true {
                    for name in [c.name] + c.attachments {
                        let url = row.folder.appendingPathComponent("intake/" + name)
                        out.digests[url.path] = Self.digest(of: url)
                    }
                    continue
                }
                if read && Date().timeIntervalSince(started) > budget { return out }
                let file = row.folder.appendingPathComponent("intake/" + c.name)
                let attachments = c.attachments.map { row.folder.appendingPathComponent("intake/" + $0) }
                for url in [file] + attachments { out.digests[url.path] = Self.digest(of: url) }
                if read {
                    let reading = IntakeReading.read(file, in: row.folder, attachments: Self.readable(attachments, of: c.name),
                                                     channel: c.channel, reader: reader)
                    out.readings[file.path] = reading
                    if reading.held == nil, !reading.text.isEmpty {
                        let anchor = Self.anchor(reading, now: now)
                        out.facts[file.path] = Prepared.Facts(anchor: anchor, json: IntakeFacts.of(reading, anchor: anchor).json)
                    }
                }
            }
        }
        return out
    }

    /// The attachments a reading reads. The importer writes a message's body as `.md` and keeps the message itself
    /// beside it as `000-original-message.eml`, whose files are also saved one by one: reading the original as well put
    /// every sentence on the card twice (#594). It is still filed with the message.
    static func readable(_ attachments: [URL], of name: String) -> [URL] {
        guard name.hasSuffix(".md") else { return attachments }
        return attachments.filter { $0.lastPathComponent != mailOriginalName }
    }

    /// One pass over the binders this Mac manages. With `requireReading`, a file is carded only once `prepare`
    /// has read it, so every card shows what the file says.
    ///
    /// With a `budget`, the pass is one step: once it has made or withdrawn a card and that many seconds have gone,
    /// every file not yet looked at stays as the cursor has it, and the result says `unfinished`. The caller runs
    /// the next step after letting the command queue go, so some hundreds of files changing together never hold the
    /// queue, and with it the app's requests and every other job that writes, for minutes.
    public func scan(binders: [ShelfRow], commands: Commands, now: Date = Date(), prepared: Prepared = Prepared(),
                     requireReading: Bool = false, budget: TimeInterval? = nil) -> ScanResult {
        var result = ScanResult()
        guard let state = try? load() else {
            result.cursorUnreadable = true
            return result
        }
        let started = Date()
        // Cards made and withdrawals tried in this step: the limit applies only after the first, so every step
        // gets somewhere however long the binder's cards take to read.
        var worked = 0
        func spent() -> Bool {
            guard let budget, worked > 0 else { return false }
            return Date().timeIntervalSince(started) > budget
        }
        // Binders not scanned this time keep their state, so a binder briefly missing is never carded again.
        var kept = state
        for row in binders where row.teka.isAdopted && !row.teka.writesBlocked && Owner.device(of: row.folder) == commands.deviceID {
            // A binder not reached in this step keeps its state, as one not scanned does.
            if spent() { result.unfinished = true; continue }
            let key = row.folder.standardizedFileURL.path
            var seen = state[key] ?? [:]
            var next: [String: Seen] = [:]
            // An intake folder that cannot be listed is not an empty one: its cards and its cursor stay as they are.
            guard let files = try? Self.listCandidates(in: row.folder) else {
                result.unreadableFolders += 1
                continue
            }
            // Nor is a binder whose cards cannot all be read one without cards: a file's card missed now would be made
            // twice, and a stranded one never withdrawn.
            guard CaptureInbox.cardsReadable(in: ProposalStore.dir(row.folder)) else {
                result.unreadableFolders += 1
                continue
            }
            // Cards already waiting for a file, matched by name and digest, are never made twice.
            var waiting = ProposalStore.list(in: row.folder).map(\.0).filter { $0.state == "proposed" && $0.raw["provenance"]?["intake"] != nil }
            let filed = prepared.filed[row.folder.path] ?? [:]
            let filedKeys = prepared.filedMessageKeys[row.folder.path] ?? []
            let messageKey = { (name: String) in prepared.messageKeys[row.folder.appendingPathComponent("intake/" + name).path] }
            for file in files {
                var entry = seen.removeValue(forKey: file.name)
                // Out of time: a file the cursor knows stays exactly as it has it. One it does not know costs nothing.
                if let e = entry, spent() {
                    result.unfinished = true
                    next[file.name] = e
                    continue
                }
                if let e = entry, e.size == file.size, e.mtime == file.mtime {
                    if e.card == nil {
                        // A copy of a document already filed, by its bytes or as the same email, needs no decision from
                        // anyone. Digests and ids come only from `prepare`: this runs on the command queue, where a large
                        // file is never hashed for this.
                        let names = [file.name] + file.attachments
                        let known = names.filter { !DocumentPaths.isKeyFile($0) }.allSatisfy {
                            prepared.digests[row.folder.appendingPathComponent("intake/" + $0).path] != nil
                        }
                        if known {
                            let isCopy = Self.isFiled(names: names, filed: filed, filedKeys: filedKeys, messageKey: messageKey) {
                                prepared.digests[row.folder.appendingPathComponent("intake/" + $0).path]
                            }
                            entry?.copy = isCopy ? true : nil
                        }
                        if entry?.copy == true {
                            result.copies += 1
                            next[file.name] = entry
                            continue
                        }
                        // Nothing here may ever be filed (only key or credential files, binder-v0 §3.3): a card would
                        // have no change to approve, so none is made; Health counts the file as held.
                        if ([file.name] + file.attachments).allSatisfy(DocumentPaths.isKeyFile) {
                            result.heldWithoutCard += 1
                            next[file.name] = entry
                            continue
                        }
                        let path = row.folder.appendingPathComponent("intake/" + file.name).path
                        let reading = prepared.readings[path]
                        if requireReading && reading == nil { result.waiting += 1; next[file.name] = entry; continue }
                        let sha = prepared.digests[path] ?? Self.digest(of: URL(fileURLWithPath: path))
                        let matching = waiting.filter { $0.raw["provenance"]?["intake"]?["name"]?.stringValue == file.name
                            && $0.raw["provenance"]?["intake"]?["sha256"]?.stringValue == sha }
                        // Only a card Sprava recorded is taken over, with its reading made sure of, and only when it files
                        // exactly the files there now: the message and every attachment, each by its digest (one that
                        // changed, or was added or removed, makes it stale). One it cannot vouch for could never be
                        // approved, so it is withdrawn and the file carded again.
                        worked += 1
                        if let existing = matching.first(where: {
                            commands.isTrusted($0.id, in: row.folder) && Self.filesSame($0, file: file, sha: sha, digests: prepared.digests, in: row.folder)
                        }) {
                            entry?.card = existing.id
                            if let sha, IntakeReadings(support: support).forCard(existing.id) == nil {
                                entry?.readingMissing = saveReading(reading, file: file, sha: sha, card: existing.id, in: row, now: now) ? nil : true
                            }
                        } else {
                            // A stale card that cannot be withdrawn now is never left beside a new one: the file waits.
                            let cleared = matching.map { withdraw($0.id, in: row.folder, deviceID: commands.deviceID, now: now) }
                            guard !cleared.contains(false) else { next[file.name] = entry; continue }
                            entry?.card = card(file, sha: sha, reading: reading, facts: prepared.facts[path], digests: prepared.digests,
                                               in: row, commands: commands, now: now)
                            if let made = entry?.card, let sha {
                                result.carded += 1
                                if reading?.held != nil { result.held += 1 }
                                // The card stands even when its reading cannot be written: the person can still file
                                // the document. The reading is tried again from the next `prepare`.
                                entry?.readingMissing = saveReading(reading, file: file, sha: sha, card: made, in: row, now: now) ? nil : true
                            }
                        }
                    } else {
                        // One waiting for a decision, once its document has been filed some other way, goes too. Its own
                        // recorded digests say so with no file read; a card Sprava did not record is left to the person.
                        // What is filed is compared first, from memory: the trust check reads the card's file, and only
                        // a card about to be withdrawn needs it.
                        if let id = e.card, let waited = waiting.first(where: { $0.id == id }),
                           Self.isFiled(card: waited, filed: filed, filedKeys: filedKeys, messageKey: messageKey),
                           commands.isTrusted(id, in: row.folder) {
                            worked += 1
                            guard withdraw(id, in: row.folder, deviceID: commands.deviceID, now: now) else {
                                next[file.name] = entry
                                continue
                            }
                            entry?.card = nil
                            entry?.copy = true
                            result.copies += 1
                            next[file.name] = entry
                            continue
                        }
                        if let card = e.card { entry?.card = finishReplacement(card, waiting: &waiting, in: row.folder, deviceID: commands.deviceID, now: now) }
                        if e.readingMissing == true, let card = e.card {
                            entry?.readingMissing = retryReading(prepared, file: file, card: card, in: row, commands: commands, now: now) ? nil : true
                        }
                        if now.timeIntervalSince(e.firstSeen) > 7 * 86_400 { result.stale += 1 }
                    }
                } else {
                    // New, or still being written, or changed after its card: wait for it to hold still. A card for
                    // the old bytes is withdrawn; its digest would be refused on approval anyway.
                    if let old = entry?.card {
                        // Until its old card is withdrawn, the entry keeps following it (and tries again next scan).
                        worked += 1
                        guard withdraw(old, in: row.folder, deviceID: commands.deviceID, now: now) else { next[file.name] = entry; continue }
                        result.replaced += 1
                    }
                    entry = Seen(size: file.size, mtime: file.mtime, card: nil, firstSeen: entry?.firstSeen ?? now)
                    result.waiting += 1
                }
                next[file.name] = entry
            }
            // Files gone from intake/ (filed, or removed by the person): cards still waiting for them are withdrawn.
            // One whose card cannot be withdrawn now stays in the cursor, so the next scan tries again.
            // In name order, so each step takes them up where the last one stopped.
            for (name, gone) in seen.sorted(by: { $0.key < $1.key }) {
                guard let card = gone.card else { continue }
                // Out of time: the cursor keeps following the card, and the next step withdraws it.
                if spent() {
                    result.unfinished = true
                    next[name] = gone
                    continue
                }
                worked += 1
                if !withdraw(card, in: row.folder, deviceID: commands.deviceID, now: now) { next[name] = gone }
            }
            kept[key] = next
        }
        // A binder with nothing in its intake is the same with an empty entry as with none.
        result.changed = kept.filter { !$0.value.isEmpty } != state.filter { !$0.value.isEmpty }
        if (try? save(kept)) == nil { result.cursorUnsaved = true }
        IntakeReadings(support: support).prune(now: now)
        return result
    }

    /// The suggested folder: where most of the binder's documents already live, else `documents`.
    static func suggestedFolder(_ catalog: JSONObject?) -> String {
        var counts: [String: Int] = [:]
        for doc in catalog?["documents"]?.arrayValue ?? [] {
            guard let path = doc["path"]?.stringValue, path.contains("/") else { continue }
            let parent = (path as NSString).deletingLastPathComponent
            if DocumentPaths.isSafe(parent + "/x") { counts[parent, default: 0] += 1 }
        }
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? "documents"
    }

    /// A free destination name in `folder`: `name`, else `name (2)`, `name (3)`, and so on.
    package static func freePath(_ folder: String, _ name: String, in binder: URL) -> String {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var candidate = "\(folder)/\(name)"
        var n = 2
        while !DocumentPaths.isFreeDestination(candidate, in: binder) && n < 1000 {
            candidate = "\(folder)/\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            n += 1
        }
        return candidate
    }

    static func day(_ time: Double) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let day = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: time))
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    /// A one-line title from a message subject, or the file name without its extension.
    static func title(_ name: String, subject: String?) -> String {
        let s = (subject ?? "").replacingOccurrences(of: #"^((re|fwd?|tr)\s*:\s*)+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { return Clerk.shorten(s, to: 120) }
        let safe = DocumentPaths.safeName((name as NSString).lastPathComponent)
        let stem = (safe as NSString).deletingPathExtension
        return stem.isEmpty ? safe : stem
    }

    /// The first words of a reading, for the card.
    static func preview(_ text: String) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).prefix(40).joined(separator: " ")
        return flat.count > 240 ? String(flat.prefix(240)) + "\u{2026}" : flat
    }

    /// Whether what came in on `channel` is private by default. Everything that reaches a binder's intake is other
    /// people's material: documents, scans and email (adaptation-layer §2.8; capture-event-v0 §9), so every channel
    /// is. A note the person wrote comes as a capture event, never through intake. The person may mark a filed
    /// document or item otherwise on its card; the op log records that.
    static func isPrivate(channel: String) -> Bool { true }

    func card(_ file: Candidate, sha: String?, reading: IntakeReading?, facts: Prepared.Facts? = nil, digests: [String: String],
              in row: ShelfRow, commands: Commands, now: Date) -> String? {
        guard let sha else { return nil }
        let folder = Self.suggestedFolder(row.teka.catalog)
        let isMail = file.name.hasPrefix("mail/")
        // How it came (docs/adaptation-layer.md §3.3): copied into every document filed from it.
        var obtained = JSONObject([(key: "channel", value: .string(reading?.channel ?? file.channel))])
        if let from = reading?.from { obtained.set("from", .string(Clerk.shorten(from, to: 200))) }
        if let received = IntakeReading.day(ofHeader: reading?.date) { obtained.set("received", .string(received.description)) }
        if let r = reading { obtained.set("text_from", .string(r.textFrom)) }

        var ops: [JSONObject] = []
        var number = 0
        var attachmentCoverage: [JSONValue] = []
        // A key or credential file is never filed (binder-v0 §3.3): the card holds it, it never moves it, so the card
        // stays one the person can approve.
        for (index, name) in ([file.name] + file.attachments).enumerated() where !DocumentPaths.isKeyFile(name) {
            let fileSHA = index == 0 ? sha : (digests[row.folder.appendingPathComponent("intake/" + name).path]
                ?? DocumentPaths.sha256(of: row.folder.appendingPathComponent("intake/" + name)))
            guard let fileSHA else { return nil }
            number += 1
            var document = JSONObject()
            document.set("id", .string("$new:\(number)"))
            document.set("title", .string(index == 0 ? Self.title(name, subject: reading?.subject) : Self.title(name, subject: nil)))
            document.set("path", .string(folder + "/" + DocumentPaths.safeName((name as NSString).lastPathComponent)))
            document.set("sha256", .string(fileSHA))
            if index == 0, let r = reading {
                if r.kind == "email" { document.set("kind", .str("email")) }
                else if r.textFrom == "ocr" { document.set("kind", .str("scan")) }
                if let d = IntakeReading.day(ofHeader: r.date) { document.set("date", .string(d.description)) }
            } else if index > 0 {
                document.set("kind", .str("attachment"))
            }
            let grades = index == 0 ? reading?.pageGrades : reading?.attachmentPageGrades[fileSHA]
            if let grades, !grades.isEmpty {
                let values = JSONValue.array(grades.map { .str($0.rawValue) })
                document.set("page_grades", values)
                if index > 0, grades.contains(where: { $0 != .good }) {
                    attachmentCoverage.append(.obj([("name", .str(name)), ("sha256", .str(fileSHA)), ("page_grades", values)]))
                }
            }
            document.set("source", .string(isMail ? "intake/mail" : "intake/"))
            // Other people's material is private by default (adaptation-layer §2.8; capture-event-v0 §3.3): the filed
            // copy is recorded redacted, and the person may change that on the card.
            if Self.isPrivate(channel: reading?.channel ?? file.channel) { document.set("redact", .bool(true)) }
            document.set("provenance", .obj([("obtained", .object(obtained))]))
            ops.append(JSONObject([(key: "op", value: .str("file_document")),
                                   (key: "args", value: .obj([("document", .object(document)), ("from", .string("intake/" + name))]))]))
        }
        ops = Self.settlingNames(ops, in: row.folder)
        let actor = JSONObject([(key: "kind", value: .str("clerk")), (key: "client", value: .string(commands.client)),
                                (key: "model", value: .str("none"))])
        var intake = JSONObject([(key: "name", value: .string(file.name)), (key: "bytes", value: .int(file.size)),
                                 (key: "modified", value: .string(Self.day(file.mtime))), (key: "sha256", value: .string(sha))])
        if !file.attachments.isEmpty { intake.set("attachments", .int(file.attachments.count)) }
        if !attachmentCoverage.isEmpty { intake.set("attachment_coverage", .array(attachmentCoverage)) }
        intake.set("obtained", .object(obtained))
        if let r = reading {
            intake.set("kind", .string(r.kind))
            intake.set("text_from", .string(r.textFrom))
            if !r.pageGrades.isEmpty { intake.set("page_grades", .array(r.pageGrades.map { .str($0.rawValue) })) }
            if let pages = r.pages { intake.set("pages", .int(pages)) }
            if let held = r.held { intake.set("held", .string(held)) }
            if !r.notes.isEmpty { intake.set("notes", .array(r.notes.map(JSONValue.string))) }
            if r.mismatch { intake.set("mismatch", .bool(true)) }
            if r.held == nil, !r.text.isEmpty {
                intake.set("preview", .string(Self.preview(r.text)))
                // As `prepare` found them, when it resolved their dates from the same day; else found here.
                let anchor = Self.anchor(r, now: now)
                intake.set("facts", facts.flatMap { $0.anchor == anchor ? $0.json : nil } ?? IntakeFacts.of(r, anchor: anchor).json)
            }
        }
        var provenance = JSONObject([(key: "intake", value: .object(intake)), (key: "filed_by", value: .str("code, no model"))])
        if Self.isPrivate(channel: reading?.channel ?? file.channel) { provenance.set("private", .bool(true)) }
        let shown = Self.title(file.name, subject: reading?.subject)
        let title: String
        if reading?.held != nil { title = "Held: \u{201C}\(shown)\u{201D} was not read" }
        else if isMail { title = "File the email \u{201C}\(shown)\u{201D}" + (file.attachments.isEmpty ? "" : " and \(file.attachments.count) attachment(s)") }
        else { title = "File \u{201C}\(DocumentPaths.safeName(file.name))\u{201D} from intake" }
        let proposal = Proposal.make(title: title, actor: actor, ops: ops, provenance: provenance, now: now)
        do {
            try BinderWrite.save(proposal, in: row.folder, deviceID: commands.deviceID)
        } catch {
            return nil
        }
        do {
            try commands.trustProposals([proposal.id], in: row.folder)
        } catch {
            // A card whose digest was not kept could never be approved: it goes, and the file stays uncarded, so the
            // next scan cards it again.
            BinderWrite.takeBackUntrusted(proposal, in: row.folder, deviceID: commands.deviceID, now: now)
            return nil
        }
        return proposal.id
    }

    /// A reading with text waits for the clerk's document reading (§4.2, §4.3). Returns false when it had to be
    /// kept and could not be written.
    func saveReading(_ reading: IntakeReading?, file: Candidate, sha: String, card: String, in row: ShelfRow, now: Date) -> Bool {
        guard let r = reading, r.held == nil, !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let entry = IntakeReadings.Entry(id: UUIDv7.make(now: now), binder: row.folder.standardizedFileURL.path, name: file.name,
                                         sha256: sha, card: card, reading: r, now: now)
        return (try? IntakeReadings(support: support).save(entry)) != nil
    }

    /// Keeps the reading of a carded file whose reading could not be written before, from what `prepare` read
    /// this time. Returns true once nothing is missing any more: the reading is kept, or its card no longer waits
    /// for the person or is not the one Sprava wrote, so nothing would follow from a reading.
    func retryReading(_ prepared: Prepared, file: Candidate, card: String, in row: ShelfRow, commands: Commands, now: Date) -> Bool {
        guard let p = try? commands.loadTrusted(card, in: row.folder), p.state == "proposed" else { return true }
        if IntakeReadings(support: support).forCard(card) != nil { return true }
        let path = row.folder.appendingPathComponent("intake/" + file.name).path
        // The bytes read now must be the ones the card files.
        guard let reading = prepared.readings[path], let sha = prepared.digests[path],
              sha == p.raw["provenance"]?["intake"]?["sha256"]?.stringValue else { return false }
        return saveReading(reading, file: file, sha: sha, card: card, in: row, now: now)
    }

    /// Finishes a replacement of a file's card by the clerk's reading that a crash cut short (`commitReading`): a
    /// clerk's card whose reading names it takes over from the card it replaces, and a card it replaces that still
    /// waits is withdrawn. Returns the card the cursor follows now.
    /// Whether a filing card files exactly `file`'s source files as they are now: each `intake/` path once, with the
    /// digest it has now. A file whose digest cannot be taken matches nothing.
    static func filesSame(_ card: Proposal, file: Candidate, sha: String?, digests: [String: String], in folder: URL) -> Bool {
        var expected: [String: String] = [:]
        for (index, name) in ([file.name] + file.attachments).enumerated() where !DocumentPaths.isKeyFile(name) {
            let url = folder.appendingPathComponent("intake/" + name)
            guard let digest = index == 0 ? sha : (digests[url.path] ?? DocumentPaths.sha256(of: url)) else { return false }
            expected["intake/" + name] = digest
        }
        var filed: [String: String] = [:]
        for op in card.ops where op["op"] == .str("file_document") {
            guard let from = op["args"]?["from"]?.stringValue, let digest = op["args"]?["document"]?["sha256"]?.stringValue,
                  filed[from] == nil else { return false }
            filed[from] = digest
        }
        return filed == expected
    }

    func finishReplacement(_ card: String, waiting: inout [Proposal], in folder: URL, deviceID: String, now: Date) -> String {
        var followed = card
        let readings = IntakeReadings(support: support)
        if let next = waiting.first(where: { $0.raw["provenance"]?["replaces"] == .string(card) }), readings.forCard(next.id)?.state == "read" {
            followed = next.id
        }
        guard let mine = waiting.first(where: { $0.id == followed }), let old = mine.raw["provenance"]?["replaces"]?.stringValue,
              waiting.contains(where: { $0.id == old }) else { return followed }
        // Left waiting when it cannot be withdrawn now: the next scan follows the same link and tries again.
        if withdraw(old, in: folder, deviceID: deviceID, now: now) { waiting.removeAll { $0.id == old } }
        return followed
    }

    /// Withdraws the card of an intake file that changed or went, or whose document is filed already. True once it no
    /// longer waits; false when it could not be withdrawn now (the binder cannot be written), so the cursor keeps
    /// following it and tries again. A card Sprava recorded is removed, never kept as rejected (the owner,
    /// 2026-12-03): Sprava made it and takes it back by itself, and a binder whose working files are rewritten in bulk
    /// kept hundreds of such cards from each rewrite, for good. A card Sprava cannot vouch for is not its own to
    /// remove: that one is rejected and stays. The reading, the clerk's included, goes with the card, and a careful
    /// reading it asked for is no longer waited for; a card the person approved or rejected stays, and an approved
    /// one keeps both.
    @discardableResult
    func withdraw(_ id: String, in folder: URL, deviceID: String, now: Date) -> Bool {
        // The one card, by its own file: a pass that withdraws many cards must not read every card for each of them.
        func stored() -> Proposal? { try? ProposalStore.load(id, in: folder, expectedDigest: nil) }
        if let proposal = stored(), proposal.state == "proposed" {
            let commands = Commands(support: support, deviceID: deviceID)
            if commands.isTrusted(id, in: folder) {
                guard (try? BinderWrite.discard(id, in: folder, commands: commands)) != nil else { return false }
            } else {
                let reason = "the file in intake/ changed or is gone"
                guard (try? BinderWrite.reject(proposal, in: folder, reason: reason, deviceID: deviceID, now: now)) != nil else { return false }
            }
        }
        // A card the person approved filed the document: its reading, and a careful reading it asked for, still stand
        // (the brain's queue takes applied cards). Only a card withdrawn or rejected retires them.
        if stored()?.state == "applied" { return true }
        let readings = IntakeReadings(support: support)
        if var e = readings.forCard(id), e.state != "gone" {
            e.state = "gone"
            if e.escalation == "waiting" { e.escalation = nil }
            // Not saved, the reading would be kept (and its words with it) for a card that is gone: tried again.
            guard (try? readings.save(e)) != nil else { return false }
        }
        return true
    }
}
