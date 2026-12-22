import BinderFormat
import Combine
import Foundation
import Services
import SpravaKit

/// One binder's conversation on its page (conversation.md §3): the person's lines, the binder's replies as they
/// stream, the changes each turn made with their Undo, and Stop. It talks only to `ChatCommands`, so the page works
/// against a stand-in until the binder's own back office answers (§15 PR 6). The model keeps one thread per binder
/// while the person moves between binders: a reply keeps streaming into its own binder's thread, and leaving a page
/// never stops a turn (only Stop does). Nothing here logs or notifies; the text is for this page only.
@MainActor
final class BinderChat: ObservableObject {
    struct Entry: Identifiable, Equatable {
        enum Speaker: Equatable { case person, binder }
        enum State: Equatable {
            /// From the binder's saved history: shown, never acted on (binder-v0 §7.2.1).
            case earlier
            case sending
            case sent
            /// Not accepted; Retry sends it again under the same request id, so it is never a second turn.
            case notSent(String)
            case replying
            case replied
            case stopped
            /// The stream ended without the turn saying it finished: never shown as a complete reply.
            case incomplete
            case failed(String)
        }
        let id: UUID
        let speaker: Speaker
        var isNotSent: Bool { if case .notSent = state { true } else { false } }
        var text: String
        var state: State
        /// What the binder is doing now, shown while it replies.
        var activity: String?
        var preview: String?
        /// A site new to the binder that the reply waits on the person to allow or refuse.
        var siteQuestion: ChatSiteQuestion?
        var changes: [ChatBinderChange] = []
        /// Sites this turn was refused that the person can allow for the binder now.
        var refusedSites: [ChatRefusedSite] = []
        /// A person's line: the request id a retry repeats. A reply: the request id of the line it answers.
        var requestID: UUID?
        /// Why this reply did not finish, and what the person can do about it.
        var problem: ReplyProblem?
        /// The reply reached its size limit; nothing more is added to it.
        var cutShort = false
        /// More changes came than the page keeps; the rest are in the binder's history.
        var changesCut = false
    }

    /// A message written while a reply was running: it goes when that reply has finished (conversation.md §3.1).
    struct Queued: Identifiable, Equatable {
        let id: UUID
        let text: String
    }

    /// One binder's conversation as the page keeps it.
    struct Thread {
        var draft = ""
        var focusRequest: UUID?
        var queued: [Queued] = []
        /// The person asked for a queued message now: it goes when the reply being stopped has ended, however it ends.
        var sendAfterStop = false
        var entries: [Entry] = []
        var turn: UUID?
        var stopping = false
        var message: String?
        var historyNote: String?
        var undone: Set<String> = []
        var history = HistoryState.unread
        var historyRevision = UUID()
        /// The request whose line the page put back in the composer, until the person types.
        var restored: UUID?
    }

    enum HistoryNote: Equatable {
        case latestOnly, message(String)

        var text: String {
            switch self {
            case .latestOnly: "Showing the latest saved messages."
            case .message(let text): text
            }
        }
    }

    enum HistoryState { case unread, reading, read }

    /// A reply longer than this is cut on screen, so a runaway stream cannot exhaust the app's memory.
    nonisolated static let maximumReplyBytes = ChatCommands.maximumLineBytes
    /// The months of saved history shown when a binder opens, newest last.
    nonisolated static let historyMonths = 2
    /// The changes one reply keeps on the page, and the bytes of each summary and reference, so a runaway stream
    /// cannot fill the app's memory with them.
    static let maximumChanges = 200
    static let maximumChangeBytes = 1024

    /// Threads by the binder's opaque identity, so a renamed or moved binder keeps its thread and a binder that
    /// replaced another at the same place does not inherit it.
    @Published private var threads: [String: Thread] = [:]
    /// The binder shown; published, so moving to a binder already read redraws the page.
    @Published private(set) var folder: URL?
    private let commands: ChatCommands?
    private let binderID: (URL) -> String?
    private let binderReady: (URL) -> Bool
    private let undoChange: ((ChatUndoReference, URL) async throws -> Void)?
    private let readHistory: @Sendable (URL) async -> (entries: [Entry], note: HistoryNote?)
    /// Called after a turn changed the binder, so the page reads it again.
    var changed: (URL) -> Void = { _ in }
    /// Asks the binder again about an accepted turn, from its durable record.
    var reattach: ((_ binderID: String, _ requestID: UUID, _ turnID: UUID, _ folder: URL) -> ChatTurn)?

    /// `binderID` gives the binder owner's opaque identity, never a path or a name; without one the binder cannot
    /// hold a conversation yet.
    init(commands: ChatCommands?, binderID: @escaping (URL) -> String?, ready: @escaping (URL) -> Bool = { _ in true },
         undo: ((ChatUndoReference, URL) async throws -> Void)? = nil,
         readHistory: @escaping @Sendable (URL) async -> (entries: [Entry], note: HistoryNote?) = BinderChat.history) {
        self.commands = commands
        self.binderID = binderID
        self.binderReady = ready
        self.undoChange = undo
        self.readHistory = readHistory
    }

    // MARK: - What the page shows

    private func key(_ folder: URL) -> String { binderID(folder).map { "binder:" + $0 } ?? "folder:" + folder.path }
    private var shownKey: String? { folder.map(key) }
    private var shown: Thread { shownKey.flatMap { threads[$0] } ?? Thread() }
    var entries: [Entry] { shown.entries }
    var message: String? { shown.message }
    var historyNote: String? { shown.historyNote }
    var draftState: DraftState {
        DraftState(hasChanges: threads.values.contains { thread in
            !thread.draft.isEmpty || !thread.queued.isEmpty || thread.entries.contains { $0.speaker == .person && $0.isNotSent }
        }, saving: threads.values.contains { $0.entries.contains { $0.state == .sending } })
    }
    var isReplying: Bool { shown.turn != nil }
    var isStopping: Bool { shown.stopping }
    var isAvailable: Bool { commands != nil && folder.flatMap(binderID) != nil && folder.map(binderReady) == true }
    var draft: String {
        get { shown.draft }
        set {
            guard let shownKey else { return }
            threads[shownKey, default: Thread()].draft = newValue
            threads[shownKey]?.restored = nil   // typed by the person: no longer the line put back
            // Once the box is empty, the line asking to send or clear it first has nothing left to say (#570).
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, threads[shownKey]?.message == Self.boxHoldsText {
                threads[shownKey]?.message = nil
            }
        }
    }
    var focusRequest: UUID? { shown.focusRequest }

    /// Only edit the composer. A running turn and its queue are untouched.
    func insertDiscussion(_ prompt: String) {
        guard let shownKey else { return }
        draft = draft.isEmpty ? prompt : draft + "\n\n" + prompt
        threads[shownKey]?.focusRequest = UUID()
    }

    func focused(_ request: UUID) {
        guard let shownKey, focusRequest == request else { return }
        threads[shownKey]?.focusRequest = nil
    }

    /// Names files in the message being written for `folder`'s binder: one quoted path on a line, as a terminal
    /// session puts a dragged file's path in its prompt (plan section 8 row 17). The person sees them in the box and
    /// can take any out; the binder's agent reads the files it is told of. Quoted, so a path stays whole when the
    /// person's words end up beside it.
    func mention(_ paths: [String], in folder: URL) {
        let key = key(folder.standardizedFileURL)
        let lines = paths.filter { !$0.isEmpty && !$0.contains(where: \.isNewline) }.map { "\"" + $0 + "\"" }
        guard !lines.isEmpty else { return }
        let draft = threads[key]?.draft ?? ""
        threads[key, default: Thread()].draft = draft + (draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n") + lines.joined(separator: "\n") + "\n"
        threads[key]?.restored = nil   // no longer only the line put back
    }
    var canSend: Bool { isAvailable && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// The messages waiting for the running reply to finish, first to go first.
    var queued: [Queued] { shown.queued }
    /// True while Send queues the message instead of sending it: a reply is running, or a line is on its way.
    var queuesNext: Bool { isReplying || shown.entries.contains { $0.state == .sending } }
    func isUndone(_ change: ChatBinderChange) -> Bool { change.undo.map { shown.undone.contains($0.batchID) } ?? false }

    /// Shows `folder`'s conversation, reading its saved history the first time.
    func show(_ folder: URL, refreshing: Bool = false) async {
        let folder = folder.standardizedFileURL
        // The binder left keeps its draft and any running reply; its saved history is read again on return, so
        // visiting many binders never holds all their histories at once.
        if let left = shownKey, left != key(folder) {
            threads[left]?.entries.removeAll { $0.state == .earlier }
            threads[left]?.historyNote = nil
            threads[left]?.historyRevision = UUID()
            threads[left]?.history = .unread
        }
        self.folder = folder
        let key = key(folder)
        if threads[key] == nil { threads[key] = Thread() }
        guard threads[key]?.history == .unread || (refreshing && threads[key]?.history == .read) else { return }
        threads[key]?.history = .reading
        let revision = threads[key]?.historyRevision
        // With a capped history, previously accepted rows outside the window predate it.
        // A local send accepted while this read is in flight can instead be newer.
        let acceptedBeforeRead = Set((threads[key]?.entries ?? []).filter {
            $0.state != .sending && !$0.isNotSent && $0.state != .replying && $0.state != .earlier
        }.map(\.id))
        let (earlier, note) = await readHistory(folder)
        // A page left while its history was read installs nothing; the next visit reads it again.
        guard shownKey == key, threads[key]?.historyRevision == revision else { return }
        guard !Task.isCancelled else { threads[key]?.history = .unread; return }
        if !earlier.isEmpty || note == nil {
            // Receipts supply the order across clients. Keep local state (including Undo and progress)
            // on matching rows, and retain lines that have yet to reach the saved history.
            let live = (threads[key]?.entries ?? []).filter { $0.state != .earlier }
            let byID = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let savedIDs = Set(earlier.map(\.id))
            let missing = live.filter { !savedIDs.contains($0.id) }
            let olderIDs = note == .latestOnly ? acceptedBeforeRead.subtracting(savedIDs) : []
            threads[key]?.entries = missing.filter { olderIDs.contains($0.id) }
                + earlier.map { byID[$0.id] ?? $0 }
                + missing.filter { !olderIDs.contains($0.id) }
        }
        threads[key]?.historyNote = note?.text
        threads[key]?.history = .read
    }

    /// Called after the runtime's clear barrier; the composer stays until the person sends it.
    func forgetHistory(_ folder: URL) {
        let key = key(folder.standardizedFileURL)
        threads[key]?.entries.removeAll()
        threads[key]?.restored = nil
        giveBackQueued(in: key, because: nil)
        threads[key]?.historyRevision = UUID()
        threads[key]?.history = .unread
        threads[key]?.turn = nil
    }

    /// Reattach to an accepted turn from durable history; never send the person's line again.
    func needsResume(requestID: UUID, in folder: URL) -> Bool {
        guard let thread = threads[key(folder.standardizedFileURL)], thread.turn == nil,
              !thread.entries.contains(where: { $0.state == .sending }) else { return false }
        return thread.entries.contains { $0.speaker == .person && $0.requestID == requestID }
    }

    func resume(_ turn: ChatTurn, in folder: URL) {
        let folder = folder.standardizedFileURL
        guard binderID(folder) == turn.binderID, needsResume(requestID: turn.requestID, in: folder) else { return }
        let key = key(folder)
        let reply = Entry(id: turn.turnID, speaker: .binder, text: "", state: .replying, requestID: turn.requestID)
        if let index = threads[key]?.entries.firstIndex(where: { $0.id == reply.id }) {
            threads[key]?.entries[index] = reply
        } else if let prompt = threads[key]?.entries.firstIndex(where: { $0.id == turn.requestID }) {
            threads[key]?.entries.insert(reply, at: prompt + 1)
        } else { return }
        threads[key]?.turn = turn.turnID
        threads[key]?.stopping = false
        Task { await self.follow(turn, reply: reply.id, key: key, folder: folder) }
    }

    // MARK: - Sending

    /// Sends the draft of the binder shown. The draft leaves the composer at once and comes back if the line is not
    /// accepted while the composer is still empty, so nothing the person typed is lost. While a reply is running the
    /// draft is queued instead, as a terminal session does with a line typed while it works.
    func send() async {
        guard let folder, canSend, let commands, let binder = binderID(folder) else { return }
        let key = key(folder)
        guard !queuesNext else {
            threads[key]?.queued.append(Queued(id: UUID(), text: draft))
            threads[key]?.draft = ""
            threads[key]?.restored = nil
            threads[key]?.message = nil
            return
        }
        // Sending again a line that was not accepted is its Retry: the same request id, never a second turn.
        if let failed = shown.entries.last(where: { $0.speaker == .person && $0.isNotSent }),
           failed.requestID != nil, shown.restored == failed.requestID {
            threads[key]?.draft = ""
            await retry(failed)
            return
        }
        let line = draft
        // Time-ordered, as binder-v0 §6.2 asks of the message id an op records.
        let requestID = UUID(uuidString: UUIDv7.make()) ?? UUID()
        let entry = Entry(id: requestID, speaker: .person, text: line, state: .sending, requestID: requestID)
        threads[key]?.draft = ""
        threads[key]?.message = nil
        threads[key]?.entries.append(entry)
        await deliver(entry, binder: binder, key: key, folder: folder, through: commands)
    }

    /// Sends a line that was not accepted again, with its first request id.
    func retry(_ entry: Entry) async {
        guard let folder, let commands, let binder = binderID(folder), shown.turn == nil,
              case .notSent = entry.state, entry.speaker == .person else { return }
        let key = key(folder)
        update(entry.id, in: key) { $0.state = .sending }
        await deliver(entry, binder: binder, key: key, folder: folder, through: commands)
    }

    /// How often, and how long apart, a queued message is offered again to a binder that answers "busy": the reply
    /// before it is reported finished a moment before the binder is free for the next.
    static let busyTries = 8
    var busyPause = Duration.milliseconds(300)

    /// Whether the line was accepted. `tries` is how often a "busy" answer is asked again, under the same request id.
    @discardableResult
    private func deliver(_ entry: Entry, binder: String, key: String, folder: URL, through commands: ChatCommands,
                         tries: Int = 0) async -> Bool {
        guard let requestID = entry.requestID else { return false }
        do {
            var left = tries
            var accepted: ChatTurn?
            while accepted == nil {
                do {
                    accepted = try await commands.send(ChatSendRequest(binderID: binder, requestID: requestID, text: entry.text))
                } catch where left > 0 && Self.isBusy(error) {
                    left -= 1
                    try? await Task.sleep(for: busyPause)
                }
            }
            guard let turn = accepted else { return false }
            update(entry.id, in: key) { $0.state = .sent }
            // A line put back in the composer when it was not accepted leaves it once it is, unless typed over since.
            if threads[key]?.restored == entry.requestID {
                threads[key]?.draft = ""
                threads[key]?.restored = nil
            }
            let reply = Entry(id: turn.turnID, speaker: .binder, text: "", state: .replying, requestID: requestID)
            threads[key]?.entries.append(reply)
            threads[key]?.turn = turn.turnID
            Task { await self.follow(turn, reply: reply.id, key: key, folder: folder) }
            return true
        } catch {
            update(entry.id, in: key) { $0.state = .notSent(Self.words(error)) }
            if threads[key]?.queued.isEmpty == false {
                // The refused line keeps its Retry in the conversation; what waited behind it goes back to the box,
                // so a binder that refuses is asked once and nothing waits for a reply that will not come.
                giveBackQueued(in: key, because: Self.queuedNotSent)
            } else if threads[key]?.draft.isEmpty == true {
                threads[key]?.draft = entry.text
                threads[key]?.restored = entry.requestID
            }
            return false
        }
    }

    static func isBusy(_ error: Error) -> Bool { error as? ChatCommandFailure == .busy }

    // MARK: - Queued messages

    static let queuedCameBack = "The reply did not finish, so your queued messages are back in the box below."
    static let queuedNotSent = "A queued message was not sent, so the ones after it are back in the box below."

    /// Sends the first queued message once nothing is running.
    private func sendNextQueued(in key: String, folder: URL) async {
        guard let thread = threads[key], thread.turn == nil, let next = thread.queued.first,
              !thread.entries.contains(where: { $0.state == .sending }) else { return }
        guard let commands, let binder = binderID(folder) else { giveBackQueued(in: key, because: Self.queuedNotSent); return }
        threads[key]?.queued.removeFirst()
        // Time-ordered at the moment it goes, so it follows the ids of the reply before it.
        let requestID = UUID(uuidString: UUIDv7.make()) ?? UUID()
        let entry = Entry(id: requestID, speaker: .person, text: next.text, state: .sending, requestID: requestID)
        threads[key]?.entries.append(entry)
        await deliver(entry, binder: binder, key: key, folder: folder, through: commands, tries: Self.busyTries)
    }

    /// Puts every queued message back in the composer, in order and ahead of what is being typed: nothing goes by
    /// itself after a reply that stopped or failed, and nothing the person wrote is dropped.
    private func giveBackQueued(in key: String, because why: String?) {
        guard let lines = threads[key]?.queued, !lines.isEmpty else { return }
        let draft = threads[key]?.draft ?? ""
        threads[key]?.queued = []
        threads[key]?.draft = (lines.map(\.text) + (draft.isEmpty ? [] : [draft])).joined(separator: "\n\n")
        threads[key]?.restored = nil
        if let why { threads[key]?.message = why }
    }

    /// Stops the running reply and sends this queued message as soon as the reply has ended.
    func sendNow(_ line: Queued) async {
        guard let folder, let shownKey, let index = shown.queued.firstIndex(of: line) else { return }
        threads[shownKey]?.queued.remove(at: index)
        threads[shownKey]?.queued.insert(line, at: 0)
        guard shown.turn != nil else { await sendNextQueued(in: shownKey, folder: folder); return }
        threads[shownKey]?.sendAfterStop = true
        guard !shown.stopping else { return }   // Stop was already asked for: the line goes when the reply ends
        await stop()
        // A Stop that was refused leaves the reply running, and the line waits for it as before.
        if threads[shownKey]?.turn != nil, threads[shownKey]?.stopping != true { threads[shownKey]?.sendAfterStop = false }
    }

    /// Takes a queued message back into the composer to change it. Never over text already there.
    func edit(_ line: Queued) {
        guard let shownKey, shown.queued.contains(line) else { return }
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            threads[shownKey]?.message = Self.boxHoldsText
            return
        }
        threads[shownKey]?.queued.removeAll { $0.id == line.id }
        threads[shownKey]?.draft = line.text
        threads[shownKey]?.restored = nil
        threads[shownKey]?.message = nil
    }

    func remove(_ line: Queued) {
        guard let shownKey else { return }
        threads[shownKey]?.queued.removeAll { $0.id == line.id }
    }

    /// Reads a turn's events into its reply until the turn says it finished or failed.
    private func follow(_ turn: ChatTurn, reply: UUID, key: String, folder: URL) async {
        var ended = false, replied = false
        for await event in turn.events {
            switch event {
            case .textDelta(let piece):
                update(reply, in: key) { entry in
                    guard !entry.cutShort else { return }
                    let room = Self.maximumReplyBytes - entry.text.utf8.count
                    if piece.utf8.count <= room {
                        entry.text += piece
                    } else {
                        // Only what fits is copied, cut at a character's edge, so one huge piece cannot pass the limit.
                        entry.text += Self.prefix(of: piece, bytes: room) + "\n[The rest of this reply is not shown.]"
                        entry.cutShort = true
                    }
                }
            case .preview(let text):
                update(reply, in: key) { $0.preview = text }
            case .activity(let doing):
                update(reply, in: key) { $0.activity = Self.prefix(of: doing, bytes: Self.maximumChangeBytes) }
            case .siteQuestion(let question):
                update(reply, in: key) { $0.siteQuestion = question }
            case .binderChanged(let change):
                update(reply, in: key) { entry in
                    guard entry.changes.count < Self.maximumChanges else { entry.changesCut = true; return }
                    entry.changes.append(Self.bounded(change))
                }
                changed(folder)
            case .refusedSites(let sites):
                update(reply, in: key) { $0.refusedSites = Self.bounded(sites) }
            case .finished(let how):
                update(reply, in: key) { $0.state = how == .replied ? .replied : .stopped }
                ended = true; replied = how == .replied
            case .failed(let failure):
                update(reply, in: key) { $0.state = .failed(Self.words(failure)); $0.problem = ReplyProblem(failure) }
                ended = true
            }
            if ended { break }
        }
        if !ended { update(reply, in: key) { $0.state = .incomplete; $0.problem = .lostTouch } }
        update(reply, in: key) { $0.activity = nil; $0.siteQuestion = nil; $0.preview = nil }
        if threads[key]?.turn == turn.turnID {
            threads[key]?.turn = nil
            threads[key]?.stopping = false
            let asked = threads[key]?.sendAfterStop == true
            threads[key]?.sendAfterStop = false
            if replied || asked {
                await sendNextQueued(in: key, folder: folder)
            } else {
                giveBackQueued(in: key, because: Self.queuedCameBack)
            }
        }
    }

    /// What this reply's Notice offers now. A later reply means the conversation has moved on, and nothing is offered. A
    /// later line alone leaves the ways out of the trouble: a line refused as busy must not remove Restart or Check Reply,
    /// which are what clears it. Words are found by request id, never by position.
    func actions(for entry: Entry) -> [ReplyProblem.Action] {
        let entries = shown.entries
        guard let problem = entry.problem, shown.turn == nil, let index = entries.firstIndex(where: { $0.id == entry.id }),
              !entries[(index + 1)...].contains(where: { $0.speaker == .binder }) else { return [] }
        return problem.actions.filter { action in
            switch action {
            case .editAndSend: index == entries.count - 1 && line(answeredBy: entry) != nil
            case .checkReply: reattach != nil && line(answeredBy: entry) != nil
            case .openAssistant, .restart: true
            }
        }
    }

    private func line(answeredBy reply: Entry) -> Entry? {
        guard let requestID = reply.requestID else { return nil }
        return shown.entries.first { $0.speaker == .person && $0.requestID == requestID }
    }

    /// What Edit and Send says when the box already holds text.
    static let boxHoldsText = "The box below already holds text. Send or clear it first."

    /// Puts the person's words back in the composer, to change or send as a new turn. Never over text already there.
    func putBack(_ entry: Entry) {
        guard let shownKey, actions(for: entry).contains(.editAndSend), let line = line(answeredBy: entry) else { return }
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            threads[shownKey]?.message = Self.boxHoldsText
            return
        }
        threads[shownKey]?.draft = line.text
        // These words are not a line waiting to be retried, which is what `restored` says of the box's contents.
        threads[shownKey]?.restored = nil
        threads[shownKey]?.message = nil
    }

    /// Asks the binder how a reply Sprava lost touch with ended; never sends the line again.
    func checkReply(_ entry: Entry) {
        guard let folder, actions(for: entry).contains(.checkReply), let requestID = entry.requestID, let binder = binderID(folder),
              let turn = reattach?(binder, requestID, entry.id, folder) else { return }
        resume(turn, in: folder)
    }

    /// The person's tap on the question a reply waits on. The question goes at once; the next poll shows any that follows.
    func answer(_ question: ChatSiteQuestion, _ answer: ChatSiteAnswer, in entry: Entry) async {
        guard let folder, let commands, let binder = binderID(folder), let turn = shown.turn else { return }
        let key = key(folder)
        update(entry.id, in: key) { if $0.siteQuestion == question { $0.siteQuestion = nil } }
        do {
            try await commands.answerSite(binderID: binder, turnID: turn, question: question.id, answer: answer)
        } catch {
            // Shown again, so the person can answer before it times out: polling repeats only a question that changed.
            update(entry.id, in: key) { if $0.siteQuestion == nil, $0.state == .replying { $0.siteQuestion = question } }
            threads[key]?.message = "Could not pass on your answer: \(Self.words(error))"
        }
    }

    /// The most refused sites one reply offers, and what a host may be; the rest are in the turn's line.
    nonisolated static let maximumRefusedSites = 20
    nonisolated static func bounded(_ sites: [ChatRefusedSite]) -> [ChatRefusedSite] {
        Array(sites.filter { (1...253).contains($0.host.utf8.count) }.prefix(maximumRefusedSites))
    }

    /// The person's tap on Allow for a site a turn was refused: the binder keeps it, and every reply on the page stops
    /// offering it. A site allowed for Claude's reading is still offered where a command asked for it.
    func allow(_ site: ChatRefusedSite) async {
        guard let folder, let commands, let binder = binderID(folder) else { return }
        let key = key(folder)
        do {
            guard try await commands.allowSite(binderID: binder, site: site) else {
                threads[key]?.message = "\(site.host) was not added: this binder's list of sites is full. Remove one in the binder's Claude settings."
                return
            }
            for index in threads[key]?.entries.indices ?? 0..<0 {
                threads[key]?.entries[index].refusedSites.removeAll { $0.host == site.host && (site.byCommand || !$0.byCommand) }
            }
            threads[key]?.message = "\(site.host) is allowed for this binder. Ask again and Claude can \(site.byCommand ? "use" : "read") it."
        } catch {
            threads[key]?.message = "Could not allow \(site.host): \(Self.words(error))"
        }
    }

    /// Asks the binder to stop the turn running on the page shown. Changes already made keep their Undo.
    func stop() async {
        guard let folder, let commands, let binder = binderID(folder), let turn = shown.turn, !shown.stopping else { return }
        let key = key(folder)
        threads[key]?.stopping = true
        do {
            try await commands.interrupt(binderID: binder, turnID: turn)
        } catch {
            threads[key]?.stopping = false
            threads[key]?.message = "Could not stop the reply: \(Self.words(error))"
        }
    }

    /// Undoes the changes one reply made, through the binder's owner.
    func undo(_ change: ChatBinderChange) async {
        guard let folder, let reference = change.undo, let undoChange, !isUndone(change) else { return }
        let key = key(folder)
        do {
            try await undoChange(reference, folder)
            threads[key]?.undone.insert(reference.batchID)
            changed(folder)
        } catch {
            threads[key]?.message = "\(error)"
        }
    }

    private func update(_ id: UUID, in key: String, _ change: (inout Entry) -> Void) {
        guard let index = threads[key]?.entries.firstIndex(where: { $0.id == id }) else { return }
        change(&threads[key]!.entries[index])
    }

    /// A change as the page keeps it: its summary cut to its limit, its ids to the reply's, and no Undo for a
    /// reference too long to be a real one.
    static func bounded(_ change: ChatBinderChange) -> ChatBinderChange {
        ChatBinderChange(operationIDs: Array(change.operationIDs.prefix(64)).filter { $0.utf8.count <= maximumChangeBytes },
                         summary: prefix(of: change.summary, bytes: maximumChangeBytes),
                         undo: change.undo.flatMap { $0.batchID.utf8.count <= maximumChangeBytes ? $0 : nil })
    }

    /// The longest start of `text` within `bytes` UTF-8 bytes, cut between characters.
    static func prefix(of text: String, bytes: Int) -> String {
        var used = 0, end = text.startIndex
        for character in text {
            let size = character.utf8.count
            guard used + size <= bytes else { break }
            used += size
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    static func words(_ error: Error) -> String {
        switch error as? ChatCommandFailure {
        // The runtime's own fixed line, such as why Codex cannot start.
        case .refused(let line)?: line
        case .invalidRequest?: "This line cannot be sent as it is."
        case .busy?: "The binder is still busy with another reply. Try again in a moment."
        case .unavailable?, nil: "Sprava's background part did not answer. Try again in a moment."
        case .cancelled?: "Sending was cancelled."
        case .turnFailed(let reason, let account, let engine)?: words(turnFailure: reason, account: account, engine: engine)
        }
    }

    /// The same for a turn that ran on Codex, where the line for Claude would name the wrong thing. Nil for the rest.
    static func codexWords(turnFailure reason: String?) -> String? {
        switch reason {
        case "authentication": "Codex rejected the sign-in of the account aiq picked. Run `aiq doctor` in a terminal, or sign that account in again."
        case "usage_limit": "The Codex account aiq picked has reached a usage limit. Try again after it resets."
        case "no_quota": "None of your Codex accounts has quota left right now. Try again after one resets."
        case "router_refused": "aiq could not start Codex. Run `aiq doctor` in a terminal to see why."
        case "codex_needs_files": "Codex works only in a binder it may change files in, and this turn could not record the binder's files first. Try again."
        default: nil
        }
    }

    /// Why Claude's turn did not finish. A code the runtime sends and this build does not know gets the general line.
    static func words(turnFailure reason: String?, account: String? = nil, engine: String? = nil) -> String {
        if engine == "codex", let words = codexWords(turnFailure: reason) { return words }
        if engine == "claude", reason == "authentication" {
            return "Claude rejected the sign-in of the account aiq selected. Refresh the account in aiq and try again."
        }
        if engine == "agy" {
            switch reason {
            case "authentication": return "Antigravity rejected the sign-in. Refresh the account in aiq and try again."
            case "usage_limit": return "Antigravity reached a usage limit before it could finish this turn."
            case "codex_needs_files": return "Antigravity needs a record of the binder’s files before it can start. Try again."
            default: break
            }
        }
        let named = account.map { "“\($0)”" }
        return switch reason {
        case "busy": "Sprava is still busy with another reply. Try again in a moment."
        case "start_failed": "The assistant could not be started. Try again in a moment."
        case "exit_unconfirmed": "Sprava could not confirm that the assistant stopped, so new messages in this binder wait. Restarting Sprava's background part may clear this."
        case "protocol": "The assistant answered in a way Sprava did not expect, so this reply was stopped. Try again, and if it keeps happening, look at the Assistant page."
        case "authentication": named.map { "Claude rejected the token for \($0). Save a new one in Assistant." } ?? "Claude rejected the sign-in. Check the connection in Assistant."
        case "usage_limit": "\(named.map { "The Claude account \($0)" } ?? "This Claude account") has reached a usage limit. Add another account in Assistant, or try again after it resets."
        case "no_quota": "None of your Claude accounts has quota left right now. Try again after one resets."
        case "router_refused": "aiq could not start Claude. Run `aiq doctor` in a terminal to see why, or look at the Assistant page."
        case "token_missing": named.map { "Sprava has no token for \($0). Add one in Assistant." } ?? "Sprava has no token for that Claude account. Add one in Assistant."
        case "engine": "This request could not be finished, which can mean a service problem or a file too large for it. Try again, or ask for less at once."
        case "ended_early": "The reply stopped before it finished. Try again."
        case "output_limit": "The reply was too long to keep. Ask for less at once."
        case "deadline": "This request ran out of time. Ask for less at once."
        case "replacement_required": "This conversation needs a fresh start. Send your message again."
        case "setup": "Claude's setup needs a look. Check the connection in Assistant."
        case "too_large": "This binder and its recent conversation are too much to send in one turn."
        case "binder_unavailable": "The binder could not be reached: it may be offloaded or off the shelf."
        default: "This request could not be finished. It was not retried."
        }
    }

    // MARK: - Saved history

    /// The last months of the binder's saved conversation, display-only (binder-v0 §7.2.1), read off the main actor.
    nonisolated static func history(_ folder: URL) async -> (entries: [Entry], note: HistoryNote?) {
        let read = Task.detached(priority: .userInitiated) { () -> (entries: [Entry], note: HistoryNote?) in
            guard case .months(let months) = ConversationHistory.months(in: folder) else {
                return ([], .message("Earlier messages could not be read; they were left as they are."))
            }
            var entries: [Entry] = [], damaged = false
            for month in months.suffix(historyMonths) {
                guard !Task.isCancelled else { return ([], nil) }
                guard case .month(let read) = ConversationHistory.read(month: month, in: folder) else { damaged = true; continue }
                damaged = damaged || !read.damage.isEmpty
                entries += read.messages.map { message in
                    Entry(id: UUID(), speaker: message.speaker == .person ? .person : .binder, text: message.text, state: .earlier)
                }
            }
            return (entries, damaged ? .message("Some earlier messages could not be read; they were left as they are.") : nil)
        }
        // Leaving the page cancels the read between months, so abandoned pages do not pile up reads.
        return await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
    }
}
