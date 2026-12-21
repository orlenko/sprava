import BinderFormat
import Foundation
import SpravaKit
import Testing
@testable import SpravaApp

@MainActor
@Suite struct TodoDiscussionTests {
    let a = URL(fileURLWithPath: "/invented/garden")
    let b = URL(fileURLWithPath: "/invented/garden-2")
    let item = Item(raw: .obj([("id", .str("task-07")), ("title", .str("Order\nseedlings 🌱"))]), index: 0)

    @Test func revealsTheConversationInBothLayouts() {
        let workspace = BinderWorkspaceSelection()
        workspace.showCards(in: b)
        workspace.toggleSettings(b)
        workspace.showConversation(in: b)
        #expect(workspace.opensConversation(b))
        #expect(!workspace.showsSettings(b))
        #expect(workspace.surface(for: b, hasConversation: false) == .conversation)
        #expect(!workspace.opensConversation(a))
    }

    @Test func opensInTheRightThreadOnceWithoutSendingOrReplacingADraft() async {
        let runtime = StandInRuntime()
        let first = UUID().uuidString, second = UUID().uuidString
        runtime.answers["claude_binder"] = { [a] value in
            let id = value["binder"] == .str(a.path) ? first : second
            return JSONWriter.compact(.obj([("ok", .bool(true)), ("enabled", .bool(true)), ("binder_id", .str(id))]))
        }
        runtime.answers["chat_history"] = { _ in #"{"ok":true,"turns":[]}"# }
        let conversation = ClaudeBinderConversation(client: runtime.client)
        await conversation.show(b)
        conversation.chat.draft = "Keep this draft."
        await conversation.show(a)
        conversation.chat.draft = "Different binder"
        conversation.discuss(item, in: b, alreadyOpen: false)
        #expect(conversation.chat.draft == "Different binder")
        await conversation.show(b)
        let expected = "Keep this draft.\n\nLet’s talk about the to-do task-07 (Order seedlings 🌱): "
        #expect(conversation.chat.draft == expected)
        #expect(conversation.chat.focusRequest != nil)
        await conversation.show(b)
        #expect(conversation.chat.draft == expected)
        #expect(conversation.chat.queued.isEmpty && conversation.chat.entries.isEmpty)
        await conversation.show(a)
        #expect(conversation.chat.draft == "Different binder")
        #expect(conversation.chat.focusRequest == nil)
        #expect(!runtime.sent.contains { $0["command"] == .str("chat_send") })
    }

    @Test func disconnectedBinderWaitsForItsIdentityAndOpenBinderUsesTheCurrentDraft() async {
        let runtime = StandInRuntime()
        runtime.answers["claude_binder"] = { _ in #"{"ok":true,"enabled":false}"# }
        let conversation = ClaudeBinderConversation(client: runtime.client)
        conversation.discuss(item, in: b, alreadyOpen: false)
        await conversation.show(b)
        #expect(conversation.chat.draft.isEmpty)
        #expect(conversation.discussionPrompts[b]?.contains("task-07") == true)
        let id = UUID().uuidString
        runtime.answers["claude_binder"] = { _ in
            JSONWriter.compact(.obj([("ok", .bool(true)), ("enabled", .bool(true)), ("binder_id", .str(id))]))
        }
        await conversation.show(b)
        #expect(conversation.chat.draft.contains("task-07"))
        #expect(conversation.discussionPrompts.isEmpty)
        conversation.chat.draft = ""
        let other = Item(raw: .obj([("id", .int(42)), ("title", .str("Pick tools"))]), index: 1)
        conversation.discuss(other, in: b, alreadyOpen: true)
        #expect(conversation.chat.draft == "Let’s talk about the to-do 42 (Pick tools): ")
        #expect(conversation.chat.queued.isEmpty)
    }
}
