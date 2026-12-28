import Foundation
import JavaScriptCore
import SpravaKit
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
        #expect(script.contains("'/api/ask'") && script.contains("'/api/sign-in'") && script.contains("'\(RemoteDoor.partPath)'") && !script.contains("XMLHttpRequest"))
    }

    /// The page's script, as far as it runs without a browser: the functions that stand before the rest.
    private func script() throws -> JSContext {
        let script = String(decoding: try #require(RemotePages.load()["/app.js"]).body, as: UTF8.self)
        let context = try #require(JSContext())
        context.exceptionHandler = { _, _ in }
        context.evaluateScript(script)
        return context
    }

    /// Files for a binder: what a paste is for, how a drop is reported, and a file named in a message.
    @Test func filesForABinderAreToldFromTextAndReportedAsTheAppDoes() throws {
        let context = try script()
        func value(_ call: String) throws -> String { try #require(context.evaluateScript("String(\(call))")?.toString()) }
        // Files, a screenshot, and a picture copied from a page are for the binder even while the person writes.
        #expect(try value("pasteKind(2, false, false, true)") == "files" && value("pasteKind(1, true, false, true)") == "files")
        // An office app adds a picture of the text it copies: that is text, and the message's own while writing.
        #expect(try value("pasteKind(1, true, true, true)") == "none" && value("pasteKind(1, true, true, false)") == "text")
        #expect(try value("pasteKind(1, false, true, true)") == "files")
        // Plain text pasted outside a field may be a password: it is left alone.
        #expect(try value("pasteKind(0, true, false, false)") == "none")

        #expect(try value("addedReport(['a.pdf'], [])") == "Added to intake: a.pdf. Each becomes a card to file within a minute.")
        #expect(try value("addedReport([], [['server.pem', 'a key'], ['b', 'It is full.']])") == "Not added: server.pem, a key.\nNot added: b, It is full.")
        #expect(try value("addedReport(Array(7).fill('x'), Array(7).fill(['y', 'z']))").contains("and 2 more. Each"))
        #expect(try value("addedReport([], Array(7).fill(['y', 'z']))").hasSuffix("\n2 more not added."))

        #expect(try value("withMentions('', ['intake/a b.pdf'])") == "\"intake/a b.pdf\"\n")
        #expect(try value("withMentions('What is this?', ['intake/a', 'intake/b'])") == "What is this?\n\"intake/a\"\n\"intake/b\"\n")
        // A file named while a message is on its way is for the next one, and what the person wrote since stays whole.
        #expect(try value("afterSending('Hello', 'Hello', [])") == "" && value("afterSending('Hello again', 'Hello', [])") == "Hello again")
        #expect(try value("afterSending('Hello', 'Hello', ['intake/a'])") == "\"intake/a\"\n")
        #expect(try value("afterSending('Hello again', 'Hello', ['intake/a'])") == "Hello again\n\"intake/a\"\n")

        // Parts grow on a fast connection and shrink on a slow one, within the door's limit on a request.
        #expect(try value("nextPart(524288, 100)") == "1048576" && value("nextPart(524288, 3000)") == "524288")
        #expect(try value("nextPart(524288, 9000)") == "262144" && value("nextPart(65536, Infinity)") == "65536")
        let largest = try #require(Int(try value("nextPart(1e9, 0)")))
        #expect(largest <= RemoteHTTP.maximumBody)
    }

    /// The page of every binder's to-dos filters as the app's To-dos page does.
    @Test func aToDoIsFoundByItsWordsItsPriorityAndItsPlace() throws {
        let context = try script()
        func passes(_ item: String, binder: String = "invented-house", _ filter: String) throws -> Bool {
            try #require(context.evaluateScript("todoMatches(\(item), \"\(binder)\", \(filter))")).toBool()
        }
        let item = #"{"id":"inv-5","title":"Buy filters for the Café","priority":"normal","tags":["house"],"contexts":["@errands"]}"#
        #expect(try passes(item, "{}"))
        // Every word, in the title, the binder's name, the id, a tag or a place; accents and capitals aside.
        for words in ["cafe FILTERS", "invented buy", "inv-5", "#house", "@errands"] { #expect(try passes(item, #"{"query":"\#(words)"}"#), "\(words)") }
        #expect(try !passes(item, #"{"query":"filters garden"}"#))
        #expect(try !passes(item, #"{"high":true}"#))
        #expect(try passes(#"{"title":"T","priority":"high"}"#, #"{"high":true}"#))
        // A to-do with no place, or `@anywhere`, can be done at any; one with another place is hidden.
        #expect(try passes(item, #"{"context":"@errands"}"#) && !passes(item, #"{"context":"@desk"}"#))
        #expect(try passes(#"{"title":"T"}"#, #"{"context":"@desk"}"#))
        #expect(try passes(#"{"title":"T","contexts":["@anywhere"]}"#, #"{"context":"@desk"}"#))
        // Fields in another shape than the catalog's do not stop the page.
        #expect(try passes(#"{"title":7,"tags":"x","contexts":[1]}"#, #"{"query":""}"#))
        #expect(try !passes(#"{"title":7,"tags":"x","contexts":[1]}"#, #"{"query":"x"}"#))
    }

    /// A to-do being typed keeps the place picked for it when the last other to-do at that place is checked off:
    /// the list was drawn again without that place, and the to-do was then added with none.
    @Test func thePlacePickedForAToDoBeingTypedIsStillOffered() throws {
        let context = try script()
        func choices(_ call: String) throws -> String { try #require(context.evaluateScript("JSON.stringify(placeChoices(\(call)))")?.toString()) }
        #expect(try choices(#"["@desk"], "@errands""#) == #"["@desk","@errands"]"#)
        #expect(try choices(#"[], "@errands""#) == #"["@errands"]"#)
        #expect(try choices(#"["@desk", "@errands"], "@errands""#) == #"["@desk","@errands"]"#)
        #expect(try choices(#"["@desk", 7, ""], """#) == #"["@desk"]"#)
        #expect(try choices("null, undefined") == "[]")
    }

    /// A document's text comes from files a binder was sent, and the page forms it into headings, lists and tables.
    /// Three reviews in a row each found a text that froze the tab for seconds or minutes: a long line of dashes
    /// under a table's head, a run of full stops after an address, and a heading whose line held a line separator.
    /// A fourth found a table of a million cells, which is built fast and laid out very slowly. The renderer now
    /// reads a line by plain code, bounds its one pattern, and forms a text only until it has taken its time or
    /// made its number of elements. This runs the page's own renderer on those texts and on others of the kind,
    /// against the clock, counts the elements made, and checks that the text is still shown to its last words.
    @Test func noTextKeepsTheRendererLong() throws {
        let context = try script()
        // What of a browser the renderer needs: elements that keep their children. Then the texts.
        context.evaluateScript(##"""
            var made = 0;
            var Node = function (tag) { made += 1; this.tagName = (tag || '').toUpperCase(); this.c = []; };
            Node.prototype.append = function () { for (const one of arguments) this.c.push(one); };
            Node.prototype.setAttribute = function () {};
            Node.prototype.addEventListener = function () {};
            Object.defineProperty(Node.prototype, 'textContent', { set(value) { this.c = [value]; } });
            Object.defineProperty(Node.prototype, 'className', { set(value) {} });
            var document = { createElement: (tag) => new Node(tag), createTextNode: (text) => text };
            var separator = String.fromCharCode(0x2028);
            function lines(line, count) { return Array(count).fill(line).join('\n'); }
            function shape(text) { return prose(text).c.map((one) => one.tagName || 'text').join(' '); }
            function flat(node) { return node.c.map((one) => typeof one === 'string' ? one : flat(one)).join(''); }
            // What forming a text and its last words costs: the elements made, and whether the last words are shown.
            function cost(text) { made = 0; const out = prose(text + '\nlast words'); return made + (flat(out).endsWith('last words') ? '' : ' cut'); }
            function letters(node) { return node.c.reduce((sum, one) => sum + (typeof one === 'string' ? one.length : letters(one)), 0); }
            var ordinary = '# T\n\nSee https://example.org/a. And *it*, **b**, `c`.\n\n- one\n- two\n\n1. a\n2) b\n\n---\n\n> q\n\n| a | b |\n|---|---|\n| 1 | 2 |\r\n### Last';
            var kinds = ['## Two words ', '-  item', '  * item', '12) item', '---', ' ***  ', '--', '-x', '#nospace', '####### seven', '1.x', 'plain']
                .map((line) => { const kind = lineKind(line); return kind ? kind.kind + (kind.level || '') + ':' + (kind.text || '') : ''; });
            // The three texts the reviews found, then others of the kind: each within a megabyte, as a document is.
            var hostile = [
                '| a |\n' + ' '.repeat(200000) + '-'.repeat(200000) + 'x',
                'https://example.org/' + '.'.repeat(900000) + 'x',
                lines('#' + ' '.repeat(9990) + 'a' + separator + 'b', 104),
                lines('-' + ' '.repeat(9990) + 'a' + separator + 'b', 104),
                lines('1.' + ' '.repeat(9990) + 'a' + separator + 'b', 104),
                lines('['.repeat(9999), 104),
                lines('['.repeat(9999) + '\n', 52),
                '| a |\n|---|\n' + lines('| ' + '['.repeat(9990) + ' |', 100),
                lines('> ' + '['.repeat(9990), 100),
                lines(' *a'.repeat(3333), 104),
                lines('`a'.repeat(4999), 104),
                lines('**a'.repeat(3333), 104),
                lines(' '.repeat(9999) + 'x', 104),
                lines('-'.repeat(9998) + 'x', 104),
                // A table of one row of a million cells, of half a million rows, and of a head of ten thousand.
                '| a |\n|---|\n' + '|'.repeat(1000000),
                '| a |\n|---|\n' + '|\n'.repeat(500000),
                '|'.repeat(9999) + '\n|---|\n| a |',
                '- a\n'.repeat(250000),
                'a\n\n'.repeat(300000),
                Array(50).fill('`a`'.repeat(6660)).join('\n\n'),
                Array(50).fill(('['.repeat(300) + '](http://' + 'b'.repeat(2001) + ' ').repeat(9).slice(0, 19990)).join('\n\n'),
            ];
            """##)
        func text(_ script: String) throws -> String { try #require(context.evaluateScript(script)?.toString()) }

        // Ordinary text is formed as before.
        #expect(try text("shape(ordinary)") == "H4 P UL OL HR BLOCKQUOTE DIV H5")
        #expect(try text("prose('See https://example.org/a. Then.').c[0].c[1].c[0]") == "https://example.org/a")
        #expect(try text("JSON.stringify(kinds)") == ##"["heading2:Two words","bullet:item","bullet:item","numbered:item","rule:","rule:","","","","","",""]"##)
        #expect(try text("String(isTableRule('|---|:--:|') && isTableRule(' - ') && !isTableRule('| a |') && !isTableRule('| : |') && !isTableRule(undefined))") == "true")
        // A no-break space after a bullet or a number is a space; a long line that opens a block of code opens it.
        #expect(try text(#"shape('-\u00a0item\n1.\u00a0item')"#) == "UL OL")
        #expect(try text("shape('```' + 'x'.repeat(20000) + '\\ncode\\n```\\nafter')") == "PRE P")
        // A row of more cells than a table shows keeps the rest in its last cell.
        #expect(try text("(() => { const row = prose('| a |\\n|---|\\n' + '|x'.repeat(60)).c[0].c[0].c[1]; return row.c.length + ' ' + flat(row.c[49]); })()") == "50 x|x|x|x|x|x|x|x|x|x|x")

        let count = Int(try text("String(hostile.length)")) ?? 0
        #expect(count == 21)
        let most = Int(try text("String(mostNodes)")) ?? 0
        #expect(most == 20_000)
        for index in 0..<count {
            let started = ContinuousClock.now
            let made = try text("String(cost(hostile[\(index)]))")
            #expect(ContinuousClock.now - started < .seconds(2), "text \(index)")
            // The elements stay near the limit (the last paragraph or row formed may pass it), and nothing is cut.
            #expect((Int(made) ?? .max) <= most + 7_000, "text \(index): \(made)")
        }
        // A text cut short for time is still shown whole: its rest goes on as it is.
        #expect(try text("String(letters(prose(hostile[6])) >= 52 * 9999)") == "true")
        // The script has no look-behind, which Safari before 16.4 refuses, the whole script with it.
        let script = String(decoding: try #require(RemotePages.load()["/app.js"]).body, as: UTF8.self)
        #expect(!script.contains("(?<"))
    }

    /// What the page's script makes of a reply, as JSON text; "null" when it would show the text as it is.
    private func read(_ reply: String) throws -> JSONValue {
        // The rest of the script needs a browser and stops there without one; `replyData` stands before it.
        let context = try script()
        context.setObject(reply, forKeyedSubscript: "kept" as NSString)
        let made = try #require(context.evaluateScript("JSON.stringify(replyData(kept))")?.toString())
        return try JSONParser.parse(made).value
    }

    /// The runtime keeps a reply as one JSON object in text. A page showed that text whole, braces and all; it shows
    /// the answer, and what came with it.
    @Test func aReplyIsReadAsTheRuntimeKeepsIt() throws {
        let source = ClaudeBinderContext.Source(id: "s1", path: "letters/invented-notice.pdf", page: 2, revision: "r1",
                                                text: "From: clerk@invented.example\nAn invented notice.")
        let kept = ClaudeBinderReply.normalize(#"""
            {"answer":"Two things are due.\n\n- The inventory\n- The instalment","citations":["s1","unknown"],
             "task":{"title":" Call the notary ","details":"About the inventory","due":"2027-01-15","priority":"high"},
             "draft":{"to":"clerk@invented.example","subject":"The inventory","body":"An invented message."}}
            """#, sources: [source])
        let shown = try read(kept)
        #expect(shown["answer"]?.stringValue == "Two things are due.\n\n- The inventory\n- The instalment")
        #expect(shown["sources"]?.arrayValue?.compactMap(\.stringValue) == ["letters/invented-notice.pdf, page 2"])
        #expect(shown["task"]?["title"]?.stringValue == "Call the notary" && shown["task"]?["due"]?.stringValue == "2027-01-15")
        #expect(shown["task"]?["priority"]?.stringValue == "high" && shown["task"]?["details"]?.stringValue == "About the inventory")
        #expect(shown["draft"]?["to"]?.stringValue == "clerk@invented.example" && shown["draft"]?["grounded"] == .bool(true))

        // Plain words from the model are kept wrapped the same way, and the page reads the words out.
        let plain = try read(ClaudeBinderReply.normalize("Your message came through.", sources: []))
        #expect(plain["answer"]?.stringValue == "Your message came through.")
        #expect(plain["sources"]?.arrayValue?.isEmpty == true && plain["task"] == .null && plain["draft"] == .null)

        // A due day that is in no calendar is left out, since the Mac would refuse the to-do for it.
        let noSuchDay = try read(#"{"answer":"A","task":{"title":"T","details":"","due":"2027-02-30"}}"#)
        #expect(noSuchDay["task"]?["due"]?.stringValue == "" && noSuchDay["task"]?["priority"]?.stringValue == "normal")

        // Text in another shape is shown as it is.
        for other in ["Plain words.", "[1, 2]", #"{"note":"no answer here"}"#, #"{"answer":7}"#] { #expect(try read(other) == .null, "\(other)") }
    }
}
