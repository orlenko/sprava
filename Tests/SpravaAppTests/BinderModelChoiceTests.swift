import Foundation
import Services
import SpravaKit
import Testing
@testable import SpravaApp

/// The model a binder's conversation runs on is the person's choice, kept per binder and sent with every message
/// (plan section 8 row 10). Invented binder ids; preferences of the test's own.
@Suite struct BinderModelChoiceTests {
    func choices() -> (BinderModelChoice, () -> Void) {
        let suite = "sprava-model-choice-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (BinderModelChoice(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    @Test func aBinderRunsOnOpusUntilThePersonChoosesAnother() {
        let (choice, clean) = choices(); defer { clean() }
        #expect(choice.model(for: "invented-a") == "opus")
        choice.choose("fable", for: "invented-a")
        #expect(choice.model(for: "invented-a") == "fable" && choice.model(for: "invented-b") == "opus")
        // Only the four the runtime takes are kept or given back.
        choice.choose("claude-invented", for: "invented-a")
        #expect(choice.model(for: "invented-a") == "fable")
        choice.defaults.set("claude-invented", forKey: "claude.model.invented-b")
        #expect(choice.model(for: "invented-b") == "opus")
        choice.choose("opus", for: "invented-a")
        #expect(choice.model(for: "invented-a") == "opus" && choice.defaults.object(forKey: "claude.model.invented-a") == nil)
        #expect(BinderModelChoice.claude.map(\.id) == ["fable", "opus", "sonnet", "haiku"] && BinderModelChoice.name("haiku") == "Haiku")
    }

    /// Codex is a choice beside Claude's models (decisions.md D62), kept and sent the same way.
    @Test func aBinderCanRunOnCodex() {
        let (choice, clean) = choices(); defer { clean() }
        choice.choose("codex", for: "invented-a")
        #expect(choice.model(for: "invented-a") == "codex" && choice.model(for: "invented-b") == "opus")
        #expect(BinderModelChoice.all.map(\.id) == ["fable", "opus", "sonnet", "haiku", "codex"] && BinderModelChoice.name("codex") == "Codex")
        let request = ChatSendRequest(binderID: "invented-a", requestID: UUID(), text: "Invented words.")
        #expect(ClaudeBinderConversation.sendFields(request, model: choice.model(for: "invented-a")).last?.1 == .str("codex"))
        choice.choose("sonnet", for: "invented-a")
        #expect(choice.model(for: "invented-a") == "sonnet")
    }

    @Test func aMessageCarriesTheChosenModel() {
        let request = ChatSendRequest(binderID: "invented-a", requestID: UUID(), text: "Invented words.")
        let fields = ClaudeBinderConversation.sendFields(request, model: "sonnet")
        #expect(fields.map(\.0) == ["request_id", "text", "model"])
        #expect(fields.last?.1 == .str("sonnet") && fields[1].1 == .str("Invented words."))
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
