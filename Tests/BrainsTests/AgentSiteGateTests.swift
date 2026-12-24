import Foundation
import Testing
@testable import Brains

/// A turn's questions about new sites, and the binder's list behind them (conversation.md 18.3.1). Hosts are invented.
@Suite struct AgentSiteGateTests {
    /// What a held connection was told, once it is told.
    final class Outcome: @unchecked Sendable {
        private let lock = NSLock(); private var value: Bool?
        var result: Bool? { lock.withLock { value } }
        func set(_ allowed: Bool) { lock.withLock { precondition(value == nil, "told twice"); value = allowed } }
        /// Returns as soon as the connection is told. The gate's timeout fires from a timer on the shared dispatch
        /// pool, and with the whole suite running at once that timer has arrived more than two seconds late (seen
        /// twice on 2026-11-29), so the wait is long: only a connection never told at all takes that long.
        func wait() -> Bool? {
            for _ in 0..<3000 { if let result { return result }; usleep(10_000) }
            return result
        }
    }

    final class Kept: @unchecked Sendable {
        private let lock = NSLock(); private var hosts: [String: Bool] = [:]
        var all: [String: Bool] { lock.withLock { hosts } }
        func add(_ host: String, _ caller: AgentEgressProxy.Caller) -> Bool { lock.withLock { hosts[host] = (hosts[host] ?? false) || caller == .command }; return true }
        func remove(_ host: String) { lock.withLock { hosts[host] = nil } }
        func has(_ host: String, _ caller: AgentEgressProxy.Caller) -> Bool { lock.withLock { hosts[host].map { $0 || caller == .agent } ?? false } }
    }

    static func gate(asks: Bool = true, timeout: TimeInterval = 120, kept: Kept = Kept()) -> AgentSiteGate {
        AgentSiteGate(asks: asks, timeout: timeout, listed: { kept.has($0, $1) }, remember: { kept.add($0, $1) })
    }

    func ask(_ gate: AgentSiteGate, _ host: String, _ caller: AgentEgressProxy.Caller = .agent) -> Outcome {
        let outcome = Outcome()
        gate.decide(host, caller) { outcome.set($0) }
        return outcome
    }

    @Test func aNewSiteWaitsForTheTapAndAlwaysKeepsIt() throws {
        let kept = Kept(), gate = Self.gate(kept: kept)
        _ = gate.question()
        let held = ask(gate, "docs.example-invoicing.test")
        let second = ask(gate, "docs.example-invoicing.test")
        #expect(held.result == nil && second.result == nil)
        let question = try #require(gate.question())
        #expect(question.host == "docs.example-invoicing.test" && question.caller == .agent)
        #expect(gate.answer(question.id, .always))
        #expect(held.wait() == true && second.wait() == true)
        #expect(kept.all == ["docs.example-invoicing.test": false])
        #expect(!gate.answer(question.id, .deny))
        #expect(gate.question() == nil)
        #expect(ask(gate, "docs.example-invoicing.test").wait() == true)
        #expect(gate.uses == [AgentSiteGate.Use(host: "docs.example-invoicing.test", caller: .agent, connections: 3, how: .listed)])
    }

    @Test func onceLastsTheTurnAndDenyIsNotAskedAgain() throws {
        let kept = Kept(), gate = Self.gate(kept: kept)
        _ = gate.question()
        let first = ask(gate, "rates.example.test")
        #expect(gate.answer(try #require(gate.question()).id, .once))
        #expect(first.wait() == true)
        #expect(ask(gate, "rates.example.test").wait() == true)
        #expect(kept.all.isEmpty)
        let denied = ask(gate, "tracker.example.test")
        #expect(gate.answer(try #require(gate.question()).id, .deny))
        #expect(denied.wait() == false)
        #expect(ask(gate, "tracker.example.test").wait() == false)
        #expect(gate.question() == nil)
    }

    @Test func claudesGrantToReadAsksAgainBeforeACommandSends() throws {
        let kept = Kept(), gate = Self.gate(kept: kept)
        _ = gate.question()
        let reading = ask(gate, "api.example-invoicing.test", .agent)
        let command = ask(gate, "api.example-invoicing.test", .command)
        let first = try #require(gate.question())
        #expect(first.caller == .agent)
        #expect(gate.answer(first.id, .always))
        #expect(reading.wait() == true)
        #expect(command.result == nil)
        let second = try #require(gate.question())
        #expect(second.host == "api.example-invoicing.test" && second.caller == .command)
        #expect(gate.answer(second.id, .always))
        #expect(command.wait() == true)
        #expect(kept.all == ["api.example-invoicing.test": true])
    }

    @Test func nobodyWatchingMeansNoQuestion() {
        #expect(ask(Self.gate(), "docs.example.test").wait() == false) // never polled
        #expect(ask(Self.gate(asks: false), "docs.example.test").wait() == false)
        let gate = Self.gate(asks: false)
        _ = gate.question()
        #expect(ask(gate, "docs.example.test").wait() == false)
        #expect(gate.uses.first?.how == .refused)
    }

    @Test func noAnswerInTimeIsANoAndThreeNoesEndTheAsking() throws {
        let gate = Self.gate(timeout: 0.2)
        _ = gate.question()
        let first = ask(gate, "a.example.test")
        _ = gate.question()
        #expect(first.wait() == false)
        #expect(gate.uses.first?.how == .unanswered)
        _ = gate.question()
        let second = ask(gate, "b.example.test"), queued = ask(gate, "c.example.test")
        #expect(gate.answer(try #require(gate.question()).id, .deny))
        #expect(second.wait() == false)
        // The third no ends asking: what waited behind it is refused, and nothing new is asked.
        #expect(gate.answer(try #require(gate.question()).id, .deny))
        #expect(queued.wait() == false)
        let fourth = ask(gate, "d.example.test")
        #expect(fourth.wait() == false)
        #expect(gate.question() == nil)
    }

    // A question nobody answered refuses the site for the rest of the turn, as a Deny does, but it stays on record as
    // unanswered however often the session tries again, for Claude and for a command: a silence is not the person's no.
    @Test func aSiteNobodyAnsweredAboutStaysUnansweredWhenTriedAgain() throws {
        let gate = Self.gate(timeout: 0.2)
        _ = gate.question()
        let first = ask(gate, "archive.example.test")
        _ = gate.question()
        #expect(first.wait() == false)
        #expect(ask(gate, "archive.example.test").wait() == false)
        #expect(ask(gate, "archive.example.test", .command).wait() == false)
        #expect(gate.question() == nil)
        #expect(gate.uses == [AgentSiteGate.Use(host: "archive.example.test", caller: .agent, refused: 2, how: .unanswered),
                              AgentSiteGate.Use(host: "archive.example.test", caller: .command, refused: 1, how: .unanswered)])
        // The person's own no is recorded as that, again and again.
        _ = gate.question()
        let other = ask(gate, "tracker.example.test")
        #expect(gate.answer(try #require(gate.question()).id, .deny))
        #expect(other.wait() == false)
        #expect(ask(gate, "tracker.example.test").wait() == false)
        #expect(gate.uses.last == AgentSiteGate.Use(host: "tracker.example.test", caller: .agent, refused: 2, how: .denied))
    }

    // Two questions about one host, Claude's and a command's. The person's Deny is for the host: it ends both, and it
    // stands for the rest of the turn whoever tries again, also when one of the two had already run out of time.
    @Test func aDenyStandsForTheHostWhateverElseWasAskedAboutIt() throws {
        // Deny on the first question ends the second without showing it.
        let gate = Self.gate(timeout: 0.3)
        _ = gate.question()
        let reading = ask(gate, "both.example.test"), sending = ask(gate, "both.example.test", .command)
        let first = try #require(gate.question())
        #expect(first.caller == .agent)
        #expect(gate.answer(first.id, .deny))
        #expect(reading.wait() == false && sending.wait() == false)
        #expect(gate.question() == nil)
        #expect(ask(gate, "both.example.test").wait() == false)
        #expect(ask(gate, "both.example.test", .command).wait() == false)
        #expect(gate.personDenied == ["both.example.test"])
        #expect(gate.uses.map(\.how) == [.denied, .denied])

        // Claude's question runs out of time; the command's is then shown and denied. Tried again, both read denied.
        let late = Self.gate(timeout: 0.3)
        _ = late.question()
        let slow = ask(late, "both.example.test"), after = ask(late, "both.example.test", .command)
        _ = late.question()
        #expect(slow.wait() == false)
        #expect(late.personDenied.isEmpty)
        let second = try #require(late.question())
        #expect(second.caller == .command)
        #expect(late.answer(second.id, .deny))
        #expect(after.wait() == false)
        #expect(ask(late, "both.example.test").wait() == false)
        #expect(ask(late, "both.example.test", .command).wait() == false)
        #expect(late.personDenied == ["both.example.test"])
        #expect(late.uses.map(\.how) == [.denied, .denied])

        // A silence alone is never the person's no.
        let quiet = Self.gate(timeout: 0.2)
        _ = quiet.question()
        let held = ask(quiet, "slow.example.test")
        _ = quiet.question()
        #expect(held.wait() == false && quiet.personDenied.isEmpty)
    }

    /// The gate's time, moved by the test, so a slow machine cannot run a question out of time.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock(); private var at = Date(timeIntervalSinceReferenceDate: 0)
        var now: Date { lock.withLock { at } }
        func pass(_ seconds: TimeInterval) { lock.withLock { at += seconds } }
    }

    // The pauses only let the gate's real timers come round; a longer one changes nothing.
    @Test func aWaitingQuestionIsNotTimedWhileTheFirstIsShown() throws {
        let clock = Clock()
        let gate = AgentSiteGate(asks: true, timeout: 0.3, now: { clock.now }, listed: { _, _ in false }, remember: { _, _ in true })
        _ = gate.question()
        let first = ask(gate, "a.example.test"), behind = ask(gate, "b.example.test")
        clock.pass(0.2)
        let shown = try #require(gate.question())
        clock.pass(0.2); usleep(400_000); _ = gate.question()
        #expect(first.result == nil && behind.result == nil)
        #expect(gate.answer(shown.id, .once))
        #expect(first.wait() == true)
        let next = try #require(gate.question())
        #expect(next.host == "b.example.test")
        clock.pass(0.2); usleep(400_000)
        #expect(behind.result == nil)
        #expect(gate.answer(next.id, .once))
        #expect(behind.wait() == true)
    }

    @Test func aWaitingQuestionEndsOnceThePersonStopsWatching() throws {
        let gate = AgentSiteGate(asks: true, timeout: 0.2, watchWindow: 0.1, listed: { _, _ in false }, remember: { _, _ in true })
        _ = gate.question()
        let first = ask(gate, "a.example.test"), behind = ask(gate, "b.example.test")
        #expect(try #require(gate.question()).host == "a.example.test")
        for _ in 0..<6 { usleep(50_000); _ = gate.question() } // watched while the one behind it is first timed
        #expect(first.wait() == false)
        #expect(behind.wait() == false)
    }

    @Test func removingAKeptSiteCountsWithinTheTurn() throws {
        let kept = Kept(), gate = Self.gate(kept: kept)
        _ = gate.question()
        let held = ask(gate, "docs.example.test")
        #expect(gate.answer(try #require(gate.question()).id, .always))
        #expect(held.wait() == true)
        kept.remove("docs.example.test")
        #expect(ask(gate, "docs.example.test").result == nil) // asked again, not let through
        #expect(try #require(gate.question()).host == "docs.example.test")
    }

    @Test func atMostFourQuestionsWaitAndTheEndRefusesThem() {
        let gate = Self.gate()
        _ = gate.question()
        let waiting = (1...4).map { ask(gate, "s\($0).example.test") }
        #expect(ask(gate, "s5.example.test").wait() == false)
        #expect(waiting.allSatisfy { $0.result == nil })
        gate.end()
        #expect(waiting.allSatisfy { $0.wait() == false })
        #expect(gate.question() == nil)
    }

    @Test func bytesAreCountedPerHostAndCaller() {
        let kept = Kept(); _ = kept.add("files.example.test", .command)
        let gate = Self.gate(kept: kept)
        #expect(ask(gate, "files.example.test", .command).wait() == true)
        gate.count("files.example.test", .command, sent: 1200)
        gate.count("files.example.test", .command, received: 300)
        gate.count("other.example.test", .command, sent: 5)
        #expect(gate.uses == [AgentSiteGate.Use(host: "files.example.test", caller: .command, connections: 1, sent: 1200, received: 300, how: .listed)])
    }

    // A binder is open unless its person turned on asking (decisions.md D52): every site is reached without a
    // question, by Claude and by a command. Asking is per binder, and survives a change of the sharing choices and a
    // disconnect, so a person who chose to be asked is never opened up again without a word.
    @Test func aBinderReachesAnySiteUnlessItsPersonTurnedOnAsking() throws {
        let f = try ClaudeReadConnectionTests.Fixture()
        let scope = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        #expect(try !f.connections.asksAboutSites(scope))
        for caller in [AgentEgressProxy.Caller.agent, .command] {
            #expect(try f.connections.reachesSite(scope, host: "anything.example.test", caller: caller))
        }
        // Through a turn's gate: let through at once, with nobody watching, and listed in the turn's summary.
        let connections = f.connections
        let gate = AgentSiteGate(asks: false, listed: { (try? connections.reachesSite(scope, host: $0, caller: $1)) == true }, remember: { _, _ in false })
        #expect(ask(gate, "anything.example.test", .command).wait() == true)
        #expect(gate.uses.map(\.how) == [.listed] && gate.question() == nil)

        try f.connections.setAsksAboutSites(scope, true)
        try f.connections.setAsksAboutSites(scope, true)
        #expect(try f.connections.asksAboutSites(scope))
        #expect(try !f.connections.reachesSite(scope, host: "anything.example.test", caller: .agent))
        #expect(ask(gate, "other.example.test").wait() == false)
        // What is on the list is still reached, by the caller it was listed for.
        try f.connections.allowSite(scope, host: "docs.example.test", commands: false)
        #expect(try f.connections.reachesSite(scope, host: "docs.example.test", caller: .agent))
        #expect(try !f.connections.reachesSite(scope, host: "docs.example.test", caller: .command))
        let changed = try f.connections.enable(folder: f.folder, documents: true, intake: false, files: false)
        #expect(try f.connections.asksAboutSites(changed))
        try f.connections.disable(changed)
        let again = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        #expect(try f.connections.asksAboutSites(again))
        try f.connections.setAsksAboutSites(again, false)
        #expect(try f.connections.reachesSite(again, host: "anything.example.test", caller: .command))
    }

    @Test func theBindersSitesAreKeptPerConnectionAndGoWithIt() throws {
        let f = try ClaudeReadConnectionTests.Fixture()
        let scope = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        try f.connections.allowSite(scope, host: "docs.example.test", commands: false)
        #expect(try f.connections.allowsSite(scope, host: "docs.example.test", caller: .agent))
        #expect(try !f.connections.allowsSite(scope, host: "docs.example.test", caller: .command))
        try f.connections.allowSite(scope, host: "docs.example.test", commands: true)
        try f.connections.allowSite(scope, host: "docs.example.test", commands: false) // never narrows
        #expect(try f.connections.allowsSite(scope, host: "docs.example.test", caller: .command))
        #expect(throws: (any Error).self) { try f.connections.allowSite(scope, host: "api.anthropic.com", commands: false) }
        #expect(throws: (any Error).self) { try f.connections.allowSite(scope, host: "Docs.example.test.", commands: false) }
        // Changing the sharing choices keeps the list; removing a site or disconnecting does not.
        let changed = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        #expect(try f.connections.sites(changed).map(\.host) == ["docs.example.test"])
        #expect(throws: ClaudeReadConnections.Refused.changed) { try f.connections.allowSite(scope, host: "old.example.test", commands: false) }
        try f.connections.allowSite(changed, host: "rates.example.test", commands: false)
        try f.connections.removeSite(changed, host: "docs.example.test")
        #expect(try f.connections.sites(changed).map(\.host) == ["rates.example.test"])
        try f.connections.disable(changed)
        let again = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        #expect(try f.connections.sites(again).isEmpty)
    }

    @Test func aBinderKeepsAtMostTwoHundredSites() throws {
        let f = try ClaudeReadConnectionTests.Fixture()
        let scope = try f.connections.enable(folder: f.folder, documents: true, intake: true, files: true)
        for n in 0..<ClaudeReadConnections.maximumSites { try f.connections.allowSite(scope, host: "s\(n).example.test", commands: false) }
        #expect(throws: ClaudeReadConnections.Refused.tooManySites) { try f.connections.allowSite(scope, host: "more.example.test", commands: false) }
        try f.connections.allowSite(scope, host: "s1.example.test", commands: true)
    }

    // What a person types or pastes to allow a site ahead of time becomes the one form the lists use, or names no site.
    @Test func aTypedNameOrAPastedAddressBecomesTheSitesOneForm() {
        let name = ClaudeReadConnections.siteName(typed:)
        #expect(name("docs.example.test") == "docs.example.test")
        #expect(name("  Docs.Example.TEST\n") == "docs.example.test")
        #expect(name("https://docs.example.test/guide/start?x=1#top") == "docs.example.test")
        #expect(name("HTTPS://docs.example.test") == "docs.example.test")
        #expect(name("docs.example.test:443/guide") == "docs.example.test")
        #expect(name("docs.example.test/guide") == "docs.example.test")
        #expect(name("xn--e1afmkfd.example.test") == "xn--e1afmkfd.example.test")
        // Nothing that is not one https site by name.
        for bad in ["", "   ", "example", "http://docs.example.test", "ftp://docs.example.test", "docs.example.test:8443",
                    "person:secret@docs.example.test", "https://person@docs.example.test/", "*.example.test", "docs.example.test.",
                    "192.0.2.7", "https://192.0.2.7/", "[2001:db8::1]", "localhost", "printer.local", "nas.home.arpa",
                    "docs example.test", "docs.example.test\u{0}", "при\u{43A}лад.example.test", "-docs.example.test",
                    "api.anthropic.com", "https://claude.ai/chat", String(repeating: "a", count: 2_049)] {
            #expect(name(bad) == nil, "\(bad.prefix(40))")
        }
        // What it gives is what the list takes.
        #expect(AgentEgressProxy.canonical("docs.example.test") == name("https://Docs.example.test/"))
    }
}
