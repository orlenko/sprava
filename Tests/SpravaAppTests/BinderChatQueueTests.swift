import Foundation
import Services
@testable import SpravaApp
import Testing

/// Messages written while a reply runs (conversation.md §3.1): Send queues them, they go in order as each reply
/// finishes, and after a reply that stopped or failed they return to the composer instead of going by themselves.
/// Invented binders.
@MainActor
@Suite struct BinderChatQueueTests {
    typealias StandIn = BinderChatTests.StandIn
    static let folder = BinderChatTests.folder
    static let other = BinderChatTests.other

    func chat(_ standIn: StandIn) -> BinderChat {
        let chat = BinderChat(commands: standIn.commands, binderID: { [Self.folder: "acme-binder", Self.other: "harbor-binder"][$0] },
                              readHistory: { _ in ([], nil) })
        chat.busyPause = .milliseconds(2)
        return chat
    }

    func until(_ done: () -> Bool) async {
        for _ in 0..<2000 where !done() { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
        #expect(done())
    }

    /// A chat with one reply running, and that reply's turn.
    func replying(_ standIn: StandIn) async -> (BinderChat, UUID) {
        let chat = chat(standIn)
        await chat.show(Self.folder)
        chat.draft = "Find the invented lease"
        await chat.send()
        return (chat, chat.entries.last!.id)
    }

    @Test func aMessageWrittenDuringAReplyWaitsAndGoesWhenTheReplyFinishes() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        chat.draft = "  Then list its dates.\n"
        #expect(chat.canSend && chat.queuesNext)
        await chat.send()
        #expect(chat.queued.map(\.text) == ["  Then list its dates.\n"] && chat.draft.isEmpty)
        #expect(standIn.received.count == 1 && chat.draftState.hasChanges)

        standIn.emit(.finished(.replied), to: first, end: true)
        await until { standIn.received.count == 2 }
        #expect(standIn.received[1].text == "  Then list its dates.\n")
        await until { chat.isReplying && chat.queued.isEmpty }
        #expect(chat.entries.map(\.speaker) == [.person, .binder, .person, .binder])
        #expect(chat.entries[2].state == .sent && chat.message == nil)
    }

    @Test func queuedMessagesGoOneReplyAtATimeInTheOrderWritten() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        for line in ["Second invented question", "Third invented question"] { chat.draft = line; await chat.send() }
        #expect(chat.queued.count == 2)

        standIn.emit(.finished(.replied), to: first, end: true)
        await until { standIn.received.count == 2 && chat.isReplying }
        #expect(chat.queued.map(\.text) == ["Third invented question"])
        standIn.emit(.finished(.replied), to: chat.entries.last!.id, end: true)
        await until { standIn.received.count == 3 && chat.isReplying }
        #expect(standIn.received.map(\.text) == ["Find the invented lease", "Second invented question", "Third invented question"])
        #expect(Set(standIn.received.map(\.requestID)).count == 3 && chat.queued.isEmpty)
    }

    @Test func afterAStoppedOrFailedReplyQueuedMessagesReturnToTheBoxAndNothingGoes() async {
        for ending in [ChatReplyEvent.finished(.interrupted), .failed(.turnFailed("usage_limit")), nil] {
            let standIn = StandIn()
            let (chat, first) = await replying(standIn)
            for line in ["Second invented question", "Third invented question"] { chat.draft = line; await chat.send() }
            chat.draft = "Half a thought"
            if let ending { standIn.emit(ending, to: first, end: true) } else { standIn.end() }
            await until { !chat.isReplying }
            #expect(chat.queued.isEmpty && standIn.received.count == 1)
            #expect(chat.draft == "Second invented question\n\nThird invented question\n\nHalf a thought")
            #expect(chat.message == BinderChat.queuedCameBack)
        }
    }

    @Test func sendNowStopsTheReplyAndSendsThatMessageFirst() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        for line in ["Second invented question", "Third invented question"] { chat.draft = line; await chat.send() }
        await chat.sendNow(chat.queued[1])
        #expect(standIn.stopped == [first])
        await until { standIn.received.count == 2 && chat.isReplying }
        #expect(standIn.received[1].text == "Third invented question")
        #expect(chat.entries[1].state == .stopped && chat.queued.map(\.text) == ["Second invented question"])
        #expect(chat.message == nil && chat.draft.isEmpty)
    }

    @Test func aStopThatIsRefusedLeavesTheMessageWaitingForTheReply() async {
        struct Refused: Error {}
        let standIn = StandIn()
        let commands = ChatCommands(send: { try standIn.send($0) }, interrupt: { _, _ in throw Refused() })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        await chat.show(Self.folder)
        chat.draft = "Find the invented lease"; await chat.send()
        let first = chat.entries.last!.id
        chat.draft = "Second invented question"; await chat.send()
        await chat.sendNow(chat.queued[0])
        #expect(chat.isReplying && !chat.isStopping && chat.queued.count == 1)
        // The reply then fails by itself: the message was not asked to go after that.
        standIn.emit(.failed(.turnFailed("engine")), to: first, end: true)
        await until { !chat.isReplying }
        #expect(standIn.received.count == 1 && chat.draft == "Second invented question")
    }

    @Test func aQueuedMessageCanBeChangedOrRemovedBeforeItGoes() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        for line in ["Second invented question", "Third invented question"] { chat.draft = line; await chat.send() }
        chat.draft = "Typing something else"
        chat.edit(chat.queued[0])
        #expect(chat.message == BinderChat.boxHoldsText && chat.queued.count == 2 && chat.draft == "Typing something else")
        chat.draft = ""
        chat.edit(chat.queued[0])
        #expect(chat.draft == "Second invented question" && chat.queued.map(\.text) == ["Third invented question"])
        chat.remove(chat.queued[0])
        #expect(chat.queued.isEmpty)

        standIn.emit(.finished(.replied), to: first, end: true)
        await until { !chat.isReplying }
        #expect(standIn.received.count == 1 && chat.draft == "Second invented question")
    }

    @Test func aBinderStillBusyJustAfterItsReplyIsAskedAgainUnderTheSameRequest() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        chat.draft = "Second invented question"; await chat.send()
        standIn.busyFor = 3
        standIn.emit(.finished(.replied), to: first, end: true)
        await until { standIn.received.count == 5 && chat.isReplying }
        #expect(Set(standIn.received.dropFirst().map(\.requestID)).count == 1)
        #expect(chat.entries.filter { $0.speaker == .person }.map(\.state) == [.sent, .sent])
    }

    @Test func aQueuedMessageThatIsRefusedKeepsItsRetryAndTheRestReturnToTheBox() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        for line in ["Second invented question", "Third invented question"] { chat.draft = line; await chat.send() }
        standIn.refuse = .unavailable
        standIn.emit(.finished(.replied), to: first, end: true)
        await until { chat.entries.last?.isNotSent == true }
        #expect(standIn.received.count == 2 && chat.queued.isEmpty)
        #expect(chat.entries.last?.text == "Second invented question")
        #expect(chat.draft == "Third invented question" && chat.message == BinderChat.queuedNotSent)

        // Retry repeats the refused line's own request; what is in the box is not that line.
        standIn.refuse = nil
        await chat.retry(chat.entries.last!)
        #expect(standIn.received.count == 3 && standIn.received[1].requestID == standIn.received[2].requestID)
        #expect(chat.draft == "Third invented question")
    }

    @Test func aMessageWrittenWhileALineIsOnItsWayIsQueuedBehindIt() async {
        let (release, released) = AsyncStream<Void>.makeStream()
        let standIn = StandIn()
        let commands = ChatCommands(send: { request in
            for await _ in release { break }
            return try standIn.send(request)
        }, interrupt: { _, turn in standIn.interrupt(turn) })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        await chat.show(Self.folder)
        chat.draft = "Find the invented lease"
        let sending = Task { await chat.send() }
        await until { chat.entries.first?.state == .sending }
        chat.draft = "Second invented question"
        await chat.send()
        #expect(chat.queued.count == 1 && standIn.received.isEmpty)
        standIn.refuse = .unavailable
        released.yield(()); await sending.value
        // The line ahead was refused: nothing waits for a reply that will not come.
        #expect(chat.queued.isEmpty && chat.draft == "Second invented question" && chat.entries[0].isNotSent)
    }

    @Test func aQueueInABinderLeftGoesWhenItsReplyFinishes() async {
        let standIn = StandIn()
        let (chat, first) = await replying(standIn)
        chat.draft = "Second invented question"; await chat.send()
        await chat.show(Self.other)
        #expect(chat.queued.isEmpty && !chat.queuesNext)
        standIn.emit(.finished(.replied), to: first, end: true)
        await until { standIn.received.count == 2 }
        #expect(standIn.received[1].binderID == "acme-binder" && standIn.received[1].text == "Second invented question")
        await chat.show(Self.folder)
        #expect(chat.isReplying && chat.queued.isEmpty)
    }

    @Test func clearingTheConversationReturnsQueuedMessagesToTheBox() async {
        let standIn = StandIn()
        let (chat, _) = await replying(standIn)
        chat.draft = "Second invented question"; await chat.send()
        chat.forgetHistory(Self.folder)
        #expect(chat.queued.isEmpty && chat.draft == "Second invented question" && chat.message == nil)
    }
}
