import Foundation
import SpravaKit

/// What a device that is let in may ask (docs/remote.md section 4): the reads of `RemoteReads`, and the commands
/// the pages use, which go through the routing the app's own requests take. Every other command is refused by name,
/// so a page reaches the conversation, the cards and the to-dos, and nothing else the runtime answers: no setting,
/// no sign-in, no backup, none of Sprava's stored secrets.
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
    public static let reads: Set<String> = ["binders", "binder", "todos"]
    /// A code that signs in one more device, also answered here. A device that is let in can do what the person
    /// can (docs/remote.md section 3), so it can let in another of theirs: the laptop at work, from the phone, with
    /// nobody at the Mac.
    public static let newDevice = "new_device"
    /// What `apply` may carry from a page: a to-do's changes. A binder's settings, what it discloses and its
    /// documents are not changed from a page in this step.
    public static let todoOps: Set<String> = ["add_item", "edit_item", "update_item", "set_status", "complete", "drop", "reopen"]

    /// The name to log for a request: one from the lists above, or `other`. Never text a page sent.
    public static func logName(_ request: JSONObject) -> String {
        guard case .string(let command)? = request["command"],
              forwarded.contains(command) || reads.contains(command) || command == newDevice else { return "other" }
        return command
    }

    let support: URL
    /// The runtime's routing of one app request: the request's text in, the answer's text out.
    let route: @Sendable (String) async -> String
    let now: @Sendable () -> Date

    public init(support: URL, now: @escaping @Sendable () -> Date = { Date() }, route: @escaping @Sendable (String) async -> String) {
        self.support = support; self.route = route; self.now = now
    }

    static func refusal(_ line: String) -> String { JSONWriter.compact(.obj([("ok", .bool(false)), ("error", .str(line))])) }
    static let unknownCommand = refusal("This page cannot do that.")
    static let unknownBinder = refusal("This binder is not on the Mac's shelf now. Reload the list.")
    static let notATodoChange = refusal("Only to-dos can be changed from this page.")

    /// The answer to one request of a signed-in device, as the text of a JSON object.
    public func ask(_ request: JSONObject) async -> String {
        guard case .string(let command)? = request["command"] else { return Self.unknownCommand }
        if command == "binders" || command == "todos" {
            var answer = command == "todos" ? RemoteReads.todos(support: support, now: now()) : RemoteReads.binders(support: support, now: now())
            answer.set("ok", .bool(true))
            return JSONWriter.compact(.object(answer))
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
        guard Self.forwarded.contains(command) || command == "binder" else { return Self.unknownCommand }
        guard case .string(let id)? = request["binder"] else { return Self.unknownBinder }
        if command == "binder" {
            guard var answer = RemoteReads.binder(id, support: support, now: now()) else { return Self.unknownBinder }
            answer.set("ok", .bool(true))
            return JSONWriter.compact(.object(answer))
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
}
