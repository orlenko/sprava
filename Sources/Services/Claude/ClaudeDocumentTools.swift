import BinderFormat
import BinderStore
import Brains
import Foundation
import SpravaKit

/// What the agent of a person's turn can do to this binder's document records (decisions.md D45, conversation.md 18.5):
/// correct a record's title, date or kind, and rename or refile a filed document, its file and its record together.
/// They follow the to-do tools: each call is one op through the guard, naming the turn, applied only to a record as this
/// turn found it, counted against the turn's limit, and undone with the turn. Nothing here reaches `sensitivity`, a
/// record's `path` without its file, or a file that is not filed. `ClaudeTodoTools` holds the turn's lock and its limit
/// and calls in here.
final class ClaudeDocumentTools: @unchecked Sendable {
    typealias Refusal = ClaudeTodoTools.Refusal
    static let names: Set<String> = ["file_document", "file_documents", "edit_document", "move_document", "add_log_entry"]
    /// The batch form of `file_document`, for what arrives by the hundred, and how many one call takes.
    static let batchName = "file_documents", maximumBatch = 200
    /// A log entry cannot be taken back. The count stops a session that loops, not a turn that records its work.
    private let maximumLogEntries: Int
    private var logged = 0

    private let folder: URL, record: ConversationTurnStore.Record, history: TurnHistory, writer: ClaudeTodoWriter
    /// Document records by id, in the catalog's compact form of it, each as a hash of the record as this turn found or left it.
    private var known: [String: String] = [:]

    init(folder: URL, record: ConversationTurnStore.Record, history: TurnHistory, writer: ClaudeTodoWriter, maximumLogEntries: Int) {
        self.folder = folder; self.record = record; self.history = history; self.writer = writer; self.maximumLogEntries = maximumLogEntries
        for document in Self.documents(folder) {
            if let id = document["id"], let hash = try? Canonical.hash(.object(document)) { known[JSONWriter.compact(id)] = hash }
        }
    }

    private static func documents(_ folder: URL) -> [JSONObject] {
        Teka.read(folder).catalog?["documents"]?.arrayValue?.compactMap(\.objectValue) ?? []
    }

    /// One changing call, under the turn's lock and inside its limit.
    func handle(_ name: String, _ args: JSONObject) throws -> JSONValue {
        switch name {
        case "edit_document": return try edit(args)
        case "file_document": return try file(args)
        case "move_document": return try move(args)
        case "add_log_entry": return try log(args)
        default: throw Refusal.invalid("No such tool.")
        }
    }

    // MARK: - The changes

    /// Catalogues a file of the binder: one that already sits where it belongs (the agent wrote it this turn, or the
    /// person names it), or, with `from`, one the person dropped in intake/, which is first moved to `path`. Filing
    /// what arrives is what intake is for (decisions.md D54): the agent decides where it goes by the binder's rules, as
    /// a secretary files what is left at the front desk. The record is private, as everything a conversation adds is.
    /// Undone with the turn: the record goes, and the turn's file Undo takes a file that came from intake/ back there.
    private func file(_ args: JSONObject) throws -> JSONValue {
        guard let path = args["path"]?.stringValue, path.utf8.count <= 1_024 else { throw Refusal.invalid("Give the file's path, from the binder's top. Nothing was filed.") }
        guard let given = args["title"] else { throw Refusal.invalid("Give the document a title, one line. Nothing was filed.") }
        let title = try Self.line(given, "A title", bytes: 512)
        var fields: [(String, JSONValue)] = [("id", .str("$new:1")), ("title", .string(title)), ("path", .string(path))]
        if let value = args["date"], value != .null {
            guard let text = value.stringValue, CalendarDate.strict(text) != nil else { throw Refusal.invalid("A document's date is YYYY-MM-DD. Nothing was filed.") }
            fields.append(("date", .string(text)))
        }
        if let value = args["kind"], value != .null { fields.append(("kind", .string(try Self.line(value, "A kind", bytes: 64)))) }
        // The guard and the store check all of this again under the binder's lock; these are here for a reason the agent can pass on.
        guard !DocumentPaths.isKeyFile(path) else { throw Refusal.invalid("A key or credential file is never filed. Nothing was filed.") }
        guard DocumentPaths.isSafe(path) else {
            throw Refusal.invalid("A document is not kept at that path: intake/, scripts/, chapters/ and the other reserved folders and names hold no documents. To file what sits in intake/, give its place there as from and the place it belongs as path. Nothing was filed.")
        }
        guard !Self.documents(folder).contains(where: { $0["path"]?.stringValue.map(DocumentPaths.fold) == DocumentPaths.fold(path) }) else {
            throw Refusal.invalid("That file is already filed. Use edit_document to correct its record. Nothing was filed.")
        }
        var from: String?
        if let value = args["from"], value != .null {
            guard let source = value.stringValue, source.utf8.count <= 1_024, DocumentPaths.isIntake(source) else {
                throw Refusal.invalid("from names a file under intake/, by its path from the binder's top. A file anywhere else is filed where it sits, or moved first with a command. Nothing was filed.")
            }
            guard !DocumentPaths.isKeyFile(source) else { throw Refusal.invalid("A key or credential file is never filed. Nothing was filed.") }
            guard DocumentPaths.plainFile(source, in: folder) else { throw Refusal.invalid("No file Sprava can read is at that path in intake/. Nothing was filed.") }
            guard !Self.tooLarge(source, in: folder) else {
                throw Refusal.invalid("That file is larger than 64 GB, more than a conversation files. Nothing was filed; tell the person.")
            }
            try bring(source, to: path)
            from = source
        }
        do {
            guard !Self.tooLarge(path, in: folder) else {
                throw Refusal.invalid("That file is larger than 64 GB, more than a conversation files. Nothing was filed; tell the person.")
            }
            guard DocumentPaths.plainFile(path, in: folder), let sha = DocumentPaths.sha256(of: folder.appendingPathComponent(path), limit: Self.maximumFileBytes) else {
                throw Refusal.invalid("No file Sprava can read is at that path. Write the file first, then file it. Nothing was filed.")
            }
            fields += [("sha256", .string(sha)), ("sensitivity", .str("private"))]
            try write("file_document", JSONObject([(key: "document", value: .obj(fields))]), expect: nil,
                      change: { .init(verb: .filed, title: title, opIDs: $0, from: from, to: path) })
        } catch {
            // A refusal comes before anything is written. Any other failure may come after the store kept the filing
            // (its snapshot could not be written, say), so the catalog decides: with the record there, the document is
            // filed and stays. Without it, a file that came from intake/ goes back where the person left it. A catalog
            // that cannot be read now decides nothing, and the file stays at its place rather than leave a record
            // pointing at nothing.
            guard let catalog = Teka.read(folder).catalog else { throw error }
            let kept = catalog["documents"]?.arrayValue?.contains { $0["path"] == .string(path) } == true
            if !kept {
                if let from { takeBack(path, to: from) }
                throw error
            }
        }
        // The record as filed is this turn's, so the turn can correct or move it afterwards.
        let filed = Self.documents(folder).first { $0["path"] == .string(path) }
        if let id = filed?["id"] { remember(id) }
        return .obj([("ok", .bool(true)), ("title", .string(title)), ("path", .string(path)), ("id", filed?["id"] ?? .null)])
    }

    /// Moves a file out of intake/ to the place it is filed at.
    private func bring(_ from: String, to path: String) throws {
        switch Self.carry(from, to: path, in: folder) {
        case .moved: return
        case .occupied: throw Refusal.invalid("A file is already at that path, and nothing is replaced. Choose another name. Nothing was filed.")
        case .noFolder: throw Refusal.invalid("The folder for that path could not be made: something on the way to it is not a folder. Nothing was filed.")
        case .failed: throw Refusal.invalid("The file could not be moved out of intake/. Nothing was filed.")
        }
    }

    /// The reverse of `bring`, when the filing after it did not happen.
    private func takeBack(_ path: String, to from: String) { _ = Self.carry(path, to: from, in: folder) }

    enum Carried { case moved, occupied, noFolder, failed }

    /// One rename inside the binder that never replaces a file. The folders on the way to `to` are made when missing
    /// and must be real folders, so a link cannot lead the file elsewhere; folders the file leaves empty go.
    static func carry(_ from: String, to: String, in folder: URL) -> Carried {
        var parent = folder
        for segment in to.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(segment))
            var info = stat()
            if lstat(parent.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { return .noFolder }
            } else {
                guard errno == ENOENT, mkdir(parent.path, 0o755) == 0 else { return .noFolder }
            }
        }
        guard renamex_np(folder.appendingPathComponent(from).path, folder.appendingPathComponent(to).path, UInt32(RENAME_EXCL)) == 0 else {
            return errno == EEXIST ? .occupied : .failed
        }
        var emptied = folder.appendingPathComponent(from).deletingLastPathComponent()
        while emptied.path.count > folder.path.count, rmdir(emptied.path) == 0 { emptied.deleteLastPathComponent() }
        return .moved
    }

    /// Undo of a filing that took its file from intake/: once the record is gone, the file goes back where the person
    /// left it. True when it is there, also when an earlier Undo already took it back.
    static func putBack(_ path: String, to from: String, in folder: URL) -> Bool {
        guard canPutBack(path, to: from, in: folder) else { return false }
        if !DocumentPaths.plainFile(path, in: folder) { return true }
        return carry(path, to: from, in: folder) == .moved
    }

    /// Whether `putBack` would succeed, asked before the record is removed, so a filing that cannot go back keeps both
    /// its file and its record: the place in intake/ is free and everything on the way to it is a folder or absent.
    static func canPutBack(_ path: String, to from: String, in folder: URL) -> Bool {
        guard DocumentPaths.isIntake(from), DocumentPaths.isSafe(path) else { return false }
        if !DocumentPaths.plainFile(path, in: folder) { return DocumentPaths.plainFile(from, in: folder) }
        var url = folder
        let segments = from.split(separator: "/").map(String.init)
        for (index, segment) in segments.enumerated() {
            url.appendPathComponent(segment)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
            guard index < segments.count - 1, info.st_mode & S_IFMT == S_IFDIR else { return false }
        }
        return false
    }

    private func edit(_ args: JSONObject) throws -> JSONValue {
        let (id, document, hash) = try find(args["document"])
        var set = JSONObject(), unset: [JSONValue] = []
        if let value = args["title"] { set.set("title", .str(try Self.line(value, "A title", bytes: 512))) }
        if let value = args["date"] {
            if value == .null { if document["date"] != nil { unset.append(.str("date")) } } else {
                guard let text = value.stringValue, CalendarDate.strict(text) != nil else { throw Refusal.invalid("A document's date is YYYY-MM-DD, or null for none. Nothing changed.") }
                set.set("date", .str(text))
            }
        }
        if let value = args["kind"] {
            if value == .null { if document["kind"] != nil { unset.append(.str("kind")) } } else { set.set("kind", .str(try Self.line(value, "A kind", bytes: 64))) }
        }
        guard !set.entries.isEmpty || !unset.isEmpty else { throw Refusal.invalid("Name at least one of title, date and kind to change. Nothing changed.") }
        var change = JSONObject([(key: "id", value: id)])
        if !set.entries.isEmpty { change.set("set", .object(set)) }
        if !unset.isEmpty { change.set("unset", .array(unset)) }
        let title = set["title"]?.stringValue ?? Self.title(document)
        try write("update_document", change, expect: hash, change: { .init(verb: .corrected, title: title, opIDs: $0) })
        remember(id)
        return .obj([("ok", .bool(true)), ("title", .str(title))])
    }

    private func move(_ args: JSONObject) throws -> JSONValue {
        let (id, document, hash) = try find(args["document"])
        guard let from = document["path"]?.stringValue else { throw Refusal.invalid("This record has no path Sprava can read. Nothing moved; tell the person.") }
        guard let path = args["path"]?.stringValue, path.utf8.count <= 1_024 else { throw Refusal.invalid("Give the new path, from the binder's top. Nothing moved.") }
        // The guard and the store check all of this again under the binder's lock; these are here for a reason the agent can pass on.
        guard !DocumentPaths.isKeyFile(from), !DocumentPaths.isKeyFile(path) else { throw Refusal.invalid("A key or credential file is never moved. Nothing moved.") }
        guard DocumentPaths.isSafe(path) else {
            throw Refusal.invalid("A document is not kept at that path. It stays inside the binder, outside intake/, scripts/, chapters/ and the other reserved folders and names, with no hidden folder and no control characters. Nothing moved.")
        }
        guard DocumentPaths.isSafe(from) else { throw Refusal.invalid("This document sits where Sprava moves nothing (\(from)). Nothing moved; tell the person.") }
        guard DocumentPaths.fold(from) != DocumentPaths.fold(path) else { throw Refusal.invalid("The new path is the old one, or differs only in letter case. Nothing moved.") }
        guard !Self.tooLarge(from, in: folder) else {
            throw Refusal.invalid("This document's file is larger than 64 GB, more than a conversation moves. Nothing moved; tell the person.")
        }
        guard DocumentPaths.plainFile(from, in: folder), let sha = DocumentPaths.sha256(of: folder.appendingPathComponent(from), limit: Self.maximumFileBytes) else {
            throw Refusal.invalid("The document's file is not at \(from), where its record says. Nothing moved; tell the person.")
        }
        guard DocumentPaths.isFreeDestination(path, in: folder) else { throw Refusal.invalid("A file is already at that path, or the way there is not a plain folder. Nothing moved.") }
        let title = Self.title(document)
        let op = JSONObject([(key: "id", value: id), (key: "from", value: .string(from)), (key: "path", value: .string(path)), (key: "sha256", value: .string(sha))])
        try write("move_document", op, expect: hash, change: { .init(verb: .moved, title: title, opIDs: $0, from: from, to: path) })
        remember(id)
        return .obj([("ok", .bool(true)), ("title", .str(title)), ("path", .str(path))])
    }

    /// One line in the binder's log, about a filed document when one is named. The log records facts and is never undone
    /// (binder-v0 §6.10): the entry stays when the turn is undone, and the turn's line says so.
    private func log(_ args: JSONObject) throws -> JSONValue {
        guard logged < maximumLogEntries else {
            throw Refusal.invalid("This turn has added as many log entries as one turn may (\(maximumLogEntries)). Nothing was added; tell the person.")
        }
        guard let given = args["entry"] else { throw Refusal.invalid("Give the entry: one line saying what happened. Nothing was added.") }
        let text = try Self.line(given, "A log entry", bytes: 512)
        var entry = JSONObject([(key: "action", value: .string(text))])
        // Naming a document needs no revision: nothing of its record changes.
        if let named = args["document"], named != .null {
            guard named.stringValue != nil || named.numberValue?.safeInteger != nil else { throw Refusal.invalid("Name the document by its path or by its id from catalog.json. Nothing was added.") }
            let documents = Self.documents(folder)
            var found = documents.filter { $0["id"] == named }
            if found.isEmpty, let path = named.stringValue { found = documents.filter { $0["path"]?.stringValue.map(DocumentPaths.fold) == DocumentPaths.fold(path) } }
            guard found.count == 1, let id = found[0]["id"] else { throw Refusal.documentNotFound }
            entry.set("document", id)
        }
        try write("add_log_entry", JSONObject([(key: "entry", value: .object(entry))]), expect: nil, change: { .init(verb: .logged, title: text, opIDs: $0) })
        logged += 1
        return .obj([("ok", .bool(true)), ("message", .str("The entry is in the binder's log. It stays there if the person undoes this turn."))])
    }

    // MARK: - Reading and writing

    /// The record a call names, by its id or by its path, and the hash this turn holds for it. A path that several records
    /// name is refused: the id says which.
    private func find(_ given: JSONValue?) throws -> (id: JSONValue, document: JSONObject, hash: String) {
        guard let given, given.stringValue != nil || given.numberValue?.safeInteger != nil else {
            throw Refusal.invalid("Name the document by its path or by its id from catalog.json. Nothing changed.")
        }
        let documents = Self.documents(folder)
        var found = documents.filter { $0["id"] == given }
        if found.isEmpty, let text = given.stringValue {
            found = documents.filter { $0["path"]?.stringValue.map(DocumentPaths.fold) == DocumentPaths.fold(text) }
            if found.count > 1 { throw Refusal.invalid("Several records name that file. Give the id of the one you mean, from catalog.json. Nothing changed.") }
        }
        guard let document = found.first, let id = document["id"] else { throw Refusal.documentNotFound }
        guard let hash = known[JSONWriter.compact(id)], (try? Canonical.hash(.object(document))) == hash else { throw Refusal.documentChangedSince }
        return (id, document, hash)
    }

    private func remember(_ id: JSONValue) {
        if let document = Self.documents(folder).first(where: { $0["id"] == id }), let hash = try? Canonical.hash(.object(document)) { known[JSONWriter.compact(id)] = hash }
    }

    private func write(_ op: String, _ args: JSONObject, expect: String?, change: @escaping ([String]) -> TurnHistory.DocumentChange) throws {
        let (folder, turn, request, history) = (self.folder, record.turnID, record.requestID, self.history)
        do {
            try writer.perform { commands in
                let stamp = history.documentsStamp(folder)
                let applied = try commands.applyTurnOp(op, args: args, expect: expect, folder: folder, model: ClaudeTodoTools.model, turn: turn, request: request)
                // The op has been written, so a line that cannot be kept does not make it a refusal. Without the line the
                // history finds the documents changed, and the turn's file Undo is refused rather than run past it.
                try? history.noteDocumentChange(change(applied.compactMap { $0["id"]?.stringValue }), turn: turn, in: folder, stampBefore: stamp)
            }
        } catch let refusal as Refusal { throw refusal }
        // The store's own reason, in its plain words, so the agent can tell the person why.
        catch let refused as TekaStore.Refused { throw Refusal.invalid("Sprava refused this: \(refused.reason). Nothing changed; tell the person.") }
        catch is TransactionGuard.Rejection { throw Refusal.invalid("Sprava's rules for the catalog refused this. Nothing changed; tell the person.") }
        catch { throw Refusal.refused }
    }

    /// Reverses a turn's document changes, newest first: a move takes the file back with its record, and so does a filing
    /// out of intake/. Returns the titles of
    /// those that changed since, or whose file is no longer as the move left it, and stayed.
    static func undo(turn: UUID, folder: URL, history: TurnHistory, writer: ClaudeTodoWriter) throws -> [String] {
        guard let record = try history.documentChanges(forTurn: turn), !record.undone else { return [] }
        return try writer.perform { commands in
            var left: [String] = []
            for change in record.changes.reversed() where change.verb != .logged {
                // A filing that took its file from intake/ puts it back there once its record is gone. The turn's file
                // history leaves a tool's own moves to the tool (`TurnHistory.withoutMoves`). Whether it can go back is
                // asked first: one that cannot keeps its record with its file.
                let origin = change.verb == .filed ? change.from.flatMap { from in change.to.map { (from: from, to: $0) } } : nil
                var reversed = origin.map { canPutBack($0.to, to: $0.from, in: folder) } ?? true
                if reversed {
                    for op in change.opIDs.reversed() where try !commands.undoTurnOp(op, folder: folder, leavingRefused: true) {
                        reversed = false
                    }
                }
                if reversed, let origin { reversed = putBack(origin.to, to: origin.from, in: folder) }
                if !reversed, !left.contains(change.title) { left.append(change.title) }
            }
            if left.isEmpty { try history.markDocumentsUndone(forTurn: turn) }
            return left
        }
    }

    // MARK: - What a tool may be given

    private static func title(_ document: JSONObject) -> String {
        document["title"]?.stringValue ?? document["path"]?.stringValue ?? "untitled"
    }

    /// The largest file a tool files or moves: past any recording or disk image a binder really holds. Until
    /// 2026-11-28 it was 1 GiB, what a turn's history copies for Undo, and the agent sent the person to drop a long
    /// video on the binder, which takes 512 MB. No copy is needed: a filing or a move by these tools is a rename, and
    /// its Undo is the rename back. The limit that stays is for time. A tool call runs inside the turn's own loop,
    /// which takes no Stop while a call is busy, and both the tool and the store read the whole file for its digest:
    /// about a minute at this size. A sparse file of any size costs nothing to make, so a larger one is refused
    /// before a byte is read.
    static let maximumFileBytes: Int64 = 64 << 30

    /// Whether the plain file at `path` is past `maximumFileBytes`, by its size alone. False for anything that is not a
    /// file there, which the checks after this one refuse in their own words.
    static func tooLarge(_ path: String, in folder: URL) -> Bool {
        var info = stat()
        guard lstat(folder.appendingPathComponent(path).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return info.st_size > maximumFileBytes
    }

    private static func line(_ value: JSONValue, _ what: String, bytes: Int) throws -> String {
        guard let text = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= bytes,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Refusal.invalid("\(what) is one line of at most \(bytes) bytes. Nothing changed.")
        }
        return text
    }

    private static func schema(_ properties: [(String, JSONValue)], required: [String]) -> JSONValue {
        .obj([("type", .str("object")), ("properties", .obj(properties)), ("required", .array(required.map(JSONValue.string))), ("additionalProperties", .bool(false))])
    }
    private static let document: (String, JSONValue) = ("document", .obj([("type", .array([.str("string"), .str("integer")])),
        ("description", .str("The filed document: its path from the binder's top, or its id from catalog.json."))]))
    private static let fileFields: [(String, JSONValue)] = [
        ("path", .obj([("type", .str("string")), ("description", .str("Where the file is kept, from the binder's top, file name included."))])),
        ("from", .obj([("type", .str("string")), ("description", .str("Only for a file in intake/: its path there, from the binder's top. The file is moved to path."))])),
        ("title", .obj([("type", .str("string")), ("description", .str("One line."))])),
        ("date", .obj([("type", .str("string")), ("description", .str("The document's own date, YYYY-MM-DD."))])),
        ("kind", .obj([("type", .str("string")), ("description", .str("Such as letter, photo, scan, recording, summary, brief, notes."))]))]
    static let tools: [ClaudeAppTools.Tool] = [
        .init(name: "file_document", description: "Catalogues one file of this binder at once. Without from: a file that already sits where it belongs, one you wrote or one the person names. With from: a file the person dropped in intake/, which is moved to path and catalogued in one step. Never replaces a file. Undo of the turn removes the record and returns a file to intake/.",
              schema: schema(fileFields, required: ["path", "title"])),
        .init(name: batchName, description: "file_document for many files in one call, up to \(maximumBatch): for a folder of photos, an unpacked archive, a batch of scans. Files in order and stops at the first one refused, saying how many were filed and why that one was not.",
              schema: schema([("documents", .obj([("type", .str("array")), ("minItems", .int(1)), ("maxItems", .int(maximumBatch)),
                                                  ("items", schema(fileFields, required: ["path", "title"]))]))], required: ["documents"])),
        .init(name: "edit_document", description: "Corrects the record of one filed document at once: its title, date or kind. The file is not touched.",
              schema: schema([document, ("title", .obj([("type", .str("string")), ("description", .str("One line."))])),
                              ("date", .obj([("type", .array([.str("string"), .str("null")])), ("description", .str("The document's own date, YYYY-MM-DD, or null for none."))])),
                              ("kind", .obj([("type", .array([.str("string"), .str("null")])), ("description", .str("Such as letter, invoice, notice, contract; or null for none."))]))],
                             required: ["document"])),
        .init(name: "add_log_entry", description: "Adds one line to this binder's log, saying what happened. It cannot be taken back: it stays when the turn is undone.",
              schema: schema([("entry", .obj([("type", .str("string")), ("description", .str("One line: what happened, in plain words."))])),
                              ("document", .obj([("type", .array([.str("string"), .str("integer")])), ("description", .str("Optional: the filed document the entry is about, by path or id."))]))],
                             required: ["entry"])),
        .init(name: "move_document", description: "Renames or refiles one filed document at once: moves its file to the new path and its record with it. Never replaces a file.",
              schema: schema([document, ("path", .obj([("type", .str("string")), ("description", .str("The new path from the binder's top, file name included."))]))],
                             required: ["document", "path"])),
    ]
}
