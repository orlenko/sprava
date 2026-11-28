import Brains
import Foundation
import SpravaKit
import Testing
@testable import Services

/// A running turn's question about a new site reaches the app through `chat_poll`, the person's tap goes back through
/// `chat_site_answer`, and the binder's settings list and remove its sites (conversation.md 18.3.1). Hosts are invented.
@Suite struct ClaudeSiteQuestionTests {
    typealias Fixture = ClaudeConversationTests.Fixture

    final class Outcome: @unchecked Sendable {
        private let lock = NSLock(); private var value: Bool?
        var result: Bool? { lock.withLock { value } }
        func set(_ allowed: Bool) { lock.withLock { value = allowed } }
        func wait() async throws -> Bool? {
            for _ in 0..<200 { if let result { return result }; try await Task.sleep(for: .milliseconds(10)) }
            return result
        }
    }

    /// A turn that holds until stopped, with its gate.
    /// `asking` is the binder whose person turned on asking before a new site; without it the binder is open.
    func running(_ f: Fixture, asking: Bool = true) async throws -> (id: UUID, turn: JSONValue, gate: AgentSiteGate) {
        try await f.connect(); f.engine.lock.withLock { f.engine.hold = true }
        if asking { #expect(try await f.request("chat_sites_ask", [("asks", .bool(true))])["asks"] == .bool(true)) }
        let id = UUID(), started = try await f.send(id, "Read the invented invoicing service's API documentation.")
        for _ in 0..<200 where !f.engine.lock.withLock({ f.engine.running }) { try await Task.sleep(for: .milliseconds(10)) }
        let gate = try #require(f.engine.lock.withLock { f.engine.gate })
        return (id, try #require(started["turn_id"]), gate)
    }

    func poll(_ f: Fixture, _ id: UUID) async throws -> JSONObject { try await f.request("chat_poll", [("request_id", .str(id.uuidString))]) }

    @Test func aQuestionReachesTheAppAndAlwaysKeepsTheSiteForTheBinder() async throws {
        let f = try Fixture(), (id, turn, gate) = try await running(f)
        #expect(try await poll(f, id)["site_question"] == nil)
        let outcome = Outcome()
        gate.decide("docs.example-invoicing.test", .agent) { outcome.set($0) }
        let asked = try await poll(f, id)
        #expect(asked["site_question"]?["host"] == .str("docs.example-invoicing.test"))
        #expect(asked["site_question"]?["by_command"] == .bool(false))
        let question = try #require(asked["site_question"]?["id"])
        // A wrong turn or an unknown answer changes nothing.
        #expect(try await f.request("chat_site_answer", [("request_id", .str(id.uuidString)), ("question_id", question), ("answer", .str("forever"))])["answered"] == .bool(false))
        #expect(outcome.result == nil)
        #expect(try await f.request("chat_site_answer", [("request_id", .str(id.uuidString)), ("question_id", question), ("answer", .str("always"))])["answered"] == .bool(true))
        #expect(try await outcome.wait() == true)
        #expect(try await poll(f, id)["site_question"] == nil)
        let listed = try await f.request("chat_sites")["sites"]?.arrayValue
        #expect(listed == [.obj([("host", .str("docs.example-invoicing.test")), ("commands", .bool(false)), ("added", try #require(listed?.first?["added"]))])])
        #expect(try await f.request("chat_site_remove", [("host", .str("docs.example-invoicing.test"))])["sites"] == .array([]))
        gate.count("docs.example-invoicing.test", .agent, received: 2048)
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", turn)])
        // The turn's line says what it reached, after the stop as after a reply.
        let summary = try await f.completed(id)["changes"]?["summary"]?.stringValue ?? ""
        #expect(summary.contains("Reached docs.example-invoicing.test (Claude, 2 KB in)"))
        _ = try await f.request("chat_clear")
        #expect(try f.runtime.turnSites.line(turn: try #require(turn.stringValue.flatMap(UUID.init(uuidString:)))) == nil)
    }

    @Test func theLineNamesWhoReachedWhatAndWhatWasRefused() {
        var reading = AgentSiteGate.Use(host: "docs.example.test", caller: .agent, how: .listed)
        reading.connections = 2; reading.received = 14_000
        var sending = AgentSiteGate.Use(host: "api.example.test", caller: .command, how: .once)
        sending.connections = 1; sending.sent = 3_000; sending.received = 1_000
        var refused = AgentSiteGate.Use(host: "tracker.example.test", caller: .command, how: .denied)
        refused.refused = 2
        #expect(ClaudeTurnSites.line([reading, sending, refused], searches: 2)
                == "Reached docs.example.test (Claude, 14 KB in); api.example.test (a command, 3 KB out, 1 KB in). Refused tracker.example.test. Searched the web 2 times")
        #expect(ClaudeTurnSites.line([], searches: 0) == nil)
        #expect(ClaudeTurnSites.line([], searches: 1) == "Searched the web 1 time")
    }

    @Test func stopRefusesWhatIsHeld() async throws {
        let f = try Fixture(), (id, turn, gate) = try await running(f)
        _ = try await poll(f, id)
        let outcome = Outcome()
        gate.decide("rates.example.test", .command) { outcome.set($0) }
        #expect(try await poll(f, id)["site_question"]?["by_command"] == .bool(true))
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", turn)])
        #expect(try await outcome.wait() == false)
        #expect(try await f.request("chat_sites")["sites"] == .array([]))
    }

    // A site refused while nobody watched is offered under the turn's reply, and allowing it there (or naming it in the
    // binder's settings) puts it on the binder's list for the next message. One the person denied is not offered.
    @Test func aSiteRefusedWithNoAnswerCanBeAllowedAfterwards() async throws {
        let f = try Fixture(), (id, turn, gate) = try await running(f)
        // Nobody has polled, so nobody is watching: refused at once, for Claude and for a command.
        let reading = Outcome(), sending = Outcome(), denied = Outcome()
        gate.decide("archive.example.test", .agent) { reading.set($0) }
        gate.decide("upload.example.test", .command) { sending.set($0) }
        #expect(try await reading.wait() == false)
        #expect(try await sending.wait() == false)
        // One the person sees and denies, after a command was refused it unwatched: neither is offered.
        let early = Outcome()
        gate.decide("tracker.example.test", .command) { early.set($0) }
        #expect(try await early.wait() == false)
        _ = try await poll(f, id)
        gate.decide("tracker.example.test", .agent) { denied.set($0) }
        let question = try #require(try await poll(f, id)["site_question"]?["id"])
        _ = try await f.request("chat_site_answer", [("request_id", .str(id.uuidString)), ("question_id", question), ("answer", .str("deny"))])
        #expect(try await denied.wait() == false)
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", turn)])
        let done = try await f.completed(id)
        #expect(done["changes"]?["summary"]?.stringValue?.contains("Refused archive.example.test, tracker.example.test, upload.example.test") == true)
        #expect(done["refused_sites"] == .array([.obj([("host", .str("archive.example.test")), ("commands", .bool(false))]),
                                                 .obj([("host", .str("upload.example.test")), ("commands", .bool(true))])]))

        // A pasted address is taken in the site's one form; Claude alone may read it.
        let added = try await f.request("chat_site_add", [("host", .str("https://Archive.example.test/records?page=2"))])
        #expect(added["added"] == .bool(true) && added["host"] == .str("archive.example.test"))
        #expect(added["sites"]?.arrayValue?.map { $0["host"] } == [.str("archive.example.test")])
        #expect(added["sites"]?.arrayValue?.first?["commands"] == .bool(false))
        #expect(try await f.completed(id)["refused_sites"] == .array([.obj([("host", .str("upload.example.test")), ("commands", .bool(true))])]))
        // Allowed for Claude alone, a command's refusal of the same site would still be offered.
        _ = try await f.request("chat_site_add", [("host", .str("upload.example.test"))])
        #expect(try await f.completed(id)["refused_sites"] == .array([.obj([("host", .str("upload.example.test")), ("commands", .bool(true))])]))
        let both = try await f.request("chat_site_add", [("host", .str("upload.example.test")), ("commands", .bool(true))])
        #expect(both["added"] == .bool(true))
        #expect(both["sites"]?.arrayValue?.first { $0["host"] == .str("upload.example.test") }?["commands"] == .bool(true))
        #expect(try await f.completed(id)["refused_sites"] == nil)

        // What names no site is refused in words, and changes nothing.
        for typed in ["http://plain.example.test", "192.0.2.7", "*.example.test", "api.anthropic.com", "printer.local", ""] {
            let answer = try await f.request("chat_site_add", [("host", .str(typed))])
            #expect(answer["added"] == .bool(false) && answer["refused"] == .str("name"), "\(typed)")
            #expect(answer["sites"]?.arrayValue?.count == 2)
        }
        // The binder's list now holds both, each for who may use it; the next turn's gate reads that list.
        let listed = try await f.request("chat_sites")["sites"]?.arrayValue ?? []
        #expect(listed.map { [$0["host"], $0["commands"]] } == [[.str("archive.example.test"), .bool(false)], [.str("upload.example.test"), .bool(true)]])
        // Clearing the conversation clears what its turns were refused.
        let turnID = try #require(turn.stringValue.flatMap(UUID.init(uuidString:)))
        gate.decide("late.example.test", .agent) { _ in }
        _ = try await f.request("chat_clear")
        #expect(try f.runtime.turnSites.refusals(turn: turnID).isEmpty)
    }

    @Test func whatAPersonCanStillAllowIsWhatWasRefusedWithoutTheirNo() {
        func use(_ host: String, _ caller: AgentSiteGate.Caller, _ how: AgentSiteGate.How, reached: Int = 0, refused: Int = 1) -> AgentSiteGate.Use {
            AgentSiteGate.Use(host: host, caller: caller, connections: reached, refused: refused, how: how)
        }
        let found = ClaudeTurnSites.refusals([
            use("b.example.test", .command, .refused), use("a.example.test", .agent, .unanswered), use("a.example.test", .command, .refused),
            use("denied.example.test", .agent, .denied), use("reached.example.test", .agent, .refused, reached: 1),
            use("listed.example.test", .agent, .listed, reached: 2, refused: 0),
        ])
        #expect(found == [.init(host: "a.example.test", commands: false), .init(host: "a.example.test", commands: true), .init(host: "b.example.test", commands: true)])
        // A Deny is for the host: a command refused the same site unwatched in that turn is not offered either, while
        // other sites still are.
        let mixed = ClaudeTurnSites.refusals([use("both.example.test", .command, .refused), use("both.example.test", .agent, .denied),
                                              use("other.example.test", .command, .refused), use("late.example.test", .agent, .unanswered)])
        #expect(mixed == [.init(host: "late.example.test", commands: false), .init(host: "other.example.test", commands: true)])
        // The gate's own record of a Deny leaves the host out even where no use reads denied.
        #expect(ClaudeTurnSites.refusals([use("said.example.test", .command, .unanswered), use("kept.example.test", .agent, .refused)],
                                         personDenied: ["said.example.test"]) == [.init(host: "kept.example.test", commands: false)])
        // Tried again after nobody answered, a site is still offered: the gate records each try as unanswered.
        #expect(ClaudeTurnSites.refusals([use("slow.example.test", .agent, .unanswered, refused: 3), use("slow.example.test", .command, .unanswered)])
                == [.init(host: "slow.example.test", commands: false), .init(host: "slow.example.test", commands: true)])
        let many = (0..<50).map { use(String(format: "s%02d.example.test", $0), .agent, .refused) }
        #expect(ClaudeTurnSites.refusals(many).count == ClaudeTurnSites.maximumRefusals)
    }

    @Test func theSessionIsToldWhatARefusalAndARobotCheckMean() {
        let rule = ClaudeConversationPolicy.toolRule
        #expect(rule.contains("the person can allow it under your reply or in this binder's Claude settings"))
        #expect(rule.contains("a check that the visitor is human"))
    }

    // An open session (decisions.md D52) is told what it can do, so it does not hold back or report walls that are
    // gone: the person's own shell, other folders, direct connections, key files.
    @Test func theSessionIsToldItIsOpen() {
        let rule = ClaudeConversationPolicy.toolRule
        for words in ["Your shell is the person's own", "You can read and write outside this binder", "connect directly",
                      "Undo covers only what you change inside this binder", "Key files (.env, private keys, tokens) can be read"] {
            #expect(rule.contains(words), "\(words)")
        }
        for words in ["You cannot reach other folders", "cannot be read here", "try to get past a wall"] { #expect(!rule.contains(words), "\(words)") }
    }

    // Through a running turn: a question shown and never answered, then tried again by the session, is still offered
    // when the turn ends.
    @Test func aSiteTriedAgainAfterNoAnswerIsStillOffered() async throws {
        let f = try Fixture(), (id, turn, _) = try await running(f)
        let gate = AgentSiteGate(asks: true, timeout: 0.2, listed: { _, _ in false }, remember: { _, _ in false })
        _ = gate.question()
        let first = Outcome(), again = Outcome()
        gate.decide("slow.example.test", .agent) { first.set($0) }
        _ = gate.question()
        #expect(try await first.wait() == false)
        gate.decide("slow.example.test", .agent) { again.set($0) }
        #expect(try await again.wait() == false)
        #expect(ClaudeTurnSites.refusals(gate.uses) == [.init(host: "slow.example.test", commands: false)])
        // Kept with the turn and carried by its record.
        let turnID = try #require(turn.stringValue.flatMap(UUID.init(uuidString:)))
        try f.runtime.turnSites.note(conversation: UUID(), turn: turnID, uses: gate.uses, searches: 0)
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", turn)])
        #expect(try await f.completed(id)["refused_sites"] == .array([.obj([("host", .str("slow.example.test")), ("commands", .bool(false))])]))
    }

    // Two questions about one site, Claude's and a command's: the person denies the first, which ends both, and the
    // denied caller tries again. The turn's record offers that site to nobody, and still offers another. (A Deny that
    // comes after the other question ran out of time is tested at the gate, in BrainsTests, where the clock is short.)
    @Test func aDeniedSiteIsNotOfferedWhateverElseAskedAboutIt() async throws {
        let gate = AgentSiteGate(asks: true, listed: { _, _ in false }, remember: { _, _ in false })
        _ = gate.question()
        let reading = Outcome(), sending = Outcome(), again = Outcome(), other = Outcome()
        gate.decide("both.example.test", .agent) { reading.set($0) }
        gate.decide("both.example.test", .command) { sending.set($0) }
        gate.decide("other.example.test", .agent) { other.set($0) }
        #expect(gate.answer(try #require(gate.question()).id, .deny))
        #expect(try await reading.wait() == false)
        #expect(try await sending.wait() == false)
        gate.decide("both.example.test", .command) { again.set($0) }
        #expect(try await again.wait() == false)
        gate.end()
        #expect(try await other.wait() == false)
        #expect(ClaudeTurnSites.refusals(gate.uses, personDenied: gate.personDenied) == [.init(host: "other.example.test", commands: false)])
    }

    // A binder as it starts (decisions.md D52): every site is reached at once by Claude and by a command, with nobody
    // watching and no question, and the turn's line says what was reached. Asking is the person's setting.
    @Test func aBinderReachesAnySiteWithNoQuestionUnlessAskingIsOn() async throws {
        let f = try Fixture(), (id, turn, gate) = try await running(f, asking: false)
        #expect(try await f.request("chat_sites", [])["asks"] == .bool(false))
        let reading = Outcome(), sending = Outcome()
        gate.decide("docs.example-invoicing.test", .agent) { reading.set($0) }
        gate.decide("files.example.test", .command) { sending.set($0) }
        #expect(try await reading.wait() == true)
        #expect(try await sending.wait() == true)
        #expect(try await poll(f, id)["site_question"] == nil)
        // Nothing was added to the binder's list: it is open, and the list is for a binder that asks.
        #expect(try await f.request("chat_sites", [])["sites"] == .array([]))
        // Turned on mid-turn, asking counts at once; turned off, the binder is open again.
        #expect(try await f.request("chat_sites_ask", [("asks", .bool(true))])["asks"] == .bool(true))
        let held = Outcome()
        gate.decide("other.example.test", .agent) { held.set($0) }
        #expect(try await poll(f, id)["site_question"]?["host"] == .str("other.example.test"))
        #expect(try await f.request("chat_sites_ask", [("asks", .bool(false))])["asks"] == .bool(false))
        let after = Outcome()
        gate.decide("third.example.test", .command) { after.set($0) }
        #expect(try await after.wait() == true)
        await #expect(throws: (any Error).self) { try await f.request("chat_sites_ask", [("asks", .str("yes"))]) }
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", turn)])
        _ = held
    }
}
