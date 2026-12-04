import BinderFormat
import Foundation
import Services
import Shelf
@testable import SpravaApp
import SpravaKit
import SpravaTestSupport
import Testing

/// The app's Briefs page: every binder's briefs in one list, a search, and the one being read. Invented binders.
@MainActor
@Suite struct BriefsTests {
    typealias Brief = RemoteDocuments.Brief
    let today = CalendarDate(year: 2026, month: 10, day: 7)!

    func brief(_ title: String, binder: String = "estate-example", kind: String? = "brief", summary: String = "", day: CalendarDate? = nil,
               current: Bool = false, path: String? = nil) -> Brief {
        Brief(folder: URL(fileURLWithPath: "/invented/\(binder)"), binder: binder, ref: "ref-" + title, title: title, path: path ?? "briefs/\(title).md", kind: kind,
              summary: summary, bytes: 2_048, day: day, current: current)
    }

    /// An invented binder with one more document record and its file.
    func row(_ name: String, record: String, file: String, text: String) throws -> ShelfRow {
        let folder = try makeTeka(fixture: "sprava-v0", folderName: name)
        let url = folder.appendingPathComponent("catalog.json")
        var catalog = try #require(try JSONParser.parse(try Data(contentsOf: url)).value.objectValue)
        catalog.set("documents", .array((catalog["documents"]?.arrayValue ?? []) + [try JSONParser.parse(record).value]))
        try Data(JSONWriter.pretty(.object(catalog)).utf8).write(to: url)
        let path = folder.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path)
        return ShelfRow(folder: folder, source: .picked, archived: false, teka: Teka.read(folder))
    }

    @Test func aBriefIsFoundByTheWordsOfItsTitleItsBinderItsKindAndItsOpeningLines() {
        let one = brief("Tonight's meeting", binder: "invented-house", kind: "meeting brief", summary: "Five things to say about the résumé.")
        #expect(BriefsModel.matches(one, "") && BriefsModel.matches(one, "  "))
        #expect(BriefsModel.matches(one, "tonight") && BriefsModel.matches(one, "HOUSE meeting") && BriefsModel.matches(one, "resume five"))
        #expect(!BriefsModel.matches(one, "tonight garden"))
    }

    @Test func thePageShowsTheCurrentBriefsThenTheEarlierOnes() {
        let all = [brief("A", current: true), brief("B"), brief("C", summary: "about the roof", current: true), brief("D", summary: "about the roof")]
        let shown = BriefsModel.shown(all, query: "")
        #expect(shown.current.map(\.title) == ["A", "C"] && shown.earlier.map(\.title) == ["B", "D"])
        let found = BriefsModel.shown(all, query: "roof")
        #expect(found.current.map(\.title) == ["C"] && found.earlier.map(\.title) == ["D"])
    }

    @Test func aBriefsDayIsSaidFromToday() {
        func line(_ days: Int) -> String? { BriefsModel.dayLine(today.checkedAdding(days: days), today: today) }
        #expect(line(0) == "Today" && line(1) == "Tomorrow" && line(-1) == "Yesterday")
        #expect(line(-3) == "Oct 4 · 3 days ago" && line(2) == "Oct 9 · in 2 days" && BriefsModel.dayLine(nil, today: today) == nil)
        // The kind is said only when it says more than "brief".
        #expect(BriefsModel.facts(brief("A", kind: "Brief", day: today), today: today) == "estate-example · Today · 2 KB")
        #expect(BriefsModel.facts(brief("A", kind: "meeting brief"), today: today, binder: false) == "meeting brief · 2 KB")
        #expect(BriefsModel.size(640) == "640 bytes" && BriefsModel.size(1536) == "2 KB" && BriefsModel.size(1_300_000) == "1.2 MB")
    }

    @Test func theListComesFromTheBindersOnTheShelfAndTheBriefPickedIsRead() async throws {
        let house = try row("invented-house", record: #"{"id":"d-9","title":"Tonight's meeting","path":"briefs/meeting.md","kind":"brief","date":"2026-10-07"}"#,
                            file: "briefs/meeting.md", text: "# Tonight\n\nFive things to say.")
        let archived = ShelfRow(folder: house.folder, source: .picked, archived: true, teka: house.teka)
        let model = BriefsModel()
        #expect(!model.loaded)
        // An archived binder's briefs are not listed.
        await model.load([archived])
        #expect(model.loaded && model.briefs.isEmpty)
        await model.load([house])
        let one = try #require(model.briefs.first)
        #expect(model.briefs.count == 1 && one.title == "Tonight's meeting" && one.binder == house.name && one.summary == "Five things to say.")

        // The page opens on the newest brief.
        #expect(model.selected == one.id)
        try await waitUntil { model.text != nil }
        #expect(model.text?.formed == "# Tonight\n\nFive things to say." && model.text?.plain == "" && model.text?.cut == false && model.selectedBrief == one)

        // The file changes: the next list brings the text up to date, and the brief stays picked.
        try Data("# Tonight\n\nSix things to say.".utf8).write(to: one.file)
        await model.load([house])
        try await waitUntil { model.text?.formed.contains("Six") == true }
        #expect(model.selected == one.id)

        // The file goes: the page says so until the list is read again, which no longer lists it.
        try FileManager.default.removeItem(at: one.file)
        model.selected = nil
        model.selected = one.id
        try await waitUntil { model.missing }
        #expect(model.text == nil)
        await model.load([house])
        #expect(model.briefs.isEmpty && model.selected == nil)
        // A brief that appears later is not picked for the person: the page opens on one only the first time.
        try Data("Back again.".utf8).write(to: one.file)
        await model.load([house])
        #expect(model.briefs.count == 1 && model.selected == nil)
    }

    /// A brief is a file a binder was sent, of up to a megabyte, and the reader draws it on the main thread: the
    /// review of this page found that a quarter of a megabyte of short list lines made some 65,000 views. Only the
    /// start is formed, a further stretch is plain text, and the page says when the file goes on.
    @Test func theReaderFormsOnlyTheStartOfALongBrief() {
        typealias Shown = BriefsModel.Shown
        let small = Shown("# Title\n\n- one\n- two\n", markdown: true)
        #expect(small.formed == "# Title\n\n- one\n- two\n" && small.plain.isEmpty && !small.cut)
        let note = Shown("Plain words.\n", markdown: false)
        #expect(note.formed.isEmpty && note.plain == "Plain words.\n" && !note.cut)

        // A megabyte of list lines: the lines formed are counted, and what the Markdown reader makes of them.
        let list = String(repeating: "- a\n", count: 262_144)
        let started = ContinuousClock.now
        let long = Shown(list, markdown: true)
        let blocks = ReplyMarkdown.blocks(long.formed)
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(blocks.count == Shown.formedLines && long.formed.utf8.count == Shown.formedLines * 4)
        #expect(long.plain.utf8.count == Shown.plainLines * 4 && long.plain.hasPrefix("- a\n") && long.plain.hasSuffix("\n") && long.cut)
        #expect(list.hasPrefix(long.formed + long.plain))

        // One line with no end, of letters of several bytes: the size bounds it, cut at a letter's edge.
        let line = String(repeating: "é", count: 300_000)
        let wide = Shown(line, markdown: true)
        #expect(wide.formed.isEmpty && wide.plain.utf8.count <= Shown.plainBytes && wide.plain.utf8.count > Shown.plainBytes - 4 && wide.cut)
        #expect(line.hasPrefix(wide.plain))
        // Blank lines are not counted as lines that say something, and do not fill the count.
        let spaced = Shown(String(repeating: "a\n\n", count: 2_000), markdown: true)
        #expect(ReplyMarkdown.blocks(spaced.formed).count == Shown.formedLines && !spaced.cut && spaced.plain.utf8.count == 1_501)
        // What the Markdown reader takes for a line that says something is counted as one: a line of a vertical tab
        // is a paragraph to it, so such lines fill the count too.
        let tabs = Shown(String(repeating: "\u{0B}\n\n", count: 20_000), markdown: true)
        #expect(ReplyMarkdown.blocks(tabs.formed).count <= Shown.formedLines)
        // Lines that end with a return and a newline are read as lines.
        let returns = Shown("# Title\r\n\r\n- one\r\n- two\r\n", markdown: true)
        #expect(ReplyMarkdown.blocks(returns.formed).count == 3)
        // One letter with a great many marks on it is cut between two marks, at once.
        let marks = ContinuousClock.now
        let marked = Shown("e" + String(repeating: "\u{0301}", count: 300_000), markdown: false)
        #expect(ContinuousClock.now - marks < .seconds(2) && marked.cut && marked.plain.utf8.count == Shown.plainBytes - 1)
        // Plain text is never formed.
        let text = Shown(String(repeating: "word ", count: 100_000), markdown: false)
        #expect(text.formed.isEmpty && text.plain.utf8.count <= Shown.plainBytes && text.cut)
    }

    @Test func anAnswerThatComesAfterANewerQuestionIsDropped() async throws {
        // The first list waits until the second has been given; the page must end with the second.
        let gate = Gate()
        let first = brief("First"), second = brief("Second")
        let model = BriefsModel(list: { binders in
            if binders.isEmpty { gate.wait(); return [first] }
            return [second]
        }, body: { _ in "text" })
        let house = try row("invented-house", record: #"{"id":"d-9","title":"x","path":"briefs/x.md","kind":"brief"}"#, file: "briefs/x.md", text: "x")
        async let slow: Void = model.load([])
        try await Task.sleep(for: .milliseconds(50))
        await model.load([house])
        #expect(model.briefs == [second])
        gate.open()
        await slow
        #expect(model.briefs == [second])
    }

    private func waitUntil(_ done: @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }
}

/// Holds a thread until it is opened.
private final class Gate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}
