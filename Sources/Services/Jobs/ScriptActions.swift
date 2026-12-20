import BinderFormat
import BinderStore
import CryptoKit
import Foundation
import Shelf
import SpravaKit

/// The app sees only this binder's actions. Scripts, their output and their environment never enter the history.
public struct ScriptAction: Codable, Identifiable, Sendable, Equatable {
    public struct Settings: Codable, Sendable, Equatable {
        public var name = ""
        public var script = ""
        public var arguments: [String] = []
        public var dailyMinute: Int?
        public init() {}
    }

    public struct Run: Codable, Identifiable, Sendable, Equatable {
        public let id: UUID
        public let started: Date
        public let scheduled: Bool
        public var finished: Date?
        public var result: String?
    }

    public let id: UUID
    public var settings: Settings
    public var history: [Run] = []
    public var running: Bool { history.first.map { $0.result == nil } ?? false }
}

extension Scheduler {
    /// Daily actions use local wall time. A spring gap catches up, and a repeated hour still has one date.
    struct ScriptClock {
        let day: String
        let minute: Int

        init(_ now: Date, in zone: TimeZone = .current) {
            day = CalendarDate.today(in: zone, now: now).description
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        }

        func due(_ dailyMinute: Int?, throughDay: String?) -> Bool {
            guard let dailyMinute else { return false }
            return minute >= dailyMinute && (throughDay ?? "") < day
        }
    }
}

/// One owner per runtime lease. Commit the day's attempt before spawning, even if the runtime stops between
/// the two. Running the same script twice can be much worse than missing one run.
public actor ScriptActions {
    private struct Entry: Codable, Sendable {
        let folder: BinderFolderIdentity
        let deviceID: String
        let digest: Data
        var action: ScriptAction
        var throughDay: String?

        func belongs(to current: BinderFolderIdentity, device: String) -> Bool {
            deviceID == device && folder.path == current.path && folder.matches(current)
        }
    }

    private let commands: Commands
    private let log: @Sendable (String) -> Void
    private let runner: ScriptRunner
    private let enqueue: @Sendable (@escaping @Sendable () -> Void) -> Void
    private var database: StateStore?
    private var entries: [Entry] = []
    private var dirty = false

    public init(commands: Commands, log: @escaping @Sendable (String) -> Void) {
        self.init(commands: commands, runner: .shared, log: log)
    }

    init(commands: Commands, runner: ScriptRunner, log: @escaping @Sendable (String) -> Void = { _ in },
         enqueue: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }) {
        self.commands = commands
        self.log = log
        self.runner = runner
        self.enqueue = enqueue
    }

    private func load() throws {
        if database == nil {
            let url = commands.support.appendingPathComponent("runtime/script-actions.sqlite")
            let db = try StateStore.open(url, schema: .init(version: 1, statements: []))
            entries = try db.read { try $0.document([Entry].self, key: "actions") ?? [] }
            database = db
            for i in entries.indices where entries[i].action.running {
                entries[i].action.history[0].result = "Sprava restarted. Check the script’s work before running again."
                dirty = true
            }
        }
        if dirty { try save(entries) }
    }

    private func save(_ next: [Entry]) throws {
        guard let database else { throw CocoaError(.fileWriteUnknown) }
        try database.write { try $0.setDocument(next, key: "actions") }
        entries = next
        dirty = false
    }

    private static func digest(_ script: String, in folder: URL) throws -> Data {
        guard SuggestionCard.isScriptPath(script),
              case .ok(let data) = SafeFile.read(folder.appendingPathComponent(script), under: folder, limit: 16 << 20)
        else { throw Commands.Failure(message: "Choose a readable script inside this binder, outside intake, without symbolic links (up to 16 MB).") }
        return Data(SHA256.hash(data: data))
    }

    private static func check(_ folder: URL, commands: Commands) throws {
        guard try ListedBinder.accepts(folder, support: commands.support),
              Owner.device(of: folder) == commands.deviceID, !Teka.expungePending(in: folder)
        else { throw Commands.Failure(message: "This binder must be on this Mac’s shelf and writable here.") }
        let binder = Teka.read(folder)
        guard binder.isAdopted, !binder.writesBlocked else {
            throw Commands.Failure(message: "This binder is not ready for changes.")
        }
    }

    private func edit(_ request: JSONObject, folder: URL, identity: BinderFolderIdentity, index: Int?, now: Date) throws {
        guard let text = request["settings"]?.stringValue, text.utf8.count <= 16_384,
              var settings = try? JSONDecoder().decode(ScriptAction.Settings.self, from: Data(text.utf8)),
              (0..<1440).contains(settings.dailyMinute ?? 0),
              !settings.arguments.contains(where: { $0.contains("\0") || $0.contains(where: \.isNewline) })
        else { throw Commands.Failure(message: "Check the time and arguments. Use one argument per line.") }
        settings.name = settings.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settings.name.isEmpty, settings.name.count <= 100, !settings.name.contains(where: \.isNewline) else {
            throw Commands.Failure(message: "Give the action a name of up to 100 characters on one line.")
        }
        guard !entries.indices.contains(where: {
            $0 != index && entries[$0].belongs(to: identity, device: commands.deviceID)
                && entries[$0].action.settings.name.caseInsensitiveCompare(settings.name) == .orderedSame
        }) else { throw Commands.Failure(message: "Choose a different name. This binder already has that action.") }
        try Self.check(folder, commands: commands)
        let hash = try Self.digest(settings.script, in: folder)
        var action = index.map { entries[$0].action } ?? ScriptAction(id: UUID(), settings: settings)
        action.settings = settings
        var entry = Entry(folder: identity, deviceID: commands.deviceID, digest: hash, action: action,
                          throughDay: index.flatMap { entries[$0].throughDay })
        // A newly enabled time that already passed starts tomorrow, without an immediate surprise run.
        let clock = Scheduler.ScriptClock(now)
        if clock.due(settings.dailyMinute, throughDay: entry.throughDay) {
            entry.throughDay = clock.day
        }
        var next = entries
        if let index { next[index] = entry } else { next.append(entry) }
        try save(next)
    }

    public static let names: Set<String> = ["script_actions", "script_action_save", "script_action_remove", "script_action_run"]

    public func handle(_ request: JSONObject, now: Date = Date()) -> JSONObject {
        do {
            try load()
            guard let path = request["binder"]?.stringValue, path.hasPrefix("/"), !path.contains("\0"),
                  let name = request["command"]?.stringValue, Self.names.contains(name)
            else { throw Commands.Failure(message: "Invalid script action request.") }
            let folder = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let identity = try BinderFolderIdentity(folder)
            var index: Int?
            if request["id"] != nil {
                guard let id = request["id"]?.stringValue,
                      let i = entries.firstIndex(where: { $0.action.id.uuidString == id && $0.belongs(to: identity, device: commands.deviceID) })
                else { throw Commands.Failure(message: "That action is no longer available in this binder.") }
                guard !entries[i].action.running else { throw Commands.Failure(message: "Wait for this run to finish.") }
                index = i
            }
            if name == "script_action_save" {
                try edit(request, folder: folder, identity: identity, index: index, now: now)
            } else if name != "script_actions" {
                guard let index else { throw Commands.Failure(message: "Choose an action first.") }
                if name == "script_action_remove" {
                    var next = entries
                    next.remove(at: index)
                    try save(next)
                } else {
                    try start(index, scheduled: false, now: now)
                }
            }
            let visible = entries.filter { $0.belongs(to: identity, device: commands.deviceID) }.map(\.action)
            let data = try JSONEncoder().encode(visible)
            return JSONObject([("ok", .bool(true)), ("actions", .str(String(decoding: data, as: UTF8.self)))])
        } catch {
            let message = (error as? Commands.Failure)?.message ?? "Could not open this binder or save its script actions. Check the folder and try again."
            return JSONObject([("ok", .bool(false)), ("error", .str(message))])
        }
    }

    public func tick(now: Date = Date()) {
        do {
            try load()
            let clock = Scheduler.ScriptClock(now)
            for i in entries.indices {
                guard clock.due(entries[i].action.settings.dailyMinute, throughDay: entries[i].throughDay),
                      entries[i].deviceID == commands.deviceID,
                      !busy(entries[i].folder.path) else { continue }
                try start(i, scheduled: true, now: now)
            }
        } catch { log("script_actions state_unavailable") }
    }

    func busy(_ path: String) -> Bool {
        entries.contains { $0.folder.path == path && $0.action.running }
    }

    private func start(_ i: Int, scheduled: Bool, now: Date) throws {
        guard !busy(entries[i].folder.path) else {
            throw Commands.Failure(message: "Another script is running in this binder. Wait for it to finish.")
        }
        let run = ScriptAction.Run(id: UUID(), started: now, scheduled: scheduled)
        var next = entries
        next[i].action.history = [run] + next[i].action.history.prefix(19)
        if scheduled { next[i].throughDay = CalendarDate.today(now: now).description }
        try save(next)
        let entry = entries[i]
        enqueue { [commands, runner] in
            let folder = URL(fileURLWithPath: entry.folder.path, isDirectory: true)
            let result = runner.run(entry.action.settings, in: folder) {
                guard let identity = try? BinderFolderIdentity(folder),
                      entry.belongs(to: identity, device: commands.deviceID),
                      (try? Self.check(folder, commands: commands)) != nil else {
                    return "Skipped. Check that the original binder is on the shelf and writable here."
                }
                guard (try? Self.digest(entry.action.settings.script, in: folder)) == entry.digest else {
                    return "Skipped. The script changed or is unavailable. Review it and save the action again."
                }
                return nil
            }
            Task { await self.finish(run.id, result: result) }
        }
    }

    private func finish(_ id: UUID, result: String) {
        guard let i = entries.firstIndex(where: { $0.action.history.first?.id == id }) else { return }
        entries[i].action.history[0].finished = Date()
        entries[i].action.history[0].result = result
        dirty = true
        do { try save(entries) } catch { log("script_actions history_write_failed") }
    }
}
