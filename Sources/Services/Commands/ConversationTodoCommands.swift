import BinderFormat
import BinderStore
import Foundation
import SpravaKit

/// The to-do writes of a person's conversation turn (conversation.md 18.5). Not in the command table: nothing that sends
/// commands can reach them, only `ClaudeTodoTools`, on the command queue.
extension Commands {
    /// One to-do's op, with the records binder-v0 §6.5 asks of a turn's op: who chose it, who asked, and for a record that
    /// exists, the revision it was based on. Returns the ops written.
    func applyTurnOp(_ op: String, args: JSONObject, expect: String?, folder f: URL, model: String, turn: UUID, request: UUID, now: Date = Date()) throws -> [JSONObject] {
        try refuseUnwritable(f)
        let actor = JSONObject([(key: "kind", value: .str("brain")), (key: "client", value: .string(client)), (key: "model", value: .string(model))])
        var extra: [(String, JSONValue)] = [
            ("approved_by", .str("user")), ("request", .str(request.uuidString.lowercased())),
            ("conversation", .obj([("turn", .str(turn.uuidString.lowercased())), ("message", .str(request.uuidString.lowercased()))])),
        ]
        if let expect { extra.append(("expect", .obj([("record", .str(expect))]))) }
        let store = TekaStore(folder: f, client: client)
        let body = TekaStore.OpBody(op: op, args: args, actor: actor, extra: extra)
        // A new to-do and a newly filed document get their ids here.
        let applied = ["add_item", "file_document"].contains(op) ? try store.applyMinting([body], now: now) : try store.apply([body], now: now)
        try recordDigests(store.createdProposals, in: f)
        return applied
    }

    /// Reverses one op of a turn. True when it is reversed, this time or before; false when it changed since and stays.
    /// With `leavingRefused`, a refusal by the store counts as staying too: a move back whose file is gone or changed, or
    /// whose old place is taken, is the person's to settle, and must not stop the rest of the turn's Undo.
    func undoTurnOp(_ opID: String, folder f: URL, leavingRefused: Bool = false, now: Date = Date()) throws -> Bool {
        try refuseUnwritable(f)
        let store = TekaStore(folder: f, client: client)
        do {
            _ = try store.undoChange(opID: opID, now: now)
            try recordDigests(store.createdProposals, in: f)
            return true
        } catch let refused as TekaStore.Refused where refused.reason == "already undone" {
            return true
        } catch is Undo.Unsupported {
            return false
        } catch is TekaStore.Refused where leavingRefused {
            return false
        } catch is TransactionGuard.Rejection where leavingRefused {
            return false
        }
    }

    /// What `run` checks of a command that writes: no interrupted expunge, and this Mac owns an adopted binder.
    /// Files a finished conversation's transcript as a private document of the binder and returns its path. The person asked for this
    /// from the app, so it is theirs. A filing that fails may already be recorded, so its file stays: an extra file harms nothing and a
    /// retry takes a new name, where deleting could leave a record with no document.
    func fileConversation(_ text: String, folder f: URL, now: Date = Date()) throws -> String {
        try refuseUnwritable(f)
        let day = String(ISOTime.string(now).prefix(10))
        var stamp = ISOTime.string(now).prefix(16).replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "T", with: "-"), path = "conversations/\(stamp).md", n = 1
        while !DocumentPaths.isFreeDestination(path, in: f) {
            n += 1
            guard n <= 100 else { throw Failure(message: "a transcript could not be given a free name") }
            stamp = "\(ISOTime.string(now).prefix(16).replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "T", with: "-"))-\(n)"; path = "conversations/\(stamp).md"
        }
        let url = f.appendingPathComponent(path), data = Data(text.utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure(message: "a transcript could not be given a free name") }
        try AtomicFile.write(data, to: url)
        guard let sha = DocumentPaths.sha256(of: url) else { throw Failure(message: "the transcript could not be read back") }
        let document = JSONValue.obj([("id", .str("$new:1")), ("title", .str("Conversation of \(day)")), ("path", .str(path)), ("sha256", .str(sha)), ("sensitivity", .str("private"))])
        let actor = JSONObject([(key: "kind", value: .str("user")), (key: "client", value: .string(client))])
        let store = TekaStore(folder: f, client: client)
        _ = try store.applyMinting([.init(op: "file_document", args: .init([(key: "document", value: document)]), actor: actor)], now: now)
        try recordDigests(store.createdProposals, in: f)
        return path
    }

    /// Replaces the Notes section of the binder's dashboard for a conversation turn; `noting` records the way back first.
    func replaceTurnNotes(_ body: String, folder f: URL, now: Date = Date(), noting: (String, String) throws -> Void) throws {
        try refuseUnwritable(f)
        try DashboardKeeper(folder: f, impl: client).replaceNotes(with: body, now: now, noting: noting)
    }

    /// Puts a turn's earlier Notes back. False when the person changed them since, and they stay.
    func restoreTurnNotes(_ before: String, ifStill after: String, folder f: URL, now: Date = Date()) throws -> Bool {
        try refuseUnwritable(f)
        return try DashboardKeeper(folder: f, impl: client).restoreNotes(before, ifStill: after, now: now)
    }

    /// Changes the person's part of a binder's instructions for a conversation turn (decisions.md D55): a learned rule
    /// added, or the learned rules rewritten. `change` gives the new text from the text now, and throws to refuse.
    /// `noting` is called with both before anything is written, so a change with no record for Undo cannot happen. The
    /// write is the Instructions tab's save: one atomic write, the earlier file kept for Undo last save, the text
    /// recorded as accepted. Text the person changed outside Sprava and has not confirmed is saved with it: nothing
    /// but the person and this save writes that file.
    func changeTurnRules(folder f: URL, change: (String) throws -> String, noting: (String, String) throws -> Void) throws {
        try refuseUnwritable(f)
        let teka = Teka.read(f)
        guard teka.isAdopted, !teka.writesBlocked else { throw Failure(message: "this binder cannot be written now") }
        let instructions: BinderInstructions
        switch BinderInstructions.read(f) {
        case .success(let found): instructions = found
        case .failure(let problem): throw Failure(message: problem.description)
        }
        let text = try change(instructions.text)
        guard BinderInstructions.fits(text) else {
            throw Failure(message: "this binder's instructions are full (\(BinderInstructions.maxCharacters) characters); the person shortens them on the Instructions tab")
        }
        try noting(instructions.text, text)
        do { try BinderInstructions.save(text, expected: instructions.digest, in: f) }
        catch let refused as BinderInstructions.Refused { throw Failure(message: refused == .changed ? "the instructions changed just now; try again" : refused.description) }
    }

    /// Takes a turn's rules back out (`TurnHistory.TurnRules.undoing`): the turn's own lines and nothing else. False
    /// when Undo cannot tell the turn's lines from the person's, and nothing changes.
    func restoreTurnRules(_ record: TurnHistory.TurnRules, folder f: URL) throws -> Bool {
        try refuseUnwritable(f)
        guard case .success(let instructions) = BinderInstructions.read(f) else { return false }
        guard let text = record.undoing(in: instructions.text) else { return false }
        guard text != instructions.text else { return true }
        guard BinderInstructions.fits(text) else { return false }
        do { try BinderInstructions.save(text, expected: instructions.digest, in: f) } catch is BinderInstructions.Refused { return false }
        return true
    }

    private func refuseUnwritable(_ f: URL) throws {
        if Teka.expungePending(in: f) { throw Failure(message: "an expunge in this binder was interrupted") }
        if FileManager.default.fileExists(atPath: f.appendingPathComponent(".sprava/ops.ndjson").path), ownerDevice(f) != deviceID {
            throw Failure(message: "this binder is read-only here")
        }
    }
}
