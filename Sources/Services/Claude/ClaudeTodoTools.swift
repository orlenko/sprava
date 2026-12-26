import BinderFormat
import BinderStore
import Brains
import Capture
import Foundation
import SpravaKit

/// The binder writer, reached from a conversation turn. Every write goes through the one queue the app's commands use.
public final class ClaudeTodoWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var target: (commands: Commands, queue: DispatchQueue)?
    public init() {}
    public func attach(commands: Commands, queue: DispatchQueue) { lock.withLock { target = (commands, queue) } }
    var attached: Bool { lock.withLock { target != nil } }
    func perform<T>(_ work: (Commands) throws -> T) throws -> T {
        guard let target = lock.withLock({ target }) else { throw ClaudeTodoTools.Refusal.unavailable }
        return try target.queue.sync { try work(target.commands) }
    }
}

/// What the agent of a person's turn can do to this binder's to-dos (conversation.md 18.5, decisions.md D32): add, edit,
/// complete and remove, at once, each op naming the turn. The check is here, not in the model: a change applies only to a
/// to-do as this turn found it, so an edit the person made meanwhile is a refusal and not overwritten, and no turn makes
/// more than its `Caps` allow. A refusal changes nothing and comes back as a reason code the agent can tell the person.
final class ClaudeTodoTools: @unchecked Sendable {
    enum Refusal: Error, Equatable {
        case invalid(String), notFound, changedSince, documentNotFound, documentChangedSince, tooMany, unavailable, refused
        var code: String {
            switch self {
            case .invalid: "invalid"
            case .notFound, .documentNotFound: "not_found"
            case .changedSince, .documentChangedSince: "changed_since"
            case .tooMany: "too_many"
            case .unavailable, .refused: "not_saved"
            }
        }
        var message: String {
            switch self {
            case .invalid(let why): why
            case .notFound: "No open to-do has that id. It may be closed already. Nothing changed."
            case .changedSince: "This to-do changed since this turn started, probably by the person. Nothing changed; tell them."
            case .documentNotFound: "No filed document has that path or id. Nothing changed."
            case .documentChangedSince: "This document's record changed since this turn started, probably by the person. Nothing changed; tell them."
            case .tooMany: "This turn has made as many changes as one turn may. Nothing more changed; tell the person."
            case .unavailable, .refused: "Sprava could not save this. Nothing changed; tell the person."
            }
        }
    }
    /// How much one turn may do through these tools. The counts stop a session that loops, not a turn that works: each
    /// is past what a real turn does, such as filing a whole import (decisions.md D52; plan section 8, row 9). Before, a
    /// turn made 50 changes, 40 searches, 5 drafts, 10 log entries, 3 rule proposals and 2 suggestions, and a larger job
    /// stopped part-way. Suggestions are cards for the person, so a turn may fill the waiting cards and no more. Rules
    /// are saved at once (D55), so their count is like the others: past what a real turn does.
    struct Caps: Sendable {
        var changes = 2_000, searches = 1_000, drafts = 100, logEntries = 500
        var rules = ClaudeRuleTool.maximumPerTurn, suggestions = ClaudeSuggestionTool.maximumWaiting
        static let usual = Caps()
    }
    private let caps: Caps
    static let model = "sonnet"

    private let folder: URL, record: ConversationTurnStore.Record, history: TurnHistory, writer: ClaudeTodoWriter
    private let lock = NSLock()
    /// Open to-dos by id, each as a hash of the record as this turn found or left it.
    private var known: [String: String]
    private var changes = 0
    private var searches = 0
    private var drafts = 0, rules = 0, rewrites = 0, suggestions = 0
    private let search: (@Sendable (String, Int) throws -> ClaudeBinderContext.Found)?
    static let wholeBinderTools: Set<String> = ClaudeDocumentTools.names.union(["search_binder", "update_notes", "show_reply_preview"])
    // Polling must not wait for the writer lock held through a filing batch.
    private let previewLock = NSLock()
    private var preview: String?
    var replyPreview: String? { previewLock.withLock { preview } }
    /// The document tools, for a session that shares the binder's documents.
    private let documents: ClaudeDocumentTools?
    static let maximumSearchBytes = 64 * 1024, maximumNotesBytes = 32 * 1024

    /// Nil, and so no tools, when nothing can write or the to-dos cannot be read.
    init?(folder: URL, record: ConversationTurnStore.Record, history: TurnHistory, writer: ClaudeTodoWriter,
          search: (@Sendable (String, Int) throws -> ClaudeBinderContext.Found)? = nil, caps: Caps = .usual) {
        guard writer.attached, let items = Self.openItems(folder) else { return nil }
        self.folder = folder; self.record = record; self.history = history; self.writer = writer; self.search = search; self.caps = caps
        documents = search == nil ? nil : ClaudeDocumentTools(folder: folder, record: record, history: history, writer: writer, maximumLogEntries: caps.logEntries)
        known = [:]
        for item in items {
            if let id = ItemID(item["id"])?.description, let hash = try? Canonical.hash(.object(item)) { known[id] = hash }
        }
    }

    private static func openItems(_ folder: URL) -> [JSONObject]? {
        Teka.read(folder).catalog?["open_items"]?.arrayValue?.compactMap(\.objectValue)
    }

    var appTools: ClaudeAppTools {
        // Search and Notes reach the whole binder, so only a session whose person allowed that is offered them; a connection that
        // shares no documents has the to-do tools alone.
        ClaudeAppTools(tools: search == nil ? Self.tools.filter { !Self.wholeBinderTools.contains($0.name) } : Self.tools) { [self] name, args in
            do { return .init(content: try handle(name, args)) }
            catch let refusal as Refusal { return .init(content: .obj([("error", .str(refusal.code)), ("message", .str(refusal.message))]), refused: true) }
            catch { return .init(content: .obj([("error", .str(Refusal.refused.code)), ("message", .str(Refusal.refused.message))]), refused: true) }
        }
    }

    /// The open to-dos with what the changing tools need, read at the moment of asking. It changes nothing, so the turn's limit is not touched.
    private func list() throws -> JSONValue {
        guard let items = Self.openItems(folder) else { throw Refusal.refused }
        // What the agent reads here is what it has seen, so a later change to one of these still counts as changed.
        for item in items {
            if let id = ItemID(item["id"])?.description, let hash = try? Canonical.hash(.object(item)) { known[id] = hash }
        }
        let fields = ["id", "title", "details", "status", "priority", "due", "waiting_on"]
        return .obj([("todos", .array(items.prefix(500).map { item in
            .obj(fields.compactMap { field in
                guard let value = item[field] else { return nil }
                return (field, value.stringValue.map { .str(String($0.prefix(2_000))) } ?? value)
            })
        })), ("more", .bool(items.count > 500))])
    }

    private func handle(_ name: String, _ args: JSONObject) throws -> JSONValue {
        guard search != nil || !Self.wholeBinderTools.contains(name) else { throw Refusal.invalid("No such tool.") }
        if name == "show_reply_preview" {
            guard let text = args["text"]?.stringValue, text.utf8.count <= 16_384,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Refusal.invalid("Provide the text for the person, up to 16 KiB.")
            }
            previewLock.withLock { preview = text }
            return .obj([("ok", .bool(true))])
        }
        if name == "list_todos" { return try lock.withLock { try list() } }
        if name == "search_binder" { return try searchBinder(args) }
        if name == "propose_email_draft" { return try lock.withLock { try proposeDraft(args) } }
        if name == ClaudeRuleTool.name {
            return try lock.withLock {
                guard rules < caps.rules else {
                    throw Refusal.invalid("This turn has saved as many rules as one turn may (\(caps.rules)). Tell the person.")
                }
                let result = try ClaudeRuleTool.learn(args, folder: folder, turn: record.turnID, history: history, writer: writer)
                rules += 1
                return result
            }
        }
        if name == ClaudeSuggestionTool.name {
            return try lock.withLock {
                guard suggestions < caps.suggestions else {
                    throw Refusal.invalid("This turn has made as many suggestions as one turn may (\(caps.suggestions)). Tell the person.")
                }
                // A script's text reaches the card only in a conversation the person let read the binder's files.
                if search == nil, args["script"] != nil {
                    throw Refusal.invalid("This conversation does not share the binder's files, so a suggestion cannot carry a script. Suggest without it; nothing was suggested.")
                }
                let result = try ClaudeSuggestionTool.suggest(args, folder: folder, writer: writer)
                suggestions += 1
                return result
            }
        }
        if name == ClaudeRuleTool.rewriteName {
            return try lock.withLock {
                guard rewrites < 1 else { throw Refusal.invalid("This turn has already rewritten the rules. Tell the person.") }
                let result = try ClaudeRuleTool.rewrite(args, folder: folder, turn: record.turnID, history: history, writer: writer)
                rewrites += 1
                return result
            }
        }
        if name == ClaudeDocumentTools.batchName {
            guard let documents else { throw Refusal.invalid("No such tool.") }
            guard let items = args["documents"]?.arrayValue, (1...ClaudeDocumentTools.maximumBatch).contains(items.count) else {
                throw Refusal.invalid("Give the documents to file, 1 to \(ClaudeDocumentTools.maximumBatch) in one call, each with path and title. Nothing was filed.")
            }
            // Each is filed as file_document files one, and counts as one change. A refusal stops the batch there: what was
            // filed before it stays filed, and the answer says how far it got and why it stopped.
            return try lock.withLock {
                var filed: [JSONValue] = []
                for (index, item) in items.enumerated() {
                    do {
                        guard changes < caps.changes else { throw Refusal.tooMany }
                        guard let fields = item.objectValue else { throw Refusal.invalid("Each document is an object with path and title.") }
                        filed.append(try documents.handle("file_document", fields))
                        changes += 1
                    } catch let refusal as Refusal {
                        guard !filed.isEmpty else { throw refusal }
                        return .obj([("ok", .bool(false)), ("filed", .int(filed.count)), ("stopped_at", .int(index)),
                                     ("message", .str(refusal.message)), ("documents", .array(filed))])
                    }
                }
                return .obj([("ok", .bool(true)), ("filed", .int(filed.count)), ("documents", .array(filed))])
            }
        }
        return try lock.withLock {
            guard changes < caps.changes else { throw Refusal.tooMany }
            let result: JSONValue
            switch name {
            case "add_todo": result = try add(args)
            case "edit_todo": result = try edit(args)
            case "complete_todo": result = try close(args, op: "complete", verb: .completed)
            case "remove_todo": result = try close(args, op: "drop", verb: .removed)
            case "update_notes": result = try updateNotes(args)
            case _ where ClaudeDocumentTools.names.contains(name):
                guard let documents else { throw Refusal.invalid("No such tool.") }
                result = try documents.handle(name, args)
            default: throw Refusal.invalid("No such tool.")
            }
            changes += 1
            return result
        }
    }

    // MARK: - Search and Notes

    /// Passages from the binder's index, within a bound. Reads nothing into the model that the person's files do not hold.
    private func searchBinder(_ args: JSONObject) throws -> JSONValue {
        guard let query = args["query"]?.stringValue, !query.isEmpty, query.utf8.count <= 2_000 else { throw Refusal.invalid("Give the words to search for. Nothing was searched.") }
        guard let search else { throw Refusal.refused }
        try lock.withLock {
            guard searches < caps.searches else { throw Refusal.invalid("This turn has searched enough. Answer from what you found.") }
            searches += 1
        }
        let found: ClaudeBinderContext.Found
        do { found = try search(query, 12) } catch { throw Refusal.invalid("The search could not run. Use Grep and Read instead.") }
        let offset: Int
        if let value = args["coverage_offset"] {
            guard let n = value.numberValue?.safeInteger, n >= 0, n <= found.gaps.count else { throw Refusal.invalid("Use the returned coverage offset to continue the list.") }
            offset = Int(n)
        } else { offset = 0 }
        var bytes = 256, details: [JSONValue] = [], results: [JSONValue] = []
        for gap in found.gaps.dropFirst(offset) {
            let value = JSONValue.obj([("path", .str(gap.path)), ("pages", .array(gap.pages.map(JSONValue.int)))])
            let size = JSONWriter.compact(value).utf8.count + 1
            guard bytes + size <= Self.maximumSearchBytes / 2 else { break }
            bytes += size
            details.append(value)
        }
        for source in found.sources {
            let value = JSONValue.obj([("path", .str(source.path)), ("page", source.page.map(JSONValue.int) ?? .null), ("text", .str(String(source.text.prefix(8_000))))])
            let count = JSONWriter.compact(value).utf8.count
            if bytes + count > Self.maximumSearchBytes { break }
            bytes += count; results.append(value)
        }
        var response = JSONObject([(key: "results", value: .array(results)), (key: "sources_not_fully_read", value: .int(found.incomplete)),
                                   (key: "incomplete_documents", value: .array(details)), (key: "unnamed_documents", value: .int(found.incomplete - details.count))])
        let next = offset + details.count
        if next < found.gaps.count, next > offset { response.set("next_coverage_offset", .int(next)) }
        if found.sources.isEmpty { response.set("search_result", .str("No matching passage was found in the readable text.")) }
        return .object(response)
    }

    private func updateNotes(_ args: JSONObject) throws -> JSONValue {
        guard let text = args["text"]?.stringValue else { throw Refusal.invalid("Give the Notes' whole new text. Nothing changed.") }
        guard text.utf8.count <= Self.maximumNotesBytes else { throw Refusal.invalid("Notes are limited to 32 KB. Nothing changed.") }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && !"\n\t".unicodeScalars.contains($0) }) else {
            throw Refusal.invalid("Notes are plain text. Nothing changed.")
        }
        let (folder, turn, history) = (self.folder, record.turnID, self.history)
        do {
            try writer.perform { commands in
                try commands.replaceTurnNotes(text, folder: folder) { before, after in try history.noteNotesChange(before: before, after: after, turn: turn) }
            }
        } catch let refusal as Refusal { throw refusal }
        // The keeper's own reason, in its plain words, so the agent can tell the person why.
        catch let refused as TekaStore.Refused { throw Refusal.invalid("The Notes were not saved: \(refused.reason). Nothing changed; tell the person.") }
        catch let failure as Commands.Failure { throw Refusal.invalid("The Notes were not saved: \(failure.message). Nothing changed; tell the person.") }
        catch { throw Refusal.invalid("The Notes could not be saved because of an error writing DASHBOARD.md. Nothing changed; tell the person.") }
        return .obj([("ok", .bool(true))])
    }

    /// Puts back the Notes a turn replaced. False when the person changed them since, and they stay.
    static func undoNotes(turn: UUID, folder: URL, history: TurnHistory, writer: ClaudeTodoWriter) throws -> Bool {
        guard let record = try history.notesChange(forTurn: turn), !record.undone else { return true }
        return try writer.perform { commands in
            guard try commands.restoreTurnNotes(record.before, ifStill: record.after, folder: folder) else { return false }
            try history.markNotesUndone(forTurn: turn)
            return true
        }
    }

    // MARK: - An email draft, on a card (decisions.md D41)

    /// Writes a draft card for the person to approve. Nothing is built or sent: approving it puts the draft in the Drafts
    /// folder of the binder's email account (integrations.md §5.2), and the person sends it from their mail program.
    private func proposeDraft(_ args: JSONObject) throws -> JSONValue {
        guard drafts < caps.drafts else { throw Refusal.invalid("This turn has proposed as many drafts as one turn may (\(caps.drafts)). Tell the person.") }
        func strings(_ key: String) throws -> [String] {
            guard let value = args[key] else { return [] }
            guard let list = value.arrayValue, list.count <= 50 else { throw Refusal.invalid("\(key) is a list of at most 50. Nothing was proposed.") }
            return try list.map { guard let s = $0.stringValue else { throw Refusal.invalid("\(key) holds text only. Nothing was proposed.") }; return s }
        }
        guard let subject = args["subject"]?.stringValue, let body = args["body"]?.stringValue else {
            throw Refusal.invalid("Give the draft's subject and body. Nothing was proposed.")
        }
        if let value = args["in_reply_to"], value.stringValue == nil { throw Refusal.invalid("in_reply_to is one Message-ID. Nothing was proposed.") }
        // Documents reach a draft only in a conversation the person let read them.
        if search == nil, !(try strings("attachments")).isEmpty {
            throw Refusal.invalid("This conversation does not share the binder's documents, so a draft cannot attach them. Nothing was proposed.")
        }
        let draft = DraftCard(to: try strings("to"), cc: try strings("cc"), subject: subject, body: body,
                              attachments: try strings("attachments").map { .init(path: $0, isPrivate: false) },
                              inReplyTo: args["in_reply_to"]?.stringValue, references: try strings("references"))
        let folder = self.folder
        let id: String
        do {
            id = try writer.perform { commands -> String in
                guard let connection = try? BinderIMAPConnections(support: commands.support).configuration(for: folder) else {
                    throw Refusal.invalid("This binder has no email connection, so a draft has nowhere to go. Tell the person; nothing was proposed.")
                }
                var card = try draft.proposal(actor: JSONObject([(key: "kind", value: .str("brain")), (key: "client", value: .str("claude"))]),
                                              catalog: Teka.read(folder).catalog)
                var provenance = card.raw["provenance"]?.objectValue ?? JSONObject()
                provenance.set("draft_connection", .str(connection.id.uuidString))
                card.raw.set("provenance", .object(provenance))
                try ProposalStore.save(card, in: folder)
                try commands.trustProposals([card.id], in: folder)
                try commands.recordDraftCard(card.id, in: folder)
                return card.id
            }
        } catch let refusal as Refusal { throw refusal }
        catch DraftCard.Refused.field(let field) { throw Refusal.invalid("The draft's \(field) cannot be written as an email. Nothing was proposed.") }
        catch DraftCard.Refused.attachment(let index) {
            throw Refusal.invalid("Attachment \(index + 1) is not a document filed in this binder, or is a key or credential file. Nothing was proposed.")
        }
        catch DraftCard.Refused.tooLarge { throw Refusal.invalid("The attachments are over 18 MiB together. Nothing was proposed.") }
        catch { throw Refusal.refused }
        drafts += 1
        return .obj([("ok", .bool(true)), ("card", .str(id)),
                     ("message", .str("The draft is on a card in this binder for the person to approve. Nothing is sent: approving puts it in their Drafts folder, and they send it from their mail program."))])
    }

    // MARK: - The four changes

    private func add(_ args: JSONObject) throws -> JSONValue {
        let title = try Self.title(args["title"])
        var fields: [(String, JSONValue)] = [("id", .str("$new:1")), ("title", .str(title)), ("status", .str("open")), ("sensitivity", .str("private")),
                                             ("priority", .str(try Self.priority(args["priority"]) ?? "normal"))]
        if let details = try Self.details(args["details"]), !details.isEmpty { fields.append(("details", .str(details))) }
        if let due = try Self.due(args["due"]) { fields.append(("due", .str(due))) } else { fields.append(("no_deadline", .bool(true))) }
        let applied = try write("add_item", .init([(key: "item", value: .obj(fields))]), expect: nil, verb: .added, title: title)
        guard let id = applied.first?["args"]?["item"]?["id"], let shown = ItemID(id)?.description else { throw Refusal.refused }
        remember(shown)
        return .obj([("ok", .bool(true)), ("id", .str(shown)), ("title", .str(title))])
    }

    private func edit(_ args: JSONObject) throws -> JSONValue {
        let (id, item, hash) = try find(args["id"])
        var set = JSONObject(), unset: [JSONValue] = []
        if let value = args["title"] { set.set("title", .str(try Self.title(value))) }
        if let value = try Self.priority(args["priority"]) { set.set("priority", .str(value)) }
        if let value = args["details"] {
            let details = try Self.details(value) ?? ""
            if details.isEmpty { if item["details"] != nil { unset.append(.str("details")) } } else { set.set("details", .str(details)) }
        }
        if let value = args["due"] {
            if let due = try Self.due(value) {
                set.set("due", .str(due))
                if item["no_deadline"] != nil { unset.append(.str("no_deadline")) }
            } else {
                set.set("no_deadline", .bool(true))
                if item["due"] != nil { unset.append(.str("due")) }
            }
        }
        guard !set.entries.isEmpty || !unset.isEmpty else { throw Refusal.invalid("Name at least one field to change. Nothing changed.") }
        var change = JSONObject([(key: "id", value: id)])
        if !set.entries.isEmpty { change.set("set", .object(set)) }
        if !unset.isEmpty { change.set("unset", .array(unset)) }
        let title = set["title"]?.stringValue ?? item["title"]?.stringValue ?? "untitled"
        _ = try write("update_item", change, expect: hash, verb: .edited, title: title)
        if let shown = ItemID(id)?.description { remember(shown) }
        return .obj([("ok", .bool(true)), ("title", .str(title))])
    }

    private func close(_ args: JSONObject, op: String, verb: TurnHistory.TodoChange.Verb) throws -> JSONValue {
        let (id, item, hash) = try find(args["id"])
        let title = item["title"]?.stringValue ?? "untitled"
        _ = try write(op, .init([(key: "id", value: id)]), expect: hash, verb: verb, title: title)
        if let shown = ItemID(id)?.description { known[shown] = nil }
        return .obj([("ok", .bool(true)), ("title", .str(title))])
    }

    // MARK: - Reading and writing

    /// The open to-do with this id, by the catalog's own form of its id, and the hash this turn holds for it.
    private func find(_ given: JSONValue?) throws -> (id: JSONValue, item: JSONObject, hash: String) {
        guard let given, let wanted = given.stringValue ?? given.numberValue?.safeInteger.map(String.init) else { throw Refusal.invalid("Give the to-do's id from current_items. Nothing changed.") }
        guard let hash = known[wanted], let item = Self.openItems(folder)?.first(where: { ItemID($0["id"])?.description == wanted }), let id = item["id"] else { throw Refusal.notFound }
        guard (try? Canonical.hash(.object(item))) == hash else { throw Refusal.changedSince }
        return (id, item, hash)
    }

    private func remember(_ id: String) {
        if let item = Self.openItems(folder)?.first(where: { ItemID($0["id"])?.description == id }), let hash = try? Canonical.hash(.object(item)) { known[id] = hash }
    }

    private func write(_ op: String, _ args: JSONObject, expect: String?, verb: TurnHistory.TodoChange.Verb, title: String) throws -> [JSONObject] {
        let (folder, turn, request, history) = (self.folder, record.turnID, record.requestID, self.history)
        do {
            return try writer.perform { commands in
                let applied = try commands.applyTurnOp(op, args: args, expect: expect, folder: folder, model: Self.model, turn: turn, request: request)
                // The op has been written, so a line that cannot be kept does not make it a refusal.
                try? history.noteTodoChange(.init(verb: verb, title: title, opIDs: applied.compactMap { $0["id"]?.stringValue }), turn: turn)
                return applied
            }
        } catch let refusal as Refusal { throw refusal }
        catch { throw Refusal.refused }
    }

    /// Reverses a turn's to-do changes, newest first. Returns the titles of those that changed since and stayed; the turn counts
    /// as undone only when there are none.
    static func undo(turn: UUID, folder: URL, history: TurnHistory, writer: ClaudeTodoWriter) throws -> [String] {
        guard let record = try history.todoChanges(forTurn: turn), !record.undone else { return [] }
        return try writer.perform { commands in
            var left: [String] = []
            for change in record.changes.reversed() {
                for op in change.opIDs.reversed() where try !commands.undoTurnOp(op, folder: folder) {
                    left.append(change.title)
                }
            }
            if left.isEmpty { try history.markTodosUndone(forTurn: turn) }
            return left
        }
    }

    // MARK: - What a tool may be given

    private static func oneLine(_ text: String) -> Bool { !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }

    private static func title(_ value: JSONValue?) throws -> String {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= 512, oneLine(text) else {
            throw Refusal.invalid("A title is one line of at most 512 bytes. Nothing changed.")
        }
        return text
    }
    private static func details(_ value: JSONValue?) throws -> String? {
        guard let value, value != .null else { return nil }
        guard let text = value.stringValue, text.utf8.count <= 8_192,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && !["\n", "\t"].contains(String($0)) }) else {
            throw Refusal.invalid("Details are text of at most 8,192 bytes. Nothing changed.")
        }
        return text
    }
    private static func due(_ value: JSONValue?) throws -> String? {
        guard let value, value != .null else { return nil }
        guard let text = value.stringValue, CalendarDate.strict(text) != nil else { throw Refusal.invalid("A due date is YYYY-MM-DD. Nothing changed.") }
        return text
    }
    private static func priority(_ value: JSONValue?) throws -> String? {
        guard let value, value != .null else { return nil }
        guard let text = value.stringValue, ["high", "normal", "low"].contains(text) else { throw Refusal.invalid("Priority is high, normal or low. Nothing changed.") }
        return text
    }

    private static func schema(_ properties: [(String, JSONValue)], required: [String]) -> JSONValue {
        .obj([("type", .str("object")), ("properties", .obj(properties)), ("required", .array(required.map(JSONValue.string))), ("additionalProperties", .bool(false))])
    }
    private static let id: (String, JSONValue) = ("id", .obj([("type", .array([.str("string"), .str("integer")])), ("description", .str("The to-do's id, from list_todos or add_todo."))]))
    private static let fields: [(String, JSONValue)] = [
        ("title", .obj([("type", .str("string")), ("description", .str("One line."))])),
        ("details", .obj([("type", .str("string"))])),
        ("due", .obj([("type", .array([.str("string"), .str("null")])), ("description", .str("YYYY-MM-DD, or null for no date."))])),
        ("priority", .obj([("type", .str("string")), ("enum", .array([.str("high"), .str("normal"), .str("low")]))])),
    ]
    static let tools: [ClaudeAppTools.Tool] = [
        .init(name: "show_reply_preview",
              description: "Show the person a time-sensitive draft or answer in chat before starting a slow task. Plain text only, up to 16 KiB. Replaces the previous preview. Include the answer again in the final reply. This does not send email.",
              schema: schema([("text", .obj([("type", .str("string"))]))], required: ["text"])),
        .init(name: "search_binder", description: "Searches this binder's documents and intake, inside PDFs and scans too. Returns passages with their path and page.",
              schema: schema([("query", .obj([("type", .str("string")), ("description", .str("Words to look for; any of them matches."))])),
                              ("coverage_offset", .obj([("type", .str("integer")), ("description", .str("Use next_coverage_offset from the last result to list further incomplete documents."))]))], required: ["query"])),
        .init(name: "update_notes", description: "Replaces the whole Notes section of DASHBOARD.md at once. Other sections cannot change.",
              schema: schema([("text", .obj([("type", .str("string")), ("description", .str("The section's whole new text, without its heading."))]))], required: ["text"])),
        .init(name: "propose_email_draft",
              description: "Proposes one email draft on a card for the person to approve. Nothing is sent: approving puts it in the Drafts folder of this binder's email account, and the person sends it from their mail program. Attachments are paths of documents filed in this binder.",
              schema: schema([
                  ("to", .obj([("type", .str("array")), ("items", .obj([("type", .str("string"))])), ("description", .str("Addresses, one per entry, such as name@example.com."))])),
                  ("cc", .obj([("type", .str("array")), ("items", .obj([("type", .str("string"))]))])),
                  ("subject", .obj([("type", .str("string"))])),
                  ("body", .obj([("type", .str("string")), ("description", .str("Plain text."))])),
                  ("attachments", .obj([("type", .str("array")), ("items", .obj([("type", .str("string"))])), ("description", .str("Paths of filed documents, as the binder lists them."))])),
                  ("in_reply_to", .obj([("type", .str("string")), ("description", .str("The Message-ID of the email this answers, when it answers one."))])),
                  ("references", .obj([("type", .str("array")), ("items", .obj([("type", .str("string"))]))])),
              ], required: ["to", "subject", "body"])),
        ClaudeRuleTool.tool, ClaudeRuleTool.rewriteTool, ClaudeSuggestionTool.tool,
        .init(name: "list_todos", description: "Lists this binder's open to-dos with their ids, as they are now.", schema: schema([], required: [])),
        .init(name: "add_todo", description: "Adds one to-do to this binder at once. Returns its id.", schema: schema(fields, required: ["title"])),
        .init(name: "edit_todo", description: "Changes the named fields of one open to-do at once.", schema: schema([id] + fields, required: ["id"])),
        .init(name: "complete_todo", description: "Marks one open to-do done at once.", schema: schema([id], required: ["id"])),
        .init(name: "remove_todo", description: "Removes one open to-do from the list at once, recording it as cancelled.", schema: schema([id], required: ["id"])),
    ] + ClaudeDocumentTools.tools
}
