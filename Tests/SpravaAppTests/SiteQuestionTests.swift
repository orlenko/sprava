import Foundation
import Services
@testable import SpravaApp
import SpravaKit
import Testing

/// A reply waiting on the person for a new site (conversation.md 18.3.1): the question shows on the reply, the tap goes
/// to the binder for that turn, and the binder's settings read its sites. Invented binders and hosts.
@MainActor
@Suite struct SiteQuestionTests {
    final class Answers: @unchecked Sendable {
        private let lock = NSLock(); private var values: [(String, UUID, UUID, ChatSiteAnswer)] = []
        var all: [(String, UUID, UUID, ChatSiteAnswer)] { lock.withLock { values } }
        func add(_ value: (String, UUID, UUID, ChatSiteAnswer)) { lock.withLock { values.append(value) } }
    }

    @Test func aQuestionShowsOnItsReplyAndTheTapGoesToThatTurn() async throws {
        let standIn = BinderChatTests.StandIn(), answers = Answers()
        let commands = ChatCommands(send: { try standIn.send($0) }, interrupt: { _, turn in standIn.interrupt(turn) },
                                    answerSite: { binder, turn, question, answer in answers.add((binder, turn, question, answer)) })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        let tests = BinderChatTests()
        await chat.show(BinderChatTests.folder)
        chat.draft = "Write a script for the invented invoicing service."
        await chat.send()
        let question = ChatSiteQuestion(id: UUID(), host: "api.example-invoicing.test", byCommand: true)
        standIn.emit(.siteQuestion(question))
        await tests.until { chat.entries.last?.siteQuestion == question }
        let reply = try #require(chat.entries.last)
        await chat.answer(question, .always, in: reply)
        #expect(chat.entries.last?.siteQuestion == nil)
        #expect(answers.all.count == 1)
        #expect(answers.all.first?.0 == "acme-binder" && answers.all.first?.2 == question.id && answers.all.first?.3 == .always)
        standIn.emit(.siteQuestion(question))
        standIn.emit(.finished(.replied), end: true)
        await tests.until { chat.entries.last?.state == .replied }
        #expect(chat.entries.last?.siteQuestion == nil)
    }

    @Test func aTapThatCouldNotBePassedOnLeavesTheQuestionToAnswerAgain() async throws {
        let standIn = BinderChatTests.StandIn()
        let commands = ChatCommands(send: { try standIn.send($0) }, interrupt: { _, turn in standIn.interrupt(turn) },
                                    answerSite: { _, _, _, _ in throw ChatCommandFailure.unavailable })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        await chat.show(BinderChatTests.folder)
        chat.draft = "Fetch the invented daily rate."
        await chat.send()
        let question = ChatSiteQuestion(id: UUID(), host: "rates.example.test", byCommand: false)
        standIn.emit(.siteQuestion(question))
        await BinderChatTests().until { chat.entries.last?.siteQuestion == question }
        await chat.answer(question, .once, in: try #require(chat.entries.last))
        #expect(chat.entries.last?.siteQuestion == question)
        #expect(chat.message != nil)
    }

    @Test func theWordsSayWhatACommandCouldDo() {
        let reading = SiteQuestionView.words(ChatSiteQuestion(id: UUID(), host: "docs.example.test", byCommand: false))
        let sending = SiteQuestionView.words(ChatSiteQuestion(id: UUID(), host: "api.example.test", byCommand: true))
        #expect(reading.title.contains("docs.example.test") && !reading.detail.contains("files"))
        #expect(sending.title.contains("api.example.test") && sending.detail.contains("files"))
    }

    @Test func pollingCarriesTheQuestionAndTheSitesListIsRead() throws {
        let id = UUID()
        let poll = JSONObject([(key: "site_question", value: .obj([("id", .str(id.uuidString)), ("host", .str("docs.example.test")), ("by_command", .bool(false))]))])
        #expect(ClaudeBinderConversation.siteQuestion(poll) == ChatSiteQuestion(id: id, host: "docs.example.test", byCommand: false))
        #expect(ClaudeBinderConversation.siteQuestion(JSONObject()) == nil)
        #expect(ClaudeBinderConversation.siteQuestion(JSONObject([(key: "site_question", value: .obj([("id", .str("x")), ("host", .str("a.test"))]))])) == nil)
        let listed = JSONObject([(key: "sites", value: .array([.obj([("host", .str("rates.example.test")), ("commands", .bool(true))]), .obj([("host", .str(""))])]))])
        #expect(BinderSites.sites(listed) == [BinderSites.Site(host: "rates.example.test", commands: true)])
    }

    final class Allowed: @unchecked Sendable {
        private let lock = NSLock(); private var values: [(String, ChatRefusedSite)] = []
        var all: [(String, ChatRefusedSite)] { lock.withLock { values } }
        func add(_ value: (String, ChatRefusedSite)) { lock.withLock { values.append(value) } }
    }

    // A site a turn was refused shows under its reply once the turn ends; one tap allows it for the binder, and no reply
    // on the page offers it again. Allowed for reading, it is still offered where a command asked.
    @Test func aRefusedSiteIsOfferedUnderTheReplyAndOneTapAllowsIt() async throws {
        let standIn = BinderChatTests.StandIn(), allowed = Allowed()
        let commands = ChatCommands(send: { try standIn.send($0) }, interrupt: { _, turn in standIn.interrupt(turn) },
                                    allowSite: { binder, site in allowed.add((binder, site)); return true })
        let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
        let tests = BinderChatTests()
        await chat.show(BinderChatTests.folder)
        chat.draft = "Look the invented family up in the invented archive."
        await chat.send()
        let reading = ChatRefusedSite(host: "archive.example.test", byCommand: false)
        let sending = ChatRefusedSite(host: "archive.example.test", byCommand: true)
        let other = ChatRefusedSite(host: "library.example.test", byCommand: false)
        standIn.emit(.refusedSites([reading, sending, other]))
        standIn.emit(.finished(.replied), end: true)
        await tests.until { chat.entries.last?.state == .replied }
        #expect(chat.entries.last?.refusedSites == [reading, sending, other])
        await chat.allow(reading)
        #expect(allowed.all.count == 1 && allowed.all.first?.0 == "acme-binder" && allowed.all.first?.1 == reading)
        #expect(chat.entries.last?.refusedSites == [sending, other])
        #expect(chat.message?.contains("archive.example.test is allowed for this binder") == true)
        await chat.allow(sending)
        #expect(chat.entries.last?.refusedSites == [other])
        // More than a reply keeps, or a host no name can be, is not shown.
        let many = (0..<40).map { ChatRefusedSite(host: "s\($0).example.test", byCommand: false) } + [ChatRefusedSite(host: "", byCommand: false)]
        #expect(BinderChat.bounded(many).count == BinderChat.maximumRefusedSites)
        #expect(BinderChat.bounded([ChatRefusedSite(host: String(repeating: "a", count: 254), byCommand: false)]).isEmpty)
    }

    @Test func anAllowThatDidNotGoThroughKeepsTheOfferAndSaysWhy() async throws {
        for full in [true, false] {
            let standIn = BinderChatTests.StandIn()
            let commands = ChatCommands(send: { try standIn.send($0) }, interrupt: { _, turn in standIn.interrupt(turn) },
                                        allowSite: { _, _ in if full { return false }; throw ChatCommandFailure.unavailable })
            let chat = BinderChat(commands: commands, binderID: { _ in "acme-binder" }, readHistory: { _ in ([], nil) })
            await chat.show(BinderChatTests.folder)
            chat.draft = "Fetch the invented daily rate."
            await chat.send()
            let site = ChatRefusedSite(host: "rates.example.test", byCommand: true)
            standIn.emit(.refusedSites([site]))
            standIn.emit(.finished(.replied), end: true)
            await BinderChatTests().until { chat.entries.last?.state == .replied }
            await chat.allow(site)
            #expect(chat.entries.last?.refusedSites == [site])
            #expect(chat.message?.contains(full ? "list of sites is full" : "Could not allow rates.example.test") == true)
        }
        // Without the command, nothing is asked of the binder.
        let bare = ChatCommands(send: { _ in throw ChatCommandFailure.unavailable }, interrupt: { _, _ in })
        await #expect(throws: ChatCommandFailure.invalidRequest) { _ = try await bare.allowSite(binderID: "acme-binder", site: .init(host: "rates.example.test", byCommand: false)) }
    }

    @Test func aTurnsRecordCarriesItsRefusedSitesAndTheWordsSayWhatAllowingDoes() {
        let record = JSONObject([(key: "refused_sites", value: .array([
            .obj([("host", .str("archive.example.test")), ("commands", .bool(false))]),
            .obj([("host", .str("upload.example.test")), ("commands", .bool(true))]), .obj([("host", .str(""))]), .str("x")]))])
        #expect(ClaudeBinderConversation.refusedSites(record) == [ChatRefusedSite(host: "archive.example.test", byCommand: false),
                                                                    ChatRefusedSite(host: "upload.example.test", byCommand: true)])
        #expect(ClaudeBinderConversation.refusedSites(JSONObject()) == nil)
        #expect(ClaudeBinderConversation.refusedSites(JSONObject([(key: "refused_sites", value: .array([]))])) == nil)
        let reading = RefusedSiteView.words(ChatRefusedSite(host: "archive.example.test", byCommand: false))
        let sending = RefusedSiteView.words(ChatRefusedSite(host: "upload.example.test", byCommand: true))
        #expect(reading.title.contains("archive.example.test") && !reading.detail.contains("files"))
        #expect(sending.title.contains("upload.example.test") && sending.detail.contains("files"))
        // The settings field's answers, in words.
        #expect(BinderSites.addProblem(JSONObject([(key: "added", value: .bool(true))])) == nil)
        #expect(BinderSites.addProblem(JSONObject()) == nil)
        #expect(BinderSites.addProblem(JSONObject([(key: "added", value: .bool(false)), (key: "refused", value: .str("name"))])) == BinderSites.notASite)
        #expect(BinderSites.addProblem(JSONObject([(key: "added", value: .bool(false)), (key: "refused", value: .str("full"))])) == BinderSites.listFull)
    }

    // The field stays editable while an add is on its way: what the person typed for the next site meanwhile is kept.
    @Test func anAddThatAnswersLateLeavesWhatWasTypedMeanwhile() {
        let after = BinderSitesList.afterAdd
        #expect(after("docs.example.test", true, ("docs.example.test", true), true) == ("", false))
        #expect(after("docs.example.test", false, ("docs.example.test", false), true) == ("", false))
        // The next site was typed, or its box ticked, while the first was being added.
        #expect(after("archive.example.test", true, ("docs.example.test", false), true) == ("archive.example.test", true))
        #expect(after("archive.example.test", false, ("docs.example.test", true), true) == ("archive.example.test", false))
        #expect(after("docs.example.test", true, ("docs.example.test", false), true) == ("", true))
        // Nothing was added: the person corrects what they typed.
        #expect(after("docs example", true, ("docs example", true), false) == ("docs example", true))
    }

    // A binder is open unless the runtime says its person turned on asking; the settings then say so in plain words.
    @Test func aBindersSettingsReadWhetherItAsksAndSayItIsOpenOtherwise() {
        #expect(BinderSites.asks(JSONObject([(key: "sites", value: .array([])), (key: "asks", value: .bool(true))])))
        #expect(!BinderSites.asks(JSONObject([(key: "sites", value: .array([])), (key: "asks", value: .bool(false))])))
        #expect(!BinderSites.asks(JSONObject([(key: "sites", value: .array([]))])))
        #expect(!BinderSites.asks(JSONObject([(key: "asks", value: .str("true"))])))
        #expect(BinderSitesList.openWords.contains("reach any site in this binder without asking"))
    }
}
