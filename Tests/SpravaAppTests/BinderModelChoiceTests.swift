import Foundation
import Services
import SpravaKit
import Testing
@testable import SpravaApp

@Suite struct BinderModelChoiceTests {
    @Test func sendsThePromptWithoutPinningAModel() {
        let request = ChatSendRequest(binderID: "invented-a", requestID: UUID(), text: "Invented words.")
        let fields = ClaudeBinderConversation.sendFields(request)
        #expect(fields.map(\.0) == ["request_id", "text"])
        #expect(fields[1].1 == .str(request.text))
    }
}

/// What a binder's earlier turns left running is shown with a way to stop it (decisions.md D56).
@Suite struct LeftRunningLineTests {
    func reply(_ fields: [(String, JSONValue)]) -> JSONObject { .init(fields.map { (key: $0.0, value: $0.1) }) }

    @Test func nothingIsShownWhenNothingIsLeft() {
        #expect(ClaudeBinderConversation.leftRunningLine(0) == nil)
        #expect(ClaudeBinderConversation.leftRunning(reply([])) == 0)
        #expect(ClaudeBinderConversation.leftRunning(reply([("running", .int(-2))])) == 0)
        #expect(ClaudeBinderConversation.leftRunning(reply([("running", .str("3"))])) == 0)
    }

    @MainActor @Test func theLineCountsWhatIsLeftAndOffersToStopIt() throws {
        #expect(ClaudeBinderConversation.leftRunning(reply([("running", .int(3))])) == 3)
        let one = try #require(ClaudeBinderConversation.leftRunningLine(1)), three = try #require(ClaudeBinderConversation.leftRunningLine(3))
        #expect(one.text == "1 process started in an earlier turn is still running." && one.button == "Stop it")
        #expect(three.text == "3 processes started in earlier turns are still running." && three.button == "Stop them")
        #expect(RuntimeClient.reads.contains("chat_background") && !RuntimeClient.reads.contains("chat_background_stop"))
    }
}
