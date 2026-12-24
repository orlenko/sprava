import BinderStore
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

struct MondayIntakeTests {
    private static func page(_ ids: [Int]) -> Data {
        let updates = ids.map { id in
            #"{"id":"\#(id)","created_at":"2026-01-01T12:00:00Z","creator":{"name":"Example"},"item_id":"200","text_body":"Example update \#(id)"}"#
        }.joined(separator: ",")
        return Data(#"{"data":{"boards":[{"id":"111","updates":[\#(updates)]}]}}"#.utf8)
    }

    private func importer(fetch: @escaping @Sendable (URLRequest) async throws -> Data) -> MondayIntake {
        MondayIntake(read: { _ in "synthetic-token" }, write: { _, _ in true }, fetch: fetch,
                     writer: DispatchQueue(label: "test.monday.writer"))
    }

    @Test func readsOnlyTheChosenBoardAndStopsAtTheSavedUpdate() async throws {
        let service = importer { request in
            #expect(request.url?.absoluteString == "https://api.monday.com/v2")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "synthetic-token")
            let json = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
            #expect((json?["query"] as? String)?.hasPrefix("query ") == true)
            let variables = try #require(json?["variables"] as? [String: Any])
            #expect(variables["board"] as? String == "111")
            let page = try #require(variables["page"] as? Int)
            return page == 1 ? Self.page(Array((10...34).reversed())) : Self.page([9, 8, 7])
        }
        let first = try await service.load(board: "111", action: UUID(), after: nil)
        #expect(first.files.count == 25 && first.cursor == "34")
        let next = try await service.load(board: "111", action: UUID(), after: "8")
        #expect(next.files.count == 26 && next.cursor == "34")
        #expect(next.files.last?.0 == "monday-111-9.md")
        let same = try await service.load(board: "111", action: UUID(), after: "34")
        #expect(same.files.isEmpty && same.cursor == "34")
        await #expect(throws: MondayIntake.Problem.gap) { try await service.load(board: "111", action: UUID(), after: "6") }
    }

    @Test func aDeletionBetweenNumberedPagesDoesNotSkipAnUpdate() async throws {
        actor Board {
            var deleted = false
            func fetch(_ page: Int) -> Data {
                if page == 2 {
                    deleted = true
                    // Removing 120 shifts 105 from the second page onto the first.
                    return MondayIntakeTests.page(Array((100...104).reversed()))
                }
                let ids = (105...130).reversed().filter { !deleted || $0 != 120 }
                return MondayIntakeTests.page(Array(ids.prefix(25)))
            }
        }
        let board = Board()
        let service = importer { request in
            let json = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
            let variables = try #require(json?["variables"] as? [String: Any])
            return await board.fetch(try #require(variables["page"] as? Int))
        }
        await #expect(throws: MondayIntake.Problem.incomplete) {
            try await service.load(board: "111", action: UUID(), after: "100")
        }
        let retried = try await service.load(board: "111", action: UUID(), after: "100")
        #expect(retried.files.contains { $0.0 == "monday-111-105.md" })
    }

    @Test func rejectsPartialRepliesWrongBoardsAndUnsafeNames() async throws {
        for raw in [
            #"{"errors":[{"message":"invented private error"}],"data":{"boards":[{"id":"111","updates":[]}]}}"#,
            #"{"data":{"boards":[{"id":"112","updates":[]}]}}"#,
            #"{"data":{"boards":[{"id":"111","updates":[{"id":"../../file","created_at":"2026-01-01"}]}]}}"#
        ] {
            let service = importer { _ in Data(raw.utf8) }
            await #expect(throws: MondayIntake.Problem.self) { try await service.load(board: "111", action: UUID(), after: nil) }
        }
        #expect(!MondayIntake.validID("111/../intake"))
        #expect(!MondayIntake.validToken("x\nHeader"))
    }

    @Test func publishesPlainTextIdempotentlyAndNeverReplacesAnExistingFile() async throws {
        let folder = try makeTeka(fixture: "sprava-v0")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let service = importer { _ in Self.page([4]) }
        let batch = try await service.load(board: "111", action: UUID(), after: nil)
        let file = folder.appendingPathComponent("intake/monday-111-4.md")
        await #expect(throws: MondayIntake.Problem.publish) {
            try await service.publish(batch, folder: folder, ready: { false })
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        for _ in 0..<2 { try await service.publish(batch, folder: folder, ready: { true }) }
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("Example update 4") && !text.contains("synthetic-token"))
        try Data("existing".utf8).write(to: file)
        await #expect(throws: MondayIntake.Problem.publish) {
            try await service.publish(batch, folder: folder, ready: { true })
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "existing")
    }

    @Test func credentialsStayOutOfHistoryAndNewRunsResumeAfterRestart() async throws {
        let folder = try makeTeka(fixture: "sprava-v0").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let support = folder.deletingLastPathComponent().appendingPathComponent("support")
        let commands = Commands(support: support, deviceID: "invented")
        try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([("device", .str("invented"))]), now: pNow)
        try ShelfStore(supportDirectory: support).add(folder)
        let monday = importer { _ in Self.page([11]) }
        let runner = ScriptRunner(environment: { Issue.record("unexpected script"); return [:] })
        let actions = ScriptActions(commands: commands, runner: runner, monday: monday)
        let common: [(String, JSONValue)] = [("binder", .str(folder.path))]
        var settings = ScriptAction.Settings()
        settings.name = "Board updates"
        settings.mondayBoard = "111"
        let payload = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        let save = JSONObject(common + [("command", .str("script_action_save")), ("settings", .str(payload)), ("token", .str("synthetic-token"))])
        func decode(_ reply: JSONObject) throws -> ScriptAction {
            #expect(!JSONWriter.compact(.object(reply)).contains("synthetic-token"))
            let body = try #require(reply["actions"]?.stringValue)
            return try #require(try JSONDecoder().decode([ScriptAction].self, from: Data(body.utf8)).first)
        }
        let action = try decode(await actions.handle(save))
        let run = JSONObject(common + [("command", .str("script_action_run")), ("id", .str(action.id.uuidString))])
        func execute(_ service: ScriptActions) async throws -> String? {
            let reply = await service.handle(run)
            try #require(reply["ok"] == .bool(true))
            for _ in 0..<200 {
                let current = try decode(await service.handle(JSONObject(common + [("command", .str("script_actions"))])))
                if !current.running { return current.history.first?.result }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw CocoaError(.fileReadUnknown)
        }
        #expect(try await execute(actions) == "Imported 1 update into intake")
        let restarted = ScriptActions(commands: commands, runner: runner, monday: monday)
        #expect(try await execute(restarted) == "No new updates")
        let db = try StateStore.open(support.appendingPathComponent("runtime/script-actions.sqlite"), schema: .init(version: 1, statements: []))
        let state = try db.read { t in try t.rows("SELECT value FROM sprava_documents").first?.first?.blob }
        #expect(try #require(state).range(of: Data("synthetic-token".utf8)) == nil)
    }

    /// A daily import that stops, here because Monday.com did not answer, is said by Health until one gets through.
    @Test func aDailyImportThatFailsIsAHealthFindingUntilOneWorks() async throws {
        actor Board {
            var answers = false
            func open() { answers = true }
            func fetch() throws -> Data {
                guard answers else { throw URLError(.notConnectedToInternet) }
                return MondayIntakeTests.page([11])
            }
        }
        let folder = try makeTeka(fixture: "sprava-v0").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let support = folder.deletingLastPathComponent().appendingPathComponent("support")
        try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([("device", .str("invented"))]), now: pNow)
        try ShelfStore(supportDirectory: support).add(folder)
        let board = Board(), morning = Calendar.current.startOfDay(for: pNow).addingTimeInterval(6 * 3600)
        let actions = ScriptActions(commands: Commands(support: support, deviceID: "invented"), runner: ScriptRunner(environment: { [:] }),
                                    monday: importer { _ in try await board.fetch() })
        var settings = ScriptAction.Settings()
        settings.name = "Board updates"
        settings.mondayBoard = "111"
        settings.dailyMinute = 60
        let payload = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        let saved = await actions.handle(JSONObject([("command", .str("script_action_save")), ("binder", .str(folder.path)),
                                                     ("settings", .str(payload)), ("token", .str("synthetic-token"))]), now: morning)
        try #require(saved["ok"] == .bool(true))
        func afterRun(day: Double) async throws -> [Doctor.Finding] {
            await actions.tick(now: morning.addingTimeInterval(day * 86_400))
            for _ in 0..<200 where await actions.busy(folder.path) { try await Task.sleep(for: .milliseconds(25)) }
            return HealthSnapshot.checks(support: support).findings.filter { $0.text.contains("Board updates") }
        }
        let stopped = try await afterRun(day: 1)
        #expect(stopped.count == 1 && stopped.first?.level == .fix && stopped.first?.binder != nil)
        #expect(stopped.first?.text.contains("Could not reach Monday.com") == true)
        await board.open()
        #expect(try await afterRun(day: 2).isEmpty)
    }
}
