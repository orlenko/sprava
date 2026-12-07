import Foundation
import SpravaKit

/// What `codex exec --json` prints, one JSON object a line, read into what a turn needs: the thread's id, the
/// reply, what the turn is doing, and how it ended. Seen with CLI 0.174.0: `thread.started` with `thread_id`,
/// `turn.started`, `item.started` / `item.updated` / `item.completed` with an `item` of a `type`
/// (`agent_message`, `reasoning`, `command_execution`, `file_change`, `mcp_tool_call`, `web_search`, `todo_list`,
/// `error`), `turn.completed` with `usage`, `turn.failed` with `error.message`, and `error` with `message`.
/// A kind this reader does not know is passed over: the CLI adds kinds, and none of them is an instruction to Sprava.
struct CodexEvents {
    /// The thread the CLI started or continued; a later turn names it to go on.
    private(set) var thread: String?
    /// The last thing the agent said; what it says before a tool call is replaced by what it says after.
    private(set) var reply: String?
    private(set) var completed = false
    /// Why the turn failed, when the CLI said: by the words of its message, never kept. A limit is one before
    /// anything ran only if nothing ran by the turn's end, whenever the CLI spoke of it.
    var failure: ClaudeReadOnlyTurn.Failure? {
        guard worked else { return said }
        switch said {
        case .usageLimit: return .usageLimitMidTurn
        case .authentication: return .authenticationMidTurn
        default: return said
        }
    }
    private var said: ClaudeReadOnlyTurn.Failure?
    /// Whether a command, a file change or a tool call began: a turn refused after that may have changed something.
    private(set) var worked = false
    private(set) var contextTokens: Int?
    private(set) var activity = ClaudeTurnActivity()

    /// The CLI said the turn failed.
    private(set) var failed = false
    /// The CLI said the turn is over, well or not: nothing after this is the turn's.
    var ended: Bool { completed || failed }

    mutating func receive(_ event: JSONObject) throws {
        switch event["type"]?.stringValue {
        case "thread.started":
            guard let id = event["thread_id"]?.stringValue, CodexLaunch.isThread(id) else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            thread = id
        case "item.started", "item.updated", "item.completed":
            guard let item = event["item"]?.objectValue else { return }
            let done = event["type"] == .str("item.completed")
            switch item["type"]?.stringValue {
            case "agent_message":
                if done, let text = item["text"]?.stringValue, !text.isEmpty { reply = text }
                activity.saw([.obj([("type", .str("text"))])])
            case "reasoning": activity.saw([.obj([("type", .str("thinking"))])])
            case "command_execution": tool("Bash", [("command", item["command"] ?? .str(""))], done: done)
            case "file_change": tool("Edit", [("file_path", item["changes"]?.arrayValue?.first?["path"] ?? .str(""))], done: done)
            case "mcp_tool_call": tool("mcp__\(item["server"]?.stringValue ?? "")__\(item["tool"]?.stringValue ?? "")", [], done: done)
            case "web_search": tool("WebSearch", [("query", item["query"] ?? .str(""))], done: done)
            default: break
            }
        case "turn.completed":
            contextTokens = (event["usage"]?["input_tokens"]?.numberValue?.safeInteger).map { Int(clamping: $0) }
            completed = true
        case "turn.failed":
            said = Self.classify(event["error"]?["message"]?.stringValue ?? ""); failed = true
        case "error":
            // The CLI's own failure, which a `turn.failed` or the process's end follows. Kept until then.
            said = Self.classify(event["message"]?.stringValue ?? "")
        default: break
        }
    }

    private mutating func tool(_ name: String, _ input: [(String, JSONValue)], done: Bool) {
        worked = true
        if done { activity.toolFinished() } else { activity.saw([.obj([("type", .str("tool_use")), ("name", .str(name)), ("input", .obj(input))])]) }
    }

    /// The words a provider refuses with when an account is at its limit, as the person's router knows them too.
    private static let limits: [NSRegularExpression] = [
        #"hit your (usage|session|weekly|5-hour|5 hour) limit"#, #"usage limit"#,
        #"you('ve| have) (reached|exceeded) (your|the) (usage|rate|weekly|session) limit"#, #"out of (codex|claude) messages"#,
        #"rate[_ ]limit[_ ]exceeded"#, #"quota (has been |is )?(exhausted|exceeded)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    private static let signIn: [NSRegularExpression] = [#"not (logged|signed) in"#, #"\b401\b"#, #"unauthorized"#, #"(log|sign) in again"#, #"refresh token"#, #"authentication required"#]
        .compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// What a failure's message means. Only its start is read, and nothing of it is kept or logged.
    static func classify(_ message: String) -> ClaudeReadOnlyTurn.Failure {
        let start = String(message.prefix(4_000)), range = NSRange(start.startIndex..., in: start)
        if limits.contains(where: { $0.firstMatch(in: start, range: range) != nil }) { return .usageLimit }
        if signIn.contains(where: { $0.firstMatch(in: start, range: range) != nil }) { return .authentication }
        return .engineFailed
    }
}
