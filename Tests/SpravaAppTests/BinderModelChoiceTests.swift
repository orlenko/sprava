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
        #expect(BinderModelChoice.all.map(\.id) == ["fable", "opus", "sonnet", "haiku"] && BinderModelChoice.name("haiku") == "Haiku")
    }

    @Test func aMessageCarriesTheChosenModel() {
        let request = ChatSendRequest(binderID: "invented-a", requestID: UUID(), text: "Invented words.")
        let fields = ClaudeBinderConversation.sendFields(request, model: "sonnet")
        #expect(fields.map(\.0) == ["request_id", "text", "model"])
        #expect(fields.last?.1 == .str("sonnet") && fields[1].1 == .str("Invented words."))
    }
}
