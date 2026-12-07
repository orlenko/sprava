import Foundation
import SpravaKit
import Synchronization
import Testing
@testable import Brains

@Suite struct AntigravityTurnTests {
    static let native = "06bc0000-1111-4222-8333-444455556666"

    @Test(arguments: [false, true])
    func sendsNativeModelAndPromptThroughACP(resume: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-agy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("router")
        try Self.router.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let keep = Mutex<String?>(nil)
        let turn = AntigravityTurn(router: .init(program: script, home: dir.path, user: "invented", path: "/usr/bin:/bin"),
                                   sessionID: UUID(), previous: resume ? Self.native : nil, model: "gemini-invented-high",
                                   policy: "Invented policy.", directory: dir, environment: [:], tools: nil,
                                   limits: try .init(inactivity: .seconds(5), overall: .seconds(10), terminationGrace: .seconds(1)),
                                   onSpawn: { _ in }, onSession: { id in keep.withLock { $0 = id } })
        #expect(try await turn.run("Invented prompt.", resume: resume) == .text("Invented reply."))
        #expect(turn.processExitConfirmed)
        #expect(keep.withLock { $0 } == Self.native)

        let frames = try String(contentsOf: dir.appendingPathComponent("requests"), encoding: .utf8)
            .split(separator: "\n").map { try JSONParser.parse(Data($0.utf8)).value }
        #expect(frames.map { $0["method"]?.stringValue } == ["initialize", resume ? "session/resume" : "session/new",
                                                             "session/set_config_option", "session/prompt"])
        #expect(frames[1]["params"]?["sessionId"]?.stringValue == (resume ? Self.native : nil))
        #expect(frames[1]["params"]?["_meta"]?["antigravity"]?["systemPrompt"]?["append"] == .str("Invented policy."))
        #expect(frames[2]["params"]?["value"] == .str("gemini-invented-high"))
        #expect(frames[3]["params"]?["prompt"]?.arrayValue?.first?["text"] == .str("Invented prompt."))
    }

    // Catches progress from another session, and provisional words that preceded tool work.
    static let router = #"""
    #!/bin/sh
    set -eu
    test "$1" = run && test "$2" = agy && test "$6" = acp || exit 78
    step() {
        IFS= read -r line
        printf '%s\n' "$line" >> requests
        printf '%s\n' "$@"
    }
    step '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"_meta":{"antigravity":{"systemPrompt":{"append":true}}}}}}'
    step '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"06bc0000-1111-4222-8333-444455556666"}}'
    step '{"jsonrpc":"2.0","id":3,"result":{}}'
    step '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"invented-other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Ignore this."}}}}' \
         '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"06bc0000-1111-4222-8333-444455556666","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"I will check."}}}}' \
         '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"06bc0000-1111-4222-8333-444455556666","update":{"sessionUpdate":"tool_call","kind":"execute","status":"pending"}}}' \
         '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"06bc0000-1111-4222-8333-444455556666","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Invented "}}}}' \
         '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"06bc0000-1111-4222-8333-444455556666","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"reply."}}}}' \
         '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
    """#
}
