import Clerk
import CryptoKit
import BinderStore
import Backup
import Shelf
import Brains
import Darwin
import Foundation
import Retrieval
import SpravaKit

/// One app-authenticated, explicitly consented conversation per physical binder. Its file tools stop at the binder's
/// folder, and the only operations it can reach are the to-do tools of a person's own turn (`ClaudeTodoTools`).
public actor ClaudeConversationRuntime {
    public enum Refused: Error, Sendable {
        case notConnected, busy, unavailable, invalidRequest, stopped, tooLarge, noQuota, tokenMissing
        /// Codex is started through the person's router, in a binder whose files it may change (decisions.md D62).
        case codexNeedsRouter, codexNeedsFiles
    }
    struct Driver: Sendable {
        let run: @Sendable (String, Bool) async throws -> String?
        let stop: @Sendable () -> Void
        let exited: @Sendable () -> Bool
        let hash: String
        var context: @Sendable () -> (used: Int, window: Int?)? = { nil }
        var activity: @Sendable () -> ClaudeTurnActivity? = { nil }
        /// Gives the agent's proxy this turn's gate to the binder's sites (conversation.md 18.3.1).
        var useSites: @Sendable (AgentSiteGate) -> Void = { _ in }
        /// How many times the turn that just ended searched the web.
        var searches: @Sendable () -> Int = { 0 }
        /// The files the turn that just ended started with its commands, as the commands wrote them.
        var ran: @Sendable () -> [String] = { [] }
    }
    struct Secrets: Sendable {
        let read: @Sendable () throws -> String?
        let replace: @Sendable (String?) throws -> Void
        var persistent: @Sendable () -> Bool = { true }
        /// Accounts beyond the main one, by name.
        var readNamed: @Sendable (String) throws -> String? = { _ in nil }
        var replaceNamed: @Sendable (String, String?) throws -> Void = { _, _ in }
    }
    typealias MakeDriver = @Sendable (URL, ClaudeLaunchCredential, UUID, UUID, String, URL?, ClaudeAppTools?, @escaping @Sendable (Int32) throws -> Void) async throws -> Driver
    typealias SelectRoute = @Sendable (URL, URL, [AssistantRoute.Provider], Set<String>) async throws -> AssistantRoute
    /// A tool-free Sonnet launch, for reading one intake document (decisions.md D40): program, credential, home id, session, policy.
    typealias MakeReader = @Sendable (URL, ClaudeLaunchCredential, UUID, UUID, String, @escaping @Sendable (Int32) throws -> Void) async throws -> Driver
    typealias ReadContext = @Sendable (URL, Bool, Bool, String, @escaping @Sendable () -> Bool) throws -> ClaudeBinderContext
    typealias SearchBinder = @Sendable (URL, String, Int, @escaping @Sendable () -> Bool) throws -> ClaudeBinderContext.Found
    /// The binder writer the to-do tools go through. The runtime attaches it at start.
    public nonisolated let todoWriter = ClaudeTodoWriter()
    /// Why a turn failed, for as long as this process runs; a failed turn from before a restart has no reason to give.
    private var failureReasons: [UUID: String] = [:]
    private let support: URL
    let connections: ClaudeReadConnections
    private var exports = ConversationExport()
    private let receipts: ConversationTurnStore
    /// What each turn reached on the web, for its summary line.
    nonisolated let turnSites: ClaudeTurnSites
    nonisolated let improvementCounts: ImprovementCounts
    private let state: ClaudeConversationState
    private let accounts: ClaudeAccountsState
    private let chooser: @Sendable (String) -> ClaudeAccountChooser.Outcome
    /// Which account a failed turn used, for the app to name it; for as long as this process runs, like `failureReasons`.
    private var failureAccounts: [UUID: String] = [:]
    /// The failed turns that ran on Codex, so the app says "Codex" where it would say "Claude"; kept as `failureReasons` is.
    private var failureEngines: [UUID: String] = [:]
    /// The name a choosing command gave, or a token that was not found, when a turn stops for it.
    private var failedAccountName: String?
    /// Binders whose session has grown long enough to suggest a new conversation; for as long as this process runs.
    private var longConversations = Set<UUID>()
    /// About where a session starts costing noticeably more per message, whatever its window: Opus reports a window of a million tokens.
    static let longConversationTokens = 100_000
    /// The line that asks a session to bring the Notes up to date before it ends. It is a turn like any other, kept in the transcript.
    static let closingLine = "This conversation is ending. Bring the Notes up to date with update_notes so the next conversation can pick up from them, then say in one line what you recorded."
    static let closingTimeLimit: Duration = .seconds(120)
    private let secrets: Secrets
    private let makeDriver: MakeDriver
    private let selectRoute: SelectRoute?
    /// The model each binder's person chose, read by the production driver when it launches a turn's session.
    nonisolated let models: ClaudeModelChoices
    private let makeReader: MakeReader
    private let readContext: ReadContext
    private let searchBinder: SearchBinder
    private let admission: AgentSessionAdmission
    private let available: @Sendable (URL) throws -> Bool
    private var lifecycleTicket: UUID?
    final class StopSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func stop() { lock.withLock { value = true } }
        var stopped: Bool { lock.withLock { value } }
    }
    struct Active {
        let request: UUID; let turn: UUID; let signal: StopSignal; let task: Task<Void, Never>
        var driver: Driver?
        var preview: (@Sendable () -> String?)?
        var indexing = true
        var gate: AgentSiteGate?
        /// The binder's browser as this turn's tools reach it (decisions.md D53).
        var browser: ClaudeBrowser?
    }
    /// How many binders may have a conversation turn running at once: each binder one, and more binders than a
    /// person works in together. A terminal has no such count (decisions.md D52); this one is only where the
    /// processes of a runaway caller stop.
    static let turnsAtOnce = 16
    var active: [UUID: Active] = [:]
    /// Intake readings under way (decisions.md D40), by their own home id, so a withdrawal can stop them.
    private struct Reading { let scope: UUID; let signal: StopSignal; var driver: Driver? }
    private var readings: [UUID: Reading] = [:]
    private var preparing = Set<UUID>()
    private var configuring = false
    private var recovered = false

    /// The processes of a native session that are running, and their end; a test gives its own.
    private let countRunning: @Sendable (UUID) -> Int
    /// The person's own standing instructions for Claude Code sessions, read when a turn with tools starts
    /// (decisions.md D57); a test gives its own, and none by default.
    private let personInstructions: @Sendable () -> String?
    private let endRunning: @Sendable (UUID) -> Bool
    /// Asks the person's router to read its accounts' quota now (`ClaudeAccountRouter.poll`).
    private let pollRouter: @Sendable (URL) -> Void
    /// The person's home, under which the CLI keeps the record of a routed session (`ClaudeReadLaunch.Router.record`).
    private let personHome: String

    init(support: URL, secrets: Secrets, models: ClaudeModelChoices = .init(),
         running: @escaping @Sendable (UUID) -> Int = { AgentContainment.running(session: $0).count },
         endRunning: @escaping @Sendable (UUID) -> Bool = { AgentContainment.sweep(session: $0) },
         makeDriver: @escaping MakeDriver, selectRoute: SelectRoute? = nil, context: @escaping ReadContext,
         search: @escaping SearchBinder = { _, _, _, _ in .init(sources: [], incomplete: 0) },
         chooser: @escaping @Sendable (String) -> ClaudeAccountChooser.Outcome = { ClaudeAccountChooser.run($0) }, available: @escaping @Sendable (URL) throws -> Bool = { _ in true },
         makeReader: MakeReader? = nil, personInstructions: @escaping @Sendable () -> String? = { nil },
         pollRouter: @escaping @Sendable (URL) -> Void = { ClaudeAccountRouter.poll($0) }, personHome: String = NSHomeDirectory()) throws {
        self.personInstructions = personInstructions; self.pollRouter = pollRouter; self.personHome = personHome
        self.selectRoute = selectRoute
        self.support = support; self.available = available; self.secrets = secrets; self.models = models; self.makeDriver = makeDriver; readContext = context; searchBinder = search
        self.makeReader = makeReader ?? { program, credential, home, session, policy, onSpawn in
            try await makeDriver(program, credential, home, session, policy, nil, nil, onSpawn)
        }
        connections = try ClaudeReadConnections(at: support.appendingPathComponent("brains/read-scopes.sqlite"))
        receipts = try ConversationTurnStore(at: support.appendingPathComponent("binder-store/conversation.sqlite"))
        turnSites = try ClaudeTurnSites(at: support.appendingPathComponent("runtime/turn-sites.sqlite"))
        improvementCounts = try ImprovementCounts(at: support.appendingPathComponent("runtime/improvement-counts.sqlite"))
        countRunning = running; self.endRunning = endRunning
        state = try ClaudeConversationState(at: support.appendingPathComponent("runtime/claude.sqlite"), ending: { _ = endRunning($0) })
        accounts = try ClaudeAccountsState(at: support.appendingPathComponent("runtime/claude-accounts.sqlite"))
        self.chooser = chooser
        admission = try AgentSessionAdmission(conversationLimit: Self.turnsAtOnce, taskLimit: 1)
    }

    /// Production registration is explicit in the runtime. Initializing this owner opens only Sprava
    /// state; it does not read Keychain, launch a model, discover binders or enable a backend by itself.
    public static func production(support: URL) throws -> ClaudeConversationRuntime {
        let models = ClaudeModelChoices(), threads = CodexThreads(support: support)
        let agyThreads = CodexThreads(support: support, name: "agy-conversations.json")
        return try Self(support: support, secrets: ClaudeSubscriptionSecrets.keychain, models: models,
                 makeDriver: { program, credential, connection, session, policy, binder, appTools, onSpawn in
            if let binder, case .automatic(let route) = credential {
                switch route.provider {
                case .agy:
                    return try await AntigravityNativeConversation.driver(program: program, route: route, session: session, threads: agyThreads,
                                                                             policy: policy, binder: binder, appTools: appTools, onSpawn: onSpawn)
                case .codex:
                    return try await CodexNativeConversation.driver(program: program, next: false, session: session, threads: threads, policy: policy,
                                                                    binder: binder, appTools: appTools, route: route, onSpawn: onSpawn)
                case .claude: break
                }
            }
            // A binder whose person chose Codex runs there, through the router (decisions.md D62).
            if let binder, models.choice(for: connection) == .codex, case .router(let next) = credential {
                return try await CodexNativeConversation.driver(program: program, next: next, session: session, threads: threads, policy: policy,
                                                                binder: binder, appTools: appTools, onSpawn: onSpawn)
            }
            // A binder's conversation runs on the model its person chose. A session with no binder is Sprava's own
            // check of the sign-in, which stays on the usual one.
            return try await ClaudeNativeConversation.driver(program: program, support: support, credential: credential, connection: connection,
                                                             session: session, policy: policy, binder: binder, appTools: appTools,
                                                             model: binder == nil ? ClaudeModelChoices.usual : models.model(for: connection), onSpawn: onSpawn)
        }, selectRoute: { program, folder, providers, excluding in
            try await AssistantRoute.select(program: program, folder: folder, providers: providers, excluding: excluding)
        }, context: { folder, documents, intake, query, cancelled in
            try ClaudeBinderContext.build(folder: folder, support: support, documents: documents, intake: intake,
                                          query: query, reader: HelperDocumentReader(binder: folder, reader: .located()), cancelled: cancelled)
        }, search: { folder, query, limit, cancelled in
            try ClaudeBinderContext.search(folder: folder, support: support, query: query, limit: limit,
                                           reader: HelperDocumentReader(binder: folder, reader: .located()), cancelled: cancelled)
        }, available: { folder in
            let path = folder.resolvingSymlinksInPath().path
            let shelf = ShelfStore(supportDirectory: support)
            let picked = try shelf.readFolders()
            let registered = try shelf.registryForShelf()?.entries.filter { !$0.archived }.compactMap { $0.workingDir }.map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
            } ?? []
            let listed = (picked + registered).contains { $0.resolvingSymlinksInPath().path == path }
            let offloading = try BackupRequests(support: support).all().contains {
                $0.kind == "offload" && $0.binder == path && ["queued", "running", "waiting_for_icloud"].contains($0.state)
            }
            return listed && !offloading
        }, makeReader: { program, credential, home, session, policy, onSpawn in
            try await ClaudeNativeConversation.driver(program: program, support: support, credential: credential, connection: home, session: session,
                                                      policy: policy, binder: nil, appTools: nil, model: .sonnet, onSpawn: onSpawn)
        }, personInstructions: { PersonClaudeSetup.instructions() })
    }

    // MARK: - Reading intake in the clerk's place (decisions.md D40)

    /// The engine for an intake document in `folder`: only when Claude is set up, the binder is connected to it with
    /// intake shared, and it is one the person keeps here. Nil otherwise, and the clerk reads it.
    public func intakeEngine(for folder: URL) -> (any DocumentEngine)? {
        guard (try? connectedAccount()) != nil, let scope = try? connections.connection(for: folder), scope.intake,
              (try? available(folder)) == true else { return nil }
        return ClaudeIntakeReading.Engine(folder: folder, runtime: self, takesGuidance: (try? connections.allowsFileChanges(scope)) == true)
    }

    /// One tool-free Sonnet call: `instructions` as the session's policy and `prompt` as its one line. Every failure is a
    /// fixed reason, and the clerk reads the document instead. A `guided` call carries the person's instructions, so it
    /// goes only while the connection allows file changes (docs/binder-instructions.md §4.3).
    func readIntake(folder: URL, instructions: String, prompt: String, guided: Bool = false) async throws -> JSONValue {
        func refused(_ why: String) -> ClerkModelError { ClaudeIntakeReading.refusal(why) }
        guard !configuring else { throw refused("busy") }
        do { try await recover() } catch { throw refused("unavailable") }
        // The connection is checked again at the call: one disconnected or narrowed since is not read.
        guard let account = try? connectedAccount(), let scope = try? connections.connection(for: folder), scope.intake,
              (try? available(folder)) == true else { throw refused("not shared") }
        guard !guided || (try? connections.allowsFileChanges(scope)) == true else { throw refused("not shared") }
        let home = UUID()
        guard let session = try? state.session(connection: home, generation: UUID(), hash: "intake") else { throw refused("unavailable") }
        guard case .reserved(let lease) = await admission.reserve(sessionID: session.native, kind: .task) else {
            try? state.exited(session, keep: false)
            throw refused("busy")
        }
        let signal = StopSignal()
        readings[home] = Reading(scope: scope.id, signal: signal)
        // Consent is checked again just before the document leaves: the person may have withdrawn it meanwhile.
        func stillShared() -> Bool {
            guard !signal.stopped, !configuring, let now = try? connections.connection(for: folder), now.id == scope.id, now.intake,
                  (try? available(folder)) == true, !guided || (try? connections.allowsFileChanges(now)) == true else { return false }
            return true
        }
        var driver: Driver?
        let outcome: Result<String?, ClerkModelError>
        do {
            guard ClaudeIntakeReading.Cap(support: support).take() else { throw refused("daily cap") }
            let (_, credential) = try await chooseToken(ask: true, tried: [])
            guard stillShared() else { throw refused("withdrawn") }
            // A stop that lands after the last check still keeps the document in: the process refuses to start, before
            // anything is written to it, as for a conversation turn.
            let made = try await makeReader(account.program, credential, home, session.native, instructions, { [state] pid in
                guard !signal.stopped else { throw Refused.stopped }
                try state.spawned(session, pid: pid)
            })
            driver = made
            readings[home]?.driver = made
            _ = await admission.started(lease); _ = await admission.beginTurn(lease)
            guard stillShared() else { throw refused("withdrawn") }
            outcome = .success(try await made.run(prompt, false))
        } catch let refusal as ClerkModelError {
            outcome = .failure(refusal)
        } catch let failure as ClaudeReadOnlyTurn.Failure {
            switch failure {
            case .usageLimit, .usageLimitMidTurn, .routerNoQuota: outcome = .failure(refused("usage limit"))
            case .deadline: outcome = .failure(refused("deadline"))
            case .authentication, .authenticationMidTurn: outcome = .failure(refused("authentication"))
            default: outcome = .failure(refused("failed"))
            }
        } catch Refused.noQuota { outcome = .failure(refused("usage limit")) }
        catch { outcome = .failure(refused("failed")) }
        // Whatever the call returned or threw after a stop, it is a withdrawal, and its reply is not used.
        let result = signal.stopped ? .failure(refused("withdrawn")) : outcome
        // Released only once its process is known to be gone, as for a conversation turn, and before the next reading asks.
        if driver?.exited() != false {
            try? state.exited(session, keep: false)
            try? removeHome(home)
            _ = await admission.confirmedExit(lease)
            readings[home] = nil
        }
        let reply = try result.get()
        guard let reply else { throw refused("interrupted") }
        return try ClaudeIntakeReading.answer(reply)
    }

    public static let commands: Set<String> = ["chat_browser_result", "chat_site_answer", "chat_sites", "chat_site_remove", "chat_site_add", "chat_sites_ask", "claude_status", "claude_configure", "claude_disconnect", "claude_token_save", "claude_token_remove", "claude_chooser_set", "claude_router_set", "claude_binder", "claude_enable", "claude_disable", "chat_send", "chat_closing_notes", "chat_file_and_clear", "chat_poll", "chat_latest", "chat_history", "chat_background", "chat_background_stop", "chat_export", "chat_undo", "chat_stop", "chat_clear"]

    public func respond(_ text: String) async -> String {
        guard text.utf8.count <= 5 * 1024 * 1024,
              let parsed = try? JSONParser.parse(text), parsed.safety.isSafe,
              let object = parsed.value.objectValue else { return Self.failure("The conversation request is invalid.") }
        do {
            let result = try await handle(object)
            var envelope = JSONObject([(key: "ok", value: .bool(true))])
            for entry in result.entries where entry.key != "ok" && entry.key != "error" { envelope.set(entry.key, entry.value) }
            return JSONWriter.compact(.object(envelope))
        } catch let issue as ClaudeSetupFailure { return Self.failure(issue.message, code: issue.rawValue) }
        catch Refused.notConnected { return Self.failure("Set up Claude in Settings › Assistant, then connect this binder.") }
        catch Refused.busy { return Self.failure("Sprava is busy with a reply. Keep this draft and try again when it finishes.", code: "busy") }
        catch Refused.codexNeedsRouter { return Self.failure("Codex is started through aiq. Choose “Use aiq” in Settings › Assistant.", code: "codex_needs_router") }
        catch Refused.codexNeedsFiles { return Self.failure("Codex works only in a binder it may change files in. Connect this binder with file changes allowed.", code: "codex_needs_files") }
        catch Refused.invalidRequest { return Self.failure("The conversation request is invalid.") }
        catch AssistantRoute.Failure.noQuota { return Self.failure("aiq has no available quota for this turn. Try again after an account resets.", code: "no_quota") }
        catch AssistantRoute.Failure.needsLogin { return Self.failure("aiq has no usable sign-in for this turn. Refresh an account in aiq and try again.", code: "authentication") }
        catch AssistantRoute.Failure.noAccounts { return Self.failure("aiq has no enabled accounts it can use here. Add or enable an account in aiq.", code: "router_no_accounts") }
        catch AssistantRoute.Failure.noProvider { return Self.failure("aiq has no supported provider available for this binder. Check its configured providers and CLI installations.", code: "router_no_provider") }
        catch AssistantRoute.Failure.updateRouter { return Self.failure("Update aiq to a version with automatic native routing, then try again.", code: "aiq_update") }
        catch AssistantRoute.Failure.unavailable { return Self.failure("aiq could not find a route for this turn. Try aiq doctor in a terminal.", code: "router_refused") }
        catch { return Self.failure("Claude could not complete this request. Check the connection and saved conversation before retrying.") }
    }
    private static func failure(_ message: String, code: String? = nil) -> String {
        JSONWriter.compact(.obj([("ok", .bool(false)), ("error", .str(message)), ("code", code.map(JSONValue.str) ?? .null)]))
    }

    /// The XPC listener routes these only after verifying Sprava's app signature. MCP/CLI never get
    /// this handler. All error envelopes are fixed text; no provider output, credentials or source text.
    public func handle(_ request: JSONObject) async throws -> JSONObject {
        try await recover()
        guard let command = request["command"]?.stringValue, Self.commands.contains(command) else { throw Refused.invalidRequest }
        if command == "claude_status" {
            let enabled = try connectedAccount() != nil
            // Where the router is when it is in use, and where one was found on this Mac, for the app to offer.
            let router: [(key: String, value: JSONValue)] = [
                (key: "router", value: try routerProgram().map { .str($0.path) } ?? .null),
                (key: "router_found", value: ClaudeAccountRouter.located(home: personHome).map { .str($0.path) } ?? .null)]
            return .init([(key: "enabled", value: .bool(enabled)), (key: "credential_persistent", value: .bool(secrets.persistent()))] + router + (enabled ? accountsJSON() : []))
        }
        if command == "claude_configure" {
            guard let path = request["program"]?.stringValue, path.hasPrefix("/"), let credential = request["credential"]?.stringValue else { throw Refused.invalidRequest }
            let name = request["name"]?.stringValue ?? ClaudeAccountsState.mainName
            guard ClaudeAccountName.isValid(name) else { throw Refused.invalidRequest }
            let limited = try await configure(program: URL(fileURLWithPath: path), credential: credential, name: name)
            return limited ? .init([(key: "at_limit", value: .bool(true))]) : .init()
        }
        if command == "claude_token_save" {
            guard let name = request["name"]?.stringValue, ClaudeAccountName.isValid(name), let credential = request["credential"]?.stringValue else { throw Refused.invalidRequest }
            try await saveToken(name: name, credential: credential)
            return .init()
        }
        if command == "claude_token_remove" {
            guard let name = request["name"]?.stringValue, ClaudeAccountName.isValid(name), !configuring else { throw Refused.invalidRequest }
            try removeToken(name)
            return .init()
        }
        if command == "claude_chooser_set" {
            guard let text = request["chooser"]?.stringValue, text.utf8.count <= ClaudeAccountChooser.maximumCommandBytes, !text.contains("\0"), !configuring else { throw Refused.invalidRequest }
            let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
            try accounts.set("chooser", command.isEmpty ? nil : command)
            return .init()
        }
        if command == "claude_router_set" {
            guard let path = request["program"]?.stringValue, path.isEmpty || path.hasPrefix("/"), path.utf8.count <= 4096, !path.contains("\0") else { throw Refused.invalidRequest }
            let limited = try await setRouter(path.isEmpty ? nil : URL(fileURLWithPath: path))
            return limited ? .init([(key: "at_limit", value: .bool(true))]) : .init()
        }
        if command == "claude_disconnect" {
            guard !configuring, preparing.isEmpty else { throw Refused.busy }
            configuring = true; defer { configuring = false }
            try await stopAll()
            try await stopReadings(nil)
            for token in try accounts.tokens() where token.name != ClaudeAccountsState.mainName { try secrets.replaceNamed(token.name, nil) }
            try accounts.clear()
            try state.setAccount(nil); try secrets.replace(nil); try connections.disableAll()
            return .init()
        }
        guard !configuring, let path = request["binder"]?.stringValue, path.hasPrefix("/"), !path.contains("\0") else { throw Refused.invalidRequest }
        let folder = URL(fileURLWithPath: path)
        if command == "claude_enable" {
            guard try connectedAccount() != nil, try available(folder) else { throw Refused.notConnected }
            guard preparing.isEmpty else { throw Refused.busy }
            configuring = true; defer { configuring = false }
            try await stopAll()
            let scope = try connections.enable(folder: folder, documents: request["documents"] == .bool(true), intake: request["intake"] == .bool(true), files: request["files"] == .bool(true))
            try await fence(scope.id)
            try await stopReadings(scope.id)
            return scopeJSON(scope)
        }
        if command == "claude_binder" {
            let id = try connections.savedID(for: folder)
            let current: ClaudeReadConnections.Connection?
            var moved = false
            do { current = try connections.connection(for: folder) }
            catch ClaudeReadConnections.Refused.changed { current = nil; moved = true }
            if let current, try connectedAccount() != nil, try available(folder) { return scopeJSON(current) }
            // A fixed word for the app to explain the state with. Whether Claude is set up is claude_status's answer.
            let reason = (try? available(folder)) != true ? "unavailable" : moved ? "moved" : id != nil ? "disconnected" : "new"
            return .init([(key: "enabled", value: .bool(false)), (key: "binder_id", value: id.map { .str($0.uuidString) } ?? .null),
                          (key: "reason", value: .str(reason))])
        }
        if command == "chat_export" {
            guard let id = try connections.savedID(for: folder) else { throw Refused.notConnected }
            return try exports.page(request, binder: id, store: receipts)
        }
        if command == "chat_undo" {
            guard let id = try connections.savedID(for: folder), let turn = request["turn_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw Refused.invalidRequest }
            guard active[id] == nil, !preparing.contains(id), try available(folder) else { throw Refused.busy }
            preparing.insert(id); defer { preparing.remove(id) }
            let history = TurnHistory(support: support, binder: id), writer = todoWriter
            return try await Task.detached(priority: .userInitiated) { () throws -> JSONObject in
                // The turn's document changes first, each on its own: a move takes its file back, which the file entry counts on
                // (TurnHistory+Documents). Then the files, whole or not at all. Only then the to-dos, each on its own. A document
                // or to-do changed since stays as it is, and is named.
                let todos = try history.todoChanges(forTurn: turn), notes = try history.notesChange(forTurn: turn)
                let documents = try history.documentChanges(forTurn: turn), rules = try history.rulesChange(forTurn: turn)
                let files = try history.entry(forTurn: turn)
                let documentsLeft = documents == nil ? [] : try ClaudeDocumentTools.undo(turn: turn, folder: folder, history: history, writer: writer)
                // What the app says of the documents when the files then stay as they are.
                // A turn that only added log entries has no document change to undo: the entries stay (binder-v0 §6.10).
                let documentFields: [(key: String, value: JSONValue)] = documents?.undoable != true ? [] : [
                    (key: "documents_undone", value: .bool(documentsLeft.isEmpty)), (key: "documents_left", value: .array(documentsLeft.prefix(20).map { .str($0) }))]
                if (todos == nil && notes == nil && rules == nil && documents?.undoable != true) || files?.unrecorded == false {
                    switch try history.undo(turn: turn, in: folder) {
                    case .undone: break
                    case .conflict(let paths): return .init([(key: "undone", value: .bool(false)), (key: "conflicts", value: .array(paths.prefix(20).map { .str($0) }))] + documentFields)
                    case .recordsChanged: return .init([(key: "undone", value: .bool(false)), (key: "records_changed", value: .bool(true))] + documentFields)
                    }
                }
                let left = todos == nil ? [] : try ClaudeTodoTools.undo(turn: turn, folder: folder, history: history, writer: writer)
                let notesBack = try ClaudeTodoTools.undoNotes(turn: turn, folder: folder, history: history, writer: writer)
                let rulesBack = try ClaudeRuleTool.undo(turn: turn, folder: folder, history: history, writer: writer)
                if left.isEmpty, notesBack, rulesBack, documentsLeft.isEmpty { return .init([(key: "undone", value: .bool(true))]) }
                return .init([(key: "undone", value: .bool(false)), (key: "todos_left", value: .array(left.prefix(20).map { .str($0) })), (key: "notes_left", value: .bool(!notesBack)),
                              (key: "rules_left", value: .bool(!rulesBack)),
                              (key: "documents_left", value: .array(documentsLeft.prefix(20).map { .str($0) }))])
            }.value
        }
        if command == "chat_file_and_clear" {
            guard let id = try connections.savedID(for: folder), let text = request["text"]?.stringValue, !text.isEmpty,
                  let settled = request["settled"]?.stringValue else { throw Refused.invalidRequest }
            guard active[id] == nil, !preparing.contains(id), try available(folder) else { throw Refused.busy }
            // The transcript was read after the conversation settled at this state. Anything since then is not in it, and clearing would lose it.
            guard try settledState(id) == settled else { throw Refused.busy }
            preparing.insert(id)
            let writer = todoWriter
            let path: String
            do {
                path = try await Task.detached(priority: .userInitiated) { try writer.perform { try $0.fileConversation(text, folder: folder) } }.value
                preparing.remove(id)
            } catch { preparing.remove(id); throw error }
            // Filed, so the clearing below can lose nothing.
            configuring = true; defer { configuring = false }
            try await fence(id); try receipts.clear(conversationID: id); try turnSites.clear(conversation: id)
            return .init([(key: "path", value: .str(path))])
        }
        if command == "chat_latest" {
            let request = try connections.savedID(for: folder).flatMap { try receipts.latestRequestID(conversationID: $0) }
            return .init([(key: "request_id", value: request.map { .str($0.uuidString) } ?? .null)])
        }
        if command == "chat_history" || command == "chat_clear" {
            guard let id = try connections.savedID(for: folder) else { return .init([(key: "turns", value: .array([]))]) }
            if command == "chat_clear" {
                configuring = true; defer { configuring = false }
                try await fence(id); try receipts.clear(conversationID: id); try turnSites.clear(conversation: id); return .init()
            }
            let records = try receipts.history(conversationID: id)
            var chosen: [JSONValue] = [], bytes = 0
            for record in records.reversed().prefix(100) {
                let value = recordJSON(record), count = JSONWriter.compact(value).utf8.count
                if bytes + count > 8 * 1024 * 1024 { break }; bytes += count; chosen.append(value)
            }
            return .init([(key: "turns", value: .array(chosen.reversed())), (key: "more", value: .bool(chosen.count < records.count))])
        }
        if command == "chat_background" {
            // How many processes this binder's earlier turns left running, for the line that offers to stop them.
            // None is said while a turn runs: its own session and commands would be counted.
            guard let id = try connections.savedID(for: folder) else { return .init([(key: "running", value: .int(0))]) }
            return .init([(key: "running", value: .int(try background(id) ?? 0))])
        }
        if command == "chat_background_stop" {
            // The person's word to end what this binder's turns left running. A turn that is running is stopped with Stop.
            guard let id = try connections.savedID(for: folder) else { return .init([(key: "stopped", value: .int(0))]) }
            guard active[id] == nil, !preparing.contains(id) else { throw Refused.busy }
            guard let session = try state.current(connection: id) else { return .init([(key: "stopped", value: .int(0))]) }
            guard session.worker == nil else { throw Refused.busy }
            let running = countRunning(session.native)
            guard endRunning(session.native) else { throw Refused.unavailable }
            return .init([(key: "stopped", value: .int(running))])
        }
        if command == "chat_poll" {
            guard let id = try connections.savedID(for: folder),
                  let requestID = request["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  let record = try receipts.record(conversationID: id, requestID: requestID) else { throw Refused.invalidRequest }
            var reply = recordJSON(record).objectValue!
            if record.phase == .running, let current = active[id], current.turn == record.turnID, let preview = current.preview?() {
                reply.set("reply_preview", .str(preview))
            }
            // Asked of the turn running now, and kept nowhere: it is only for the person's status line.
            if let current = active[id], current.turn == record.turnID, let activity = current.driver?.activity(), let doing = activity.doing {
                reply.set("activity", .str(doing))
                reply.set("steps", .int(activity.steps))
            }
            if let current = active[id], current.turn == record.turnID, let question = current.gate?.question() {
                reply.set("site_question", Self.siteQuestionJSON(question))
            }
            // What the turn's browser tools wait for the app to do; the app answers with `chat_browser_result`. A
            // remote page has no browser to do it in: its poll only learns that a tool waits and leaves the request
            // to the app's window, so with no window open the tool is told so in its usual time (docs/remote.md 4).
            if request["remote"] == .bool(true) {
                if let current = active[id], current.turn == record.turnID, current.browser?.waits == true { reply.set("browser_waiting", .bool(true)) }
            } else if let current = active[id], current.turn == record.turnID, let wanted = current.browser?.request() {
                reply.set("browser_request", ClaudeBrowser.requestJSON(wanted))
            }
            return reply
        }
        guard let scope = try connections.connection(for: folder) else { throw Refused.notConnected }
        _ = try currentFolder(scope)
        if command == "chat_sites" || command == "chat_site_remove" || command == "chat_site_add" || command == "chat_sites_ask" { return try sites(command, request, scope: scope) }
        if command == "claude_disable" {
            configuring = true; defer { configuring = false }
            try await fence(scope.id); try await stopReadings(scope.id); try connections.disable(scope); return .init()
        }
        guard let requestID = request["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw Refused.invalidRequest }
        if command == "chat_closing_notes" {
            guard active[scope.id] == nil, !preparing.contains(scope.id) else { throw Refused.busy }
            try await closingNotes(scope: scope, requestID: requestID)
            guard active[scope.id] == nil else { throw Refused.busy }
            return .init([(key: "settled", value: .str(try settledState(scope.id)))])
        }
        if command == "chat_send" {
            guard let text = request["text"]?.stringValue, request["attachments"] == nil || request["attachments"] == .array([]) else { throw Refused.invalidRequest }
            // Older clients can still send the model field. Automatic routing uses aiq's choice.
            guard request["model"] == nil || request["model"]?.stringValue != nil else { throw Refused.invalidRequest }
            let model = try ClaudeModelChoices.named(request["model"]?.stringValue)
            let record = try await send(scope: scope, requestID: requestID, text: text, model: model)
            return recordJSON(record).objectValue!
        }
        guard let record = try receipts.record(conversationID: scope.id, requestID: requestID) else { throw Refused.invalidRequest }
        if command == "chat_stop" {
            guard request["turn_id"]?.stringValue.flatMap(UUID.init(uuidString:)) == record.turnID else { throw Refused.invalidRequest }
            if let current = active[scope.id], current.turn == record.turnID {
                current.signal.stop(); current.gate?.end(); current.browser?.end(); current.driver?.stop()
                if current.indexing {
                    // A sandboxed document reader may finish the file it already received. No more
                    // sources are read and no model is started; its slot stays held until it finishes.
                    _ = try receipts.finish(conversationID: scope.id, requestID: requestID, phase: .interrupted)
                } else {
                    await current.task.value
                    guard current.driver?.exited() != false, active[scope.id] == nil else { throw Refused.unavailable }
                }
            } else if preparing.contains(scope.id) { throw Refused.busy }
            return .init()
        }
        if command == "chat_site_answer" { return answerSite(request, scope: scope, turn: record.turnID) }
        if command == "chat_browser_result" {
            // The app did, or could not do, what a browser tool asked. `taken` false when the call no longer waits.
            guard let id = request["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw Refused.invalidRequest }
            let taken = active[scope.id].flatMap { $0.turn == record.turnID ? $0.browser?.finish(id, ClaudeBrowser.result(request)) : nil } ?? false
            return .init([(key: "taken", value: .bool(taken))])
        }
        return recordJSON(record).objectValue!
    }

    /// Whether the account was at its usage limit. A refusal for that comes after the token is accepted, so the token is good and is kept.
    private func configure(program: URL, credential: String, name: String) async throws -> Bool {
        guard !configuring, active.isEmpty, preparing.isEmpty else { throw Refused.busy }
        let credential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty, credential.utf8.count <= 16_384,
              !credential.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { throw ClaudeSetupFailure.tokenFormat }
        configuring = true; defer { configuring = false }
        let id = UUID()
        let firstSession = try state.session(connection: id, generation: UUID(), hash: "setup")
        var recorded = firstSession
        var driver: Driver?
        let question = Self.setupQuestion
        var stage = ClaudeSetupFailure.firstReply
        do {
            let first = try await makeDriver(program, .token(credential), id, firstSession.native, Self.setupPolicy + "\nCURRENT_CHECK=FIRST", nil, nil, { [state] pid in try state.spawned(firstSession, pid: pid) })
            driver = first
            var limited = false, answer: String?
            do { answer = try await first.run(question, false) }
            catch ClaudeReadOnlyTurn.Failure.usageLimit { limited = true; answer = "FIRST" }
            guard first.exited(), answer?.trimmingCharacters(in: .whitespacesAndNewlines) == "FIRST" else { throw ClaudeSetupFailure.firstReply }
            try state.exited(firstSession, keep: false)
            try state.forget(connection: id)
            if !limited {
                let secondSession = try state.session(connection: id, generation: UUID(), hash: "setup")
                recorded = secondSession
                stage = .resume
                let second = try await makeDriver(program, .token(credential), id, secondSession.native, Self.setupPolicy + "\nCURRENT_CHECK=SECOND", nil, nil, { [state] pid in try state.spawned(secondSession, pid: pid) })
                driver = second
                guard first.hash == second.hash else { throw Refused.unavailable }
                let fresh = try await second.run(question, false)
                guard second.exited(), fresh?.trimmingCharacters(in: .whitespacesAndNewlines) == "SECOND" else { throw ClaudeSetupFailure.resume }
                try state.exited(secondSession, keep: false)
            }
            let home = support.appendingPathComponent("brains/read-homes/" + id.uuidString)
            if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) }
            try state.setAccount(nil); try connections.disableAll()
            stage = .keychain
            if name == ClaudeAccountsState.mainName { try secrets.replace(credential) } else { try secrets.replaceNamed(name, credential) }
            try accounts.saved(name)
            stage = .unavailable
            try state.setAccount(.init(program: program, hash: first.hash))
            return limited
        } catch {
            driver?.stop()
            if driver?.exited() != false { try? state.exited(recorded, keep: false) }
            throw ClaudeSetupFailure.classify(error, stage: stage)
        }
    }

    private func send(scope: ClaudeReadConnections.Connection, requestID: UUID, text: String, model: ClaudeModelChoices.Choice? = nil) async throws -> ConversationTurnStore.Record {
        if let previous = try receipts.record(conversationID: scope.id, requestID: requestID) {
            guard previous.text.unicodeScalars.elementsEqual(text.unicodeScalars) else { throw Refused.invalidRequest }; return previous
        }
        // One turn in a binder at a time; other binders' turns run beside it (decisions.md D52).
        guard active[scope.id] == nil, !preparing.contains(scope.id), !configuring else { throw Refused.busy }
        guard var account = try connectedAccount() else { throw Refused.notConnected }
        let folder = try currentFolder(scope)
        let filesAllowed = (try? connections.allowsFileChanges(scope)) == true
        if !filesAllowed { try await fence(scope.id) }
        preparing.insert(scope.id); defer { preparing.remove(scope.id) }
        let route: AssistantRoute?
        if let selectRoute, let router = try routerProgram() {
            route = try await selectRoute(router, folder, filesAllowed ? AssistantRoute.Provider.allCases : [.claude], [])
        } else {
            route = nil
        }
        // A message that names no model, as one from the remote page or a conversation's closing turn, goes to the
        // session that is there when that is a Codex one. Replacing it would also end what its commands left running.
        // Only while Codex can still be started there: with the router off, such a message goes to Claude.
        let model = model ?? ((try? state.current(connection: scope.id))?.hash == CodexNativeConversation.hash && (try? routerProgram()) != nil
                              && (try? connections.allowsFileChanges(scope)) == true ? .codex : nil)
        // Codex is started by the router, with its tools: there is no Codex session without them (decisions.md D62).
        // Its session is kept apart from a Claude one, so a binder that changes from one to the other starts a new
        // session from the saved conversation.
        if let route {
            account = .init(program: account.program, hash: route.provider.sessionHash)
        } else if model == .codex {
            guard let router = try routerProgram() else { throw Refused.codexNeedsRouter }
            guard (try? connections.allowsFileChanges(scope)) == true else { throw Refused.codexNeedsFiles }
            account = .init(program: router, hash: CodexNativeConversation.hash)
        }
        // The model this turn's session starts on. A session picked up again takes the model of the message that
        // picks it up, as a terminal session does after /model.
        models.choose(route == nil ? model : nil, for: scope.id)
        // A binder with file tools keeps one native session, whose static instructions stay in the prompt cache; it reads
        // the binder's current state itself. Without tools each turn is rebuilt from the durable app history and the scoped
        // source pack, so native cache can never freeze prior binder state.
        let session = try state.session(connection: scope.id, generation: scope.generation, hash: account.hash)
        if !session.resumed { try removeHome(scope.id) }
        guard case .reserved(let lease) = await admission.reserve(sessionID: session.native, kind: .conversation) else { throw Refused.busy }
        do {
            _ = try currentFolder(scope)
            let record = try receipts.accept(conversationID: scope.id, requestID: requestID, text: text)
            guard try receipts.claim(conversationID: scope.id, requestID: requestID) else { throw Refused.unavailable }
            let signal = StopSignal()
            let task = Task { await self.run(scope: scope, record: record, session: session, lease: lease,
                                             account: account, route: route, tried: [], signal: signal) }
            active[scope.id] = Active(request: requestID, turn: record.turnID, signal: signal, task: task)
            return record
        } catch {
            _ = await admission.confirmedExit(lease)
            throw error
        }
    }

    private func run(scope: ClaudeReadConnections.Connection, record: ConversationTurnStore.Record,
                     session: ClaudeConversationState.Session, lease: AgentSessionAdmission.Lease,
                     account: ClaudeConversationState.Account, route: AssistantRoute? = nil, tried: Set<String>, signal: StopSignal) async {
        var keep = false, driver: Driver?, used: String?, gate: AgentSiteGate?, counted = false
        // A session with tools has the binder's browser too. Its calls end with the turn.
        let browser = ClaudeBrowser(stopped: { signal.stopped })
        defer { gate?.end(); browser.end() }
        var mayRelease = true
        let turnHistory = TurnHistory(support: support, binder: scope.id)
        do {
            // A switch loses the prompt cache, so the choosing command runs for a new session or after a refusal, not every turn.
            let (name, credential): (String, ClaudeLaunchCredential)
            if let route {
                (name, credential) = (ClaudeAccountRouter.name, .automatic(route))
            } else {
                (name, credential) = try await chooseToken(ask: !session.resumed || !tried.isEmpty, tried: tried)
            }
            used = name
            let connections = self.connections, read = self.readContext, available = self.available, versions = turnHistory
            let writer = todoWriter, search = searchBinder, summaries = turnSites
            let (context, reach, todos, revision, corrected) = try await Task.detached(priority: .userInitiated) {
                guard !signal.stopped else { throw Refused.stopped }
                let folder = try connections.currentFolder(scope)
                guard try available(folder) else { throw Refused.notConnected }
                // Only a binder that allowed file changes has a history, and its copies of the files. First the person's own
                // edits since the last record, so they are not taken for this turn's. Without that record the turn could not
                // be undone, so it runs with no tools rather than fail.
                var tools = (try? connections.allowsFileChanges(scope)) == true
                if tools { do { try versions.record(folder, cancelled: { signal.stopped }) } catch { tools = false } }
                guard !signal.stopped else { throw Refused.stopped }
                // Read before the source pack, so a to-do changed after the agent could have seen it counts as changed.
                let wholeBinder: @Sendable (String, Int) throws -> ClaudeBinderContext.Found = { query, limit in
                    let found = try search(folder, query, limit, { signal.stopped })
                    if let line = found.coverageLine {
                        try summaries.noteCoverage(conversation: record.conversationID, turn: record.turnID, line: line)
                    }
                    return found
                }
                let todos = ClaudeTodoTools(folder: folder, record: record, history: versions, writer: writer, search: tools ? wholeBinder : nil)
                // An agent with file tools finds what it needs itself; nothing of the binder is sent ahead of it.
                let context = tools ? ClaudeBinderContext(data: .obj([]), sources: []) : try read(folder, scope.documents, scope.intake, record.text, { signal.stopped })
                // Only a session with file tools, which may read the paths anyway, is told of the person's corrections.
                return (context, tools ? folder : nil, todos, tools ? ClaudeConversationPolicy.revision(of: folder) : nil,
                        tools ? ClaudeFilingCorrections.read(in: folder) : [])
            }.value
            guard !signal.stopped else { throw Refused.stopped }
            _ = try currentFolder(scope)
            let history = try receipts.history(conversationID: scope.id).filter { $0.requestID != record.requestID }
            // What the turn's record could not be made for runs without tools, and Codex has no such session.
            let codex = account.hash == CodexNativeConversation.hash
            let agy = route?.provider == .agy
            guard (!codex && !agy) || reach != nil else { throw Refused.codexNeedsFiles }
            let policy = try reach != nil ? ((codex || agy) ? ClaudeConversationPolicy.codexSession(todos: todos != nil, agent: agy ? "Antigravity" : "Codex")
                                                   : ClaudeConversationPolicy.session(todos: todos != nil, person: personInstructions()))
                : ClaudeConversationPolicy.make(context: context, history: session.resumed ? [] : history, tools: false, todos: todos != nil)
            let corrections = ClaudeFilingCorrections.line(corrected, since: history.last?.createdAt)
            let line = reach != nil ? ClaudeConversationPolicy.message(record.text, revision: revision, history: session.resumed ? [] : history.map { ($0.text, $0.reply) },
                                                                       corrections: corrections) : record.text
            active[scope.id]?.indexing = false
            active[scope.id]?.preview = { todos?.replyPreview }
            if reach != nil { active[scope.id]?.browser = browser }
            let made = try await makeDriver(account.program, credential, scope.id, session.native, policy, reach,
                                            reach != nil ? browser.appTools(with: todos?.appTools) : todos?.appTools, { [state] pid in
                guard !signal.stopped else { throw Refused.stopped }
                try state.spawned(session, pid: pid)
            })
            driver = made; active[scope.id]?.driver = made
            if reach != nil {
                // Only a turn the person sent asks about a new site; the closing turn of a conversation never does.
                let made = siteGate(scope: scope, asks: record.text != Self.closingLine)
                gate = made; driver?.useSites(made); active[scope.id]?.gate = made
            }
            guard !signal.stopped else { throw Refused.stopped }
            // prepare verifies Anthropic's signature for each launch; a normal Claude update may
            // change its binary hash without disconnecting the person's enabled account.
            _ = try currentFolder(scope)
            _ = await admission.started(lease); _ = await admission.beginTurn(lease)
            let result = try await made.run(line, session.resumed)
            if let context = made.context() {
                let limit = min(Self.longConversationTokens, context.window.map { $0 * 7 / 10 } ?? Self.longConversationTokens)
                if context.used >= limit { longConversations.insert(scope.id) } else { longConversations.remove(scope.id) }
            }
            if reach != nil { await recordTurn(record, scope: scope, history: turnHistory) }
            noteSites(record, gate: gate, driver: made)
            counted = true; await noteCounts(scope: scope, gate: gate, driver: made)
            _ = try currentFolder(scope)
            if let result, !signal.stopped {
                _ = try receipts.finish(conversationID: scope.id, requestID: record.requestID, phase: .replied,
                                        reply: ClaudeBinderReply.normalize(result, sources: context.sources))
                keep = true
            } else {
                keep = session.resumed
                _ = try receipts.finish(conversationID: scope.id, requestID: record.requestID, phase: .interrupted)
            }
        } catch {
            if error as? ClaudeReadOnlyTurn.Failure == .exitUnconfirmed { mayRelease = false }
            // A session that has answered before stays usable after a turn that a limit or a Stop cut short. Any other failure,
            // or one in a session's first turn, starts the next turn fresh from the saved conversation.
            // A router that started nothing left the session as it was.
            keep = session.resumed && (signal.stopped || [.usageLimit, .usageLimitMidTurn, .authentication, .deadline, .routerNoQuota, .routerRefused, .routerAccountUnavailable].contains(error as? ClaudeReadOnlyTurn.Failure))
            // A routed turn can move between providers before it does any work. Once an agent used a tool,
            // the result belongs to this attempt and Sprava never sends the prompt a second time.
            if let route, let selectRoute, !signal.stopped, driver?.exited() != false,
               [.usageLimit, .authentication, .routerAccountUnavailable].contains(error as? ClaudeReadOnlyTurn.Failure),
               let folder = try? currentFolder(scope) {
                let excluded = tried.union([route.account])
                let allowed: [AssistantRoute.Provider] = (try? connections.allowsFileChanges(scope)) == true ? AssistantRoute.Provider.allCases : [.claude]
                if let alternate = try? await selectRoute(account.program, folder, allowed, excluded),
                   !signal.stopped, !excluded.contains(alternate.account) {
                    try? state.exited(session, keep: keep)
                    _ = await admission.confirmedExit(lease)
                    let nextAccount = ClaudeConversationState.Account(program: account.program, hash: alternate.provider.sessionHash)
                    if let next = try? state.session(connection: scope.id, generation: scope.generation, hash: nextAccount.hash),
                       next.resumed || (try? removeHome(scope.id)) != nil,
                       case .reserved(let nextLease) = await admission.reserve(sessionID: next.native, kind: .conversation) {
                        await run(scope: scope, record: record, session: next, lease: nextLease,
                                  account: nextAccount, route: alternate, tried: excluded, signal: signal)
                        return
                    }
                    noteFailure(of: record.requestID, error, engine: route.provider.rawValue)
                    _ = try? receipts.finish(conversationID: scope.id, requestID: record.requestID, phase: .failed)
                    active.removeValue(forKey: scope.id)
                    return
                }
            }
            // Direct Claude configurations and older explicit routes keep their same-provider retry.
            if route == nil, !signal.stopped, error as? ClaudeReadOnlyTurn.Failure == .usageLimit, let used, driver?.exited() != false, hasAnotherToken(tried: tried.union([used])) {
                try? state.exited(session, keep: keep)
                _ = await admission.confirmedExit(lease)
                // The router learns of the limit before it is asked for another account.
                if used.hasPrefix(ClaudeAccountRouter.name), let router = try? routerProgram() {
                    let poll = pollRouter
                    await Task.detached(priority: .userInitiated) { poll(router) }.value
                }
                if let next = try? state.session(connection: scope.id, generation: scope.generation, hash: account.hash), next.resumed || (try? removeHome(scope.id)) != nil,
                   case .reserved(let nextLease) = await admission.reserve(sessionID: next.native, kind: .conversation) {
                    await run(scope: scope, record: record, session: next, lease: nextLease, account: account, tried: tried.union([used]), signal: signal)
                    return
                }
                noteFailure(of: record.requestID, error, account: Self.accountName(used), engine: account.hash == CodexNativeConversation.hash ? "codex" : nil)
                _ = try? receipts.finish(conversationID: scope.id, requestID: record.requestID, phase: .failed)
                active.removeValue(forKey: scope.id)
                return
            }
            if !signal.stopped {
                noteFailure(of: record.requestID, error, account: Self.accountName(used) ?? failedAccountName,
                            engine: route?.provider.rawValue ?? (account.hash == CodexNativeConversation.hash ? "codex" : nil))
                failedAccountName = nil
            }
            if (try? connections.allowsFileChanges(scope)) == true { await recordTurn(record, scope: scope, history: turnHistory) }
            noteSites(record, gate: gate, driver: driver)
            if !counted { await noteCounts(scope: scope, gate: gate, driver: driver) }
            _ = try? receipts.finish(conversationID: scope.id, requestID: record.requestID,
                                     phase: signal.stopped ? .interrupted : .failed)
        }
        if mayRelease && driver?.exited() != false {
            try? state.exited(session, keep: keep)
            _ = await admission.confirmedExit(lease)
            active.removeValue(forKey: scope.id)
        } // Otherwise the active entry and slot stay quarantined; no silent retry.
    }

    /// Keeps why a turn failed for the app to say, and logs it. A closed set of codes: no words of the turn reach the log.
    private func noteFailure(of request: UUID, _ error: Error, account: String? = nil, engine: String? = nil) {
        let reason = Self.failureCode(error)
        if failureReasons.count >= 64 { failureReasons.removeAll(); failureAccounts.removeAll(); failureEngines.removeAll() }
        failureReasons[request] = reason
        failureAccounts[request] = account
        failureEngines[request] = engine
        // "other" and "setup" alone say nothing to look at later: the kind of error names no file or text of the person's.
        let kind = ["other", "setup"].contains(reason) ? " kind=\(Self.errorKind(error))" : ""
        AtomicFile.appendLine("\(ISOTime.string(Date())) claude turn outcome=failed reason=\(reason)\(kind)",
                              to: support.appendingPathComponent("runtime/jobs.log"))
    }

    /// The error's type, and for Sprava's own refusals on a turn's way which one; these carry no data. Any other
    /// error is named by its type with the types and module it sits in, and nothing of its value: a dozen types are
    /// called `Refused`, and that word alone in the log of build 1522 did not say which had refused every turn.
    static func errorKind(_ error: Error) -> String {
        if let refused = error as? Refused { return "Refused.\(refused)" }
        if let refused = error as? ClaudeReadLaunch.Refused { return "ClaudeReadLaunch.\(refused)" }
        if let refused = error as? ClaudeReadAccount.Refused { return "ClaudeReadAccount.\(refused)" }
        if let refused = error as? ClaudeReadConnections.Refused { return "ClaudeReadConnections.\(refused)" }
        if let refused = error as? ClaudeConversationState.Refused { return "ClaudeConversationState.\(refused)" }
        return String(reflecting: type(of: error))
    }

    static func failureCode(_ error: Error) -> String {
        if let failure = error as? ClaudeReadOnlyTurn.Failure {
            switch failure {
            case .busy: return "busy"
            case .startFailed: return "start_failed"
            case .protocolMismatch: return "protocol"
            case .authentication, .authenticationMidTurn: return "authentication"
            case .usageLimit, .usageLimitMidTurn: return "usage_limit"
            case .engineFailed: return "engine"
            case .endedWithoutResult: return "ended_early"
            case .outputLimit: return "output_limit"
            case .deadline: return "deadline"
            case .exitUnconfirmed: return "exit_unconfirmed"
            case .replacementRequired: return "replacement_required"
            case .routerNoQuota: return "no_quota"
            case .routerRefused, .routerAccountUnavailable: return "router_refused"
            }
        }
        // The account check before a turn did not pass: the person is sent to the Assistant page.
        if error is ClaudeSetupFailure || error is ClaudeReadAccount.Refused { return "setup" }
        if error as? Refused == .noQuota { return "no_quota" }
        if error as? Refused == .tokenMissing { return "token_missing" }
        if error as? Refused == .unavailable { return "binder_unavailable" }
        if error as? Refused == .tooLarge { return "too_large" }
        if error as? Refused == .codexNeedsFiles { return "codex_needs_files" }
        return "other"
    }

    /// What the turn changed, whether or not it finished. Runs before the turn's phase is reported, so the reply and its
    /// summary line arrive together. A second call for one turn finds nothing more and leaves the first entry.
    /// One last turn of a session with something to bring up to date, within a time limit. Whatever becomes of it, the conversation
    /// can still end: a person out of quota can start anew, and only the Notes go without that update.
    private func closingNotes(scope: ClaudeReadConnections.Connection, requestID: UUID) async throws {
        guard try connections.allowsFileChanges(scope), try state.allSessions().contains(where: { $0.connection == scope.id && $0.resumed }) else { return }
        // The closing turn names no model, so a Codex session is closed by Codex (`send`).
        guard (try? await send(scope: scope, requestID: requestID, text: Self.closingLine)) != nil, let turn = active[scope.id] else { return }
        let limit = Task { [signal = turn.signal, id = scope.id] in
            try await Task.sleep(for: Self.closingTimeLimit)
            signal.stop(); self.stopDriver(id)
        }
        await turn.task.value
        limit.cancel()
    }
    private func stopDriver(_ id: UUID) { active[id]?.driver?.stop() }
    /// Which turns exist and how each ended. A finished turn never changes, so an equal state means nothing has happened in between.
    private func settledState(_ id: UUID) throws -> String {
        let rows = try receipts.history(conversationID: id).map { "\($0.turnID.uuidString):\($0.phase.rawValue)" }.joined(separator: ",")
        return SHA256.hash(data: Data(rows.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func recordTurn(_ record: ConversationTurnStore.Record, scope: ClaudeReadConnections.Connection, history: TurnHistory) async {
        guard (try? history.entry(forTurn: record.turnID)) == nil else { return }
        let turn = record.turnID
        // A folder that cannot be found now is one more way to have no record, and the conversation says so.
        guard let folder = try? connections.currentFolder(scope) else { try? history.noteUnrecorded(turn: turn); return }
        await Task.detached(priority: .userInitiated) {
            do { try history.record(folder, turn: turn) } catch { try? history.noteUnrecorded(turn: turn) }
        }.value
    }

    // MARK: - Accounts

    private func allTokenNames() throws -> [String] {
        // The Keychain says whether the main token is there, whatever the list remembers: a token kept only in memory is gone after a restart.
        var names = try accounts.tokens().map(\.name).filter { $0 != ClaudeAccountsState.mainName }
        if try secrets.read() != nil { names.insert(ClaudeAccountsState.mainName, at: 0) }
        return names
    }
    private func credential(named name: String) throws -> String? {
        name == ClaudeAccountsState.mainName ? try secrets.read() : try secrets.readNamed(name)
    }
    private func runChooser() async throws -> ClaudeAccountChooser.Outcome? {
        guard let command = try accounts.setting("chooser") else { return nil }
        let chooser = self.chooser
        let outcome = await Task.detached(priority: .userInitiated) { chooser(command) }.value
        if outcome == .failed { AtomicFile.appendLine("\(ISOTime.string(Date())) claude chooser outcome=failed", to: support.appendingPathComponent("runtime/jobs.log")) }
        return outcome
    }
    /// The account for this launch. `ask` runs the person's command if there is one; a command that fails leaves the account in use.
    /// One that says no account has quota, or names an account with no token, stops the turn and the person is told which.
    private func chooseToken(ask: Bool, tried: Set<String>) async throws -> (String, ClaudeLaunchCredential) {
        // With the router the account is its choice. After a limit it is asked for another than the folder was on.
        if try routerProgram() != nil { return (tried.isEmpty ? ClaudeAccountRouter.name : "\(ClaudeAccountRouter.name)-\(tried.count)", .router(next: !tried.isEmpty)) }
        let names = try allTokenNames()
        var wanted: String?
        if ask {
            switch try await runChooser() {
            case .account(let name)?:
                guard names.contains(name) else { failedAccountName = name; throw Refused.tokenMissing }
                if !tried.contains(name) { wanted = name }
            case .noQuota?: throw Refused.noQuota
            case .failed?, nil: break
            }
        }
        let active = try accounts.setting("active")
        let order = (active.map { [$0] } ?? []) + names
        guard let name = wanted ?? order.first(where: { names.contains($0) && !tried.contains($0) }) else { throw Refused.noQuota }
        guard let value = try credential(named: name) else { failedAccountName = name; throw Refused.tokenMissing }
        if name != active { try accounts.set("active", name) }
        return (name, .token(value))
    }
    /// The account's name for the person; a routed launch has none Sprava knows.
    private static func accountName(_ used: String?) -> String? { used.flatMap { $0.hasPrefix(ClaudeAccountRouter.name) ? nil : $0 } }
    /// The person's router, when they chose it (decisions.md D61).
    private func routerProgram() throws -> URL? { try accounts.setting(ClaudeAccountRouter.setting).map { URL(fileURLWithPath: $0) } }
    /// What Claude is started with: the router when the person chose it, else the program Sprava's tokens were
    /// checked with, when there is a token. Nil when Claude is not set up.
    private func connectedAccount() throws -> ClaudeConversationState.Account? {
        if let router = try routerProgram() { return .init(program: router, hash: ClaudeReadLaunch.routerHash) }
        return try allTokenNames().isEmpty ? nil : try state.account()
    }
    /// Turns the router on, after one data-free turn through it has answered, or off. Nothing of the binders'
    /// connections changes: a conversation's next turn starts a fresh session and is given what was said. Sprava's
    /// own tokens stay where they are, for the day the router is turned off. Whether every account was at its
    /// limit, which still shows the router works.
    private func setRouter(_ program: URL?) async throws -> Bool {
        guard !configuring, active.isEmpty, preparing.isEmpty else { throw Refused.busy }
        guard let program else { try accounts.set(ClaudeAccountRouter.setting, nil); return false }
        guard FileManager.default.isExecutableFile(atPath: program.path) else { throw ClaudeSetupFailure.router }
        configuring = true; defer { configuring = false }
        if let selectRoute {
            var limited = false
            do {
                _ = try await selectRoute(program, support, AssistantRoute.Provider.allCases, [])
            } catch AssistantRoute.Failure.noQuota {
                limited = true
            }
            try accounts.set(ClaudeAccountRouter.setting, program.path)
            return limited
        }
        let id = UUID()
        let session = try state.session(connection: id, generation: UUID(), hash: "setup")
        var driver: Driver?, limited = false
        do {
            let check = try await makeDriver(program, .router(next: false), id, session.native, Self.setupPolicy + "\nCURRENT_CHECK=FIRST", nil, nil, { [state] pid in try state.spawned(session, pid: pid) })
            driver = check
            do {
                let answer = try await check.run(Self.setupQuestion, false)
                guard answer?.trimmingCharacters(in: .whitespacesAndNewlines) == "FIRST" else { throw ClaudeSetupFailure.firstReply }
            } catch ClaudeReadOnlyTurn.Failure.usageLimit { limited = true }
            catch ClaudeReadOnlyTurn.Failure.routerNoQuota { limited = true }
            guard check.exited() else { throw Refused.unavailable }
            try state.exited(session, keep: false); try state.forget(connection: id); try removeHome(id)
        } catch {
            driver?.stop()
            if driver?.exited() != false { try? state.exited(session, keep: false) }
            try? removeHome(id)
            // The CLI's own refusal of a sign-in: the account the router picked is not signed in.
            if error as? ClaudeReadOnlyTurn.Failure == .authentication { throw ClaudeSetupFailure.routerSignIn }
            throw ClaudeSetupFailure.classify(error, stage: .firstReply)
        }
        try accounts.set(ClaudeAccountRouter.setting, program.path)
        return limited
    }
    /// Whether an account has not refused this turn yet. A choosing command that says none has quota ends the turn in `chooseToken`.
    private func hasAnotherToken(tried: Set<String>) -> Bool {
        if (try? routerProgram()) != nil { return tried.count < ClaudeAccountRouter.attempts }
        return (try? allTokenNames())?.contains { !tried.contains($0) } == true
    }
    private func accountsJSON() -> [(key: String, value: JSONValue)] {
        let saved = (try? accounts.tokens()) ?? [], active = try? accounts.setting("active")
        let names = (try? allTokenNames()) ?? []
        let rows: [JSONValue] = names.map { name in
            let date = saved.first { $0.name == name }?.saved
            return .obj([("name", .str(name)), ("saved", date.map { .str(ISOTime.string($0)) } ?? .null),
                         ("renew_by", date.map { .str(ISOTime.string($0.addingTimeInterval(ClaudeAccountsState.tokenLife))) } ?? .null),
                         ("renew_soon", .bool(date.map { Date().timeIntervalSince($0) > ClaudeAccountsState.tokenLife - ClaudeAccountsState.reminder } ?? false))])
        }
        return [(key: "tokens", value: .array(rows)), (key: "active", value: active.flatMap { $0 }.map(JSONValue.str) ?? .null),
                (key: "chooser", value: ((try? accounts.setting("chooser")) ?? nil).map(JSONValue.str) ?? .null)]
    }
    /// Saves a token under a name once one small data-free turn has shown it works. A token whose account is at its limit is kept:
    /// that is what several accounts are for.
    private func saveToken(name: String, credential: String) async throws {
        guard !configuring, active.isEmpty, preparing.isEmpty else { throw Refused.busy }
        let credential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty, credential.utf8.count <= 16_384,
              !credential.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let account = try state.account() else { throw Refused.invalidRequest }
        configuring = true; defer { configuring = false }
        let id = UUID()
        let session = try state.session(connection: id, generation: UUID(), hash: "setup")
        var driver: Driver?
        do {
            let check = try await makeDriver(account.program, .token(credential), id, session.native, Self.setupPolicy + "\nCURRENT_CHECK=FIRST", nil, nil, { [state] pid in try state.spawned(session, pid: pid) })
            driver = check
            do {
                let answer = try await check.run(Self.setupQuestion, false)
                guard answer?.trimmingCharacters(in: .whitespacesAndNewlines) == "FIRST" else { throw ClaudeSetupFailure.firstReply }
            } catch ClaudeReadOnlyTurn.Failure.usageLimit {}
            guard check.exited() else { throw Refused.unavailable }
            try state.exited(session, keep: false); try state.forget(connection: id); try removeHome(id)
        } catch {
            driver?.stop()
            if driver?.exited() != false { try? state.exited(session, keep: false) }
            try? removeHome(id)
            throw ClaudeSetupFailure.classify(error, stage: .firstReply)
        }
        if name == ClaudeAccountsState.mainName { try secrets.replace(credential) } else { try secrets.replaceNamed(name, credential) }
        try accounts.saved(name)
    }
    private func removeToken(_ name: String) throws {
        guard active.isEmpty, preparing.isEmpty else { throw Refused.busy }
        // The last one goes with Disconnect, which also closes the binders' connections.
        guard try allTokenNames().contains(where: { $0 != name }) else { throw Refused.invalidRequest }
        if name == ClaudeAccountsState.mainName { try secrets.replace(nil) } else { try secrets.replaceNamed(name, nil) }
        try accounts.removed(name)
    }

    /// How many processes this binder's earlier turns left running; nil while a turn runs or with no session.
    private func background(_ id: UUID) throws -> Int? {
        guard active[id] == nil, !preparing.contains(id), let session = try state.current(connection: id), session.worker == nil else { return nil }
        return countRunning(session.native)
    }

    private func fence(_ id: UUID) async throws {
        guard !preparing.contains(id) else { throw Refused.busy }
        if let current = active[id] {
            current.signal.stop(); current.driver?.stop(); await current.task.value
            guard current.driver?.exited() != false, active[id] == nil else { throw Refused.unavailable }
        }
        try state.forget(connection: id)
        try removeHome(id)
        longConversations.remove(id)
    }
    /// Directory names are generated by Sprava, never from a binder/model path.
    private func removeHome(_ id: UUID) throws {
        let home = support.appendingPathComponent("brains/read-homes/" + id.uuidString)
        guard FileManager.default.fileExists(atPath: home.path) else { return }
        // A routed session without tools ran in its folder here, and the CLI kept its record in the person's Claude
        // Code folder under a name made of that folder's path (`Router.records`). It goes with the folder: only a
        // record whose name holds this connection's folder whole, which nothing of the person's does. A path so
        // long that the CLI cut the name before that leaves the record where it is.
        let router = ClaudeReadLaunch.Router(program: URL(fileURLWithPath: "/usr/bin/false"), home: personHome, path: "/usr/bin")
        let own = "-brains-read-homes-\(id.uuidString)-"
        for session in (try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [] where UUID(uuidString: session.lastPathComponent) != nil {
            // The CLI names the record by the folder's path as the kernel gives it, which Foundation may spell otherwise
            // (`/private/var` against `/var`).
            let real = realpath(session.path, nil); defer { free(real) }
            for folder in Set([session] + (real.map { [URL(fileURLWithPath: String(cString: $0))] } ?? [])) where ClaudeReadLaunch.Router.recordName(of: folder).start.contains(own) {
                for record in router.records(of: folder) where record.lastPathComponent.contains(own) { try? FileManager.default.removeItem(at: record) }
            }
        }
        try FileManager.default.removeItem(at: home)
    }
    private func stopAll() async throws { for id in Array(active.keys) { try await fence(id) } }
    /// Stops the intake readings for one binder's connection, or every one, when its consent is withdrawn or it is
    /// removed or offloaded (decisions.md D40). One not yet started sees its signal and never runs; one running is
    /// stopped and waited for, and its reply is not used.
    private func stopReadings(_ scope: UUID?) async throws {
        let mine = Set(readings.filter { scope == nil || $0.value.scope == scope }.keys)
        for id in mine { readings[id]?.signal.stop() }
        // Stop is asked again while waiting: a turn only takes it once it has begun.
        for _ in 0..<500 {
            let running = mine.compactMap { readings[$0]?.driver }
            if running.isEmpty { return }
            running.forEach { $0.stop() }
            try? await Task.sleep(for: .milliseconds(10))
        }
        throw Refused.unavailable
    }

    private func recover() async throws {
        guard !recovered else { return }
        // No awaits until all recorded workers are fenced. A reused pid is never signalled.
        for session in try state.allSessions() {
            if let pid = session.worker, let started = session.started,
               let actual = ProcessCheck.startTime(pid: pid), abs(actual.timeIntervalSince1970 - started) < 0.001 {
                killpg(pid, SIGKILL)
                for _ in 0..<100 where kill(pid, 0) == 0 { usleep(10_000) }
                guard kill(pid, 0) != 0, errno == ESRCH else { throw Refused.unavailable }
            }
            // A turn that was running when the runtime stopped is over, and so is what its commands ran. What earlier
            // turns left running carries on, as it would have had the runtime stayed up (plan section 8 row 11).
            if session.worker != nil || session.hash == "intake" { guard endRunning(session.native) else { throw Refused.unavailable } }
            try receipts.recoverInterrupted(conversationID: session.connection)
            for record in try receipts.history(conversationID: session.connection) where record.phase == .accepted {
                _ = try receipts.finish(conversationID: session.connection, requestID: record.requestID, phase: .interrupted)
            }
            if session.worker != nil { try state.exited(session, keep: false) }
            // An intake reading's home holds the document's transcript: it never outlives the runtime that made it.
            if session.hash == "intake" { try state.exited(session, keep: false); try removeHome(session.connection) }
        }
        recovered = true
    }

    private func scopeJSON(_ scope: ClaudeReadConnections.Connection) -> JSONObject {
        .init([(key: "enabled", value: .bool(true)), (key: "binder_id", value: .str(scope.id.uuidString)),
               (key: "documents", value: .bool(scope.documents)), (key: "intake", value: .bool(scope.intake)),
               (key: "files", value: .bool((try? connections.allowsFileChanges(scope)) == true))])
    }
    private func recordJSON(_ r: ConversationTurnStore.Record) -> JSONValue {
        var fields: [(String, JSONValue)] = [("binder_id", .str(r.conversationID.uuidString)), ("request_id", .str(r.requestID.uuidString)),
              ("turn_id", .str(r.turnID.uuidString)), ("text", .str(r.text)), ("phase", .str(r.phase.rawValue)), ("reply", r.reply.map(JSONValue.str) ?? .null)]
        if r.phase == .failed, let reason = failureReasons[r.requestID] { fields.append(("reason", .str(reason))) }
        if longConversations.contains(r.conversationID) { fields.append(("conversation_long", .bool(true))) }
        if r.phase == .failed, let account = failureAccounts[r.requestID] { fields.append(("account", .str(account))) }
        if r.phase == .failed, let engine = failureEngines[r.requestID] { fields.append(("engine", .str(engine))) }
        let history = TurnHistory(support: support, binder: r.conversationID)
        let entry = try? history.entry(forTurn: r.turnID), todos = try? history.todoChanges(forTurn: r.turnID), notes = try? history.notesChange(forTurn: r.turnID)
        let documents = try? history.documentChanges(forTurn: r.turnID), rules = try? history.rulesChange(forTurn: r.turnID)
        let sites = try? turnSites.line(turn: r.turnID)
        let coverage = try? turnSites.coverageLine(turn: r.turnID)
        if entry != nil || todos != nil || notes != nil || documents != nil || rules != nil {
            let summary = [entry?.summary, documents?.summary, todos?.summary, notes == nil ? nil : "Updated the notes", rules?.summary, sites, coverage].compactMap { $0 }.joined(separator: ". ")
            fields.append(("changes", .obj([("summary", .str(summary)),
                                            ("undone", .bool(entry?.undone ?? true && todos?.undone ?? true && notes?.undone ?? true && documents?.undone ?? true && rules?.undone ?? true)),
                                            ("undoable", .bool(todos != nil || notes != nil || rules != nil || documents?.undoable == true || entry?.unrecorded == false))])))
        } else if sites != nil || coverage != nil {
            fields.append(("changes", .obj([("summary", .str([sites, coverage].compactMap { $0 }.joined(separator: ". "))), ("undone", .bool(false)), ("undoable", .bool(false))])))
        }
        // Beside the changes, never inside them: allowing a site is no part of what Undo reverses.
        if sites != nil, let refused = refusedSitesJSON(turn: r.turnID) { fields.append(("refused_sites", refused)) }
        return .obj(fields)
    }
    static let setupQuestion = "Read CURRENT_CHECK in the app's current policy and return only its exact value."
    static let setupPolicy = "Sprava connection check only. No binder data or tools. On every turn the newest CURRENT_CHECK overrides any earlier value."

    private func currentFolder(_ scope: ClaudeReadConnections.Connection) throws -> URL {
        let folder = try connections.currentFolder(scope)
        guard try available(folder) else { throw Refused.notConnected }; return folder
    }

    func beginLifecycle(folder: URL) async throws -> UUID {
        try await recover()
        guard !configuring, preparing.isEmpty else { throw Refused.busy }
        configuring = true
        do {
            if let id = try connections.savedID(for: folder) {
                try await fence(id)
                try await stopReadings(id)
                if let scope = try connections.activeConnections().first(where: { $0.id == id }) { try connections.disable(scope) }
                // Its copies of the binder's files must not outlive a binder being removed or offloaded.
                try TurnHistory(support: support, binder: id).forget()
            }
            let ticket = UUID(); lifecycleTicket = ticket; return ticket
        } catch { configuring = false; throw error }
    }
    func finishLifecycle(_ ticket: UUID) {
        guard lifecycleTicket == ticket else { return }; lifecycleTicket = nil; configuring = false
    }

    /// Also fences a removal/offload queued through other installation controls before another
    /// request can use it. This reads only local availability metadata, never credentials or content.
    public func reconcileAvailability() async {
        guard !configuring, preparing.isEmpty else { return }
        do {
            try await recover()
            for scope in try connections.activeConnections() {
                if (try? currentFolder(scope)) == nil {
                    configuring = true
                    do { try await fence(scope.id); try await stopReadings(scope.id); try connections.disable(scope) }
                    catch { configuring = false; return }
                    configuring = false
                }
            }
        } catch { return }
    }
}
