import BinderFormat
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// What a remote page reads of the documents: the briefs of every binder, a binder's records, one document's text.
/// Invented data only.
@Suite struct RemoteDocumentsTests {
    let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-documents-" + UUID().uuidString)
    /// 2026-10-07, noon, in UTC.
    let noon = Date(timeIntervalSince1970: 1_791_374_400)
    let utc = TimeZone(identifier: "UTC")!

    init() throws { try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true) }

    /// An invented binder on the shelf, with these records added to its documents and these files written.
    func binder(_ name: String, records: [JSONValue] = [], files: [String: String] = [:]) throws -> URL {
        let folder = try makeTeka(fixture: "sprava-v0", folderName: name)
        let url = folder.appendingPathComponent("catalog.json")
        var catalog = try #require(try JSONParser.parse(try Data(contentsOf: url)).value.objectValue)
        catalog.set("documents", .array((catalog["documents"]?.arrayValue ?? []) + records))
        try Data(JSONWriter.pretty(.object(catalog)).utf8).write(to: url)
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try ShelfStore(supportDirectory: support).add(folder)
        let ids = support.appendingPathComponent("binder-ids.json")
        var known = try BinderIDs.load(ids)
        _ = known.id(for: folder)
        try known.save(ids)
        return folder
    }

    func record(_ id: JSONValue, _ title: String, _ path: String, kind: String? = nil, date: String? = nil, summary: String? = nil) -> JSONValue {
        var out = JSONObject([("id", id), ("title", .str(title)), ("path", .str(path))])
        if let kind { out.set("kind", .str(kind)) }
        if let date { out.set("date", .str(date)) }
        if let summary { out.set("summary", .str(summary)) }
        return .object(out)
    }

    /// Sets a file's day of last writing, so a test does not depend on the day it runs.
    func written(_ file: URL, _ day: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: day], ofItemAtPath: file.path)
    }

    @Test func theBriefsOfEveryBinderAreListedNewestFirst() throws {
        let meeting = "---\ntitle: x\n---\n# Tonight\n\nFive things to say, in order.\n\n## One\n\nThe reserve."
        let folder = try binder("estate-example", records: [
            record(.str("d-1"), "Tonight's meeting", "briefs/2026-10-07_meeting.md", kind: "meeting brief", date: "2026-10-07"),
            record(.str("d-2"), "What the notary asked", "notes/notary.txt", kind: "Brief", date: "2026-09-30", summary: "An invented summary."),
            // Kept under briefs/ with no kind; not text, so a page could not show it; and a brief whose file is gone.
            record(.int(7), "An older one", "briefs/older.md"),
            record(.str("d-4"), "A scanned brief", "briefs/scan.pdf", kind: "brief"),
            record(.str("d-5"), "A lost brief", "briefs/lost.md", kind: "brief"),
            record(.str("d-6"), "A letter", "letters/letter.md", kind: "letter"),
        ], files: [
            "briefs/2026-10-07_meeting.md": meeting,
            "notes/notary.txt": "Plain words.", "briefs/older.md": "An older brief.", "briefs/scan.pdf": "%PDF", "letters/letter.md": "A letter.",
        ])
        let lastMonth = Date(timeIntervalSince1970: 1_789_000_000)
        for path in ["briefs/2026-10-07_meeting.md", "notes/notary.txt", "briefs/older.md"] { try written(folder.appendingPathComponent(path), lastMonth) }

        let answer = RemoteDocuments.briefs(support: support, now: noon, timeZone: utc)
        #expect(answer["today"] == .str("2026-10-07"))
        let briefs = try #require(answer["briefs"]?.arrayValue)
        #expect(briefs.compactMap { $0["title"]?.stringValue } == ["Tonight's meeting", "What the notary asked", "An older one"])
        #expect(briefs.allSatisfy { $0["binder"] == .str("b1") } && answer["binders"] == .array([.obj([("id", .str("b1")), ("name", .str("estate-example"))])]))
        let first = briefs[0]
        // The lines under the title are the start of the text, without the front matter and the headings.
        #expect(first["summary"] == .str("Five things to say, in order. The reserve.") && first["kind"] == .str("meeting brief"))
        #expect(first["day"] == .str("2026-10-07") && first["current"] == .bool(true) && first["bytes"] == .int(meeting.utf8.count))
        // A record's own summary is shown as it is; a brief dated in the past and written long ago is an earlier one.
        #expect(briefs[1]["summary"] == .str("An invented summary.") && briefs[1]["current"] == .bool(false))
        // An undated brief goes by the day its file was written.
        #expect(briefs[2]["day"] == .str("2026-09-10") && briefs[2]["current"] == .bool(false) && briefs[2]["id"] == .str("7"))
        // A page names a document by a reference, and no folder's path goes to it.
        #expect(briefs.allSatisfy { ($0["ref"]?.stringValue ?? "").utf8.count == 16 })
        #expect(!JSONWriter.compact(.object(answer)).contains(folder.path))

        // The app's Briefs page lists the same briefs by the same rule, from the binders it holds, and reads one.
        let listed = RemoteDocuments.briefs(of: [(folder: folder, teka: Teka.read(folder))], now: noon, timeZone: utc)
        #expect(listed.map(\.title) == ["Tonight's meeting", "What the notary asked", "An older one"])
        #expect(listed.map(\.current) == [true, false, false] && listed.allSatisfy { $0.binder == "estate-example" && $0.folder == folder })
        #expect(listed[0].summary == "Five things to say, in order. The reserve." && listed[0].kind == "meeting brief" && listed[0].bytes == meeting.utf8.count)
        #expect(listed[0].day == CalendarDate(year: 2026, month: 10, day: 7) && listed[0].file == folder.appendingPathComponent("briefs/2026-10-07_meeting.md"))
        #expect(RemoteDocuments.text(of: listed[0]) == meeting && Set(listed.map(\.id)).count == 3)
        // A brief whose path was changed to leave the binder is not read.
        let moved = RemoteDocuments.Brief(folder: folder, binder: "x", ref: "0000000000000000", title: "x", path: "../outside.md", kind: nil, summary: "", bytes: 0, day: nil, current: false)
        #expect(RemoteDocuments.text(of: moved) == nil)

        // A brief written today is current whatever its date.
        try written(folder.appendingPathComponent("briefs/older.md"), noon)
        let again = RemoteDocuments.briefs(support: support, now: noon, timeZone: utc)
        #expect(again["briefs"]?.arrayValue?.first { $0["title"] == .str("An older one") }?["current"] == .bool(true))
    }

    @Test func aBindersDocumentsAreListedAndOnlyTextIsOffered() throws {
        _ = try binder("estate-example", records: [record(.str("d-1"), "Notes of the call", "notes/call.md", kind: "notes", date: "2026-10-01")])
        let answer = try #require(RemoteDocuments.documents("b1", support: support))
        let rows = try #require(answer["documents"]?.arrayValue)
        // The newest first, by the document's own date.
        #expect(rows.compactMap { $0["title"]?.stringValue } == ["Notes of the call", "Letter from the notary about the estate inventory", "Will of A. Example, certified copy"])
        #expect(rows.map { $0["text"] } == [.bool(true), .bool(false), .bool(false)])
        #expect(rows[0]["path"] == .str("notes/call.md") && rows[0]["kind"] == .str("notes") && rows[0]["date"] == .str("2026-10-01"))
        #expect(answer["name"] == .str("estate-example") && RemoteDocuments.documents("b9", support: support) == nil)
    }

    @Test func oneDocumentIsGivenAsTextAndOnlyFromInsideItsBinder() throws {
        let outside = support.appendingPathComponent("outside.md")
        try Data("Not this binder's.".utf8).write(to: outside)
        let folder = try binder("estate-example", records: [
            record(.str("d-1"), "Notes of the call", "notes/call.md", kind: "notes"),
            record(.str("d-2"), "Leaves the binder", "../outside.md"), record(.str("d-3"), "An absolute path", outside.path),
            record(.str("d-4"), "A dot folder", ".sprava/secret.md"), record(.str("d-5"), "Through a link", "linked/outside.md"),
            record(.str("d-6"), "A link itself", "notes/link.md"), record(.str("d-7"), "Too large", "notes/large.md"),
            record(.str("d-8"), "Not text", "notes/scan.pdf"),
        ], files: ["notes/call.md": "# The call\n\nAn invented note.", ".sprava/secret.md": "Sprava's own.", "notes/scan.pdf": "%PDF",
                   "notes/large.md": String(repeating: "x", count: RemoteDocuments.textLimit + 1)])
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: support)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("notes/link.md"), withDestinationURL: outside)

        func ref(_ id: String) -> String { RemoteDocuments.ref(.str(id)) }
        let one = try #require(RemoteDocuments.document("b1", ref: ref("d-1"), support: support, timeZone: utc))
        #expect(one["body"] == .str("# The call\n\nAn invented note.") && one["title"] == .str("Notes of the call"))
        #expect(one["binder"] == .str("b1") && one["name"] == .str("estate-example") && one["written"]?.stringValue != nil)
        for id in ["d-2", "d-3", "d-4", "d-5", "d-6", "d-7", "d-8", "d-9"] {
            #expect(RemoteDocuments.document("b1", ref: ref(id), support: support) == nil, "\(id)")
        }
        #expect(RemoteDocuments.document("b9", ref: ref("d-1"), support: support) == nil)
        // The id 7 and the id "7" are two documents, with two references.
        #expect(RemoteDocuments.ref(.int(7)) != RemoteDocuments.ref(.str("7")))
    }

    @Test func theLinesUnderABriefsTitleAreItsOpeningWords() {
        #expect(RemoteDocuments.opening("# Title\n\n| a | b |\n|---|---|\n\nFirst line.\nSecond line.") == "First line. Second line.")
        #expect(RemoteDocuments.opening("") == "" && RemoteDocuments.opening("---\nno end of front matter") == "no end of front matter")
        // The marks of bold, italics and code are left out; a star inside a word stays.
        #expect(RemoteDocuments.opening("Five things, *in order*: the **reserve**, `lift`, _so_ first_name and 2*3. ** *") == "Five things, in order: the reserve, lift, so first_name and 2*3.")
        // A file from another system ends its lines with a return and a newline.
        #expect(RemoteDocuments.opening("---\r\ntitle: x\r\n---\r\n# Title\r\n\r\nFirst line.\r\nSecond.") == "First line. Second.")
        // A kind says "brief" in a word of its own.
        func brief(_ kind: String) -> Bool { RemoteDocuments.Record(.obj([("id", .str("d")), ("path", .str("a/b.md")), ("kind", .str(kind))]))?.isBrief == true }
        #expect(brief("brief") && brief("Meeting Brief") && brief("briefing") && !brief("debrief") && !brief("letter"))
        let long = RemoteDocuments.opening(String(repeating: "word ", count: 200))
        #expect(long.hasSuffix("…") && long.count <= RemoteDocuments.summaryLength + 1)
    }
}
