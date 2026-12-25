import BinderStore
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// A calendar import as the app asks for it: saved, run, repeated after a restart, and never telling its address.
struct CalendarIntakeTests {
    static let secret = "https://calendar.example.invalid/ical/private-0123abcd/basic.ics"

    /// A calendar the test edits between runs, and a Keychain of its own.
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var body = Data(), secrets: [UUID: String] = [:], asked: [URL] = []
        func serve(_ data: Data) { lock.withLock { body = data } }
        var kept: [String] { lock.withLock { Array(secrets.values) } }
        var urls: [URL] { lock.withLock { asked } }
        var importer: CalendarIntake {
            CalendarIntake(read: { id in self.lock.withLock { self.secrets[id] } },
                           write: { id, value in self.lock.withLock { self.secrets[id] = value }; return true },
                           fetch: { request in self.lock.withLock { self.asked.append(request.url!); return self.body } },
                           writer: DispatchQueue(label: "test.calendar.writer"))
        }
    }

    /// Yearly events, so they are coming up whatever day the test runs.
    static func birthdays(_ names: String...) -> Data {
        let events = names.map { "BEGIN:VEVENT\r\nUID:\($0)\r\nSUMMARY:\($0)'s birthday\r\nDTSTART;VALUE=DATE:19800514\r\nRRULE:FREQ=YEARLY\r\nEND:VEVENT\r\n" }
        return Data("BEGIN:VCALENDAR\r\n\(events.joined())END:VCALENDAR\r\n".utf8)
    }

    @Test func acceptsAnAddressAsItIsPasted() {
        #expect(CalendarIntake.address(" webcal://calendar.example.invalid/a?b=c \n")?.absoluteString == "https://calendar.example.invalid/a?b=c")
        #expect(CalendarIntake.address(Self.secret)?.absoluteString == Self.secret)
        for wrong in ["", "http://calendar.example.invalid/a", "file:///etc/hosts", "calendar.example.invalid/a", "https://", "https://a.invalid/b c"] {
            #expect(CalendarIntake.address(wrong) == nil, "\(wrong)")
        }
    }

    @Test func aBadAnswerSaysWhyAndGivesNoFile() async throws {
        let fake = Fake(), id = UUID(), importer = fake.importer
        await #expect(throws: CalendarIntake.Problem.credential) { try await importer.load(action: id, name: "Family", after: nil) }
        _ = importer.write(id, Self.secret)
        fake.serve(Data("<html>Sign in</html>".utf8))
        await #expect(throws: CalendarIntake.Problem.notACalendar) { try await importer.load(action: id, name: "Family", after: nil) }
        fake.serve(Self.birthdays("Sam").dropLast(20))
        await #expect(throws: CalendarIntake.Problem.incomplete) { try await importer.load(action: id, name: "Family", after: nil) }
        fake.serve(Self.birthdays())
        let empty = try await importer.load(action: id, name: "Family", after: nil)
        #expect(empty.files.isEmpty && empty.result == "Nothing coming up")
    }

    @Test func importsOnceThenOnlyWhatChangedAlsoAfterARestart() async throws {
        let folder = try makeTeka(fixture: "sprava-v0").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let support = folder.deletingLastPathComponent().appendingPathComponent("support")
        let commands = Commands(support: support, deviceID: "invented")
        try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([("device", .str("invented"))]), now: pNow)
        try ShelfStore(supportDirectory: support).add(folder)
        let fake = Fake(), runner = ScriptRunner(environment: { Issue.record("unexpected script"); return [:] })
        func service() -> ScriptActions { ScriptActions(commands: commands, runner: runner, calendar: fake.importer) }
        func ask(_ service: ScriptActions, _ command: String, _ fields: [(String, JSONValue)] = []) async throws -> [ScriptAction] {
            let reply = await service.handle(JSONObject([("binder", .str(folder.path)), ("command", .str(command))] + fields))
            #expect(!JSONWriter.compact(.object(reply)).contains("private-0123abcd"))
            try #require(reply["ok"] == .bool(true), "\(reply["error"]?.stringValue ?? "")")
            return try JSONDecoder().decode([ScriptAction].self, from: Data((reply["actions"]?.stringValue ?? "").utf8))
        }
        func run(_ service: ScriptActions, _ id: UUID) async throws -> String? {
            _ = try await ask(service, "script_action_run", [("id", .str(id.uuidString))])
            for _ in 0..<200 {
                let action = try #require(try await ask(service, "script_actions").first)
                if !action.running { return action.history.first?.result }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw CocoaError(.fileReadUnknown)
        }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("intake").path)
                .filter { $0.hasPrefix("calendar-") }.sorted()
        }

        var settings = ScriptAction.Settings()
        settings.name = "Family birthdays"
        settings.calendar = true
        let payload = JSONValue.str(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self))
        let first = service()
        let refused = await first.handle(JSONObject([("binder", .str(folder.path)), ("command", .str("script_action_save")),
                                                     ("settings", payload), ("token", .str("http://calendar.example.invalid"))]))
        #expect(refused["ok"] == .bool(false) && fake.kept.isEmpty)
        let action = try #require(try await ask(first, "script_action_save", [("settings", payload), ("token", .str(Self.secret))]).first)
        #expect(fake.kept == [Self.secret])

        fake.serve(Self.birthdays("Sam"))
        #expect(try await run(first, action.id) == "Listed 1 event in intake")
        #expect(fake.urls.map(\.absoluteString) == [Self.secret])
        #expect(try files().count == 1)
        let restarted = service()
        #expect(try await run(restarted, action.id) == "No changes")
        fake.serve(Self.birthdays("Sam", "Kim"))
        #expect(try await run(restarted, action.id) == "1 new or changed, 0 gone: added to intake")
        #expect(try files().count == 2)

        // A calendar that arrives cut short is no reason to say its birthdays are gone.
        fake.serve(Self.birthdays("Sam", "Kim").dropLast(20))
        #expect(try await run(restarted, action.id) == CalendarIntake.Problem.incomplete.rawValue)
        fake.serve(Self.birthdays("Sam", "Kim"))
        #expect(try await run(restarted, action.id) == "No changes")

        // A new address is read as a new calendar; the old address is forgotten, and both go with the action.
        _ = try await ask(restarted, "script_action_save", [("id", .str(action.id.uuidString)), ("settings", payload),
                                                            ("token", .str("webcal://other.example.invalid/a"))])
        #expect(fake.kept == ["webcal://other.example.invalid/a"])
        #expect(try await run(restarted, action.id) == "Listed 2 events in intake")
        #expect(try await ask(restarted, "script_action_remove", [("id", .str(action.id.uuidString))]).isEmpty)
        #expect(fake.kept.isEmpty)
        let db = try StateStore.open(support.appendingPathComponent("runtime/script-actions.sqlite"), schema: .init(version: 1, statements: []))
        let state = try db.read { t in try t.rows("SELECT value FROM sprava_documents").first?.first?.blob }
        #expect(try #require(state).range(of: Data("example.invalid".utf8)) == nil)
    }
}
