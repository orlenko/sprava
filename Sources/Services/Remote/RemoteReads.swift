import BinderFormat
import BinderStore
import Foundation
import Shelf
import SpravaKit

/// The reads the remote pages need that the app takes from disk in its own process: the binders, one binder's
/// state, and what is open in every binder (docs/remote.md section 4). Reads only: nothing here writes, in a binder
/// or in Sprava's state, so they run off the single writer's queue and a page that reloads its list holds up nothing.
///
/// A binder is named by the id Sprava keeps for it (`binder-ids.json`), never by a path. An id is resolved against
/// the binders on the shelf at that moment, so a remote request reaches a binder on the shelf or nothing.
public enum RemoteReads {
    /// The buckets a page shows, in their order (binder-v0 section 5.2).
    static let buckets: [Bucket] = [.overdue, .today, .next7, .later, .noDeadline, .nudge, .waiting]

    /// Whether `text` has the form of a binder id: `b` and a number, as `BinderIDs` gives them out.
    public static func isID(_ text: String) -> Bool {
        let digits = text.utf8.dropFirst()
        return text.utf8.first == UInt8(ascii: "b") && (1...9).contains(digits.count)
            && digits.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } && digits.first != UInt8(ascii: "0")
    }

    /// The binders on the shelf that have an id, with the id of each. A binder gets its id at the runtime's next
    /// pass after it is put on the shelf; until then it is counted in `unlisted`, not shown.
    static func shelf(support: URL) -> (rows: [(id: String, row: ShelfRow)], unlisted: Int, note: String?) {
        let snapshot = ShelfSnapshot.read(support: support)
        guard let ids = try? BinderIDs.load(support.appendingPathComponent("binder-ids.json")) else {
            return ([], snapshot.rows.count, "The list of binders could not be read on the Mac.")
        }
        var rows: [(id: String, row: ShelfRow)] = [], unlisted = 0
        for row in snapshot.rows {
            if let id = ids.byPath[row.folder.standardizedFileURL.path], isID(id) { rows.append((id, row)) } else { unlisted += 1 }
        }
        return (rows, unlisted, snapshot.note == nil ? nil : "Some binders could not be read on the Mac.")
    }

    /// The folder `id` names among the binders on the shelf now; nil for any other text.
    public static func folder(of id: String, support: URL) -> URL? { place(of: id, support: support)?.folder }

    /// Where `id` is on the shelf, found without reading any binder: every request of a page names its binder, a
    /// running turn's every second or two. The folders are the ones `Shelf.rows` lists: the registry's entries
    /// that are not archived, when the person shows the registry, then the picked folders.
    static func place(of id: String, support: URL) -> (folder: URL, source: ShelfRow.Source, displayName: String?)? {
        guard isID(id), let ids = try? BinderIDs.load(support.appendingPathComponent("binder-ids.json")) else { return nil }
        let store = ShelfStore(supportDirectory: support)
        let listing = try? store.readListing()
        for entry in ((try? store.registryForShelf()) ?? nil)?.entries ?? [] where !entry.archived {
            guard let dir = entry.workingDir else { continue }
            let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
            if ids.byPath[url.path] == id { return (url, .registry, listing?.displayNames[url.path]) }
        }
        for url in (listing?.folders ?? []).map(\.standardizedFileURL) where ids.byPath[url.path] == id { return (url, .picked, listing?.displayNames[url.path]) }
        return nil
    }

    /// The list of binders: each one's id, name, counts by bucket and the number of cards that wait.
    public static func binders(support: URL, now: Date = Date(), timeZone: TimeZone = .current) -> JSONObject {
        let today = CalendarDate.today(in: timeZone, now: now)
        let (rows, unlisted, note) = shelf(support: support)
        var out = JSONObject([("today", .str(today.description)), ("binders", .array(rows.map { .object(summary($0.id, $0.row, today, timeZone)) }))])
        if unlisted > 0 { out.set("unlisted", .int(unlisted)) }
        if let note { out.set("note", .str(note)) }
        return out
    }

    /// One binder's state: its to-dos by bucket, what was closed lately and the number of cards that wait. Nil when
    /// `id` names no binder on the shelf.
    public static func binder(_ id: String, support: URL, now: Date = Date(), timeZone: TimeZone = .current) -> JSONObject? {
        guard let place = place(of: id, support: support) else { return nil }
        let today = CalendarDate.today(in: timeZone, now: now)
        let teka = Teka.read(place.folder)
        let page = teka.nowPage(today: today, timeZone: timeZone)
        var out = summary(id, ShelfRow(folder: place.folder, source: place.source, archived: false, teka: teka, displayName: place.displayName), today, timeZone)
        out.set("today", .str(today.description))
        out.set("buckets", .array(buckets.compactMap { bucket in
            guard let items = page.items[bucket], !items.isEmpty else { return nil }
            return .obj([("bucket", .str(bucket.rawValue)), ("title", .str(bucket.title)), ("items", .array(items.map(\.raw)))])
        }))
        out.set("closed", .array(page.closed.map { entry in
            var line = JSONObject([("id", .str(entry.idText)), ("title", .str(entry.title)), ("action", .str(entry.action))])
            if let day = entry.closedOn { line.set("closed_on", .str(day.description)) }
            return .object(line)
        }))
        if page.hiddenCount > 0 { out.set("hidden", .int(page.hiddenCount)) }
        return out
    }

    /// The groups of the page that shows every binder's open items, in their order: the buckets of binder-v0
    /// section 5.2 with Nudge and Waiting together, the items to chase, as the app's To-dos page has them.
    static let groups: [(key: String, title: String, buckets: [Bucket])] = [
        ("overdue", Bucket.overdue.title, [.overdue]), ("today", Bucket.today.title, [.today]),
        ("next7", Bucket.next7.title, [.next7]), ("waiting", Bucket.waiting.title, [.nudge, .waiting]),
        ("later", Bucket.later.title, [.later]), ("no_deadline", Bucket.noDeadline.title, [.noDeadline]),
    ]

    /// What is open in every binder on the shelf, in one list: each group's items across binders, each with the id
    /// of its binder and its bucket there. `binders` names them: every binder that can be opened from a page, with
    /// whether a to-do can be added to it. `contexts` are the places the open items name, `@anywhere` aside.
    public static func todos(support: URL, now: Date = Date(), timeZone: TimeZone = .current) -> JSONObject {
        let today = CalendarDate.today(in: timeZone, now: now)
        let (rows, unlisted, note) = shelf(support: support)
        var found: [Bucket: [Open]] = [:], binders: [JSONValue] = [], contexts = Set<String>(), hidden = 0
        // An archived binder is listed and cannot be opened (`place`), so nothing of it could be changed here.
        for (id, row) in rows where !row.archived {
            let teka = row.teka, page = teka.nowPage(today: today, timeZone: timeZone)
            binders.append(.obj([("id", .str(id)), ("name", .str(row.displayName)), ("writable", .bool(teka.isAdopted && !teka.writesBlocked))]))
            hidden += page.hiddenCount
            for (bucket, items) in page.items {
                // An entry of `open_items[]` that is no object has nothing a page could show or change.
                for item in items where item.object != nil {
                    found[bucket, default: []].append(Open(binder: id, name: row.displayName, bucket: bucket, item: item))
                    contexts.formUnion(item.contexts)
                }
            }
        }
        contexts.remove("@anywhere")
        var out = JSONObject([("today", .str(today.description))])
        out.set("groups", .array(groups.compactMap { group in
            let entries = group.buckets.flatMap { found[$0] ?? [] }.sorted(by: Open.order(waiting: group.key == "waiting", dated: group.key != "no_deadline"))
            guard !entries.isEmpty else { return nil }
            return .obj([("group", .str(group.key)), ("title", .str(group.title)), ("items", .array(entries.map { entry in
                .obj([("binder", .str(entry.binder)), ("bucket", .str(entry.bucket.rawValue)), ("item", entry.item.raw)])
            }))])
        }))
        out.set("binders", .array(binders))
        // Choosing a label such as “General” must never redirect the default destination.
        if let folder = try? GeneralBinder(support: support).folder(),
           let entry = rows.first(where: { $0.row.folder.standardizedFileURL == folder.standardizedFileURL }) {
            out.set("general", .str(entry.id))
        }
        out.set("contexts", .array(contexts.sorted(by: Open.textLess).map { .str($0) }))
        if hidden > 0 { out.set("hidden", .int(hidden)) }
        if unlisted > 0 { out.set("unlisted", .int(unlisted)) }
        if let note { out.set("note", .str(note)) }
        return out
    }

    /// One open item among every binder's.
    struct Open {
        let binder: String, name: String, bucket: Bucket, item: Item

        static func textLess(_ a: String, _ b: String) -> Bool {
            Array(a.precomposedStringWithCanonicalMapping.unicodeScalars.map(\.value))
                .lexicographicallyPrecedes(b.precomposedStringWithCanonicalMapping.unicodeScalars.map(\.value))
        }

        static func rank(_ item: Item) -> Int {
            switch item.priority {
            case .high?: 0
            case .normal?: 1
            case .low?: 2
            case nil: 3
            }
        }

        /// binder-v0 section 5.2's order within a bucket, across binders: by date (the oldest first; in Waiting the
        /// day to follow up, a missing one first), then priority, title and id, then the binder's name and its id.
        static func order(waiting: Bool, dated: Bool) -> (Open, Open) -> Bool {
            { a, b in
                let x = !dated ? nil : waiting ? a.item.followUpAt : a.item.due
                let y = !dated ? nil : waiting ? b.item.followUpAt : b.item.due
                if x != y {
                    guard let x else { return waiting }
                    guard let y else { return !waiting }
                    return x < y
                }
                if rank(a.item) != rank(b.item) { return rank(a.item) < rank(b.item) }
                if a.item.titleSortKey != b.item.titleSortKey { return textLess(a.item.titleSortKey, b.item.titleSortKey) }
                if a.item.idText != b.item.idText { return textLess(a.item.idText, b.item.idText) }
                if a.name != b.name { return textLess(a.name, b.name) }
                return textLess(a.binder, b.binder)
            }
        }
    }

    private static func summary(_ id: String, _ row: ShelfRow, _ today: CalendarDate, _ timeZone: TimeZone) -> JSONObject {
        let teka = row.teka
        let page = teka.nowPage(today: today, timeZone: timeZone)
        var out = JSONObject([("id", .str(id)), ("name", .str(row.displayName))])
        if case .string(let text)? = teka.catalog?["meta"]?["description"], !text.isEmpty { out.set("description", .str(text)) }
        if row.archived { out.set("archived", .bool(true)) }
        // A binder Sprava cannot write shows what it holds and takes no change; the page says so.
        let writable = teka.isAdopted && !teka.writesBlocked
        out.set("writable", .bool(writable))
        if !writable { out.set("state", .str(teka.isAdopted ? teka.state.label : "Not adopted by Sprava yet")) }
        var counts = JSONObject()
        for bucket in buckets where page.count(bucket) > 0 { counts.set(bucket.rawValue, .int(page.count(bucket))) }
        out.set("counts", .object(counts))
        // The bounded read the app's count uses: decided cards stay in the folder for years.
        out.set("cards", .int(((try? ProposalStore.boundedList(in: row.folder)) ?? []).filter { $0.0.state == "proposed" }.count))
        return out
    }
}
