import BinderFormat
import Foundation
import SpravaKit

/// Undo appends a compensating op that names the op it reverses (binder-v0 §6.10). Nothing is deleted.
public enum Undo {
    public struct Unsupported: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    /// The ops `compensate` can reverse; every other op records a fact or is corrected by another op (binder-v0 §6.10).
    public static func supported(_ op: JSONObject) -> Bool {
        // A filing recorded where the file already was is undone by removing the record. One that took the file from
        // intake/ is not: returning it needs the intake hold (binder-v0 §6.9), which this version does not keep.
        if op["op"] == .str("file_document") { return op["args"]?["from"] == nil }
        return ["add_item", "update_item", "set_status", "dismiss", "undismiss", "complete", "drop", "move_document", "update_document"]
            .contains(op["op"]?.stringValue ?? "")
    }

    /// A compensating op, the state it assumes, and the fields it leaves alone because they changed since.
    public struct Compensation {
        public let op: String
        public let args: JSONObject
        /// `{set?, absent?}`: the values the undone op left in the fields this one restores; `{record}` for an undo of a
        /// whole record, its hash as the undone op left it (binder-v0 §6.2, §6.10).
        public let expect: JSONObject?
        /// Fields the undone op changed that were changed again since; the undo keeps their newer values.
        public let kept: [String]
    }

    /// The compensating op body for `target` (see `compensation`).
    public static func compensate(_ target: JSONObject, catalog: JSONObject, opLog: [JSONObject], stateBefore: JSONObject,
                                  stateAfter: JSONObject? = nil, year: Int, now: Date) throws -> (op: String, args: JSONObject) {
        let c = try compensation(target, catalog: catalog, opLog: opLog, stateBefore: stateBefore, stateAfter: stateAfter,
                                 year: year, now: now)
        return (c.op, c.args)
    }

    /// The compensating op for `target`, given the catalog now and the op log. `stateBefore` is the catalog as it was
    /// just before `target` (from replay), used to restore earlier values. `stateAfter`, the catalog just after it,
    /// guards against undoing through a newer change, field by field (binder-v0 §6.10): an edit's fields changed
    /// since keep their newer values and are reported in `kept`; a change whose fields belong together (a status
    /// with its waiting fields, a recurring date) is refused whole when any of them changed.
    public static func compensation(_ target: JSONObject, catalog: JSONObject, opLog: [JSONObject], stateBefore: JSONObject,
                                    stateAfter: JSONObject? = nil, year: Int, now: Date) throws -> Compensation {
        let args = target["args"]?.objectValue ?? JSONObject()
        let at = ISOTime.string(now, timeZone: TimeZone(identifier: "UTC")!)
        func itemBefore(_ id: JSONValue) -> JSONObject? {
            stateBefore["open_items"]?.arrayValue?.first { $0["id"] == id }?.objectValue
        }
        func currentItem(_ id: JSONValue) -> JSONObject? {
            catalog["open_items"]?.arrayValue?.first { $0["id"] == id }?.objectValue
        }
        // The item's `derived` with the names of `fields` as they were before the target and every other name as it
        // is now, so a field confirmed since is never marked inferred again. The earlier order comes first, so an undo
        // with nothing changed since gives back the very same array.
        func derivedRestored(_ id: JSONValue, before: JSONObject, fields: [String]) -> [JSONValue] {
            func names(_ o: JSONObject?) -> [String] { o?["derived"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
            let now = names(currentItem(id)), was = names(before)
            let kept = was.filter { fields.contains($0) || now.contains($0) } + now.filter { !fields.contains($0) && !was.contains($0) }
            return kept.map(JSONValue.string)
        }
        // The item as the undone op left it; without `stateAfter`, as it is now.
        func itemAfter(_ id: JSONValue) -> JSONObject? {
            (stateAfter ?? catalog)["open_items"]?.arrayValue?.first { $0["id"] == id }?.objectValue
        }
        // The item's fields any later op wrote, even one set back to the value the undone op left: a person who
        // changed a field and chose that value again keeps it. Nil when the log after the target cannot be stepped
        // through, which counts as every field changed.
        var written: [JSONValue: Set<String>?] = [:]
        func writtenSince(_ id: JSONValue) -> Set<String>? {
            if let known = written[id] { return known }
            let fields = stateAfter.flatMap { after in
                opLog.firstIndex { $0["id"] == target["id"] }.flatMap { writes(after: $0, in: opLog, from: after, item: id) }
            } ?? (stateAfter == nil ? [] : nil)
            written[id] = fields
            return fields
        }
        func changedSince(_ id: JSONValue, _ fields: [String]) -> [String] {
            let then = itemAfter(id), current = currentItem(id), later = writtenSince(id)
            return fields.filter { current?[$0] != then?[$0] || later?.contains($0) ?? true }
        }
        func itemChangedSince(_ id: JSONValue) -> Bool {
            currentItem(id) != itemAfter(id) || !(writtenSince(id)?.isEmpty ?? false)
        }
        func unchangedSince(_ id: JSONValue, _ fields: [String]) throws {
            if let field = changedSince(id, fields).first { throw Unsupported(message: "\(field) changed since; edit it instead") }
        }
        // What the compensating op assumes: each restored field as the undone op left it, or absent.
        func expectation(_ id: JSONValue, _ fields: [String]) -> JSONObject? {
            let then = itemAfter(id)
            var set = JSONObject(), absent: [JSONValue] = []
            for field in fields { if let value = then?[field] { set.set(field, value) } else { absent.append(.string(field)) } }
            var expect = JSONObject()
            if !set.entries.isEmpty { expect.set("set", .object(set)) }
            if !absent.isEmpty { expect.set("absent", .array(absent)) }
            return expect.entries.isEmpty ? nil : expect
        }
        switch target["op"]?.stringValue {
        case "add_item":
            guard let id = args["item"]?["id"] else { throw Unsupported(message: "no item id") }
            // The drop is bound to the item as it was added, so it never closes an item edited since (binder-v0 §6.10).
            guard let added = itemAfter(id), !itemChangedSince(id), let hash = try? Canonical.hash(.object(added)) else {
                throw Unsupported(message: "the item changed since; drop it instead")
            }
            var a = JSONObject()
            a.set("id", id)
            a.set("closed_at", .string(at))
            a.set("source", .str("user"))
            a.set("reason", .str("undo"))
            return Compensation(op: "drop", args: a, expect: JSONObject([(key: "record", value: .string(hash))]), kept: [])

        case "move_document":
            // Moved back, from and path swapped, only while the record is still where the move put it; otherwise the
            // person decides (binder-v0 §6.10). The digest here is the move's; `undoChange` replaces it with the
            // file's as it is when the undo is built, so the move back checks the file it is about to move.
            guard let id = args["id"], case .string(let from)? = args["from"], case .string(let path)? = args["path"],
                  let sha = args["sha256"] else { throw Unsupported(message: "the move is incomplete") }
            let current = catalog["documents"]?.arrayValue?.first { $0["id"] == id }
            guard current?["path"] == .string(path) else { throw Unsupported(message: "the document moved or changed since; move it yourself") }
            let back = JSONObject([(key: "id", value: id), (key: "from", value: .string(path)), (key: "path", value: .string(from)),
                                   (key: "sha256", value: sha)])
            return Compensation(op: "move_document", args: back, expect: JSONObject([(key: "set", value: .obj([("path", .string(path))]))]),
                                kept: [])

        case "update_document":
            return try documentCompensation(target, catalog: catalog, opLog: opLog, stateBefore: stateBefore, stateAfter: stateAfter)

        case "file_document":
            guard let stateAfter else { throw Unsupported(message: "the record as the filing left it is unknown") }
            return try filingCompensation(target, catalog: catalog, opLog: opLog, stateAfter: stateAfter)

        case "update_item":
            guard let id = args["id"], let before = itemBefore(id) else { throw Unsupported(message: "the item's earlier state is unknown") }
            let set = args["set"]?.objectValue ?? JSONObject()
            let unset = args["unset"]?.arrayValue?.compactMap(\.stringValue) ?? []
            // Fields changed since keep their newer values; the others go back (conversation.md §17.2).
            // After any later change to the item, by an op or an outside edit, an undo goes field by field only while
            // the item's privacy stands as it did before the undone edit: one that wrote a privacy marker, or one
            // undone after a marker changed, is refused whole, so restored content never meets a looser privacy state
            // than it had (binder-v0 §5.5).
            if itemChangedSince(id),
               !privacyFields.isDisjoint(with: set.keys + unset) || !changedSince(id, privacyFields.sorted()).isEmpty {
                throw Unsupported(message: "the item changed since and this undo touches its privacy; edit it instead")
            }
            let kept = changedSince(id, set.keys + unset)
            let fields = (set.keys + unset).filter { !kept.contains($0) }
            guard !fields.isEmpty else {
                throw Unsupported(message: "\(kept.joined(separator: ", ")) changed since; edit it instead")
            }
            var restore = JSONObject()
            var remove: [String] = []
            for key in fields {
                if let old = before[key] { restore.set(key, old) } else { remove.append(key) }
            }
            // An edit that wrote `derived` itself gets it back whole (the loop above). Otherwise only the names of the
            // restored fields change, and the array is supplied, since setting a field would otherwise drop its name.
            if !fields.contains("derived") {
                let derived = derivedRestored(id, before: before, fields: fields)
                if !derived.isEmpty || currentItem(id)?["derived"] != nil { restore.set("derived", .array(derived)) }
            }
            var a = JSONObject()
            a.set("id", id)
            if !restore.entries.isEmpty { a.set("set", .object(restore)) }
            let current = currentItem(id)
            let reallyRemove = remove.filter { current?[$0] != nil && !restore.contains($0) }
            if !reallyRemove.isEmpty { a.set("unset", .array(reallyRemove.map(JSONValue.string))) }
            return Compensation(op: "update_item", args: a, expect: expectation(id, fields), kept: kept)

        case "set_status":
            guard let id = args["id"], let before = itemBefore(id) else { throw Unsupported(message: "the item's earlier state is unknown") }
            let fields = ["status", "waiting_on", "follow_up_at", "expected_by"]
            try unchangedSince(id, fields)
            var a = JSONObject()
            a.set("id", id)
            a.set("status", before["status"] ?? .str("open"))
            for key in ["waiting_on", "follow_up_at", "expected_by"] { if let v = before[key] { a.set(key, v) } }
            a.set("derived", .array(derivedRestored(id, before: before, fields: fields)))
            return Compensation(op: "set_status", args: a, expect: expectation(id, fields), kept: [])

        case "dismiss", "undismiss":
            guard let id = args["id"], let before = itemBefore(id) else { throw Unsupported(message: "the item's earlier state is unknown") }
            // A dismiss of a hidden item (or an undismiss of a shown one) changed nothing; its opposite would.
            let dismiss = target["op"]?.stringValue == "dismiss"
            if (before["dismissed"] == .bool(true)) == dismiss {
                throw Unsupported(message: "the item was already \(dismiss ? "hidden" : "shown"), so there is nothing to undo")
            }
            try unchangedSince(id, ["dismissed"])
            return Compensation(op: dismiss ? "undismiss" : "dismiss", args: JSONObject([(key: "id", value: id)]),
                                expect: expectation(id, ["dismissed"]), kept: [])

        case "complete" where args["next_due"] != nil:
            // The due date the item had just before this completion is set back, with its `derived` flag as it was: a
            // date the clerk inferred stays marked inferred (binder-v0 §6.10).
            guard let id = args["id"], let before = itemBefore(id), let due = before["due"] else {
                throw Unsupported(message: "the item's due date before this occurrence is unknown")
            }
            // A later completion advanced the series again; setting this occurrence back would erase that one too.
            try unchangedSince(id, ["due"])
            var set = JSONObject([(key: "due", value: due)])
            let derived = derivedRestored(id, before: before, fields: ["due"])
            if !derived.isEmpty || currentItem(id)?["derived"] != nil { set.set("derived", .array(derived)) }
            return Compensation(op: "update_item", args: JSONObject([(key: "id", value: id), (key: "set", value: .object(set))]),
                                expect: expectation(id, ["due"]), kept: [])

        case "complete", "drop":
            // Reopen under a new id with every field the item had when it was closed (binder-v0 §6.10). A dismissed item
            // stays dismissed: `TekaStore.undo` follows the reopen with a `dismiss` in the same batch. A field this version
            // cannot write back with the same meaning refuses the undo, so it never reports success with a changed item.
            guard let closedID = args["id"] else { throw Unsupported(message: "no item id") }
            let source = try closedItem(target, catalog: catalog, stateBefore: stateBefore)
            // A series comes back as a series: reopening without its `recurrence` would quietly turn it into a one-off,
            // so a rule this version cannot read refuses the undo.
            if let recurrence = source["recurrence"], recurrence != .null, Recurrence.rule(recurrence) == nil {
                throw Unsupported(message: "this item repeated by a rule this version cannot read; add it again instead")
            }
            guard case .string(let title)? = source["title"], !title.isEmpty else {
                throw Unsupported(message: "it had no title this version can write back; add it again with its title")
            }
            var item = JSONObject()
            item.set("id", .string(try IDMint.next(catalog: catalog, opLog: opLog, year: year)))
            item.set("title", .string(title))
            if let kind = source["kind"] { item.set("kind", kind) }
            // Every other field is copied first, nulls dropped since null means absent; only then are values rewritten,
            // so a legacy name chosen below is never one a copied field still holds.
            for e in source.entries
            where !["id", "title", "kind", "provenance", "created_at", "updated_at", "derived", "dismissed"].contains(e.key)
                && e.value != .null {
                item.set(e.key, e.value)
            }
            // A value the reopen must write in another shape stays on the item under the next free `legacy_<field>`
            // (binder-v0 §9.5), never dropped; with no legacy name free, the undo is refused.
            func replace(_ field: String, was old: JSONValue, with new: JSONValue?) throws {
                item.set(field, old)
                do { _ = try Adoption.keepAside(field, in: &item, becoming: new) } catch {
                    throw Unsupported(message: "its \(field) cannot be kept aside, every legacy name is taken; add it again instead")
                }
                if let new { item.set(field, new) } else { item.remove(field) }
            }
            // A compact or week date is written out and marked inferred, as adoption does (binder-v0 §9.4 step 3); a
            // date that cannot be read refuses the undo.
            var rewritten: [String] = []
            for key in ["due", "follow_up_at", "expected_by"] {
                guard let value = item[key] else { continue }
                guard case .string(let text) = value, let date = CalendarDate.strict(text) ?? CalendarDate.lenient(text) else {
                    throw Unsupported(message: "its saved \(key) is not a date this version can read; add it again with its date")
                }
                if CalendarDate.strict(text) == nil {
                    try replace(key, was: value, with: .string(date.description))
                    rewritten.append(key)
                }
            }
            // Without a due date and without `no_deadline` the deadline was unknown; reopening must not make it "none".
            let noDeadline = item["no_deadline"] == .bool(true)
            if item["due"] == nil, !noDeadline {
                throw Unsupported(message: "it had no due date and was not marked as having none; add it again with its date")
            }
            if item["due"] != nil, noDeadline {
                throw Unsupported(message: "it had both a due date and no_deadline; add it again with the one that holds")
            }
            if item["due"] != nil { item.remove("no_deadline") }
            if item["priority"] == nil {
                throw Unsupported(message: "it had no priority, and this version will not choose one; add it again instead")
            }
            // Reopening is what undoing a closure means: a status of done (an item closed at adoption) becomes open, and a
            // missing status already reads as open (binder-v0 §5.2).
            if item["status"] == nil || item["status"] == .str("done") { item.set("status", .str("open")) }
            item.set("created_at", .string(at))
            item.set("updated_at", .string(at))
            // Fields still inferred stay marked so and a date written out is marked too. A `derived` that is not a list of
            // names (an object, a mixed list) is kept aside; names of fields the item no longer has mean nothing.
            var derived = source["derived"]?.arrayValue?.filter { $0.stringValue.map { item[$0] != nil } ?? false } ?? []
            for name in rewritten where !derived.contains(.string(name)) { derived.append(.string(name)) }
            if let old = source["derived"], old != .null {
                try replace("derived", was: old, with: .array(derived))
                if derived.isEmpty { item.remove("derived") }
            } else if !derived.isEmpty {
                item.set("derived", .array(derived))
            }
            // The original provenance is kept, with the closed id added; one that is not an object stays aside.
            var provenance = source["provenance"]?.objectValue ?? JSONObject()
            provenance.set("reopened_from", closedID)
            if provenance["approved_by"] == nil { provenance.set("approved_by", .str("user")) }
            if let old = source["provenance"], old != .null, old.objectValue == nil {
                try replace("provenance", was: old, with: .object(provenance))
            } else {
                item.set("provenance", .object(provenance))
            }
            return Compensation(op: "reopen", args: JSONObject([(key: "id", value: closedID), (key: "item", value: .object(item))]),
                                expect: nil, kept: [])

        case "unfile_document":
            throw Unsupported(message: "file the document again to bring its record back; it gets a new id")

        case let other:
            throw Unsupported(message: "\(other ?? "this op") records a fact and cannot be undone")
        }
    }

    /// The fields of open item `id` (or, with `list` "documents", of that document record) that the ops after
    /// `log[index]` changed at any step, starting from `state`, the catalog just after it; aborted ops never took
    /// effect and are skipped. A later op that was undone, and the op that undid it, cancel out and count for nothing.
    /// Nil when a step cannot be applied.
    static func writes(after index: Int, in log: [JSONObject], from state: JSONObject, item id: JSONValue,
                       list: String = "open_items") -> Set<String>? {
        let aborted = Set(log.filter { $0["op"] == .str("abort") }.flatMap { $0["args"]?["ops"]?.arrayValue ?? [] }.compactMap(\.stringValue))
        let later = log.dropFirst(index + 1).filter { !aborted.contains($0["id"]?.stringValue ?? "") }
        let laterIDs = Set(later.compactMap { $0["id"]?.stringValue })
        var cancelled = Set<String>()
        for op in later {
            guard let undone = op["compensates"]?.stringValue, laterIDs.contains(undone), let id = op["id"]?.stringValue else { continue }
            cancelled.formUnion([undone, id])
        }
        func item(_ c: JSONObject) -> JSONObject? { c[list]?.arrayValue?.first { $0["id"] == id }?.objectValue }
        var state = state, fields = Set<String>()
        for op in later {
            let next: JSONObject
            if op["op"] == .str("import_snapshot") {
                guard case .object(let snapshot)? = op["args"]?["catalog"] else { return nil }
                next = snapshot
            } else {
                guard let applied = try? OpApplier.apply(op, to: state) else { return nil }
                next = applied
            }
            let was = item(state), now = item(next)
            if !cancelled.contains(op["id"]?.stringValue ?? "") {
                for key in Set((was?.keys ?? []) + (now?.keys ?? [])) where was?[key] != now?[key] { fields.insert(key) }
                // A value written again unchanged, such as an approved proposal that sets the same date, is a choice too.
                if op["args"]?["id"] == id, documentOps.contains(op["op"]?.stringValue ?? "") == (list == "documents") {
                    fields.formUnion(named(op))
                }
            }
            state = next
        }
        return fields
    }

    /// The ops whose `args.id` names a document record, not an open item: the two lists may hold the same id.
    static let documentOps: Set<String> = ["update_document", "move_document"]

    /// The fields `op` writes by name, whatever their values were: an edit's `set` and `unset`, a status with the
    /// waiting fields it is given, a move's `path`.
    static func named(_ op: JSONObject) -> [String] {
        let args = op["args"]?.objectValue ?? JSONObject()
        switch op["op"]?.stringValue {
        case "move_document": return ["path"]
        case "update_item", "update_document": return (args["set"]?.objectValue?.keys ?? []) + (args["unset"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        case "set_status": return ["status"] + ["waiting_on", "follow_up_at", "expected_by"].filter { args[$0] != nil }
        default: return []
        }
    }

    /// The item fields the privacy ratchet watches (binder-v0 §5.5).
    static let privacyFields: Set<String> = ["redact", "slice_title", "tags", "kind"]

    /// The item `target` closed, as it was then: the closure entry's `final` with the entry's title and kind, or, for
    /// an entry without `final` (an outside edit removed it), the replayed item just before the closing op (binder-v0
    /// §6.10). Throws when neither is there, so the person fills the item in again rather than get one of defaults.
    static func closedItem(_ target: JSONObject, catalog: JSONObject, stateBefore: JSONObject) throws -> JSONObject {
        guard let closedID = target["args"]?["id"], let entry = closureEntry(target, catalog: catalog) else {
            throw Unsupported(message: "the closure entry is not in the processing log")
        }
        if case .object(var final)? = entry["final"] {
            final.set("title", entry["title"] ?? .str(""))
            if let kind = entry["kind"] { final.set("kind", kind) } else { final.remove("kind") }
            return final
        }
        if let was = stateBefore["open_items"]?.arrayValue?.first(where: { $0["id"] == closedID })?.objectValue { return was }
        throw Unsupported(message: "the item's fields before it was closed are not recorded; add it again instead")
    }

    /// The processing log entry the closure `target` wrote; nil when it is not there.
    static func closureEntry(_ target: JSONObject, catalog: JSONObject) -> JSONObject? {
        guard let closedID = target["args"]?["id"] else { return nil }
        return catalog["processing_log"]?.arrayValue?.last(where: {
            ($0["id"] ?? $0["item"]) == closedID && $0["op_id"] == target["id"] })?.objectValue
    }
}

extension TekaStore {
    /// An undo as applied, and the fields it left alone because they changed since (binder-v0 §6.10).
    public struct UndoOutcome {
        public let ops: [JSONObject]
        public let kept: [String]
    }

    /// Undoes one applied op by appending its compensating op (actor user), with `compensates` set.
    @discardableResult
    public func undo(opID: String, now: Date = Date()) throws -> [JSONObject] {
        try undoChange(opID: opID, now: now).ops
    }

    /// Undoes one applied op, field by field: the compensating op carries `expect` for the fields it restores, so the
    /// guard refuses it if they changed under it, and fields changed since are kept and reported (binder-v0 §6.10).
    public func undoChange(opID: String, now: Date = Date()) throws -> UndoOutcome {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let actor = JSONObject([(key: "kind", value: .str("user"))])
        // The compensation is built from the catalog and log read under the lock, after outside edits were absorbed,
        // so an edit made meanwhile is seen and never overwritten with older values.
        var kept: [String] = []
        let ops = try apply(building: { catalog, log in
            // An aborted op never took effect: it cannot be undone, and an aborted compensation (an outside edit landed
            // while it was written, and the batch is being retried) does not count as an undo.
            let aborted = Set(log.filter { $0["op"] == .str("abort") }.flatMap { $0["args"]?["ops"]?.arrayValue ?? [] }.compactMap(\.stringValue))
            guard let index = log.firstIndex(where: { $0["id"]?.stringValue == opID }) else { throw Refused(reason: "no such op") }
            if aborted.contains(opID) { throw Refused(reason: "that change was aborted and never took effect") }
            if log.contains(where: { $0["compensates"]?.stringValue == opID && !aborted.contains($0["id"]?.stringValue ?? "") }) {
                throw Refused(reason: "already undone")
            }
            guard index > 0 else { throw Refused(reason: "the import snapshot cannot be undone") }
            let before = try Replay.run(Array(log[..<index]))
            let after = try Replay.run(Array(log[...index]))
            let compensation = try Undo.compensation(log[index], catalog: catalog, opLog: log, stateBefore: before, stateAfter: after,
                                                     year: calendar.component(.year, from: now), now: now)
            var (op, args) = (compensation.op, compensation.args)
            kept = compensation.kept
            // A move back is an op built now, so it carries the digest of the file as it is now (binder-v0 §6.3,
            // §6.10): a document edited where the move put it goes back with its record, the edit with it. Nothing
            // is lost by that, and without it a turn that moved a document and then edited it could not be undone
            // (#723). A file that is gone, or no plain file, keeps the old digest and the write refuses it.
            if op == "move_document", let from = args["from"]?.stringValue, DocumentPaths.plainFile(from, in: folder),
               let current = DocumentPaths.sha256(of: folder.appendingPathComponent(from)) {
                args.set("sha256", .string(current))
            }
            var bodies: [OpBody] = [.init(op: op, args: args, actor: actor, extra: [("compensates", .string(opID)), ("note", .str("undo"))]
                                          + (compensation.expect.map { [("expect", JSONValue.object($0))] } ?? []))]
            // An item hidden when it was closed comes back hidden: never shown on the dashboard or published (binder-v0
            // §5.7) only because its closure was undone.
            if op == "reopen", let newID = args["item"]?["id"],
               (try? Undo.closedItem(log[index], catalog: catalog, stateBefore: before))?["dismissed"] == .bool(true) {
                bodies.append(.init(op: "dismiss", args: JSONObject([(key: "id", value: newID)]), actor: actor,
                                    extra: [("compensates", .string(opID)), ("note", .str("undo"))]))
            }
            // set_status keeps waiting fields it is not given unless the status is open, so fields the undone op
            // introduced are removed by a second op in the same batch.
            if op == "set_status", let id = args["id"],
               let now_ = catalog["open_items"]?.arrayValue?.first(where: { $0["id"] == id })?.objectValue,
               let was = before["open_items"]?.arrayValue?.first(where: { $0["id"] == id })?.objectValue,
               args["status"]?.stringValue != "open" {
                let introduced = ["waiting_on", "follow_up_at", "expected_by"].filter { now_[$0] != nil && was[$0] == nil }
                if !introduced.isEmpty {
                    bodies.append(.init(op: "update_item", args: JSONObject([(key: "id", value: id), (key: "unset", value: .array(introduced.map(JSONValue.string)))]),
                                        actor: actor, extra: [("compensates", .string(opID)), ("note", .str("undo"))]))
                }
            }
            return bodies
        }, batch: UUIDv7.make(now: now), now: now)
        return UndoOutcome(ops: ops, kept: kept)
    }
}
