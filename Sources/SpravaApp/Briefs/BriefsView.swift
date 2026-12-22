import AppKit
import BinderFormat
import Services
import Shelf
import SpravaKit
import SwiftUI

/// The briefs of every binder on the Shelf, as the Briefs page lists them, and the text of the one being read.
/// They are the briefs a remote page lists, found by the same rule (`RemoteDocuments.briefs(of:)`): a document
/// whose kind says "brief", or one kept under `briefs/`, in Markdown or plain text. The files are read off the main
/// thread; an answer that comes back after a newer one was asked for is dropped.
@MainActor
final class BriefsModel: ObservableObject {
    typealias Brief = RemoteDocuments.Brief

    @Published private(set) var briefs: [Brief] = []
    /// False until the first list has come back, so the page does not say "none" while it reads.
    @Published private(set) var loaded = false
    @Published var query = ""
    @Published var selected: Brief.ID? { didSet { if selected != nil { picked = true }; if selected != oldValue { read() } } }
    /// Whether a brief was ever picked, by the page or by the person: the page picks one only once.
    private var picked = false
    /// The text of the selected brief as the reader shows it; nil while it is read, and when `missing`.
    @Published private(set) var text: Shown?
    /// The selected brief's file has gone, or is no longer text, since the list was made.
    @Published private(set) var missing = false

    private var listing = 0, reading = 0
    private let list: @Sendable ([(folder: URL, teka: Teka)]) -> [Brief]
    private let body: @Sendable (Brief) -> String?

    /// A brief's text as the reader shows it. A brief is a file a binder was sent or its assistant wrote, of up to
    /// a megabyte, and the reader draws it on the main thread: so only its start is formed as Markdown (a view for
    /// each heading, paragraph and list item), a further stretch is shown as plain text, and past that the page
    /// says where the rest is. Nothing here limits the file; Open shows all of it.
    struct Shown: Equatable, Sendable {
        /// The most lines formed as Markdown and the most shown plain, and the most text of each in UTF-8 bytes.
        /// Measured with the app's offscreen snapshot: 48,000 short lines of plain text took three seconds to lay
        /// out, and these bounds take about half a second at their worst.
        static let formedLines = 1_500, formedBytes = 64 * 1024, plainLines = 2_000, plainBytes = 192 * 1024
        let formed: String, plain: String
        /// Whether the file goes on past what is shown.
        let cut: Bool

        init(_ text: String, markdown: Bool) {
            // A file from another system ends its lines with a return and a newline, which the Markdown reader
            // would take for one long line.
            let text = text.replacingOccurrences(of: "\r\n", with: "\n")
            var formed = Substring(), rest = text[...]
            if markdown {
                // Whole lines, until the count of lines that say something or the size is reached. A line and an
                // empty line are what the Markdown reader takes for them (`ReplyMarkdown.blocks`), and it makes at
                // most one view for each line that is not empty.
                var lines = 0, end = text.startIndex, bytes = 0
                while end < text.endIndex, lines < Self.formedLines {
                    let next = text[end...].firstIndex(of: "\n").map { text.index(after: $0) } ?? text.endIndex
                    bytes += text[end..<next].utf8.count
                    if bytes > Self.formedBytes { break }
                    let line = text[end..<next]
                    if !(line.last == "\n" ? line.dropLast() : line).trimmingCharacters(in: .whitespaces).isEmpty { lines += 1 }
                    end = next
                }
                formed = text[..<end]; rest = text[end...]
            }
            // The plain stretch ends at a character's edge, on a line's end when one is near, and holds so many lines.
            var plain = rest
            if rest.utf8.count > Self.plainBytes {
                // Back to the first byte of a letter's code, three bytes at most: a letter with marks on it may be
                // cut between two of them, which shows as it is.
                var end = rest.utf8.index(rest.utf8.startIndex, offsetBy: Self.plainBytes)
                while end > rest.startIndex, rest.utf8[end] & 0xC0 == 0x80 { end = rest.utf8.index(before: end) }
                plain = rest[..<end]
                if let line = plain.lastIndex(where: \.isNewline), plain[line...].utf8.count < 4_096 { plain = plain[...line] }
            }
            var lines = 0
            if let last = plain.indices.first(where: { index in
                if plain[index].isNewline { lines += 1 }
                return lines == Self.plainLines
            }) { plain = plain[...last] }
            self.formed = String(formed); self.plain = String(plain)
            cut = plain.endIndex < rest.endIndex
        }
    }

    init(list: @escaping @Sendable ([(folder: URL, teka: Teka)]) -> [Brief] = { RemoteDocuments.briefs(of: $0) },
         body: @escaping @Sendable (Brief) -> String? = { RemoteDocuments.text(of: $0) }) {
        self.list = list
        self.body = body
    }

    var selectedBrief: Brief? { briefs.first { $0.id == selected } }

    /// Reads the list again from the binders on the Shelf. The brief being read stays selected while it is still
    /// listed, and its text is read again, since its file may have changed.
    func load(_ rows: [ShelfRow]) async {
        listing += 1
        let mine = listing, list = self.list
        let binders = rows.filter { !$0.archived }.map { (folder: $0.folder, teka: $0.teka) }
        let found = await Task.detached(priority: .userInitiated) { list(binders) }.value
        guard mine == listing else { return }
        let names = Dictionary(rows.map { ($0.folder, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        briefs = found.map { brief in
            var result = brief
            result.binder = names[brief.folder] ?? brief.binder
            return result
        }
        loaded = true
        if selected != nil { if selectedBrief == nil { selected = nil } else { read(keeping: true) } }
        // The page opens on the newest brief, so the one most likely wanted is already there to read.
        else if !picked { selected = found.first?.id }
    }

    /// Reads the selected brief's text. `keeping` leaves the text on the page meanwhile, for a read that only
    /// brings it up to date.
    private func read(keeping: Bool = false) {
        reading += 1
        let mine = reading, body = self.body
        if !keeping { text = nil; missing = false }
        guard let brief = selectedBrief else { text = nil; missing = false; return }
        Task {
            let markdown = !["txt", "text"].contains(brief.file.pathExtension.lowercased())
            let found = await Task.detached(priority: .userInitiated) { body(brief).map { Shown($0, markdown: markdown) } }.value
            guard mine == self.reading else { return }
            self.text = found
            self.missing = found == nil
        }
    }

    /// Lower case, without accents, so "resume" finds "Résumé".
    static func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// Whether a brief holds every word of what was typed: in its title, its binder's name, its kind or the lines
    /// under its title.
    static func matches(_ brief: Brief, _ query: String) -> Bool {
        let words = fold(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let text = fold([brief.title, brief.binder, brief.kind ?? "", brief.summary].joined(separator: "\n"))
        return words.allSatisfy { text.contains($0) }
    }

    /// The briefs the page shows for what was typed: the current ones, then the earlier ones, each the newest first
    /// as the list came.
    static func shown(_ briefs: [Brief], query: String) -> (current: [Brief], earlier: [Brief]) {
        let found = briefs.filter { matches($0, query) }
        return (found.filter(\.current), found.filter { !$0.current })
    }

    /// A brief's day as its row says it: "Today", "Nov 6 · 3 days ago", "Nov 9 · in 2 days".
    static func dayLine(_ day: CalendarDate?, today: CalendarDate) -> String? {
        guard let day else { return nil }
        let away = today.days(to: day)
        switch away {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return TodoDates.label(day, today: today) + (away < 0 ? " · \(-away) days ago" : " · in \(away) days")
        }
    }

    /// What stands under a brief's title: its binder, its kind when that says more than "brief", its day and its size.
    static func facts(_ brief: Brief, today: CalendarDate, binder: Bool = true) -> String {
        var parts: [String] = binder ? [brief.binder] : []
        if let kind = brief.kind, fold(kind) != "brief" { parts.append(kind) }
        if let day = dayLine(brief.day, today: today) { parts.append(day) }
        parts.append(size(brief.bytes))
        return parts.joined(separator: " · ")
    }

    /// A file's size in the same words on every Mac: "640 bytes", "2 KB", "1.2 MB".
    static func size(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) bytes" }
        if bytes < 1024 * 1024 { return "\((bytes + 512) / 1024) KB" }
        return String(format: "%.1f MB", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / (1024 * 1024))
    }
}

/// The Briefs page: every binder's briefs in one list, the current ones first, a search, and the brief that is
/// picked beside the list, as text. A brief is read here; it is changed where it is written, by asking its binder's
/// assistant or in another program ("Open").
struct BriefsView: View {
    @ObservedObject var model: BriefsModel
    let rows: [ShelfRow]
    let today: CalendarDate
    /// When the Shelf last read its binders: the list is read again after each time.
    let refreshed: Date?
    let open: (URL) -> Void

    var body: some View {
        HSplitView {
            list.frame(minWidth: 280, idealWidth: 360, maxWidth: 520, maxHeight: .infinity)
            reader.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: refreshed) { await model.load(rows) }
    }

    private var list: some View {
        let shown = BriefsModel.shown(model.briefs, query: model.query)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Briefs").font(.title2.bold())
                    if model.loaded, !model.briefs.isEmpty {
                        Text("\(model.briefs.filter(\.current).count) current, \(model.briefs.count) in all").foregroundStyle(.secondary)
                    }
                }
                TextField("Search briefs", text: $model.query).textFieldStyle(.roundedBorder)
            }
            .padding([.horizontal, .top], 16).padding(.bottom, 8)
            if !model.loaded {
                ProgressView().controlSize(.small).padding(16)
                Spacer()
            } else if model.briefs.isEmpty {
                Text("No briefs yet. Ask a binder's assistant for one, such as \u{201C}prepare a brief for tonight's meeting\u{201D}, and it is listed here. A document filed with the kind \u{201C}brief\u{201D}, or kept in a binder's briefs folder, is listed too.")
                    .foregroundStyle(.secondary).padding(16)
                Spacer()
            } else if shown.current.isEmpty && shown.earlier.isEmpty {
                Text("No brief has those words.").foregroundStyle(.secondary).padding(16)
                Spacer()
            } else {
                List(selection: $model.selected) {
                    if !shown.current.isEmpty { Section("Current") { ForEach(shown.current) { row($0).tag($0.id) } } }
                    if !shown.earlier.isEmpty { Section("Earlier") { ForEach(shown.earlier) { row($0).tag($0.id) } } }
                }
                .listStyle(.inset)
            }
        }
    }

    private func row(_ brief: BriefsModel.Brief) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(brief.title).fontWeight(.semibold).lineLimit(2)
            Text(BriefsModel.facts(brief, today: today)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if !brief.summary.isEmpty { Text(brief.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder private var reader: some View {
        if let brief = model.selectedBrief {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(brief.title).font(.title2.bold()).textSelection(.enabled)
                        Spacer(minLength: 10)
                        Button("Open") { NSWorkspace.shared.open(brief.file) }.fixedSize()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([brief.file]) }.fixedSize()
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Button(brief.binder) { open(brief.folder) }.buttonStyle(.link).lineLimit(1).fixedSize()
                        Text("· " + BriefsModel.facts(brief, today: today, binder: false)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Divider()
                    if let text = model.text {
                        // Markdown as the conversation shows a reply; plain text, and what follows the part that
                        // is formed, as it was written.
                        if !text.formed.isEmpty { ReplyText(text: text.formed, folder: brief.folder) }
                        if !text.plain.isEmpty { Text(verbatim: text.plain).font(.system(size: 14)).textSelection(.enabled) }
                        if text.cut {
                            Text("The rest of this brief is not shown here. Open shows all of it.").foregroundStyle(.secondary)
                        }
                    } else if model.missing {
                        Text("This brief cannot be shown: its file was moved or removed, or it is no longer text.").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(20)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(model.loaded && model.briefs.isEmpty ? "" : "Pick a brief to read it.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
