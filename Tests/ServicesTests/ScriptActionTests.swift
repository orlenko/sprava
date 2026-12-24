import BinderStore
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

struct ScriptActionTests {
    private struct Fixture {
        let folder: URL
        let commands: Commands
        let scripts: ScriptActions
        let start: Date
        let file: URL
        var settings = ScriptAction.Settings()

        init(body: String = "echo done >> runs\n") throws {
            folder = try makeTeka(fixture: "sprava-v0").resolvingSymlinksInPath()
            let support = folder.deletingLastPathComponent().appendingPathComponent("support")
            commands = Commands(support: support, deviceID: "invented-device")
            try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([("device", .str(commands.deviceID))]), now: pNow)
            try ShelfStore(supportDirectory: support).add(folder)
            start = Calendar.current.startOfDay(for: pNow).addingTimeInterval(6 * 3600)
            settings.name = "Daily report"
            settings.script = "scripts/a report.sh"
            file = folder.appendingPathComponent(settings.script)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: file)
            scripts = ScriptActions(commands: commands, runner: ScriptRunner(environment: { [:] }))
        }

        func clean() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        func request(_ command: String, id: UUID? = nil, settings: ScriptAction.Settings? = nil) throws -> JSONObject {
            var fields: [(String, JSONValue)] = [("command", .str(command)), ("binder", .str(folder.path))]
            if let id { fields.append(("id", .str(id.uuidString))) }
            if let settings { fields.append(("settings", .str(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)))) }
            return JSONObject(fields)
        }

        func list(_ service: ScriptActions? = nil) async throws -> [ScriptAction] {
            let answer = await (service ?? scripts).handle(try request("script_actions"))
            return try JSONDecoder().decode([ScriptAction].self, from: Data(try #require(answer["actions"]?.stringValue).utf8))
        }

        func save(id: UUID? = nil) async throws -> ScriptAction {
            let reply = await scripts.handle(try request("script_action_save", id: id, settings: settings), now: start)
            try #require(reply["ok"] == .bool(true), "\(reply)")
            return try #require(try await list().first)
        }

        func run(_ action: ScriptAction) async throws {
            let reply = await scripts.handle(try request("script_action_run", id: action.id))
            try #require(reply["ok"] == .bool(true))
        }

        func completed(_ service: ScriptActions? = nil) async throws -> [ScriptAction.Run] {
            for _ in 0..<200 {
                let history = try await list(service).first?.history ?? []
                if history.first?.result != nil { return history }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw CocoaError(.fileReadUnknown)
        }
    }

    /// A daily run nobody watched is counted by Health (HealthSnapshot.checks) until a later run works.
    @Test func aDailyActionThatFailsIsAHealthFindingUntilARunWorks() async throws {
        var f = try Fixture(body: "test -e ready\n")
        defer { f.clean() }
        func found() -> [Doctor.Finding] {
            HealthSnapshot.checks(support: f.commands.support).findings.filter { $0.text.contains("Daily report") }
        }
        f.settings.dailyMinute = 60
        let action = try await f.save()
        #expect(found().isEmpty)
        await f.scripts.tick(now: f.start.addingTimeInterval(86_400))
        #expect(try await f.completed().first?.scheduled == true)
        let finding = try #require(found().first)
        #expect(found().count == 1 && finding.level == .fix)
        #expect(finding.binder == ShelfStore(supportDirectory: f.commands.support).rows().first?.displayName)
        #expect(finding.text.contains("Failed (exit 1)"))

        // Another Mac's binder is that Mac's to report, and an action run only by hand was watched.
        let deviceID = f.commands.support.appendingPathComponent("device-id")
        try Data("7f000000-0000-4000-8000-000000000001\n".utf8).write(to: deviceID)
        #expect(try DeviceID.existing(support: f.commands.support) != nil && found().isEmpty)
        try FileManager.default.removeItem(at: deviceID)
        f.settings.dailyMinute = nil
        _ = try await f.save(id: action.id)
        #expect(found().isEmpty)
        f.settings.dailyMinute = 60
        _ = try await f.save(id: action.id)
        #expect(found().count == 1)

        try Data().write(to: f.folder.appendingPathComponent("ready"))
        try await f.run(action)
        #expect(try await f.completed().first?.result == "Succeeded")
        #expect(found().isEmpty)
    }

    @Test func literalArgumentsRunAtTheBinderRootAndHistoryStaysLocal() async throws {
        var f = try Fixture(body: """
            printf '%s' "$1" > "$2/result"
            echo 'private output'
            echo 'private diagnostic' >&2
            exit 7
            """)
        defer { f.clean() }
        f.settings.arguments = ["$(echo expanded) * ; '", "."]
        let action = try await f.save()
        await f.scripts.tick(now: f.start.addingTimeInterval(86400))
        #expect(try await f.list().first?.history.isEmpty == true)
        try await f.run(action)
        let history = try await f.completed()
        #expect(history.first?.result == "Failed (exit 7)")
        #expect(history.first?.scheduled == false)
        #expect(try String(contentsOf: f.folder.appendingPathComponent("result"), encoding: .utf8) == f.settings.arguments[0])
        let reply = await f.scripts.handle(try f.request("script_actions"))
        #expect(!JSONWriter.compact(.object(reply)).contains("private"))
        let removed = await f.scripts.handle(try f.request("script_action_remove", id: action.id))
        #expect(removed["ok"] == .bool(true))
        #expect(try await f.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: f.file.path))
    }

    @Test func dailyCatchesUpOnceEvenAfterRestartAndCanBeTurnedOff() async throws {
        var f = try Fixture()
        defer { f.clean() }
        f.settings.dailyMinute = 8 * 60
        let action = try await f.save()
        await f.scripts.tick(now: f.start)
        #expect(try await f.list().first?.history.isEmpty == true)
        let afternoon = f.start.addingTimeInterval(8 * 3600)
        await f.scripts.tick(now: afternoon)
        await f.scripts.tick(now: afternoon)
        let first = try await f.completed()
        #expect(first.count == 1 && first.first?.scheduled == true && first.first?.result == "Succeeded")
        let restarted = ScriptActions(commands: f.commands, runner: ScriptRunner(environment: { [:] }))
        await restarted.tick(now: afternoon.addingTimeInterval(60))
        #expect(try await f.list(restarted).first?.history == first)
        await restarted.tick(now: afternoon.addingTimeInterval(86400))
        #expect(try await f.completed(restarted).count == 2)
        #expect(try String(contentsOf: f.folder.appendingPathComponent("runs"), encoding: .utf8) == "done\ndone\n")
        f.settings.dailyMinute = nil
        let reply = await restarted.handle(try f.request("script_action_save", id: action.id, settings: f.settings))
        #expect(reply["ok"] == .bool(true))
        await restarted.tick(now: afternoon.addingTimeInterval(172800))
        #expect(try await f.list(restarted).first?.history.count == 2)
    }

    @Test func noRetroactiveRunAndNoExecutionAfterChangeOrRemoval() async throws {
        var f = try Fixture()
        defer { f.clean() }
        f.settings.dailyMinute = 60
        let action = try await f.save()
        await f.scripts.tick(now: f.start.addingTimeInterval(60))
        #expect(try await f.list().first?.history.isEmpty == true)
        try Data("touch unexpected".utf8).write(to: f.file)
        await f.scripts.tick(now: f.start.addingTimeInterval(86400))
        #expect(try await f.completed().first?.result?.contains("changed") == true)
        _ = try await f.save(id: action.id)
        try ShelfStore(supportDirectory: f.commands.support).remove(f.folder)
        try await f.run(action)
        #expect(try await f.completed().first?.result?.contains("shelf") == true)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("unexpected").path))
    }

    @Test func rejectsLinksInvalidTimesDuplicateNamesAndRequestsFromOtherDoors() async throws {
        let f = try Fixture()
        defer { f.clean() }
        _ = try await f.save()
        let request = try f.request("script_action_save", settings: f.settings)
        let duplicate = await f.scripts.handle(request)
        #expect(duplicate["ok"] == .bool(false))
        let other = try JSONParser.parse(f.commands.handle(JSONWriter.compact(.object(request)))).value
        #expect(other["ok"] == .bool(false))
        var second = f.settings
        second.name = "Different"
        second.dailyMinute = 1440
        let invalid = await f.scripts.handle(try f.request("script_action_save", settings: second))
        #expect(invalid["ok"] == .bool(false))
        second.dailyMinute = nil
        second.script = "scripts/link.sh"
        try FileManager.default.createSymbolicLink(at: f.folder.appendingPathComponent(second.script), withDestinationURL: f.file)
        let linked = await f.scripts.handle(try f.request("script_action_save", settings: second))
        #expect(linked["ok"] == .bool(false))
    }

    @Test func actionsDoNotFollowAReplacementBinderAtTheSamePath() async throws {
        var f = try Fixture()
        defer { f.clean() }
        f.settings.dailyMinute = 720
        _ = try await f.save()
        let old = f.folder.deletingLastPathComponent().appendingPathComponent("old")
        try FileManager.default.moveItem(at: f.folder, to: old)
        try FileManager.default.copyItem(at: old, to: f.folder)
        #expect(try await f.list().isEmpty)
        await f.scripts.tick(now: f.start.addingTimeInterval(8 * 3600))
        for _ in 0..<200 {
            if !(await f.scripts.busy(f.folder.path)) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(await f.scripts.busy(f.folder.path) == false)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("runs").path))
        try FileManager.default.removeItem(at: f.folder)
        try FileManager.default.moveItem(at: old, to: f.folder)
        #expect(try await f.completed().first?.result?.contains("Skipped") == true)
    }

    @Test func anInterruptedAttemptIsNotLaunchedAgainOrEditedWhileRunning() async throws {
        var f = try Fixture()
        defer { f.clean() }
        f.settings.dailyMinute = 720
        let action = try await f.save()
        // Simulate stopping after the attempt is committed, before its worker can launch.
        let interrupted = ScriptActions(commands: f.commands, runner: ScriptRunner(environment: { [:] }), enqueue: { _ in })
        let afternoon = f.start.addingTimeInterval(8 * 3600)
        await interrupted.tick(now: afternoon)
        for name in ["script_action_remove", "script_action_run", "script_action_save"] {
            let reply = await interrupted.handle(try f.request(name, id: action.id, settings: f.settings))
            #expect(reply["ok"] == .bool(false))
        }
        let restarted = ScriptActions(commands: f.commands, runner: ScriptRunner(environment: { [:] }))
        await restarted.tick(now: afternoon)
        let history = try await f.list(restarted).first?.history
        #expect(history?.count == 1)
        #expect(history?.first?.result?.contains("restarted") == true)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("runs").path))
    }

    @Test func timeoutEndsTheProcessGroup() throws {
        let f = try Fixture(body: "sleep 30")
        defer { f.clean() }
        let runner = ScriptRunner(timeout: .milliseconds(100), environment: { [:] })
        let result = runner.run(f.settings, in: f.folder) { nil }
        #expect(result.contains("time limit"))
    }
}
