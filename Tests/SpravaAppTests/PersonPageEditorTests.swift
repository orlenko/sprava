import Foundation
import Testing
import SpravaKit
@testable import SpravaApp

@MainActor @Suite struct PersonPageEditorTests {
    @Test func aFailedSavePreservesTheTextAndTheExpectedOriginal() async {
        var sent: JSONValue?
        let client = RuntimeClient(answer: { raw in
            let request = try JSONParser.parse(raw).value
            if request["command"] == .str("page_reading") { return #"{"ok":true,"text":""}"# }
            sent = request
            throw CocoaError(.fileWriteNoPermission)
        })
        let editor = PersonPageEditor(client: client)
        let page = PersonPageEditor.Page(folder: URL(fileURLWithPath: "/invented"), document: .int(7), path: "garden.pdf", revision: String(repeating: "a", count: 64), number: 3)
        await editor.open(page)
        #expect(editor.original == "" && editor.loaded)
        editor.text = "Water the trays at dusk."
        await editor.save()
        #expect(sent?["document_id"] == .int(7) && sent?["page"] == .int(3) && sent?["expected"] == .str(""))
        #expect(editor.text == "Water the trays at dusk." && editor.draftState.hasChanges && !editor.saving)
    }

    /// Two windows open one page before either reply is here; a page closed and opened again has an old reply coming.
    @Test(arguments: [false, true]) func aLateReplyNeverReplacesWhatWasTyped(reopened: Bool) async throws {
        var waiting: [CheckedContinuation<String, any Error>] = []
        let client = RuntimeClient(answer: { _ in try await withCheckedThrowingContinuation { waiting.append($0) } })
        let editor = PersonPageEditor(client: client)
        let page = PersonPageEditor.Page(folder: URL(fileURLWithPath: "/invented"), document: .int(7), path: "garden.pdf", revision: String(repeating: "a", count: 64), number: 3)
        let first = Task { await editor.open(page) }
        while waiting.count < 1 { await Task.yield() }
        if reopened { editor.close() }
        let second = Task { await editor.open(page) }
        while waiting.count < 2 { await Task.yield() }
        // The reply to this visit opens the page: the second one after a close, else whichever comes first.
        waiting[reopened ? 1 : 0].resume(returning: #"{"ok":true,"text":"Old."}"#)
        await (reopened ? second : first).value
        #expect(editor.loaded && editor.text == "Old.")
        editor.text = "Water the trays at dusk."
        waiting[reopened ? 0 : 1].resume(returning: #"{"ok":true,"text":"Old."}"#)
        await (reopened ? first : second).value
        #expect(editor.text == "Water the trays at dusk." && editor.draftState.hasChanges && editor.message == nil)
    }
}
