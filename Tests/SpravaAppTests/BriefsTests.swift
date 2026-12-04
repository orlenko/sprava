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
        Brief(folder: URL(fileURLWithPath: "/invented/\(binder)"), binder: binder, title: title, path: path ?? "briefs/\(title).md", kind: kind,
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
        #expect(model.text == "# Tonight\n\nFive things to say." && model.selectedBrief == one)

        // The file changes: the next list brings the text up to date, and the brief stays picked.
        try Data("# Tonight\n\nSix things to say.".utf8).write(to: one.file)
        await model.load([house])
        try await waitUntil { model.text?.contains("Six") == true }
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
