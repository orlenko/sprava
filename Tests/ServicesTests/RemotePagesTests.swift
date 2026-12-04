import Foundation
@testable import Services
import Testing

/// The remote door's pages as they ship: all there, and within what the door's content policy lets a page do.
@Suite struct RemotePagesTests {
    @Test func thePagesShipAndHoldToTheDoorsContentPolicy() throws {
        let pages = RemotePages.load()
        #expect(Set(pages.keys) == ["/index.html", "/app.css", "/app.js"])
        let index = String(decoding: try #require(pages["/index.html"]).body, as: UTF8.self)
        let script = String(decoding: try #require(pages["/app.js"]).body, as: UTF8.self)
        #expect(pages["/index.html"]?.type == "text/html; charset=utf-8" && pages["/app.js"]?.type == "text/javascript; charset=utf-8")
        // The policy allows this door's own files only: no inline script or style, and nothing from another site.
        #expect(index.contains(#"<script src="/app.js" defer></script>"#) && index.contains(#"<link rel="stylesheet" href="/app.css">"#))
        #expect(!index.contains("<style") && !index.contains("style=") && !index.contains("onclick") && !index.contains("http"))
        // What the Mac sends is put into the page as text, never as markup.
        for word in ["innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval("] { #expect(!script.contains(word), "\(word)") }
        // Everything is asked of this door, by `fetch`, and a binder is named by its id.
        #expect(script.contains("'/api/ask'") && script.contains("'/api/sign-in'") && !script.contains("XMLHttpRequest"))
    }
}
