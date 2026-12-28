import Foundation
import SpravaKit

/// The remote door as the runtime runs it (docs/remote.md section 2): its settings, the listener, and the commands
/// the app sends to change them. Off until the person turns it on; on, it listens on the Mac's loopback address
/// only, and the person's own `tailscale serve` publishes that port in their tailnet.
///
/// The settings and the devices let in are files of Sprava's own state, written here only: the app shows and
/// changes them through `handle`, so the listener and the files never disagree.
public final class RemoteRuntime: @unchecked Sendable {
    public struct Settings: Codable, Equatable, Sendable {
        public var enabled = false
        public var port = RemoteRuntime.defaultPort
        /// The Mac's name in the tailnet, as a browser shows it.
        public var authority = ""
        /// The person's login in the tailnet.
        public var login = ""
        public init() {}
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    /// The loopback port `tailscale serve` is pointed at, unless the person chose another.
    public static let defaultPort: UInt16 = 4780
    /// The app's commands answered here. None of them is on the list a remote page may send.
    public static let commands: Set<String> = ["remote_status", "remote_configure", "remote_new_key", "remote_remove_device"]

    static let needsNames = "Enter this Mac's Tailscale name and your Tailscale login first."
    static let portTaken = "Sprava could not listen on that port on this Mac. Another program may be using it."
    static let unreadable = "Sprava's remote settings cannot be read or written; they were left as they are."
    static let devicesUnreadable = "Sprava's record of the devices let in cannot be read, so no device is let in."

    private let lock = NSLock()
    private let url: URL
    private let devices: RemoteDevices
    private let pages: [String: RemoteDoor.Page]
    private let commands: RemoteCommands
    private let uploads: RemoteUploads
    private let refusals: RemoteRefusals
    private let log: @Sendable (String) -> Void
    /// How long after the port could not be taken it is tried again.
    private let retryEvery: TimeInterval
    // Under `lock`.
    private var server: RemoteServer?
    private var door: RemoteDoor?
    private var problem: String?
    private var retrying = false, stopped = false

    /// `route` is the runtime's routing of one app request, without a log line of its own: a remote request is
    /// logged here, by a name from the list (`RemoteCommands.logName`). `importFile` is the runtime's way in for a file.
    public init(support: URL, pages: [String: RemoteDoor.Page], retryEvery: TimeInterval = 15, log: @escaping @Sendable (String) -> Void,
                importFile: @escaping RemoteUploads.Import, route: @escaping @Sendable (String) async -> String) {
        self.retryEvery = retryEvery
        url = support.appendingPathComponent("remote/settings.json")
        devices = RemoteDevices(support: support)
        self.pages = pages
        uploads = RemoteUploads(support: support, importFile: importFile)
        commands = RemoteCommands(support: support, uploads: uploads, route: route)
        refusals = RemoteRefusals(log: log)
        self.log = log
    }

    func settings() throws -> Settings {
        do { return try StateFile.read(Settings.self, from: url) ?? Settings() } catch { throw Failure(Self.unreadable) }
    }

    /// At the runtime's start: listens when the person had remote access on.
    public func start() {
        uploads.removeLeftovers()
        lock.withLock {
            stopped = false
            guard let settings = try? settings() else { problem = Self.unreadable; log("remote failed reason=settings"); return }
            listen(settings)
        }
    }

    public func stop() { lock.withLock { stopped = true; close() } }

    /// A port that could not be taken is tried again until it can be, or until the person turns remote access off
    /// or moves it. At an update the runtime that is leaving may still hold the port when this one starts, and the
    /// person who is away from the Mac has no other way back in. Under `lock`.
    private func retryLater() {
        guard !retrying, !stopped else { return }
        retrying = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + retryEvery) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.retrying = false
                guard !self.stopped, self.server == nil, self.problem == Self.portTaken,
                      let settings = try? self.settings(), settings.enabled else { return }
                self.listen(settings)
            }
        }
    }

    /// The port the listener holds now; nil when it does not listen.
    var listeningPort: UInt16? { lock.withLock { server?.port } }

    /// Under `lock`.
    private func close() {
        guard let running = server else { return }
        running.stop()
        server = nil
        door = nil
        log("remote stopped")
    }

    /// Makes the listener match `settings`: started, stopped, moved to another port, or given the new names. A
    /// listener already on the right port is kept, so a change of the names never loses the port. Under `lock`.
    private func listen(_ settings: Settings) {
        let wasTaken = problem == Self.portTaken
        problem = nil
        guard settings.enabled else { close(); return }
        guard let gate = RemoteGate(authority: settings.authority, login: settings.login) else {
            close()
            problem = Self.needsNames
            log("remote failed reason=names")
            return
        }
        let commands = commands, uploads = uploads, log = log, refusals = refusals
        let door = RemoteDoor(gate: gate, devices: devices, pages: pages, refusals: refusals, part: { id, offset, data in
            // A large file comes in hundreds of parts: only one that was not taken is worth a line.
            let answer = uploads.part(id, offset: offset, data: data)
            if (try? JSONParser.parse(answer).value["ok"]) != .bool(true) { log("job=remote_request command=upload_part ok=false") }
            return answer
        }) { request, _ in
            let started = ContinuousClock.now
            let answer = await commands.ask(request)
            let ok = (try? JSONParser.parse(answer).value["ok"]) == .bool(true)
            let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
            log("job=remote_request command=\(RemoteCommands.logName(request)) ok=\(ok) ms=\(ms)")
            return answer
        }
        if let running = server, settings.port == 0 || running.port == settings.port { self.door = door; return }
        // Another port: the old listener goes, and its door with it, before the new one is there.
        close()
        do {
            let started = try RemoteServer(port: settings.port, refused: { refusals.record(RemoteRefusals.reason(status: $0)) }) { [weak self] request in
                // The door as it is now: one made for names the person since changed answers nobody.
                guard let door = self?.lock.withLock({ self?.door }) else { return .refusal(503) }
                return await door.answer(request)
            }
            server = started
            self.door = door
            log("remote listening port=\(started.port)")
        } catch {
            problem = Self.portTaken
            // Said once, however many times it is tried again.
            if !wasTaken { log("remote failed reason=port") }
            retryLater()
        }
    }

    /// One request of the app, as `{"ok": true, ...}` or `{"ok": false, "error": ...}`.
    public func handle(_ request: JSONObject, now: Date = Date()) -> JSONObject {
        do {
            var answer = try run(request, now: now)
            answer.set("ok", .bool(true))
            return answer
        } catch {
            return JSONObject([(key: "ok", value: .bool(false)), (key: "error", value: .str("\(error)"))])
        }
    }

    private func run(_ request: JSONObject, now: Date) throws -> JSONObject {
        guard case .string(let command)? = request["command"] else { throw Failure("malformed request") }
        switch command {
        case "remote_status":
            return try lock.withLock { try status() }
        case "remote_configure":
            return try lock.withLock {
                var next = try settings()
                if case .bool(let on)? = request["enabled"] { next.enabled = on }
                if case .string(let text)? = request["authority"] { next.authority = Self.name(text) }
                if case .string(let text)? = request["login"] { next.login = Self.name(text) }
                if let number = request["port"]?.numberValue?.safeInteger {
                    guard (1024...65535).contains(number) else { throw Failure("The port is a number from 1024 to 65535.") }
                    next.port = UInt16(number)
                }
                // Turned on without names, the door could let nobody in: it is not saved as on.
                if next.enabled, RemoteGate(authority: next.authority, login: next.login) == nil { throw Failure(Self.needsNames) }
                do { try StateFile.write(try JSONEncoder().encode(next), to: url) } catch { throw Failure(Self.unreadable) }
                listen(next)
                return try status()
            }
        case "remote_new_key":
            guard case .string(let name)? = request["name"] else { throw Failure("malformed request") }
            let current = try lock.withLock { try settings() }
            guard current.enabled, let gate = RemoteGate(authority: current.authority, login: current.login) else {
                throw Failure("Turn remote access on first.")
            }
            let key = try devices.newKey(name: name.trimmingCharacters(in: .whitespacesAndNewlines), now: now)
            // The key is in the link's fragment, which a browser never sends to a server (docs/remote.md section 3).
            // A device with no camera is given the same key as a code to type.
            return JSONObject([(key: "link", value: .str("https://\(gate.authority)/#key=\(key)")),
                               (key: "code", value: .str(RemoteDevices.shown(key))),
                               (key: "expires", value: .str(ISOTime.string(now.addingTimeInterval(RemoteDevices.keyLife))))])
        case "remote_remove_device":
            guard case .string(let id)? = request["id"] else { throw Failure("malformed request") }
            try devices.remove(id)
            return try lock.withLock { try status() }
        default:
            throw Failure("unknown command \(command)")
        }
    }

    /// A name as the person typed or pasted it: without the scheme, a trailing slash or dot, or capitals.
    static func name(_ text: String) -> String {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("https://") { name.removeFirst("https://".count) }
        while name.hasSuffix("/") || name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// Under `lock`.
    private func status() throws -> JSONObject {
        let settings = try settings()
        var out = JSONObject([(key: "enabled", value: .bool(settings.enabled)), (key: "port", value: .int(Int(settings.port))),
                              (key: "authority", value: .str(settings.authority)), (key: "login", value: .str(settings.login)),
                              (key: "listening", value: .bool(server != nil))])
        // A record of devices that cannot be read lets nobody in (`RemoteDevices.device`). It is said here, and the
        // rest is still answered, so the person can see the state and turn remote access off.
        let listed = try? devices.list()
        if let problem = problem ?? (listed == nil ? Self.devicesUnreadable : nil) { out.set("problem", .str(problem)) }
        out.set("devices", .array((listed ?? []).map { device in
            var row = JSONObject([(key: "id", value: .str(device.id)), (key: "name", value: .str(device.name)),
                                  (key: "added", value: .str(ISOTime.string(Date(timeIntervalSince1970: device.added))))])
            if let used = device.lastUsed { row.set("last_used", .str(ISOTime.string(Date(timeIntervalSince1970: used)))) }
            return .object(row)
        }))
        return out
    }
}
