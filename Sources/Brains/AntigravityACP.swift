import Foundation
import SpravaKit

/// The ACP messages for one agy turn. The native session is resumed in a fresh process, with this turn's MCP
/// socket. Agent text is collected only from updates for that session and only while the prompt is in flight.
struct AntigravityACP {
    typealias Failure = ClaudeReadOnlyTurn.Failure
    private enum Step: Int { case initialize = 1, open, model, prompt }
    private var step = Step.initialize
    private let folder: URL
    private let previous: String?
    private let model: String
    private let prompt: String
    private let socket: String?
    private let policy: String
    private var replaceText = false
    private var answer = ""
    private var answerBytes = 0
    private var worked = false
    private(set) var session: String?
    private(set) var reply: ClaudeReadOnlyTurn.Reply?
    private(set) var activity = ClaudeTurnActivity()
    private(set) var context: (used: Int, window: Int?)?

    init(folder: URL, previous: String?, model: String, policy: String, prompt: String, socket: String?) {
        self.folder = folder
        self.previous = previous
        self.model = model
        self.policy = policy
        self.prompt = prompt
        self.socket = socket
    }

    var firstRequest: JSONValue {
        request(.initialize, "initialize", [("protocolVersion", .int(1)), ("clientCapabilities", .obj([]))])
    }

    mutating func receive(_ frame: JSONObject) throws -> JSONValue? {
        guard frame["jsonrpc"] == .str("2.0") else { throw Failure.protocolMismatch }
        if let method = frame["method"]?.stringValue {
            if let id = frame["id"] {
                // The CLI owns terminal and file tools. The client advertises no filesystem or terminal APIs.
                return .obj([("jsonrpc", .str("2.0")), ("id", id), ("error", .obj([
                    ("code", .int(-32601)), ("message", .str("Client method unavailable"))
                ]))])
            }
            if method == "session/update", step == .prompt, reply == nil, let session,
               let params = frame["params"]?.objectValue, params["sessionId"] == .str(session),
               let update = params["update"]?.objectValue {
                try updateActivity(update)
            }
            return nil
        }
        guard reply == nil, frame["id"] == .int(step.rawValue) else { throw Failure.protocolMismatch }
        if let error = frame["error"]?.objectValue {
            let failure = CodexEvents.classify(error["message"]?.stringValue ?? "")
            switch failure {
            case .usageLimit: throw worked ? Failure.usageLimitMidTurn : failure
            case .authentication: throw worked ? Failure.authenticationMidTurn : failure
            default: throw failure
            }
        }
        guard let result = frame["result"]?.objectValue else { throw Failure.protocolMismatch }
        switch step {
        case .initialize:
            guard result["protocolVersion"] == .int(1) else { throw Failure.protocolMismatch }
            let server: [JSONValue] = socket.map { [.obj([
                ("name", .str(ClaudeAppTools.server)), ("command", .str(CodexLaunch.relay)),
                ("args", .array([.str("-U"), .str($0)])), ("env", .array([]))
            ])] } ?? []
            var params: [(String, JSONValue)] = [("cwd", .str(folder.path)), ("mcpServers", .array(server))]
            if let previous { params.append(("sessionId", .str(previous))) }
            if !policy.isEmpty, result["agentCapabilities"]?["_meta"]?["antigravity"]?["systemPrompt"]?["append"] == .bool(true) {
                params.append(("_meta", .obj([("antigravity", .obj([("systemPrompt", .obj([("append", .str(policy))]))]))])))
            } else if !policy.isEmpty {
                throw Failure.protocolMismatch
            }
            step = .open
            return request(step, previous == nil ? "session/new" : "session/resume", params)
        case .open:
            guard let id = result["sessionId"]?.stringValue ?? previous, CodexLaunch.isThread(id),
                  previous == nil || previous == id else { throw Failure.protocolMismatch }
            session = id
            step = .model
            return request(step, "session/set_config_option", [("sessionId", .str(id)), ("configId", .str("model")), ("value", .str(model))])
        case .model:
            guard let session else { throw Failure.protocolMismatch }
            step = .prompt
            return request(step, "session/prompt", [
                ("sessionId", .str(session)), ("prompt", .array([.obj([("type", .str("text")), ("text", .str(prompt))])]))
            ])
        case .prompt:
            switch result["stopReason"]?.stringValue {
            case "end_turn":
                guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.endedWithoutResult }
                reply = .text(answer)
            case "cancelled": reply = .interrupted
            default: throw Failure.endedWithoutResult
            }
            return nil
        }
    }

    private func request(_ step: Step, _ method: String, _ params: [(String, JSONValue)]) -> JSONValue {
        .obj([("jsonrpc", .str("2.0")), ("id", .int(step.rawValue)), ("method", .str(method)), ("params", .obj(params))])
    }

    private mutating func updateActivity(_ update: JSONObject) throws {
        switch update["sessionUpdate"]?.stringValue {
        case "agent_message_chunk":
            guard update["content"]?["type"] == .str("text"), let text = update["content"]?["text"]?.stringValue else { return }
            if replaceText { answer = ""; answerBytes = 0; replaceText = false }
            answerBytes += text.utf8.count
            guard answerBytes <= ClaudeReadOnlyFrames.maximumReplyBytes else { throw Failure.outputLimit }
            answer += text
            worked = true
            activity.saw([.obj([("type", .str("text"))])])
        case "agent_thought_chunk":
            activity.saw([.obj([("type", .str("thinking"))])])
        case "tool_call", "tool_call_update":
            worked = true
            replaceText = true
            if ["completed", "failed"].contains(update["status"]?.stringValue ?? "") {
                activity.toolFinished()
            } else if update["sessionUpdate"] == .str("tool_call") {
                let name: String = switch update["kind"]?.stringValue {
                case "execute": "Bash"
                case "edit": "Edit"
                case "search": "Grep"
                case "fetch": "WebFetch"
                default: "Tool"
                }
                activity.saw([.obj([("type", .str("tool_use")), ("name", .str(name)), ("input", .obj([]))])])
            }
        case "usage_update":
            if let used = update["used"]?.numberValue?.safeInteger {
                context = (Int(clamping: used), update["size"]?.numberValue?.safeInteger.map { Int(clamping: $0) })
            }
        default: break
        }
    }
}
