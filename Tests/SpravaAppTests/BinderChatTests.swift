import BinderFormat
import Combine
import Foundation
import Services
@testable import SpravaApp
import SpravaKit
import Testing

/// The conversation on a binder's page, against a stand-in for the binder's back office (conversation.md §3,
/// §15 PR 6): lines are sent whole under one request id, replies stream into their own binder's thread, Stop asks
/// the binder to stop that turn, and nothing the person typed is lost when a line is not accepted. Invented binders.
@MainActor
@Suite struct BinderChatTests {
    /// A back office that hands each turn's events to the test.
    final class StandIn: @unchecked Sendable {
        private let lock = NSLock()
        private var _received: [ChatSendRequest] = []
        private var _stopped: [UUID] = []
        private var streams: [UUID: AsyncStream<ChatReplyEvent>.Continuation] = [:]
        var refuse: ChatCommandFailure?
        /// How many of the next sends are answered "busy", as a binder does just after a reply.
        var busyFor = 0

        var received: [ChatSendRequest] { lock.withLock { _received } }
        var stopped: [UUID] { lock.withLock { _stopped } }

        var commands: ChatCommands {
            ChatCommands(send: { request in try self.send(request) }, interrupt: { _, turn in self.interrupt(turn) })
        }

        func send(_ request: ChatSendRequest) throws -> ChatTurn {
            try lock.withLock {
                _received.append(request)
                if busyFor > 0 { busyFor -= 1; throw ChatCommandFailure.busy }
                if let refuse { throw refuse }
                let (stream, continuation) = AsyncStream<ChatReplyEvent>.makeStream()
                let turn = UUID()
                streams[turn] = continuation
                return ChatTurn(binderID: request.binderID, requestID: request.requestID, turnID: turn, events: stream)
            }
        }

        func interrupt(_ turn: UUID) {
            lock.withLock { _stopped.append(turn) }
            emit(.finished(.interrupted), to: turn, end: true)
        }

        func emit(_ event: ChatReplyEvent, to turn: UUID? = nil, end: Bool = false) {
            let continuation = lock.withLock { turn.flatMap { streams[$0] } ?? streams.values.first }
            continuation?.yield(event)
            if end { continuation?.finish() }
        }

        func end() { lock.withLock { streams.values.forEach { $0.finish() } } }
    }

    static let folder = URL(fileURLWithPath: "/invented/binders/acme-books")
    static let other = URL(fileURLWithPath: "/invented/binders/harbor-house")

    func chat(_ standIn: StandIn, ids: [URL: String] = [folder: "acme-binder", other: "harbor-binder"],
              history: [BinderChat.Entry] = [], note: BinderChat.HistoryNote? = nil) -> BinderChat {
        BinderChat(commands: standIn.commands, binderID: { ids[$0] }, readHistory: { _ in (history, note) })
    }

    func until(_ done: () -> Bool) async {
        for _ in 0..<2000 where !done() { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
        #expect(done())
    }

    @Test func aLineIsSentWholeAndItsReplyStreamsUntilFinished() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "  Keep these exact words.\n"
        #expect(chat.canSend)
        await chat.send()
        #expect(standIn.received.map(\.text) == ["  Keep these exact words.\n"])
        #expect(standIn.received.first?.binderID == "acme-binder")
        #expect(chat.draft.isEmpty && chat.isReplying && !chat.canSend)

        standIn.emit(.activity("Reading the invented lease"))
        standIn.emit(.textDelta("The invented lease "))
        standIn.emit(.textDelta("ends in March."))
        await until { chat.entries.last?.text == "The invented lease ends in March." }
        #expect(chat.entries.last?.activity == "Reading the invented lease")
        standIn.emit(.finished(.replied), end: true)
        await until { chat.entries.last?.state == .replied }
        #expect(chat.entries.map(\.speaker) == [.person, .binder])
        #expect(chat.entries.first?.state == .sent)
        #expect(chat.entries.last?.activity == nil)
        #expect(!chat.isReplying)
    }

    @Test func aStreamThatEndsWithoutFinishingIsNeverAReply() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "Summarize the invented letters"
        await chat.send()
        standIn.emit(.textDelta("Half an answer"))
        standIn.end()
        await until { chat.entries.last?.state == .incomplete }
        #expect(!chat.isReplying)
    }

    @Test func stopAsksForThatTurnAndChangesKeepTheirUndo() async {
        let standIn = StandIn()
        var undone: [String] = [], reloads = 0
        let chat = BinderChat(commands: standIn.commands, binderID: { _ in "acme-binder" },
                              undo: { reference, _ in undone.append(reference.batchID) }, readHistory: { _ in ([], nil) })
        chat.changed = { _ in reloads += 1 }
        await chat.show(Self.folder)
        chat.draft = "File the invented receipts"
        await chat.send()
        let change = ChatBinderChange(operationIDs: ["op-1"], summary: "Filed 2 invented receipts in receipts/",
                                      undo: ChatUndoReference(batchID: "batch-1"))
        standIn.emit(.binderChanged(change))
        await until { chat.entries.last?.changes == [change] }
        #expect(reloads == 1)

        await chat.stop()
        await until { chat.entries.last?.state == .stopped }
        #expect(standIn.stopped.count == 1)
        #expect(!chat.isReplying && !chat.isStopping)

        await chat.undo(change)
        #expect(undone == ["batch-1"] && chat.isUndone(change) && reloads == 2)
        await chat.undo(change)
        #expect(undone == ["batch-1"])
    }

    @Test func aLineNotAcceptedComesBackAndRetryRepeatsItsRequestID() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        standIn.refuse = .busy
        chat.draft = "Renew the invented permit"
        await chat.send()
        guard case .notSent? = chat.entries.last?.state else { Issue.record("not marked as not sent"); return }
        #expect(chat.draft == "Renew the invented permit")
        #expect(!chat.isReplying)

        standIn.refuse = nil
        await chat.retry(chat.entries[0])
        #expect(chat.draft.isEmpty)   // the line put back leaves the composer once it is accepted
        #expect(standIn.received.count == 2)
        #expect(standIn.received[0].requestID == standIn.received[1].requestID)
        #expect(standIn.received[1].text == "Renew the invented permit")
        #expect(chat.entries.count == 2 && chat.entries[0].state == .sent && chat.isReplying)
    }

    @Test func sendingALineThatWasNotAcceptedAgainIsItsRetry() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        standIn.refuse = .unavailable
        chat.draft = "Renew the invented permit"
        await chat.send()
        #expect(chat.draft == "Renew the invented permit")
        standIn.refuse = nil
        await chat.send()   // the person presses Send, not Retry
        #expect(standIn.received.count == 2 && standIn.received[0].requestID == standIn.received[1].requestID)
        #expect(chat.entries.filter { $0.speaker == .person }.count == 1)
        #expect(!chat.entries.contains { $0.isNotSent } && chat.draft.isEmpty)
    }

    @Test func aLineRetypedWhileSendingIsKept() async {
        let (release, released) = AsyncStream<Void>.makeStream()
        let commands = ChatCommands(send: { request in
            for await _ in release { break }
            return ChatTurn(binderID: request.binderID, requestID: request.requestID, turnID: UUID(),
                            events: AsyncStream { $0.yield(.finished(.replied)); $0.finish() })
        }, interrupt: { _, _ in })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        await chat.show(Self.folder)
        chat.draft = "Check the invented meter"
        let sending = Task { await chat.send() }
        await until { chat.entries.first?.state == .sending }
        chat.draft = "Check the invented meter"   // typed again on purpose while the first is being sent
        released.yield(())
        await sending.value
        await until { chat.entries.last?.state == .replied }
        #expect(chat.draft == "Check the invented meter")
    }

    @Test func savedHistoryOfABinderLeftIsReadAgainOnReturn() async {
        actor Reads { var count = 0; func add() { count += 1 } }
        let reads = Reads()
        let earlier = [BinderChat.Entry(id: UUID(), speaker: .person, text: "An earlier invented line", state: .earlier)]
        let chat = BinderChat(commands: StandIn().commands, binderID: { $0.lastPathComponent }, readHistory: { _ in
            await reads.add()
            return (earlier, nil)
        })
        await chat.show(Self.folder)
        chat.draft = "A draft kept while away"
        await chat.show(Self.other)
        await chat.show(Self.folder)
        #expect(chat.entries == earlier && chat.draft == "A draft kept while away")
        #expect(await reads.count == 3)
    }

    @Test(arguments: [false, true])
    func aWebPromptFollowsThePreviousLocalReplyInReceiptOrder(clipped: Bool) async {
        actor History {
            var rows: [BinderChat.Entry] = []
            func save(_ entries: [BinderChat.Entry]) { rows = entries }
        }
        let history = History(), standIn = StandIn()
        let chat = BinderChat(commands: standIn.commands, binderID: { $0.lastPathComponent },
                              readHistory: { _ in (await history.rows, clipped ? .latestOnly : nil) })
        await chat.show(Self.folder)
        chat.draft = "First question from the Mac"
        await chat.send()
        standIn.emit(.textDelta("First answer"))
        standIn.emit(.finished(.replied), end: true)
        await until { chat.entries.last?.state == .replied }
        let local = chat.entries
        let remote = BinderChat.Entry(id: UUID(), speaker: .person, text: "Next question from the web", state: .earlier)
        let savedLocal = local.map { entry in var saved = entry; saved.state = .earlier; return saved }
        await history.save((clipped ? [] : savedLocal) + [remote])
        await chat.show(Self.other)
        await chat.show(Self.folder)
        #expect(chat.entries == local + [remote])
    }

    @Test func aBinderLeftDuringAReplyKeepsTheReplyButNotItsSavedHistory() async {
        let standIn = StandIn()
        let earlier = [BinderChat.Entry(id: UUID(), speaker: .person, text: "An earlier invented line", state: .earlier)]
        let chat = BinderChat(commands: standIn.commands, binderID: { $0.lastPathComponent }, readHistory: { _ in (earlier, nil) })
        await chat.show(Self.folder)
        chat.draft = "A question while away"
        await chat.send()
        await chat.show(Self.other)
        standIn.emit(.textDelta("The answer"))
        standIn.emit(.finished(.replied), end: true)
        await chat.show(Self.folder)
        await until { chat.entries.last?.state == .replied }
        // Saved lines are read again on return, and the live turn is still there after them.
        #expect(chat.entries.map(\.state) == [.earlier, .sent, .replied])
        await chat.show(Self.other)
        await chat.show(Self.folder)
        #expect(chat.entries.filter { $0.state == .earlier }.count == 1)
    }

    @Test func aRunawayStreamOfChangesIsBounded() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "File everything"
        await chat.send()
        let long = String(repeating: "s", count: 10_000)
        standIn.emit(.activity(String(repeating: "r", count: 5_000_000)))
        await until { chat.entries.last?.activity != nil }
        #expect((chat.entries.last?.activity?.utf8.count ?? .max) <= BinderChat.maximumChangeBytes)
        for n in 0..<(BinderChat.maximumChanges + 50) {
            standIn.emit(.binderChanged(ChatBinderChange(operationIDs: ["op-\(n)"], summary: long, undo: ChatUndoReference(batchID: "batch-\(n)"))))
        }
        standIn.emit(.finished(.replied), end: true)
        await until { chat.entries.last?.state == .replied }
        let reply = chat.entries.last
        #expect(reply?.changes.count == BinderChat.maximumChanges && reply?.changesCut == true)
        #expect(reply?.changes.allSatisfy { $0.summary.utf8.count <= BinderChat.maximumChangeBytes } == true)
        #expect(BinderChat.bounded(ChatBinderChange(operationIDs: [], summary: "x", undo: ChatUndoReference(batchID: long))).undo == nil)
    }

    @Test func aHistoryReadForAPageLeftInstallsNothingAndIsReadAgain() async {
        actor Reads { var count = 0; func add() { count += 1 } }
        let reads = Reads()
        let earlier = [BinderChat.Entry(id: UUID(), speaker: .person, text: "An earlier invented line", state: .earlier)]
        let chat = BinderChat(commands: StandIn().commands, binderID: { _ in "acme-binder" }, readHistory: { _ in
            await reads.add()
            if await reads.count == 1 { try? await Task.sleep(for: .seconds(30)) }
            return (earlier, nil)
        })
        let first = Task { await chat.show(Self.folder) }
        await until { chat.folder != nil }
        first.cancel()
        await first.value
        #expect(chat.entries.isEmpty)
        await chat.show(Self.folder)
        #expect(chat.entries == earlier)
        #expect(await reads.count == 2)
    }

    @Test func eachBinderKeepsItsDraftAndAReplyStreamsIntoItsOwnThread() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "First invented question"
        await chat.send()
        await chat.show(Self.other)
        chat.draft = "A draft for the other binder"
        #expect(chat.entries.isEmpty && !chat.isReplying)
        standIn.emit(.textDelta("Answer for the first binder"))
        standIn.emit(.finished(.replied), end: true)
        await chat.show(Self.folder)
        await until { chat.entries.last?.state == .replied }
        #expect(chat.entries.last?.text == "Answer for the first binder")
        var redraws = 0
        let watching = chat.objectWillChange.sink { redraws += 1 }
        await chat.show(Self.other)
        #expect(redraws > 0)   // moving to a binder already read redraws the page
        watching.cancel()
        #expect(chat.draft == "A draft for the other binder" && chat.entries.isEmpty)
        #expect(standIn.stopped.isEmpty)   // leaving a page is not Stop
    }

    @Test func aMovedBinderKeepsItsThreadAndAReplacementStartsFresh() async {
        let standIn = StandIn()
        var ids: [URL: String] = [Self.folder: "acme-binder"]
        let chat = BinderChat(commands: standIn.commands, binderID: { ids[$0] }, readHistory: { _ in ([], nil) })
        await chat.show(Self.folder)
        chat.draft = "A draft typed before the move"
        // The same binder under a new folder: its draft comes along.
        let moved = URL(fileURLWithPath: "/invented/binders/acme-books-2026")
        ids = [moved: "acme-binder"]
        await chat.show(moved)
        #expect(chat.draft == "A draft typed before the move")
        // Another binder now at the first place: nothing of the first one's thread.
        ids[Self.folder] = "another-binder"
        await chat.show(Self.folder)
        #expect(chat.draft.isEmpty && chat.entries.isEmpty)
    }

    @Test func oneHugePieceOfAReplyIsCutToTheLimit() async {
        let standIn = StandIn(), chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "Read me everything"
        await chat.send()
        standIn.emit(.textDelta("é" + String(repeating: "x", count: BinderChat.maximumReplyBytes + 10)))
        standIn.emit(.textDelta("more after the cut"))
        standIn.emit(.finished(.replied), end: true)
        await until { chat.entries.last?.state == .replied }
        let text = chat.entries.last?.text ?? ""
        #expect(text.hasSuffix("[The rest of this reply is not shown.]"))
        #expect(!text.contains("more after the cut"))
        #expect(text.utf8.count <= BinderChat.maximumReplyBytes + 64)
        #expect(BinderChat.prefix(of: "aé", bytes: 2) == "a")
    }

    @Test func blankLinesAndBindersWithoutAnIdentityAreNotSent() async {
        let standIn = StandIn(), chat = chat(standIn, ids: [:])
        await chat.show(Self.folder)
        #expect(!chat.isAvailable)
        chat.draft = "An invented question"
        await chat.send()
        #expect(standIn.received.isEmpty && chat.entries.isEmpty)

        let available = self.chat(standIn)
        await available.show(Self.folder)
        available.draft = " \n "
        #expect(!available.canSend)
        await available.send()
        #expect(standIn.received.isEmpty)
    }

    @Test func savedHistoryIsShownAboveAndItsDamageNamed() async {
        let earlier = [BinderChat.Entry(id: UUID(), speaker: .person, text: "An earlier invented line", state: .earlier)]
        let chat = chat(StandIn(), history: earlier, note: .message("Some earlier messages could not be read; they were left as they are."))
        await chat.show(Self.folder)
        #expect(chat.entries == earlier)
        #expect(chat.historyNote?.hasPrefix("Some earlier messages") == true)
    }

    @Test func historyIsReadFromTheBindersFilesDisplayOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-chat-\(UUID().uuidString)")
        let dir = folder.appendingPathComponent(".sprava/conversation")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let line = try ConversationMessage(id: "0199e9e6-3c00-7000-8000-000000000001", turn: "0199e9e6-3c00-7000-8000-000000000002",
                                           at: "2026-10-16T12:00:00Z", speaker: .person, origin: .app, text: "An earlier invented line",
                                           device: "device-example", requestID: "0199e9e6-3c00-7000-8000-000000000003").lines()
        try (line.reduce(Data(), +) + Data("not a record\n".utf8)).write(to: dir.appendingPathComponent("2026-10.ndjson"))
        let (entries, note) = await BinderChat.history(folder)
        #expect(entries.map(\.text) == ["An earlier invented line"])
        #expect(entries.map(\.state) == [.earlier])
        #expect(note != nil)
    }

    /// A failed turn says what happened; only a binder that truly could not be reached says that.
    @Test func aFailedTurnSaysWhyAndDoesNotBlameTheBinder() {
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("deadline")).contains("ran out of time"))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("usage_limit")).contains("Add another account"))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("authentication", account: "invented-name")).contains("invented-name"))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("token_missing", account: "invented-name")).contains("no token for “invented-name”"))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("no_quota")).contains("has quota left"))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("binder_unavailable")).contains("could not be reached"))
        for failure in [ChatCommandFailure.turnFailed(nil), .turnFailed("engine"), .turnFailed("invented-code"), .unavailable] {
            #expect(!BinderChat.words(failure).contains("could not be reached"))
        }
        #expect(!BinderChat.words(ChatCommandFailure.turnFailed("invented-code")).contains("invented-code"))
        // A turn that ran on Codex is not blamed on a Claude account, and sends nobody to add one.
        for reason in ["usage_limit", "no_quota", "router_refused", "authentication", "codex_needs_files"] {
            let words = BinderChat.words(ChatCommandFailure.turnFailed(reason, engine: "codex"))
            #expect(words.contains("Codex") && !words.contains("Claude account") && !words.contains("Add another account"), "\(reason)")
        }
        // The rest read the same for either, and a Claude turn's lines are as they were.
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("deadline", engine: "codex")) == BinderChat.words(ChatCommandFailure.turnFailed("deadline")))
        #expect(BinderChat.words(ChatCommandFailure.turnFailed("usage_limit", engine: nil)).contains("Claude account"))
        // A message the runtime refused with a fixed line of its own is shown with that line.
        #expect(BinderChat.words(ChatCommandFailure.refused("Codex is started through aiq. An invented line.")) == "Codex is started through aiq. An invented line.")
        #expect(BinderChat.words(RuntimeClient.Failure(message: "an invented refusal")).contains("did not answer"))
    }
}
