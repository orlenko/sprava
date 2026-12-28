import Foundation
import BinderStore
import Services
import SpravaKit

/// The runtime's XPC listener: the only door through which the app changes a binder (architecture 2.1).
/// Binder commands run on one serial queue, so the runtime is the single writer; backup repository work runs on a
/// queue of its own (`RequestQueues`).
final class XPCService: NSObject, NSXPCListenerDelegate, SpravaRuntimeXPC, @unchecked Sendable {
    let commands: Commands
    let queues: RequestQueues
    let scripts: ScriptActions
    /// The same session is available to future companion jobs; never construct another owner per request.
    let companion: CompanionRuntimeRequests?
    let claude: ClaudeConversationRuntime?
    let imap: BinderIMAPRuntime?
    /// The command queue, which the MCP listener and the jobs that write cards share.
    var queue: DispatchQueue { queues.commands }
    let log: @Sendable (String) -> Void
    var listener: NSXPCListener?
    /// The remote door (docs/remote.md), set once before the listener starts; its settings are the app's to change.
    var remote: RemoteRuntime?

    init(commands: Commands, watch: WatchBox?, development: Bool, companion: CompanionRuntimeRequests?, claude: ClaudeConversationRuntime? = nil, imap: BinderIMAPRuntime? = nil, log: @escaping @Sendable (String) -> Void) {
        self.commands = commands
        let queues = RequestQueues(watch: watch)
        self.queues = queues
        scripts = ScriptActions(commands: commands, intakeWriter: development ? nil : queues.commands, log: log)
        self.companion = companion
        self.claude = claude
        self.imap = imap
        self.log = log
    }

    func start() {
        let listener = NSXPCListener(machServiceName: XPCNames.runtime)
        listener.delegate = self
        listener.resume()
        self.listener = listener
    }

    /// Only the app in this runtime's own bundle (`XPCPeer`). Its signature is read for each connection, so an app
    /// updated together with the bundle is admitted; one that cannot be read admits nobody.
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let app: XPCPeer.App
        do {
            app = try XPCPeer.app(at: Bundle.main.bundleURL)
        } catch {
            log("xpc refused reason=app_unverifiable")
            return false
        }
        guard XPCPeer.accepts(peerUID: connection.effectiveUserIdentifier, peerPath: XPCPeer.path(of: connection.processIdentifier), app: app) else {
            log("xpc refused reason=not_the_app")
            return false
        }
        // Checked by the system on every message, against the peer's audit token.
        connection.setCodeSigningRequirement(XPCPeer.requirement(for: app))
        connection.exportedInterface = NSXPCInterface(with: SpravaRuntimeXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func handle(_ request: String, reply: @escaping (String) -> Void) {
        nonisolated(unsafe) let reply = reply
        let remote = self.remote, log = self.log
        Task {
            // Only the signed app reaches these settings. Remote requests enter at route() below.
            if let object = Self.appSetting(request), let command = object["command"]?.stringValue {
                if ScriptActions.names.contains(command) {
                    reply(JSONWriter.compact(.object(await scripts.handle(object))))
                    return
                }
                guard let remote else {
                    reply(await route(request, logged: true))
                    return
                }
                let started = ContinuousClock.now
                let answer = remote.handle(object)
                let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
                log("job=app_request command=\(command) ok=\(answer["ok"] == .bool(true)) ms=\(ms)")
                reply(JSONWriter.compact(.object(answer)))
                return
            }
            reply(await route(request, logged: true))
        }
    }

    /// A request for one of the app-only settings commands, parsed; nil for every other request.
    static func appSetting(_ request: String) -> JSONObject? {
        guard request.utf8.count <= 64 * 1024, let parsed = try? JSONParser.parse(request), parsed.safety.isSafe,
              case .object(let object) = parsed.value, let command = object["command"]?.stringValue,
              RemoteRuntime.commands.contains(command) || ScriptActions.names.contains(command) else { return nil }
        return object
    }

    /// The routing every request for a binder takes, the app's and a remote page's alike: the mail connection, then
    /// the conversation, then the single writer. A remote request writes no log line here: the door logs it, by a
    /// name from its own list (docs/remote.md section 5).
    func route(_ request: String, logged: Bool) async -> String {
        let commands = self.commands
        let log = self.log
        let queues = self.queues, companion = self.companion, claude = self.claude, imap = self.imap
        if let refusal = commands.generalRetirementRefusal(request) { return refusal }
        let write: @Sendable (String) async -> String = { body in
            await withCheckedContinuation { continuation in
                queues.submit(body, handle: { commands.handle($0) }, companion: companion?.requests) { answer, command, ms in
                    if logged {
                        let ok = (try? JSONParser.parse(answer).value["ok"]) == .bool(true)
                        log("job=app_request command=\(command) ok=\(ok) ms=\(ms)")
                    }
                    continuation.resume(returning: answer)
                }
            }
        }
        // Both owners fence lifecycle changes before the existing single writer acknowledges
        // them. Model/MCP/CLI traffic never reaches this app-authenticated configuration door.
        let conversation: @Sendable (String) async -> String = { body in
            if let claude { return await claude.routeAppRequest(body, perform: write) }
            return await write(body)
        }
        if let imap { return await imap.routeAppRequest(request, perform: conversation) }
        return await conversation(request)
    }

    /// A dropped file (conversation.md 5.1): copied on the command queue, so it is serialized with every binder change.
    func importFile(_ request: String, file: FileHandle, reply: @escaping (String) -> Void) {
        nonisolated(unsafe) let reply = reply
        importFile(request, file: file, logged: true) { reply($0) }
    }

    /// The same for a file a remote page sent, once it is here whole. The door logs its own requests.
    func importFile(_ request: String, file: FileHandle) async -> String {
        await withCheckedContinuation { continuation in
            importFile(request, file: file, logged: false) { continuation.resume(returning: $0) }
        }
    }

    private func importFile(_ request: String, file: FileHandle, logged: Bool, done: @escaping (String) -> Void) {
        let commands = self.commands, log = self.log, support = commands.support
        nonisolated(unsafe) let done = done
        queue.async {
            let started = ContinuousClock.now
            let answer = commands.dropIntake(request, file: file, listed: { try ListedBinder.accepts($0, support: support) })
            try? file.close()
            if logged {
                let ok = (try? JSONParser.parse(answer).value["ok"]) == .bool(true)
                let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
                log("job=app_request command=intake_drop ok=\(ok) ms=\(ms)")
            }
            done(answer)
        }
    }
}
