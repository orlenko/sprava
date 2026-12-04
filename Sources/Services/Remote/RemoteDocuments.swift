import BinderFormat
import CryptoKit
import Darwin
import Foundation
import SpravaKit

/// What a remote page reads of the documents (docs/remote.md section 4): the briefs of every binder, one binder's
/// document records, and the text of one document that is text. Reads only: nothing here writes, so they run off
/// the single writer's queue, as the reads of `RemoteReads` do.
///
/// A page names a document by a reference made from its id (`ref`), never by its path or its id, so nothing of a
/// binder's naming goes into a page's address. The file a record names is opened from the binder's folder down
/// with no symbolic link on the way, and only as text of at most `textLimit` bytes.
public enum RemoteDocuments {
    /// The largest document a page is given as text.
    static let textLimit = 1 << 20
    /// How many of a binder's documents one answer lists, the newest first.
    static let listLimit = 1_000
    /// How many briefs one answer lists, the newest first.
    static let briefLimit = 200
    /// The length of the lines shown under a brief's title, in characters.
    static let summaryLength = 280
    /// The files a page shows as text, by the ending of their names.
    static let textTypes: Set<String> = ["md", "markdown", "txt", "text"]

    /// One record of `documents[]` that names a file.
    struct Record {
        let ref: String, id: ItemID, title: String, path: String, kind: String?, date: CalendarDate?, summary: String?

        init?(_ value: JSONValue) {
            guard let raw = value.objectValue, let id = ItemID(raw["id"]), let given = raw["id"],
                  case .string(let path)? = raw["path"], !path.isEmpty else { return nil }
            self.id = id
            self.path = path
            ref = RemoteDocuments.ref(given)
            title = raw["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "(untitled)"
            kind = raw["kind"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            date = raw["date"]?.stringValue.flatMap(CalendarDate.lenient)
            summary = raw["summary"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }

        /// Whether a page can show the file as text.
        var isText: Bool { RemoteDocuments.textTypes.contains((path as NSString).pathExtension.lowercased()) }

        /// A brief: a document whose kind says so in a word of its own ("brief", "meeting brief", "briefing"; not
        /// "debrief"), or one kept under `briefs/`.
        var isBrief: Bool {
            if let kind, DocumentPaths.fold(kind).split(whereSeparator: { !$0.isLetter }).contains(where: { ["brief", "briefs", "briefing"].contains($0) }) {
                return true
            }
            return path.split(separator: "/").first.map { DocumentPaths.fold(String($0)) == "briefs" } ?? false
        }

        /// The record as a page lists it.
        var row: JSONObject {
            var out = JSONObject([("ref", .str(ref)), ("id", .str(id.description)), ("title", .str(title)), ("path", .str(path)),
                                  ("text", .bool(isText))])
            if let kind { out.set("kind", .str(kind)) }
            if let date { out.set("date", .str(date.description)) }
            return out
        }
    }

    /// The reference a page names a document by: sixteen hex digits of the SHA-256 of its id as the catalog holds it.
    static func ref(_ id: JSONValue) -> String {
        SHA256.hash(data: Data(JSONWriter.compact(id).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func records(_ teka: Teka) -> [Record] {
        (teka.catalog?["documents"]?.arrayValue ?? []).compactMap(Record.init)
    }

    /// The newest first: by the document's own date, an undated one last, then by title.
    static func newestFirst(_ a: Record, _ b: Record) -> Bool {
        if a.date != b.date {
            guard let x = a.date else { return false }
            guard let y = b.date else { return true }
            return x > y
        }
        return RemoteReads.Open.textLess(a.title, b.title)
    }

    /// The file's text and the day it was last written; nil when the record names no file a page may be given: a
    /// path that leaves the binder or goes through a dot folder or a link, a file that is not text, or one too large.
    static func text(of record: Record, in folder: URL, timeZone: TimeZone) -> (text: String, bytes: Int, written: CalendarDate?)? {
        guard record.isText, !record.path.hasPrefix("/") else { return nil }
        let segments = record.path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("~") }) else { return nil }
        let file = folder.appendingPathComponent(record.path)
        guard case .ok(let data) = SafeFile.read(file, under: folder, limit: textLimit) else { return nil }
        var info = stat()
        let written = lstat(file.path, &info) == 0
            ? CalendarDate.today(in: timeZone, now: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))) : nil
        return (String(decoding: data, as: UTF8.self), data.count, written)
    }

    /// The lines shown under a brief's title when its record has no summary: the start of its text, without the
    /// front matter, the headings and the rules.
    static func opening(_ text: String) -> String {
        // By any line end: a file written on another system ends its lines with a return and a newline.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") { lines.removeFirst(end + 1) }
        var words: [Substring] = [], length = 0
        for line in lines where !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix("---") && !line.hasPrefix("|") {
            for word in line.split(separator: " ") {
                words.append(word)
                length += word.count + 1
                if length > summaryLength { return words.dropLast().joined(separator: " ") + "…" }
            }
        }
        return words.joined(separator: " ")
    }

    /// The briefs of every binder on the shelf, the newest first: each with its binder's id, its title, kind, day,
    /// the lines under its title, its size and whether it is current. Current is a brief dated today or later, or
    /// written today or yesterday; the rest are earlier ones.
    public static func briefs(support: URL, now: Date = Date(), timeZone: TimeZone = .current) -> JSONObject {
        let today = CalendarDate.today(in: timeZone, now: now)
        let (rows, unlisted, note) = RemoteReads.shelf(support: support)
        var found: [(binder: String, record: Record)] = [], binders: [JSONValue] = []
        for (id, row) in rows where !row.archived {
            let briefs = records(row.teka).filter { $0.isBrief && $0.isText }
            if !briefs.isEmpty { binders.append(.obj([("id", .str(id)), ("name", .str(row.teka.name))])) }
            found += briefs.map { (id, $0) }
        }
        found.sort { a, b in
            if a.record.date != b.record.date || a.record.title != b.record.title { return newestFirst(a.record, b.record) }
            return RemoteReads.Open.textLess(a.binder, b.binder)
        }
        var folders: [String: URL] = [:]
        for (id, row) in rows { folders[id] = row.folder }
        var out = JSONObject([("today", .str(today.description))])
        out.set("briefs", .array(found.prefix(briefLimit).compactMap { entry -> JSONValue? in
            // A brief whose file is gone, or cannot be given to a page, is not listed: there is nothing to open.
            guard let folder = folders[entry.binder], let read = text(of: entry.record, in: folder, timeZone: timeZone) else { return nil }
            var line = entry.record.row
            line.set("binder", .str(entry.binder))
            line.set("summary", .str(entry.record.summary ?? opening(read.text)))
            line.set("bytes", .int(read.bytes))
            if let written = read.written { line.set("written", .str(written.description)) }
            let day = entry.record.date ?? read.written
            if let day { line.set("day", .str(day.description)) }
            let fresh = read.written.map { today.days(to: $0) >= -1 } ?? false
            line.set("current", .bool((entry.record.date.map { $0 >= today } ?? false) || fresh))
            return .object(line)
        }))
        out.set("binders", .array(binders))
        if found.count > briefLimit { out.set("more", .int(found.count - briefLimit)) }
        if unlisted > 0 { out.set("unlisted", .int(unlisted)) }
        if let note { out.set("note", .str(note)) }
        return out
    }

    /// One binder's document records, the newest first; nil when `id` names no binder on the shelf.
    public static func documents(_ id: String, support: URL) -> JSONObject? {
        guard let place = RemoteReads.place(of: id, support: support) else { return nil }
        let teka = Teka.read(place.folder)
        let all = records(teka).sorted(by: newestFirst)
        var out = JSONObject([("id", .str(id)), ("name", .str(teka.name))])
        out.set("documents", .array(all.prefix(listLimit).map { .object($0.row) }))
        if all.count > listLimit { out.set("more", .int(all.count - listLimit)) }
        return out
    }

    /// The text of one document of a binder, with its record; nil when `id` names no binder on the shelf or `ref`
    /// no document of it that a page may be given as text.
    public static func document(_ id: String, ref: String, support: URL, timeZone: TimeZone = .current) -> JSONObject? {
        guard let place = RemoteReads.place(of: id, support: support) else { return nil }
        let teka = Teka.read(place.folder)
        guard let record = records(teka).first(where: { $0.ref == ref }),
              let read = text(of: record, in: place.folder, timeZone: timeZone) else { return nil }
        var out = record.row
        out.set("binder", .str(id))
        out.set("name", .str(teka.name))
        out.set("body", .str(read.text))
        if let written = read.written { out.set("written", .str(written.description)) }
        return out
    }
}
