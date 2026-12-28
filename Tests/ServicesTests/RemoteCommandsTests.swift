import BinderFormat
import BinderStore
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// What a signed-in device may ask: the listed commands, for a binder named by id. Invented data only.
@Suite struct RemoteCommandsTests {
    final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [JSONObject] = []
        func add(_ text: String) { lock.withLock { if case .object(let r)? = try? JSONParser.parse(text).value { requests.append(r) } } }
        var all: [JSONObject] { lock.withLock { requests } }
    }

    let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-commands-" + UUID().uuidString)
    let noon = Date(timeIntervalSince1970: 1_791_374_400)
    let routed = Routed()
    let folder: URL

    init() throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        folder = try makeTeka(fixture: "sprava-v0", folderName: "estate-example")
        try ShelfStore(supportDirectory: support).add(folder)
        var ids = BinderIDs()
        _ = ids.id(for: folder)
        try ids.save(support.appendingPathComponent("binder-ids.json"))
    }

    var commands: RemoteCommands {
        let routed = routed, noon = noon
        return RemoteCommands(support: support, uploads: RemoteUploads(support: support, importFile: { _, _ in #"{"ok":false}"# }), now: { noon }) { text in
            routed.add(text)
            return #"{"ok":true,"from":"the runtime"}"#
        }
    }

    func ask(_ fields: [(String, JSONValue)]) async throws -> JSONObject {
        let text = await commands.ask(JSONObject(fields.map { (key: $0.0, value: $0.1) }))
        return try #require(try JSONParser.parse(text).value.objectValue)
    }

    @Test func theTwoReadsAreAnsweredHereAndNeverReachTheRuntime() async throws {
        let list = try await ask([("command", .str("binders"))])
        #expect(list["ok"] == .bool(true) && list["binders"]?.arrayValue?.first?["id"] == .str("b1"))
        let board = try await ask([("command", .str("todos"))])
        #expect(board["ok"] == .bool(true) && board["groups"]?.arrayValue?.first?["items"]?.arrayValue?.first?["binder"] == .str("b1"))
        #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str("todos"))])) == "todos")
        // The documents: the briefs of every binder, one binder's records, and one document by its reference.
        #expect(try await ask([("command", .str("briefs"))])["briefs"] == .array([]))
        let listed = try await ask([("command", .str("documents")), ("binder", .str("b1"))])
        #expect(listed["ok"] == .bool(true) && listed["documents"]?.arrayValue?.count == 2)
        #expect(try await ask([("command", .str("documents")), ("binder", .str("b9"))]) == RemoteCommandsTests.object(RemoteCommands.unknownBinder))
        for fields: [(String, JSONValue)] in [[("document", .str("0123456789abcdef"))], [("document", .int(1))], []] {
            let answer = try await ask([("command", .str("document")), ("binder", .str("b1"))] + fields)
            #expect(answer == RemoteCommandsTests.object(RemoteCommands.unknownDocument))
        }
        #expect(try await ask([("command", .str("document")), ("binder", .str("b9")), ("document", .str("0123456789abcdef"))])
                == RemoteCommandsTests.object(RemoteCommands.unknownBinder))
        for name in ["briefs", "documents", "document"] { #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str(name))])) == name) }
        let one = try await ask([("command", .str("binder")), ("binder", .str("b1"))])
        #expect(one["ok"] == .bool(true) && one["name"] == .str("estate-example") && one["buckets"]?.arrayValue?.isEmpty == false)
        #expect(try await ask([("command", .str("binder")), ("binder", .str("b9"))]) == RemoteCommandsTests.object(RemoteCommands.unknownBinder))
        #expect(routed.all.isEmpty)
    }

    static func object(_ text: String) -> JSONObject { (try? JSONParser.parse(text).value.objectValue) ?? JSONObject() }

    @Test func aListedCommandGoesToTheRuntimeWithTheBindersFolderInPlaceOfItsId() async throws {
        let request: [(String, JSONValue)] = [("command", .str("chat_send")), ("binder", .str("b1")), ("remote", .bool(false)),
                                              ("request_id", .str("11111111-1111-4111-8111-111111111111")), ("text", .str("Invented words"))]
        let answer = try await ask(request)
        #expect(answer["from"] == .str("the runtime"))
        let sent = try #require(routed.all.first)
        #expect(sent["command"] == .str("chat_send") && sent["text"] == .str("Invented words"))
        #expect(sent["request_id"] == .str("11111111-1111-4111-8111-111111111111"))
        #expect(sent["binder"]?.stringValue.map { URL(fileURLWithPath: $0).standardizedFileURL } == folder.standardizedFileURL)
        // The runtime is told the request came from a page, whatever the page said about that.
        #expect(sent["remote"] == .bool(true))
        // Every listed command is passed on; the runtime's answer comes back as it is.
        for command in RemoteCommands.forwarded.subtracting(["apply"]) {
            #expect(try await ask([("command", .str(command)), ("binder", .str("b1"))])["from"] == .str("the runtime"))
        }
        #expect(routed.all.count == RemoteCommands.forwarded.count)
    }

    @Test func aBinderIsNamedByAnIdOnTheShelfAndNeverByAPath() async throws {
        let outside = try makeTeka(fixture: "sprava-v0", folderName: "invented-outside")
        for binder in [JSONValue.str(folder.path), .str(outside.path), .str("b2"), .str("../b1"), .str(""), .null, .int(1), .array([.str("b1")])] {
            let answer = try await ask([("command", .str("chat_history")), ("binder", binder)])
            #expect(answer == Self.object(RemoteCommands.unknownBinder))
        }
        #expect(try await ask([("command", .str("chat_history"))]) == Self.object(RemoteCommands.unknownBinder))
        #expect(routed.all.isEmpty)
    }

    @Test func everyOtherCommandIsRefusedByName() async throws {
        // Commands the runtime answers to the app, among them ones that carry a stored secret or change a setting.
        for command in ["claude_connect", "claude_token", "claude_disconnect", "claude_enable", "imap_set_password", "backup_key", "backup_now",
                        "shelf_add", "shelf_remove", "binder_settings", "save_instructions", "file_card", "create_binder", "companion_configure",
                        "companion_reset", "chat_sites", "chat_site_add", "chat_browser_result", "chat_clear", "chat_export", "expunge", "ping",
                        "CHAT_SEND", "chat_send ", ""] {
            #expect(try await ask([("command", .str(command)), ("binder", .str("b1"))]) == Self.object(RemoteCommands.unknownCommand))
        }
        #expect(try await ask([("binder", .str("b1"))]) == Self.object(RemoteCommands.unknownCommand))
        #expect(try await ask([("command", .array([.str("chat_send")])), ("binder", .str("b1"))]) == Self.object(RemoteCommands.unknownCommand))
        #expect(routed.all.isEmpty)
    }

    @Test func applyCarriesAToDosChangeAndNothingElse() async throws {
        for op in RemoteCommands.todoOps {
            let answer = try await ask([("command", .str("apply")), ("binder", .str("b1")), ("op", .str(op)), ("args", .obj([]))])
            #expect(answer["from"] == .str("the runtime"))
        }
        #expect(routed.all.count == RemoteCommands.todoOps.count)
        for op in [JSONValue.str("set_meta"), .str("set_disclosure"), .str("move_document"), .str("expunge"), .str(""), .null] {
            let answer = try await ask([("command", .str("apply")), ("binder", .str("b1")), ("op", op), ("args", .obj([]))])
            #expect(answer == Self.object(RemoteCommands.notATodoChange))
        }
        #expect(try await ask([("command", .str("apply")), ("binder", .str("b1"))]) == Self.object(RemoteCommands.notATodoChange))
        #expect(routed.all.count == RemoteCommands.todoOps.count)
    }

    /// From the phone, with nobody at the Mac: a signed-in device gets a code that signs in one more.
    @Test func aSignedInDeviceGetsACodeForOneMoreDevice() async throws {
        let made = try await ask([("command", .str("new_device")), ("name", .str("  Invented laptop  "))])
        let code = try #require(made["code"]?.stringValue)
        #expect(made["ok"] == .bool(true) && code.count == 11 && made["expires"]?.stringValue == ISOTime.string(noon.addingTimeInterval(RemoteDevices.keyLife)))
        let devices = RemoteDevices(support: support)
        #expect(try devices.redeem(code, now: noon) != nil)
        #expect(try devices.list().map(\.name) == ["Invented laptop"])
        #expect(try devices.redeem(code, now: noon) == nil)
        // Without a name it is refused as any unknown request is; a blank one is given a plain name.
        #expect(try await ask([("command", .str("new_device"))]) == Self.object(RemoteCommands.unknownCommand))
        let unnamed = try #require(try await ask([("command", .str("new_device")), ("name", .str(" "))])["code"]?.stringValue)
        #expect(try devices.redeem(unnamed, now: noon) != nil && devices.list().map(\.name) == ["Invented laptop", "A device"])
        #expect(routed.all.isEmpty)
        #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str("new_device"))])) == "new_device")
    }

    @Test func theLogNamesACommandFromTheListOrSaysOther() {
        #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str("chat_send"))])) == "chat_send")
        #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str("binders"))])) == "binders")
        #expect(RemoteCommands.logName(JSONObject([(key: "command", value: .str("an invented title\nline"))])) == "other")
        #expect(RemoteCommands.logName(JSONObject()) == "other")
    }
}
