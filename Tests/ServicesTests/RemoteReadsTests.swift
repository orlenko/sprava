import BinderFormat
import BinderStore
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// The reads of the remote pages: the binders by id, one binder's state, and every binder's to-dos. Invented data only.
@Suite struct RemoteReadsTests {
    let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-reads-" + UUID().uuidString)
    /// 2026-10-07, noon, in UTC.
    let noon = Date(timeIntervalSince1970: 1_791_374_400)

    init() throws { try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true) }

    /// An invented binder on the shelf, adopted or not, with an id or not.
    func binder(_ name: String, adopted: Bool = true, onShelf: Bool = true, id: Bool = true) throws -> URL {
        let folder = try makeTeka(fixture: "sprava-v0", folderName: name)
        if adopted {
            try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([("device", .string("invented-mac"))]), now: noon)
        }
        if onShelf { try ShelfStore(supportDirectory: support).add(folder) }
        if id {
            let url = support.appendingPathComponent("binder-ids.json")
            var ids = try BinderIDs.load(url)
            _ = ids.id(for: folder)
            try ids.save(url)
        }
        return folder
    }

    func card(in folder: URL) throws {
        let actor = JSONObject([(key: "kind", value: .str("clerk")), (key: "client", value: .str("t"))])
        let item = JSONValue.obj([("id", .str("$new:1")), ("title", .str("Invented task")), ("status", .str("open")),
                                  ("priority", .str("normal")), ("no_deadline", .bool(true))])
        let card = Proposal.make(title: "Invented card", actor: actor,
                                 ops: [JSONObject([(key: "op", value: .str("add_item")), (key: "args", value: .obj([("item", item)]))])],
                                 provenance: JSONObject(), now: noon)
        try ProposalStore.save(card, in: folder)
    }

    func text(_ value: JSONObject) -> String { JSONWriter.compact(.object(value)) }

    @Test func displayNamesFollowTheIDAndCannotRedirectGeneral() throws {
        let first = try binder("garden")
        let second = try binder("general-2")
        _ = try GeneralBinder(support: support).ensure { second }
        let store = ShelfStore(supportDirectory: support)
        try store.setDisplayName("General", for: first)
        try store.setDisplayName("📬 Ideas", for: second)
        let board = RemoteReads.todos(support: support)
        #expect(board["general"] == .str("b2"))
        #expect(board["binders"]?.arrayValue?.first { $0["id"] == .str("b2") }?["name"] == .str("📬 Ideas"))
        #expect(RemoteReads.binder("b2", support: support)?["name"] == .str("📬 Ideas"))
        #expect(RemoteDocuments.documents("b2", support: support)?["name"] == .str("📬 Ideas"))
        #expect(RemoteReads.folder(of: "b1", support: support)?.path == first.path)
        #expect(!text(board).contains(second.path))
    }

    @Test func theListNamesEachBinderByItsIdAndNeverByAPath() throws {
        let first = try binder("estate-example")
        let second = try binder("invented-garden", adopted: false)
        _ = try binder("invented-new", id: false)
        try card(in: first)

        let list = RemoteReads.binders(support: support, now: noon, timeZone: utc)
        #expect(list["today"] == .str("2026-10-07"))
        #expect(list["unlisted"] == .int(1) && list["note"] == nil)
        let rows = try #require(list["binders"]?.arrayValue)
        #expect(Set(rows.compactMap { $0["id"]?.stringValue }) == ["b1", "b2"])
        let one = try #require(rows.first { $0["id"] == .str("b1") })
        #expect(one["name"] == .str("estate-example") && one["writable"] == .bool(true) && one["state"] == nil)
        #expect(one["cards"] == .int(1))
        // The fixture on 2026-10-07: one due within the week, two later, one to nudge, one waiting, one hidden.
        #expect(one["counts"] == .obj([("next7", .int(1)), ("later", .int(2)), ("nudge", .int(1)), ("waiting", .int(1))]))
        let two = try #require(rows.first { $0["id"] == .str("b2") })
        #expect(two["writable"] == .bool(false) && two["state"] == .str("Not adopted by Sprava yet") && two["cards"] == .int(0))
        // No folder path, in whole or in part, goes to a page.
        let sent = text(list)
        for folder in [first, second] {
            #expect(!sent.contains(folder.path) && !sent.contains(folder.deletingLastPathComponent().lastPathComponent))
        }
        #expect(!sent.contains(support.path))
    }

    @Test func oneBinderIsItsToDosByBucket() throws {
        let folder = try binder("estate-example")
        let state = try #require(RemoteReads.binder("b1", support: support, now: noon, timeZone: utc))
        #expect(state["id"] == .str("b1") && state["name"] == .str("estate-example") && state["today"] == .str("2026-10-07"))
        let buckets = try #require(state["buckets"]?.arrayValue)
        #expect(buckets.compactMap { $0["bucket"]?.stringValue } == ["next7", "later", "nudge", "waiting"])
        #expect(buckets.compactMap { $0["title"]?.stringValue } == ["Next 7 days", "Later", "Nudge", "Waiting"])
        let ids = buckets.map { ($0["items"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue } }
        #expect(ids == [["estate-example-2026-007"], ["estate-example-2026-009", "estate-example-2026-010"],
                        ["estate-example-2026-012"], ["estate-example-2026-008"]])
        // An item is passed whole, as the catalog holds it.
        let item = try #require(buckets.first?["items"]?.arrayValue?.first)
        #expect(item["title"] == .str("File the estate inventory with the notary") && item["due"] == .str("2026-10-10"))
        #expect(state["hidden"] == .int(1) && state["closed"]?.arrayValue != nil)
        #expect(!text(state).contains(folder.path))

        // What the page shows is the catalog as it is now.
        var catalog = try #require(try JSONParser.parse(try Data(contentsOf: folder.appendingPathComponent("catalog.json"))).value.objectValue)
        var meta = try #require(catalog["meta"]?.objectValue)
        meta.set("description", .str("An invented description"))
        catalog.set("meta", .object(meta))
        try Data(JSONWriter.pretty(.object(catalog)).utf8).write(to: folder.appendingPathComponent("catalog.json"))
        #expect(RemoteReads.binder("b1", support: support, now: noon, timeZone: utc)?["description"] == .str("An invented description"))
    }

    /// Every binder's open to-dos in one list: the groups of the app's To-dos page, each item with its binder's id.
    @Test func everyBindersToDosAreOneListByGroup() throws {
        let first = try binder("estate-example")
        let second = try binder("invented-garden", adopted: false)
        // In the second binder the instalment is due on the day the appraisal is.
        let url = second.appendingPathComponent("catalog.json")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        try Data(text.replacingOccurrences(of: "2026-11-14", with: "2026-10-15").utf8).write(to: url)

        let board = RemoteReads.todos(support: support, now: noon, timeZone: utc)
        #expect(board["today"] == .str("2026-10-07"))
        let groups = try #require(board["groups"]?.arrayValue)
        // Nudge and Waiting are one group; a group with nothing in it is left out.
        #expect(groups.compactMap { $0["group"]?.stringValue } == ["next7", "waiting", "later"])
        #expect(groups.compactMap { $0["title"]?.stringValue } == ["Next 7 days", "Waiting", "Later"])
        func rows(_ group: Int) -> [String] {
            (groups[group]["items"]?.arrayValue ?? []).map { entry in
                let id = entry["item"]?["id"]?.stringValue ?? ""
                return "\(entry["binder"]?.stringValue ?? "") \(entry["bucket"]?.stringValue ?? "") \(id.suffix(3))"
            }
        }
        // The same to-do in two binders of one name (the fixture's): the binder's id decides.
        #expect(rows(0) == ["b1 next7 007", "b2 next7 007"])
        // By the day to follow up, so what is to nudge comes before what still waits.
        #expect(rows(1) == ["b1 nudge 012", "b2 nudge 012", "b1 waiting 008", "b2 waiting 008"])
        // By the day due, then priority: high before normal on the same day, across binders.
        #expect(rows(2) == ["b1 later 009", "b2 later 009", "b2 later 010", "b1 later 010"])
        // An item is passed whole, as the catalog holds it.
        #expect(groups[0]["items"]?.arrayValue?.first?["item"]?["title"] == .str("File the estate inventory with the notary"))
        // The binders a row names, by the name each catalog gives, and whether a to-do can be added to each.
        let named = (board["binders"]?.arrayValue ?? []).map(JSONWriter.compact).sorted()
        #expect(named == [#"{"id":"b1","name":"estate-example","writable":true}"#, #"{"id":"b2","name":"estate-example","writable":false}"#])
        // The places open items name: not `@anywhere`, and not the place of a hidden item.
        #expect(board["contexts"] == .array([.str("@computer"), .str("@online")]))
        let sent = self.text(board)
        for folder in [first, second] { #expect(!sent.contains(folder.path)) }
        #expect(!sent.contains(support.path))
    }

    @Test func aShelfWithNothingOpenIsAnEmptyList() throws {
        let board = RemoteReads.todos(support: support, now: noon, timeZone: utc)
        #expect(board["groups"] == .array([]) && board["binders"] == .array([]) && board["contexts"] == .array([]))
    }

    @Test func anIdReachesABinderOnTheShelfOrNothing() throws {
        let folder = try binder("estate-example")
        // A folder Sprava once gave an id that is not on the shelf now.
        let gone = try binder("invented-gone", onShelf: false)
        let ids = try BinderIDs.load(support.appendingPathComponent("binder-ids.json"))
        #expect(ids.byPath[gone.standardizedFileURL.path] == "b2")

        #expect(RemoteReads.folder(of: "b1", support: support)?.standardizedFileURL == folder.standardizedFileURL)
        #expect(RemoteReads.folder(of: "b2", support: support) == nil)
        #expect(RemoteReads.binder("b2", support: support, now: noon, timeZone: utc) == nil)
        #expect(RemoteReads.binder("b3", support: support, now: noon, timeZone: utc) == nil)
        for text in ["", "b", "b0", "b01", "B1", "1", "b1 ", " b1", "b1/..", "../b1", "b1\n", "b1234567890", "b-1", "b１", folder.path] {
            #expect(!RemoteReads.isID(text))
            #expect(RemoteReads.folder(of: text, support: support) == nil)
            #expect(RemoteReads.binder(text, support: support, now: noon, timeZone: utc) == nil)
        }
        #expect(RemoteReads.isID("b1") && RemoteReads.isID("b123456789"))
    }

    @Test func idsThatCannotBeReadShowNoBinderAndSaySo() throws {
        _ = try binder("estate-example")
        try Data("{ not the ids".utf8).write(to: support.appendingPathComponent("binder-ids.json"))
        let list = RemoteReads.binders(support: support, now: noon, timeZone: utc)
        #expect(list["binders"] == .array([]) && list["unlisted"] == .int(1))
        #expect(list["note"] == .str("The list of binders could not be read on the Mac."))
        #expect(RemoteReads.binder("b1", support: support, now: noon, timeZone: utc) == nil)
    }
}
