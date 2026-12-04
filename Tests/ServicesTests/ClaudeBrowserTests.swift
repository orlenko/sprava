import Brains
import Foundation
import SpravaKit
import Testing
@testable import Services

/// The binder's browser as a session's tools reach it (decisions.md D53). Addresses and pages are invented.
@Suite struct ClaudeBrowserTests {
    typealias Fixture = ClaudeConversationTests.Fixture

    /// A tool call made on another thread, as the turn's loop makes it, and its answer once it has one.
    final class Call: @unchecked Sendable {
        private let lock = NSLock(); private var value: ClaudeAppTools.Answer?
        init(_ browser: ClaudeBrowser, _ name: String, _ args: [(key: String, value: JSONValue)] = []) {
            Thread.detachNewThread { [self] in
                let answer = browser.call(name, JSONObject(args))
                lock.withLock { value = answer }
            }
        }
        var answer: ClaudeAppTools.Answer? { lock.withLock { value } }
        func wait() async throws -> ClaudeAppTools.Answer? {
            for _ in 0..<300 { if let answer { return answer }; try await Task.sleep(for: .milliseconds(10)) }
            return answer
        }
    }

    func taken(_ browser: ClaudeBrowser) async throws -> ClaudeBrowser.Request {
        for _ in 0..<300 { if let request = browser.request() { return request }; try await Task.sleep(for: .milliseconds(10)) }
        return try #require(browser.request())
    }

    @Test func aCallWaitsForTheAppAndGetsWhatItFound() async throws {
        let browser = ClaudeBrowser(pickup: 600, doing: 600, absent: 600)
        let call = Call(browser, "browser_open", [(key: "url", value: .str("https://records.example.test/search?q=1"))])
        let request = try await taken(browser)
        #expect(request.action == "open" && request.fields == ["url": "https://records.example.test/search?q=1"])
        // Returned again until answered, so an app that lost its view finds it.
        #expect(browser.request() == request && call.answer == nil)
        let result = ClaudeBrowser.result(JSONObject([(key: "url", value: .str("https://records.example.test/search?q=1")),
                                                     (key: "title", value: .str("Invented records")), (key: "text", value: .str("Two entries found."))]))
        #expect(browser.finish(request.id, result))
        let answer = try #require(try await call.wait())
        #expect(!answer.refused && answer.content["title"] == .str("Invented records") && answer.content["text"] == .str("Two entries found."))
        #expect(browser.request() == nil && !browser.finish(request.id, result))
    }

    @Test func aCallIsToldWhenTheBindersWindowIsNotOpenOrTheBrowserIsSlow() async throws {
        // Nobody polls: the app is not showing this binder.
        let unwatched = ClaudeBrowser(pickup: 0.2, doing: 600)
        let first = try #require(try await Call(unwatched, "browser_text").wait())
        #expect(first.refused && first.content["message"] == .str(ClaudeBrowser.closed))
        // Picked up and never finished.
        let slow = ClaudeBrowser(pickup: 600, doing: 0.2, absent: 600)
        let call = Call(slow, "browser_run", [(key: "javascript", value: .str("return 1"))])
        _ = try await taken(slow)
        let second = try #require(try await call.wait())
        #expect(second.refused && second.content["message"] == .str(ClaudeBrowser.slow))
        #expect(slow.request() == nil)
    }

    @Test func askingThePersonWaitsAsLongAsTheyTakeAndTheTurnsEndAnswersIt() async throws {
        let browser = ClaudeBrowser(pickup: 600, doing: 0.1, absent: 600)
        let ask = Call(browser, "browser_ask_person", [(key: "message", value: .str("Pass the check on this page, then tap Done."))])
        let request = try await taken(browser)
        #expect(request.action == "ask" && request.fields["message"] == "Pass the check on this page, then tap Done.")
        try await Task.sleep(for: .milliseconds(400))
        #expect(ask.answer == nil)
        #expect(browser.finish(request.id, ClaudeBrowser.result(JSONObject([(key: "done", value: .bool(true))]))))
        #expect(try await ask.wait()?.content["done"] == .bool(true))
        // Stop: a call that waits is answered at once, and no new one is taken.
        let waiting = Call(browser, "browser_ask_person", [(key: "message", value: .str("Sign in, then tap Done."))])
        _ = try await taken(browser)
        browser.end()
        #expect(try await waiting.wait()?.content["message"] == .str(ClaudeBrowser.stopped))
        #expect(browser.call("browser_text", JSONObject()).refused)
    }

    /// A clock a test moves by hand, so no outcome depends on how loaded the machine is.
    final class Hand: @unchecked Sendable {
        private let lock = NSLock(); private var time = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { time } }
        func move(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }

    /// A remote page's poll only learns that a tool waits (docs/remote.md section 4): the request is left for the
    /// app's window, and with none open the tool is told so in its usual time, not the longer one of a request the
    /// app took.
    @Test func learningThatACallWaitsTakesNothingFromIt() async throws {
        let hand = Hand()
        let browser = ClaudeBrowser(pickup: 20, doing: 120, absent: 60, now: { hand.now })
        #expect(!browser.waits)
        let call = Call(browser, "browser_text")
        for _ in 0..<3000 where !browser.waits { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.waits && call.answer == nil)
        hand.move(21)
        let answer = try #require(try await call.wait())
        #expect(answer.refused && answer.content["message"] == .str(ClaudeBrowser.closed))
        #expect(!browser.waits)
    }

    // A call waits on the thread that watches the session's process. A wait nothing could end left that thread, and
    // with it a disconnect that waits for the turn, stuck until the runtime restarted.
    @Test func aWaitForThePersonEndsWhenTheTurnIsStopped() async throws {
        final class Flag: @unchecked Sendable { let lock = NSLock(); var on = false }
        let flag = Flag()
        let browser = ClaudeBrowser(pickup: 600, doing: 600, absent: 600, stopped: { flag.lock.withLock { flag.on } })
        let ask = Call(browser, "browser_ask_person", [(key: "message", value: .str("Pass the check, then tap Done."))])
        _ = try await taken(browser)
        try await Task.sleep(for: .milliseconds(300))
        #expect(ask.answer == nil)
        flag.lock.withLock { flag.on = true }
        #expect(try await ask.wait()?.content["message"] == .str(ClaudeBrowser.stopped))
        #expect(browser.call("browser_text", JSONObject()).refused)
    }

    // The app repeats its poll while it watches a turn. A wait for the person goes on as long as it does, and ends
    // when the app took the question and then stopped asking about it: it quit, or the binder's window closed.
    @Test func aWaitForThePersonEndsWhenTheAppStopsAskingAboutIt() async throws {
        let hand = Hand()
        let browser = ClaudeBrowser(pickup: 20, doing: 120, absent: 60, now: { hand.now })
        let ask = Call(browser, "browser_ask_person", [(key: "message", value: .str("Sign in, then tap Done."))])
        _ = try await taken(browser)
        // An hour of polls, each within the minute.
        for _ in 0..<72 { hand.move(50); #expect(browser.request() != nil) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(ask.answer == nil)
        hand.move(61)
        #expect(try await ask.wait()?.content["message"] == .str(ClaudeBrowser.closed))
        #expect(browser.request() == nil)
    }

    @Test func whatNamesNoPageOrNoWorkIsRefusedAtOnce() {
        let browser = ClaudeBrowser(pickup: 0.1, doing: 0.1)
        for args in [[(key: "url", value: JSONValue.str("file:///etc/hosts"))], [(key: "url", value: .str("records.example.test"))],
                     [(key: "url", value: .str("https://"))], [(key: "url", value: .str(String(repeating: "a", count: 9_000)))], []] {
            #expect(browser.call("browser_open", JSONObject(args)).refused)
        }
        #expect(browser.call("browser_run", JSONObject([(key: "javascript", value: .str(""))])).refused)
        #expect(browser.call("browser_ask_person", JSONObject([(key: "message", value: .str("   "))])).refused)
        #expect(browser.call("browser_ask_person", JSONObject([(key: "message", value: .str("two\nlines"))])).refused)
        #expect(browser.call("browser_close", JSONObject()).refused)
        #expect(browser.request() == nil)
    }

    // A page chooses its own title, address and text. A result refused for its size left the call waiting for good,
    // so every result is cut to fit and settles the call.
    @Test func aResultIsCutToWhatASessionIsGivenAndNeverRefused() {
        let long = String(repeating: "x", count: ClaudeBrowser.maximumText + 10)
        let cut = ClaudeBrowser.result(JSONObject([(key: "text", value: .str(long)), (key: "other", value: .str("dropped"))]))
        #expect(cut["text"]?.stringValue?.utf8.count == ClaudeBrowser.maximumText && cut["truncated"] == .bool(true) && cut["other"] == nil)
        let failed = ClaudeBrowser.result(JSONObject([(key: "error", value: .str(String(repeating: "e", count: 5_000)))]))
        #expect(failed["error"] == .str("refused") && failed["message"]?.stringValue?.utf8.count == 2_000)
        let titled = ClaudeBrowser.result(JSONObject([(key: "url", value: .str("https://records.example.test/" + String(repeating: "u", count: 9_000))),
                                                      (key: "title", value: .str(String(repeating: "t", count: 9_000))), (key: "done", value: .bool(true))]))
        #expect(titled["title"]?.stringValue?.utf8.count == ClaudeBrowser.maximumAddress && titled["url"]?.stringValue?.utf8.count == ClaudeBrowser.maximumAddress)
        #expect(titled["done"] == .bool(true) && titled["truncated"] == nil)
        // The app cut the text itself and says so.
        #expect(ClaudeBrowser.result(JSONObject([(key: "text", value: .str("part")), (key: "truncated", value: .bool(true))]))["truncated"] == .bool(true))
    }

    @Test func theSessionIsToldWhenToUseTheBrowser() {
        let rule = ClaudeConversationPolicy.toolRule
        #expect(rule.contains("browser_open") && rule.contains("browser_ask_person") && rule.contains("at a person's pace"))
    }

    // Through a running turn: the session's tools include the browser's, a poll carries what a call waits for, and
    // the app's result reaches the call.
    @Test func aTurnsPollCarriesTheBrowsersRequestAndTheResultComesBack() async throws {
        let f = try Fixture()
        try await f.connect(); f.engine.lock.withLock { f.engine.hold = true }
        let id = UUID(), started = try await f.send(id, "Look up the invented record.")
        for _ in 0..<200 where !f.engine.lock.withLock({ f.engine.running }) { try await Task.sleep(for: .milliseconds(10)) }
        let tools = try #require(f.engine.lock.withLock { f.engine.appTools })
        #expect(Set(tools.tools.map(\.name)).isSuperset(of: ClaudeBrowser.names))
        final class Box: @unchecked Sendable { let lock = NSLock(); var answer: ClaudeAppTools.Answer? }
        let box = Box()
        Thread.detachNewThread {
            let answer = tools.call("browser_text", JSONObject())
            box.lock.withLock { box.answer = answer }
        }
        var wanted: JSONValue?
        for _ in 0..<300 where wanted == nil {
            wanted = try await f.request("chat_poll", [("request_id", .str(id.uuidString))])["browser_request"]
            if wanted == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let request = try #require(wanted)
        #expect(request["action"] == .str("text"))
        let reply = try await f.request("chat_browser_result", [("request_id", .str(id.uuidString)), ("id", try #require(request["id"])),
                                                               ("url", .str("https://records.example.test/")), ("title", .str(String(repeating: "t", count: 9_000))), ("text", .str("One entry."))])
        #expect(reply["taken"] == .bool(true))
        for _ in 0..<300 where box.lock.withLock({ box.answer }) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(box.lock.withLock { box.answer }?.content["text"] == .str("One entry."))
        // Twice is not taken, and a stopped turn answers a waiting call.
        #expect(try await f.request("chat_browser_result", [("request_id", .str(id.uuidString)), ("id", try #require(request["id"])), ("text", .str("again"))])["taken"] == .bool(false))
        _ = try await f.request("chat_stop", [("request_id", .str(id.uuidString)), ("turn_id", try #require(started["turn_id"]))])
        #expect(tools.call("browser_text", JSONObject()).refused)
    }

    // Disconnecting stops the turn by its flag alone and then waits for it; a call that waits for the person ends.
    @Test func disconnectingEndsACallThatWaitsForThePerson() async throws {
        let f = try Fixture()
        try await f.connect(); f.engine.lock.withLock { f.engine.hold = true }
        let id = UUID()
        _ = try await f.send(id, "Open the invented register.")
        for _ in 0..<200 where !f.engine.lock.withLock({ f.engine.running }) { try await Task.sleep(for: .milliseconds(10)) }
        let tools = try #require(f.engine.lock.withLock { f.engine.appTools })
        final class Box: @unchecked Sendable { let lock = NSLock(); var answer: ClaudeAppTools.Answer? }
        let box = Box()
        Thread.detachNewThread {
            let answer = tools.call("browser_ask_person", JSONObject([(key: "message", value: .str("Pass the check, then tap Done."))]))
            box.lock.withLock { box.answer = answer }
        }
        var wanted: JSONValue?
        for _ in 0..<300 where wanted == nil {
            wanted = try await f.request("chat_poll", [("request_id", .str(id.uuidString))])["browser_request"]
            if wanted == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(wanted?["action"] == .str("ask"))
        _ = try await f.runtime.handle(.init([(key: "command", value: .str("claude_disconnect"))]))
        for _ in 0..<300 where box.lock.withLock({ box.answer }) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(box.lock.withLock { box.answer }?.content["message"] == .str(ClaudeBrowser.stopped))
    }
}
