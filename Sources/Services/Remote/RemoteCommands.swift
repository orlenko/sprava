import Foundation
import SpravaKit

/// What a device that is let in may ask (docs/remote.md section 4): the reads of `RemoteReads`, and the commands
/// the pages use, which go through the routing the app's own requests take. Every other command is refused by name,
/// so a page reaches the conversation, the cards, the to-dos and the documents that are text, and nothing else
/// the runtime answers: no setting, no sign-in, no backup, none of Sprava's stored secrets.
///
/// A request names its binder by id. The id is resolved here against the shelf, and the folder's path is put in its
/// place for the runtime; a path a page sends is never used.
public struct RemoteCommands: Sendable {
    /// The commands passed on to the runtime, as the app sends them.
    public static let forwarded: Set<String> = [
        // The conversation: read it, write, watch a turn, stop it, undo it, answer its question about a site.
        "claude_binder", "chat_history", "chat_send", "chat_poll", "chat_stop", "chat_undo", "chat_site_answer",
        // The cards that wait.
        "proposals", "approve", "reject", "accept_rule", "send_suggestion",
        // The to-dos, and what Undo names after a reload.
        "apply", "undo", "history",
    ]
    /// The reads answered here, off the runtime's queue.
    public static let reads: Set<String> = ["binders", "binder", "todos", "briefs", "documents", "document"]
    /// A code that signs in one more device, also answered here. A device that is let in can do what the person
    /// can (docs/remote.md section 3), so it can let in another of theirs: the laptop at work, from the phone, with
    /// nobody at the Mac.
    public static let newDevice = "new_device"
    /// A file for a binder's `intake/`, as `RemoteUploads` takes it; its parts have a path of their own at the door.
    public static let uploadCommands: Set<String> = ["upload_start", "upload_finish", "upload_cancel"]
    /// What `apply` may carry from a page: a to-do's changes. A binder's settings, what it discloses and its
    /// documents are not changed from a page in this step.
    public static let todoOps: Set<String> = ["add_item", "edit_item", "update_item", "set_status", "complete", "drop", "reopen"]

    /// The name to log for a request: one from the lists above, or `other`. Never text a page sent.
    public static func logName(_ request: JSONObject) -> String {
        guard case .string(let command)? = request["command"],
              forwarded.contains(command) || reads.contains(command) || uploadCommands.contains(command) || command == newDevice else { return "other" }
        return command
    }

    let support: URL
    /// The runtime's routing of one app request: the request's text in, the answer's text out.
    let route: @Sendable (String) async -> String
    let uploads: RemoteUploads
    let now: @Sendable () -> Date

    public init(support: URL, uploads: RemoteUploads, now: @escaping @Sendable () -> Date = { Date() }, route: @escaping @Sendable (String) async -> String) {
        self.support = support; self.uploads = uploads; self.route = route; self.now = now
    }

    static func refusal(_ line: String) -> String { JSONWriter.compact(.obj([("ok", .bool(false)), ("error", .str(line))])) }
    static let unknownCommand = refusal("This page cannot do that.")
    static let unknownBinder = refusal("This binder is not on the Mac's shelf now. Reload the list.")
    static let notATodoChange = refusal("Only to-dos can be changed from this page.")
    static let unknownDocument = refusal("This document cannot be shown here: it was moved or removed, or it is not text.")

    /// The answer to one request of a signed-in device, as the text of a JSON object.
    public func ask(_ request: JSONObject) async -> String {
        guard case .string(let command)? = request["command"] else { return Self.unknownCommand }
        func answered(_ answer: JSONObject) -> String {
            var answer = answer
            answer.set("ok", .bool(true))
            return JSONWriter.compact(.object(answer))
        }
        switch command {
        case "binders": return answered(RemoteReads.binders(support: support, now: now()))
        case "todos": return answered(RemoteReads.todos(support: support, now: now()))
        case "briefs": return answered(RemoteDocuments.briefs(support: support, now: now()))
        default: break
        }
        if command == Self.newDevice {
            guard case .string(let name)? = request["name"] else { return Self.unknownCommand }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key = try? RemoteDevices(support: support).newKey(name: trimmed.isEmpty ? "A device" : trimmed, now: now()) else {
                return Self.refusal("\(RemoteDevices.Failure()).")
            }
            return JSONWriter.compact(.obj([("ok", .bool(true)), ("code", .str(RemoteDevices.shown(key))),
                                            ("expires", .str(ISOTime.string(now().addingTimeInterval(RemoteDevices.keyLife))))]))
        }
        if Self.uploadCommands.contains(command) { return await upload(command, request) }
        guard Self.forwarded.contains(command) || Self.reads.contains(command) else { return Self.unknownCommand }
        guard case .string(let id)? = request["binder"] else { return Self.unknownBinder }
        switch command {
        case "binder": return RemoteReads.binder(id, support: support, now: now()).map(answered) ?? Self.unknownBinder
        case "documents": return RemoteDocuments.documents(id, support: support).map(answered) ?? Self.unknownBinder
        case "document":
            guard RemoteReads.folder(of: id, support: support) != nil else { return Self.unknownBinder }
            guard case .string(let ref)? = request["document"] else { return Self.unknownDocument }
            return RemoteDocuments.document(id, ref: ref, support: support).map(answered) ?? Self.unknownDocument
        default: break
        }
        guard let folder = RemoteReads.folder(of: id, support: support) else { return Self.unknownBinder }
        if command == "apply" {
            guard case .string(let op)? = request["op"], Self.todoOps.contains(op) else { return Self.notATodoChange }
        }
        var passed = request
        passed.set("binder", .str(folder.path))
        // Said here, never by a page: the runtime tells a page's poll from the app's (`chat_poll`, the browser tools).
        passed.set("remote", .bool(true))
        return await route(JSONWriter.compact(.object(passed)))
    }

    private func upload(_ command: String, _ request: JSONObject) async -> String {
        guard case .string(let id)? = request["upload"] else { return RemoteUploads.unknown }
        if command == "upload_start" {
            guard case .string(let binder)? = request["binder"] else { return Self.unknownBinder }
            guard case .string(let name)? = request["name"], let size = request["size"]?.numberValue?.safeInteger else { return RemoteUploads.badName }
            return uploads.start(id, binder: binder, name: name, size: Int(size), now: now())
        }
        return command == "upload_finish" ? await uploads.finish(id, now: now()) : uploads.cancel(id)
    }
}
