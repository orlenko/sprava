import Foundation
import SpravaKit

/// The installed CLI's contract, checked on invented binders (Claude 2.1.304; with tools, 2.1.316).
/// A genuine result, the original input acknowledgment, and the same verified session are all required.
/// `tools` is what the launch offered: without a shell among them, a frame naming any other tool fails the turn, and
/// with none it is the tool-free contract of the setup check. This does not authorize a launch or grant any capability.
///
/// A session with a shell is a binder's agent, which does what the person can (decisions.md D52), and it runs with the
/// person's own Claude Code setup under a CLI that updates itself. It is held only to what makes a turn: its own
/// session, a start that lists the shell and has Sprava's tools connected, the person's line taken, and one result.
/// A tool, a server, a kind of block or a notice it was not told of does not fail the turn: a plugin the person
/// installed or a newer CLI may add any of them, none can do what the shell cannot, and refusing would end every turn
/// in every binder until Sprava was changed.
struct ClaudeReadOnlyFrames {
    let sessionID: UUID
    let original: String
    var tools: Set<String> = []
    /// Whether the launch offered Sprava's own tools, so the agent may send their requests on this pipe.
    var appTools = false
    /// A routed CLI can refresh its own login. Give it one native retry within this process.
    var canRetrySignIn = false
    /// Requests from the agent for Sprava's tools, oldest first, to be answered on the same pipe.
    private(set) var toolRequests: [(id: String, message: JSONObject)] = []
    private var answeredRequests = Set<String>()
    private(set) var initialized = false
    private(set) var acknowledged = false
    private(set) var reply: String?
    private var receivedResult = false
    private(set) var backgroundTaskStarted = false
    private var interruptAcknowledged = false
    private var limitReached = false
    private var toolUsed = false
    /// How much of the model's context this session's last request used, and how much it can hold.
    private(set) var contextTokens: Int?
    private(set) var contextWindow: Int?
    /// What the turn is doing now, for the person's status line and nothing else.
    private(set) var activity = ClaudeTurnActivity()
    /// The model the session's own requests ran on, as its last frame named it. A subagent may run on another.
    private var sessionModel: String?
    /// A binder's agent, which runs a whole session and is walled by its sandbox.
    private var hasShell: Bool { tools.contains("Bash") }
    /// The CLI lists its subagent tool as Task and names its calls Agent (CLI 2.1.332); an older one used one name for both.
    static func offered(_ name: String) -> String { name == "Agent" ? "Task" : name }
    /// Whether a frame is a subagent's: one the session started with Task, working inside the same process.
    private static func fromSubagent(_ value: JSONObject) -> Bool { value["parent_tool_use_id"] != nil && value["parent_tool_use_id"] != .null }
    var ended: Bool { receivedResult && (interruptID == nil || interruptAcknowledged) }
    var interruptID: UUID?
    static let maximumReplyBytes = 1024 * 1024

    mutating func receive(_ value: JSONObject) throws {
        guard let type = value["type"]?.stringValue else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
        if let session = value["session_id"], session != .string(sessionID.uuidString.lowercased()) {
            throw ClaudeReadOnlyTurn.Failure.protocolMismatch
        }
        switch type {
        case "system":
            try system(value)
        case "user":
            // Native interruption markers belong to discarded engine context, never app/person history.
            if acknowledged && interruptID != nil { return }
            if acknowledged, !receivedResult { activity.toolFinished() }
            // A tool's result: data for the model, never a reply, an acknowledgment or a permission. An agent with file tools runs a
            // whole session, so a compaction's summary and whatever else the CLI streams as a user frame pass the same way.
            if acknowledged, !receivedResult, hasShell { return }
            if acknowledged, !tools.isEmpty, !receivedResult, value["parent_tool_use_id"] == nil || value["parent_tool_use_id"] == .null,
               let blocks = value["message"]?["content"]?.arrayValue, blocks.allSatisfy({ $0["type"] == .str("tool_result") }) { return }
            guard initialized, !acknowledged, value["session_id"] != nil,
                  value["message"]?["role"] == .str("user"),
                  value["parent_tool_use_id"] == nil || value["parent_tool_use_id"] == .null,
                  text(value["message"]?["content"]) == original else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            acknowledged = true
        case "assistant":
            // In a session with a shell the blocks are not checked (see the type's note): a subagent has the tools its
            // kind is given, and the session's own may come from a plugin or a newer CLI.
            let subagent = Self.fromSubagent(value)
            guard initialized, acknowledged, !receivedResult, hasShell || safeBlocks(value["message"]?["content"]) else {
                throw ClaudeReadOnlyTurn.Failure.protocolMismatch
            }
            if value["message"]?["content"]?.arrayValue?.contains(where: { $0["type"] == .str("tool_use") }) == true { toolUsed = true }
            activity.saw(value["message"]?["content"]?.arrayValue ?? [])
            if !subagent, let model = value["message"]?["model"]?.stringValue, model.utf8.count <= 128 { sessionModel = model }
            // The last model request's whole prompt is how full the session is; the result's totals add up every request and every resume.
            // A subagent's request is its own conversation, and says nothing of how full the session is.
            if !subagent, let usage = value["message"]?["usage"] {
                let parts: [Int] = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].map { key in
                    usage[key]?.numberValue?.safeInteger.map { Int(clamping: $0) } ?? 0
                }
                if parts.contains(where: { $0 > 0 }) { contextTokens = parts.reduce(0) { $0.addingReportingOverflow($1).partialValue } }
            }
            if value["is_api_error_message"] == .bool(true), value["error"] == .str("authentication_failed"),
               value["api_error_status"] == .int(401) { throw authenticationFailure }
        case "stream_event":
            guard initialized, acknowledged, !receivedResult, let event = value["event"]?.objectValue,
                  event["type"]?.stringValue != nil else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            if hasShell {
                if event["content_block"]?["type"] == .str("tool_use") { toolUsed = true }
                return // Partial data; only the result makes a reply.
            }
            if let block = event["content_block"], !safeBlocks(.array([block])) { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            if let blocks = event["message"]?["content"], !safeBlocks(blocks) { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            if let delta = event["delta"] {
                guard delta.objectValue != nil else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
                let kind = delta["type"]?.stringValue ?? ""
                guard !tools.isEmpty || (kind != "input_json_delta" && !kind.hasPrefix("tool_")), !kind.hasPrefix("mcp_") else {
                    throw ClaudeReadOnlyTurn.Failure.protocolMismatch
                }
            } // Partial data never becomes a final reply, acknowledgment, or permission.
        case "result":
            guard initialized, acknowledged, !receivedResult, value["session_id"] != nil,
                  let failed = value["is_error"]?.boolValue, let subtype = value["subtype"]?.stringValue else {
                throw ClaudeReadOnlyTurn.Failure.protocolMismatch
            }
            // The session's own model when subagents ran on others; the only one otherwise.
            let models = value["modelUsage"]?.objectValue?.entries
            if let window = (models?.first { $0.key == sessionModel } ?? models?.first)?.value["contextWindow"]?.numberValue?.safeInteger { contextWindow = Int(clamping: window) }
            if failed, value["api_error_status"] == .int(401) { throw authenticationFailure }
            // Before any tool ran nothing can have changed, so this turn can start again on another account.
            if failed, limitReached || value["api_error_status"] == .int(429) { throw toolUsed ? ClaudeReadOnlyTurn.Failure.usageLimitMidTurn : .usageLimit }
            // Current native versions can use subtype=success for an API failure. is_error is decisive;
            // no error body becomes a reply, and a network/provider refusal is not a protocol mismatch.
            if failed { receivedResult = true; return }
            if subtype == "success", !failed {
                if let result = value["result"]?.stringValue {
                    guard result.utf8.count <= Self.maximumReplyBytes else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
                    reply = result
                } else if interruptID == nil { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            } else {
                throw ClaudeReadOnlyTurn.Failure.protocolMismatch
            }
            receivedResult = true
        case "control_request":
            // These come before the init frame as well: the agent asks what the tools are while starting.
            guard appTools, !receivedResult, let id = value["request_id"]?.stringValue, id.utf8.count <= 128,
                  value["request"]?["subtype"] == .str("mcp_message"), value["request"]?["server_name"] == .str(ClaudeAppTools.server),
                  let message = value["request"]?["message"]?.objectValue else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            toolRequests.append((id, message))
        case "control_response":
            // The agent repeats an answer it was sent.
            if appTools, let id = value["response"]?["request_id"]?.stringValue, answeredRequests.remove(id) != nil { return }
            guard initialized, let interruptID,
                  value["response"]?["request_id"] == .str(interruptID.uuidString.lowercased()),
                  value["response"]?["subtype"] == .str("success") else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            interruptAcknowledged = true
        case "rate_limit_event":
            guard initialized else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
            // Only a turn that then fails is put down to it: an allowance can be refused and a fallback still answer.
            if value["rate_limit_info"]?["status"] == .str("rejected") { limitReached = true }
        default:
            // Only the result frame can make a reply, so a kind of frame a newer CLI adds cannot fail an agent's long turn.
            guard hasShell else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
        }
    }

    /// The requests waiting for an answer; each is expected back once, as `control_response`, when the agent repeats it.
    mutating func takeToolRequests() -> [(id: String, message: JSONObject)] {
        defer { toolRequests = [] }
        for request in toolRequests { answeredRequests.insert(request.id) }
        return toolRequests
    }
    /// Whether a tool may run now: the person's line has arrived, the turn has no result yet and no Stop was sent.
    var turnOpen: Bool { acknowledged && !receivedResult && interruptID == nil }

    /// Sprava's own server is there exactly when the launch offered its tools, and connected. A session with a shell
    /// may list others in any state: the person's own (decisions.md D57), one that did not connect taking nothing
    /// from the session. Without a shell no other server may be listed.
    private var serversAsExpected: (JSONValue?) -> Bool {
        let expected = appTools, others = hasShell
        return { value in
            guard let listed = value?.arrayValue else { return false }
            let own = listed.filter { $0["name"] == .str(ClaudeAppTools.server) }
            return own.count == (expected ? 1 : 0) && own.allSatisfy({ $0["status"] == .str("connected") }) && (others || own.count == listed.count)
        }
    }

    private mutating func system(_ value: JSONObject) throws {
        guard let subtype = value["subtype"]?.stringValue, subtype.utf8.count <= 128 else { throw ClaudeReadOnlyTurn.Failure.protocolMismatch }
        if subtype == "init" {
            // The CLI turns dontAsk into default when it strips the token from commands' environments (CLI 2.1.316). With no
            // person to ask, a tool not on the launch's list is still refused.
            // A session with a shell starts whatever else it lists, fewer tools than it was offered or more, and
            // whatever it calls its mode, as long as the shell is there (see the type's note). Without a shell the
            // list must be the one offered.
            let listed = Set((value["tools"]?.arrayValue?.compactMap(\.stringValue) ?? ["(none)"]).map(Self.offered))
            guard !initialized, value["session_id"] == .str(sessionID.uuidString.lowercased()),
                  listed == tools || (hasShell && listed.contains("Bash")), serversAsExpected(value["mcp_servers"]),
                  hasShell || value["permissionMode"] == .str("dontAsk") || (!tools.isEmpty && value["permissionMode"] == .str("default")) else {
                throw ClaudeReadOnlyTurn.Failure.protocolMismatch
            }
            initialized = true
        } else {
            // CLI 2.1.304 emits ui_invalidate/status and further system telemetry. None establishes
            // readiness or turn success. Unexpected capability activity/scope changes still fail closed.
            // A session with a shell is told whatever the CLI tells it: of a server of the person's that connects
            // late, of its tools, or anything a newer CLI adds. None of that makes a reply.
            guard hasShell || (!(tools.isEmpty ? ["hook_", "tool_", "mcp_", "permission_"] : ["hook_", "mcp_"]).contains(where: subtype.hasPrefix)
                               && ["tools", "mcp_servers", "permissionMode"].allSatisfy({ value[$0] == nil })) else {
                throw ClaudeReadOnlyTurn.Failure.protocolMismatch
            }
            if acknowledged, subtype == "task_started", hasShell, tools.contains("TaskStop") {
                backgroundTaskStarted = true
            }
            if initialized, subtype == "api_retry", value["error"] == .str("authentication_failed"),
               value["error_status"] == .int(401) {
                guard canRetrySignIn else { throw authenticationFailure }
                canRetrySignIn = false
            }
        }
    }

    private var authenticationFailure: ClaudeReadOnlyTurn.Failure { toolUsed ? .authenticationMidTurn : .authentication }

    /// For a session without a shell: only text, thinking and the tools the launch offered.
    private func safeBlocks(_ value: JSONValue?) -> Bool {
        guard let blocks = value?.arrayValue else { return false }
        return blocks.allSatisfy { block in
            if block["type"] == .str("tool_use") { return block["name"]?.stringValue.map { tools.contains(Self.offered($0)) } == true }
            return ["text", "thinking", "redacted_thinking"].contains(block["type"]?.stringValue ?? "")
        }
    }

    private func text(_ value: JSONValue?) -> String? {
        if let string = value?.stringValue { return string }
        guard let blocks = value?.arrayValue,
              blocks.allSatisfy({ $0["type"] == .str("text") && $0["text"]?.stringValue != nil }) else { return nil }
        return blocks.compactMap { $0["text"]?.stringValue }.joined()
    }
}
