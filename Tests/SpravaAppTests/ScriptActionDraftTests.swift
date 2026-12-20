import Foundation
import Services
import SpravaKit
@testable import SpravaApp
import Testing

struct ScriptActionDraftTests {
    @Test func manualByDefaultWithLiteralLinesAndOptionalLocalTime() {
        var draft = ScriptDraft()
        #expect(draft.settings.dailyMinute == nil)
        draft.arguments = "one two\n--flag\n.\n"
        #expect(draft.settings.arguments == ["one two", "--flag", "."])
        for minute in [0, 125, 1439] {
            draft.time = ScriptDraft.clock(minute)
            draft.daily = true
            #expect(draft.settings.dailyMinute == minute)
        }
        draft.daily = false
        #expect(draft.settings.dailyMinute == nil)
    }

    @Test func mondayDraftNeedsNoScriptOrArguments() {
        var draft = ScriptDraft(monday: true)
        draft.board = " 1234 "
        #expect(draft.settings.mondayBoard == "1234")
        #expect(draft.settings.script.isEmpty && draft.settings.arguments.isEmpty)
        #expect(draft.settings.dailyMinute == nil)
    }

    @MainActor @Test func onlyTheListCanRetryAfterConnectionLoss() {
        for name in ScriptActions.names {
            let request = JSONObject([("command", .str(name)), ("binder", .str("/example"))])
            #expect(RuntimeClient.isRead(request) == (name == "script_actions"))
        }
    }
}
