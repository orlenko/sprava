import Foundation
import SpravaKit
import Testing
import WebKit
@testable import SpravaApp

/// A binder's browser (decisions.md D53). Pages and addresses are invented; nothing is fetched from the network.
@MainActor
@Suite struct BinderBrowserTests {
    func browser() -> BinderBrowser { BinderBrowser(binder: "binder-invented", name: "Invented", store: .nonPersistent()) }

    @Test func aPollsRequestIsReadAndAnythingElseIsNot() {
        let id = UUID()
        func poll(_ fields: [(String, JSONValue)]) -> JSONObject { JSONObject([(key: "browser_request", value: JSONValue.obj(fields))]) }
        let open = BinderBrowser.request(poll([("id", .str(id.uuidString)), ("action", .str("open")), ("url", .str("https://records.example.test/"))]))
        #expect(open == BinderBrowser.Request(id: id, action: "open", fields: ["url": "https://records.example.test/"]))
        #expect(BinderBrowser.request(poll([("id", .str(id.uuidString)), ("action", .str("close"))])) == nil)
        #expect(BinderBrowser.request(poll([("id", .str("no id")), ("action", .str("text"))])) == nil)
        #expect(BinderBrowser.request(JSONObject()) == nil)
    }

    @Test func whatThePersonTypesBecomesAnAddressOrASearch() {
        #expect(BinderBrowser.address(typed: "https://records.example.test/a?b=1")?.absoluteString == "https://records.example.test/a?b=1")
        #expect(BinderBrowser.address(typed: "records.example.test")?.absoluteString == "https://records.example.test")
        let search = BinderBrowser.address(typed: "invented parish records")
        #expect(search?.host == "duckduckgo.com" && search?.query?.contains("invented") == true)
    }

    @Test func aScriptsValueIsGivenAsText() {
        #expect(BinderBrowser.text(of: nil) == "null" && BinderBrowser.text(of: NSNull()) == "null")
        #expect(BinderBrowser.text(of: "plain") == "plain")
        #expect(BinderBrowser.text(of: ["b": 2, "a": [1, "x"]] as [String: Any]) == #"{"a":[1,"x"],"b":2}"#)
        #expect(BinderBrowser.text(of: 7) == "7")
    }

    @Test func aBinderKeepsOneStoreOfSiteDataAndAnotherBinderAnother() {
        let id = UUID()
        #expect(BinderBrowser.store(id.uuidString) == id)
        #expect(BinderBrowser.store("binder-one") == BinderBrowser.store("binder-one"))
        #expect(BinderBrowser.store("binder-one") != BinderBrowser.store("binder-two"))
    }

    // The page itself: read as text, worked in with a script, and handed to the person until they tap Done.
    @Test(.timeLimit(.minutes(2))) func aPageIsReadWorkedInAndHandedToThePerson() async throws {
        let browser = browser()
        let problem = await browser.load(html: "<html><head><title>Invented records</title></head><body><h1>Two entries</h1><p id='p'>first</p><script>window.total = 2</script></body></html>")
        #expect(problem == nil)
        let page = await browser.perform(.init(id: UUID(), action: "text", fields: [:]))
        #expect(page.first { $0.0 == "title" }?.1 == .str("Invented records"))
        #expect(page.first { $0.0 == "text" }?.1.stringValue?.contains("Two entries") == true)
        let ran = await browser.perform(.init(id: UUID(), action: "run", fields: ["javascript": "document.getElementById('p').textContent = 'changed'; return {total: window.total}"]))
        #expect(ran.first { $0.0 == "value" }?.1 == .str(#"{"total":2}"#))
        let failed = await browser.perform(.init(id: UUID(), action: "run", fields: ["javascript": "return missing.thing"]))
        #expect(failed.first?.0 == "error")

        // Asked once however often the poll repeats the request; the result goes back when the person taps Done.
        final class Sent { var results: [(UUID, [(String, JSONValue)])] = [] }
        let sent = Sent(), ask = BinderBrowser.Request(id: UUID(), action: "ask", fields: ["message": "Pass the check, then tap Done."])
        for _ in 0..<3 { browser.take(ask) { id, result in sent.results.append((id, result)); return true } }
        for _ in 0..<200 where browser.asking == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.asking == BinderBrowser.Asking(id: ask.id, message: "Pass the check, then tap Done.") && sent.results.isEmpty)
        browser.done()
        for _ in 0..<200 where sent.results.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sent.results.count == 1 && sent.results.first?.0 == ask.id && browser.asking == nil)
        #expect(sent.results.first?.1.first { $0.0 == "done" }?.1 == .bool(true))
        #expect(sent.results.first?.1.first { $0.0 == "text" }?.1.stringValue?.contains("changed") == true)

        // A result that did not reach the runtime is sent again when the poll repeats the request, and the page is
        // not read or changed a second time. One that reached it is not sent again.
        final class Tries { var count = 0; var texts: [String] = [] }
        let tries = Tries(), run = BinderBrowser.Request(id: UUID(), action: "run", fields: ["javascript": "window.total += 1; return window.total"])
        let lossy: @MainActor (UUID, [(String, JSONValue)]) async -> Bool = { _, result in
            tries.count += 1
            tries.texts.append(result.first { $0.0 == "value" }?.1.stringValue ?? "")
            return tries.count >= 3
        }
        for _ in 0..<400 where tries.count < 3 { browser.take(run, send: lossy); try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<5 { browser.take(run, send: lossy); try await Task.sleep(for: .milliseconds(10)) }
        #expect(tries.count == 3 && tries.texts == ["3", "3", "3"])

        // A turn that ends while the person is asked lets the line go.
        browser.take(.init(id: UUID(), action: "ask", fields: ["message": "Sign in, then tap Done."])) { _, _ in true }
        for _ in 0..<200 where browser.asking == nil { try await Task.sleep(for: .milliseconds(10)) }
        browser.turnEnded()
        #expect(browser.asking == nil)
    }
}
