import Foundation
import SpravaKit
import Testing
@testable import Brains

/// A binder's session may start the CLI's subagents (plan section 8 row 10). These are the frames such a turn
/// streams, in the shapes CLI 2.1.332 sent on an invented folder (2026-11-29): the tool is listed as Task and called
/// as Agent, each subagent's work carries the call's id as its parent, and the CLI reports on each as system frames.
@Suite struct ClaudeSubagentFramesTests {
    let session = UUID()
    var id: String { session.uuidString.lowercased() }
    func frame(_ json: String) throws -> JSONObject { try #require(JSONParser.parse(json).value.objectValue) }
    func started(_ tools: Set<String>, listed: [String]? = nil) throws -> ClaudeReadOnlyFrames {
        var frames = ClaudeReadOnlyFrames(sessionID: session, original: "Sort these", tools: tools)
        let list = (listed ?? tools.sorted()).map { "\"\($0)\"" }.joined(separator: ",")
        try frames.receive(frame(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":[\#(list)],"agents":["claude","Explore","general-purpose","Plan"],"mcp_servers":[],"permissionMode":"dontAsk"}"#))
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"isReplay":true,"message":{"role":"user","content":"Sort these"}}"#))
        return frames
    }
    static let binder: Set<String> = ["Read", "Write", "Edit", "Glob", "Grep", "Bash", "WebSearch", "WebFetch", "Task", "NotebookEdit"]

    @Test func aBindersLaunchOffersSubagentsAndNotebooks() {
        // Offered (`--tools`) and allowed without a question (`--allowedTools`): the same list.
        #expect(Set(ClaudeReadLaunch.allowedTools) == Self.binder && ClaudeReadLaunch.tools == ClaudeReadLaunch.allowedTools)
    }

    @Test func aTurnThatStartsSubagentsReachesItsReply() throws {
        var frames = try started(Self.binder)
        let usage = #""usage":{"input_tokens":40000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}"#
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","model":"claude-invented-large","content":[{"type":"tool_use","id":"a1","name":"Agent","input":{"description":"Count the scans","prompt":"How many scans are there?","subagent_type":"Explore"}}],\#(usage)}}"#))
        #expect(frames.activity.doing == "A helper: Count the scans" && frames.contextTokens == 40_000)
        try frames.receive(frame(#"{"type":"system","subtype":"task_started","session_id":"\#(id)","task_id":"t1","run_id":"r1","task_type":"local_agent","subagent_type":"Explore","description":"Count the scans","prompt":"How many scans are there?","is_backgrounded":false,"spawn_depth":1}"#))
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"user","content":[{"type":"text","text":"How many scans are there?"}]}}"#))
        try frames.receive(frame(#"{"type":"rate_limit_event","session_id":"\#(id)","rate_limit_info":{"status":"allowed"}}"#))
        try frames.receive(frame(#"{"type":"system","subtype":"task_progress","session_id":"\#(id)","task_id":"t1","run_id":"r1","tool_use_id":"a1","last_tool_name":"Glob","description":"Count the scans","subagent_type":"Explore","usage":{"total_tokens":900}}"#))
        // The subagent's own request: a small prompt on another model, which is not how full the session is.
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"assistant","model":"claude-invented-small","content":[{"type":"tool_use","id":"g1","name":"Glob","input":{"pattern":"*.pdf"}}],"usage":{"input_tokens":900,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}"#))
        #expect(frames.contextTokens == 40_000 && frames.activity.doing == "Looking through the folders" && frames.activity.steps == 2)
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"g1","content":"a.pdf"}]}}"#))
        try frames.receive(frame(#"{"type":"system","subtype":"task_updated","session_id":"\#(id)","task_id":"t1","run_id":"r1","patch":{"status":"completed"}}"#))
        try frames.receive(frame(#"{"type":"system","subtype":"task_notification","session_id":"\#(id)","task_id":"t1","run_id":"r1","tool_use_id":"a1","status":"completed","summary":"Count the scans","output_file":"","usage":{"total_tokens":1200}}"#))
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"a1","content":"One scan."}]}}"#))
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","model":"claude-invented-large","content":[{"type":"text","text":"One."}]}}"#))
        // The small model is listed first; the session's meter takes its own model's window.
        try frames.receive(frame(#"{"type":"result","subtype":"success","is_error":false,"session_id":"\#(id)","result":"One.","modelUsage":{"claude-invented-small":{"contextWindow":200000},"claude-invented-large":{"contextWindow":1000000}}}"#))
        #expect(frames.reply == "One." && frames.ended && frames.contextTokens == 40_000 && frames.contextWindow == 1_000_000)
    }

    /// A CLI that lists the tool by the name it calls it with is the same launch.
    @Test func theSubagentToolIsOneToolUnderEitherName() throws {
        var listedAsAgent = try started(Self.binder, listed: Self.binder.sorted().map { $0 == "Task" ? "Agent" : $0 })
        try listedAsAgent.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"a1","name":"Task","input":{}}]}}"#))
        #expect(listedAsAgent.activity.doing == "Working with a helper")
        // With one model in the result, the window is that model's whatever the frames named.
        try listedAsAgent.receive(frame(#"{"type":"result","subtype":"success","is_error":false,"session_id":"\#(id)","result":"ok","modelUsage":{"claude-invented-large":{"contextWindow":1000000}}}"#))
        #expect(listedAsAgent.contextWindow == 1_000_000)
    }

    /// A subagent's kind brings its own tools, and the session's own may come from a plugin the person installed or
    /// a newer CLI. In a session with a shell none can do what the shell cannot, so a tool or a kind of block the
    /// launch did not list does not end a long turn, and only the result makes the reply.
    @Test func aToolOrBlockTheLaunchDidNotListDoesNotFailASessionWithAShell() throws {
        var frames = try started(Self.binder)
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"assistant","content":[{"type":"tool_use","id":"x1","name":"InventedHelperTool","input":{}}]}}"#))
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"x2","name":"mcp__invented_plugin__draw","input":{}}]}}"#))
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"assistant","content":[{"type":"invented_block"}]}}"#))
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"invented_block"},{"type":"text","text":"Not the reply."}]}}"#))
        try frames.receive(frame(#"{"type":"stream_event","session_id":"\#(id)","event":{"type":"content_block_start","content_block":{"type":"invented_block"}}}"#))
        try frames.receive(frame(#"{"type":"system","subtype":"mcp_invented_notice","session_id":"\#(id)","tools":["InventedTool"],"permissionMode":"invented"}"#))
        try frames.receive(frame(#"{"type":"system","subtype":"hook_invented_notice","session_id":"\#(id)"}"#))
        #expect(frames.reply == nil && !frames.ended)
        try frames.receive(frame(#"{"type":"result","subtype":"success","is_error":false,"session_id":"\#(id)","result":"the reply"}"#))
        #expect(frames.reply == "the reply" && frames.ended)
        // Another session's frame is still refused.
        var other = try started(Self.binder)
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) {
            try other.receive(frame(#"{"type":"assistant","session_id":"\#(UUID().uuidString.lowercased())","message":{"role":"assistant","content":[{"type":"text","text":"x"}]}}"#))
        }
    }

    /// A CLI that no longer has one of the tools a binder's launch names (a later version renames one) still starts
    /// the session, since the shell does what that tool did. So does one that lists more: a tool a plugin of the
    /// person's adds, or one a newer CLI always has. Without the shell itself the session does not start.
    @Test func aCLIThatListsFewerOrMoreToolsStillStartsABindersSession() throws {
        _ = try started(Self.binder, listed: Self.binder.subtracting(["NotebookEdit", "Task"]).sorted())
        _ = try started(Self.binder, listed: Self.binder.union(["InventedTool", "mcp__invented_plugin__draw"]).sorted())
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { _ = try started(Self.binder, listed: Self.binder.subtracting(["Bash"]).sorted()) }
        // Without a shell the list is exact, as before.
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { _ = try started(["Read", "Glob"], listed: ["Read"]) }
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { _ = try started(["Read"], listed: ["Read", "Glob"]) }
    }

    /// Without a shell nothing changed: no subagent tool is offered, and a frame naming one fails the turn.
    @Test func aSessionWithoutAShellHasNoSubagents() throws {
        var frames = try started(["Read"])
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) {
            try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":"a1","message":{"role":"assistant","content":[{"type":"tool_use","id":"x1","name":"Glob","input":{}}]}}"#))
        }
        var agent = try started(["Read"])
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) {
            try agent.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"x1","name":"Agent","input":{}}]}}"#))
        }
    }
}
