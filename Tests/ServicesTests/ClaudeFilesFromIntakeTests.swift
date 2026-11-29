import BinderFormat
import BinderStore
import Brains
import CaptureTestSupport
import Foundation
@testable import Services
import SpravaKit
import SpravaTestSupport
import Testing

/// The binder's Claude files what the person leaves in intake/ (decisions.md D54). The person drops it at the front
/// desk; the agent decides where it belongs and files it. Files and names are invented.
@Suite struct ClaudeFilesFromIntakeTests {
    typealias Turn = ClaudeTodoToolsTests.Turn
    typealias Conversation = ClaudeTodoToolsTests.Conversation

    func drop(_ s: PSetup, _ path: String, _ text: String = "an invented scan") throws {
        let url = s.folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ s: PSetup, _ path: String) -> String? {
        (try? Data(contentsOf: s.folder.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }
    func record(_ s: PSetup, _ path: String) -> JSONObject? {
        Teka.read(s.folder).catalog?["documents"]?.arrayValue?.first { $0["path"] == .string(path) }?.objectValue
    }

    // The tool refused every path under intake/, and the session was told never to file what is there, so the person
    // was sent to file each arrival by hand.
    @Test func aFileLeftInIntakeIsMovedToItsPlaceAndCatalogued() throws {
        let s = try pSetup(), turn = try Turn(s)
        try drop(s, "intake/Старі фото/знімок 001.jpg", "an invented photo")
        let answer = turn.call("file_document", [("from", .str("intake/Старі фото/знімок 001.jpg")), ("path", .str("documents/photos/1968/знімок 001.jpg")),
                                                 ("title", .str("Invented family photo, 1968")), ("date", .str("1968-07-01")), ("kind", .str("photo"))])
        #expect(!answer.refused, "\(answer.content)")
        #expect(read(s, "documents/photos/1968/знімок 001.jpg") == "an invented photo" && read(s, "intake/Старі фото/знімок 001.jpg") == nil)
        let filed = try #require(record(s, "documents/photos/1968/знімок 001.jpg"))
        #expect(filed["title"] == .str("Invented family photo, 1968") && filed["kind"] == .str("photo") && filed["sensitivity"] == .str("private"))
        #expect(filed["sha256"]?.stringValue == DocumentPaths.sha256(of: s.folder.appendingPathComponent("documents/photos/1968/знімок 001.jpg")))
        // The turn's record says where it came from.
        let change = try #require(try turn.history.documentChanges(forTurn: turn.record.turnID)?.changes.first)
        #expect(change.verb == .filed && change.from == "intake/Старі фото/знімок 001.jpg" && change.to == "documents/photos/1968/знімок 001.jpg")
        // A file that sits where it belongs is still filed where it is.
        try drop(s, "documents/notes/summary.md", "an invented summary")
        #expect(!turn.call("file_document", [("path", .str("documents/notes/summary.md")), ("title", .str("Invented summary"))]).refused)
    }

    @Test func whatCannotBeFiledStaysInIntake() throws {
        let s = try pSetup(), turn = try Turn(s)
        try drop(s, "intake/scan.pdf"); try drop(s, "documents/taken.pdf", "already here"); try drop(s, "work/draft.md")
        let filedBefore = Teka.read(s.folder).catalog?["documents"]?.arrayValue?.count
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: s.folder.appendingPathComponent("linked"), withDestinationURL: outside)
        let refused: [[(String, JSONValue)]] = [
            [("from", .str("intake/scan.pdf")), ("path", .str("documents/taken.pdf")), ("title", .str("Invented scan"))],      // never replaces
            [("from", .str("intake/scan.pdf")), ("path", .str("intake/kept/scan.pdf")), ("title", .str("Invented scan"))],     // no document lives in intake/
            [("from", .str("intake/scan.pdf")), ("path", .str("linked/scan.pdf")), ("title", .str("Invented scan"))],          // a link leads nowhere
            [("from", .str("intake/absent.pdf")), ("path", .str("documents/absent.pdf")), ("title", .str("Invented scan"))],
            [("from", .str("work/draft.md")), ("path", .str("documents/draft.md")), ("title", .str("Invented draft"))],        // from is for intake/
            [("from", .str("intake/../catalog.json")), ("path", .str("documents/c.json")), ("title", .str("Invented"))],
            [("from", .str("intake/scan.pdf")), ("path", .str("documents/.env")), ("title", .str("Invented"))],
            [("from", .str("intake/scan.pdf")), ("path", .str("documents/scan.pdf"))],                                         // no title
        ]
        for fields in refused {
            let answer = turn.call("file_document", fields)
            #expect(answer.refused, "\(fields.map { "\($0.0)=\($0.1)" })")
            #expect(read(s, "intake/scan.pdf") == "an invented scan")
        }
        #expect(read(s, "documents/taken.pdf") == "already here" && read(s, "work/draft.md") != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(Teka.read(s.folder).catalog?["documents"]?.arrayValue?.count == filedBefore)
    }

    @Test func aBatchFilesManyAndStopsAtTheFirstRefusal() throws {
        let s = try pSetup(), turn = try Turn(s)
        for n in 1...5 { try drop(s, "intake/album/p\(n).jpg", "invented photo \(n)") }
        func item(_ n: Int, to path: String? = nil) -> JSONValue {
            .obj([("from", .str("intake/album/p\(n).jpg")), ("path", .str(path ?? "documents/album/p\(n).jpg")), ("title", .str("Invented album page \(n)")), ("kind", .str("photo"))])
        }
        let all = turn.call("file_documents", [("documents", .array([item(1), item(2), item(3)]))])
        #expect(!all.refused && all.content["ok"] == .bool(true) && all.content["filed"] == .int(3), "\(all.content)")
        #expect((1...3).allSatisfy { record(s, "documents/album/p\($0).jpg") != nil && read(s, "intake/album/p\($0).jpg") == nil })
        // The second of these would replace a file: the first is filed, the batch stops, the rest stay in intake/.
        let part = turn.call("file_documents", [("documents", .array([item(4), item(5, to: "documents/album/p1.jpg"), item(5)]))])
        #expect(part.content["ok"] == .bool(false) && part.content["filed"] == .int(1) && part.content["stopped_at"] == .int(1), "\(part.content)")
        #expect(part.content["message"]?.stringValue?.contains("already filed") == true)
        #expect(record(s, "documents/album/p4.jpg") != nil && read(s, "intake/album/p5.jpg") == "invented photo 5" && read(s, "documents/album/p1.jpg") == "invented photo 1")
        // Nothing to file, or more than a call takes, is refused whole.
        #expect(turn.call("file_documents", [("documents", .array([]))]).refused)
        #expect(turn.call("file_documents", [("documents", .array(Array(repeating: item(5), count: ClaudeDocumentTools.maximumBatch + 1)))]).refused)
        // Each counts against the turn like one filing.
        let few = try Turn(s, caps: .init(changes: 1))
        try drop(s, "intake/album/q1.jpg"); try drop(s, "intake/album/q2.jpg")
        let capped = few.call("file_documents", [("documents", .array([
            .obj([("from", .str("intake/album/q1.jpg")), ("path", .str("documents/album/q1.jpg")), ("title", .str("Invented q1"))]),
            .obj([("from", .str("intake/album/q2.jpg")), ("path", .str("documents/album/q2.jpg")), ("title", .str("Invented q2"))])]))])
        #expect(capped.content["filed"] == .int(1) && read(s, "intake/album/q2.jpg") != nil)
    }

    // Through a whole turn: Undo takes the record away and puts the file back where the person left it.
    @Test func undoOfTheTurnReturnsTheFileToIntake() async throws {
        let c = try await Conversation()
        try drop(c.s, "intake/letter.pdf", "an invented letter")
        let (turn, done) = try await c.turn("File what I left in intake.") { tools in
            _ = tools?.call("file_document", .init([(key: "from", value: .str("intake/letter.pdf")), (key: "path", value: .str("documents/letters/letter.pdf")),
                                                    (key: "title", value: .str("Invented letter")), (key: "kind", value: .str("letter"))]))
        }
        #expect(done["phase"] == .str("replied"))
        #expect(read(c.s, "documents/letters/letter.pdf") == "an invented letter" && read(c.s, "intake/letter.pdf") == nil)
        #expect(record(c.s, "documents/letters/letter.pdf") != nil)
        #expect(done["changes"]?["summary"] == .str("Filed 1 document: Invented letter"))
        #expect(try await c.request("chat_undo", [("turn_id", .str(turn))])["undone"] == .bool(true))
        #expect(read(c.s, "intake/letter.pdf") == "an invented letter" && read(c.s, "documents/letters/letter.pdf") == nil)
        // The folder made for it goes with it.
        #expect(!FileManager.default.fileExists(atPath: c.s.folder.appendingPathComponent("documents/letters").path))
        #expect(record(c.s, "documents/letters/letter.pdf") == nil)
    }

    // The person put another file at the old place since: Undo replaces nothing, and names what stayed.
    @Test func undoLeavesAFilingWhosePlaceInIntakeIsTaken() throws {
        let s = try pSetup(), turn = try Turn(s)
        try drop(s, "intake/scan.pdf", "the first invented scan")
        #expect(!turn.call("file_document", [("from", .str("intake/scan.pdf")), ("path", .str("documents/scan.pdf")), ("title", .str("Invented scan"))]).refused)
        try drop(s, "intake/scan.pdf", "a second invented scan")
        let left = try ClaudeDocumentTools.undo(turn: turn.record.turnID, folder: s.folder, history: turn.history, writer: turn.writer)
        #expect(left == ["Invented scan"])
        #expect(read(s, "intake/scan.pdf") == "a second invented scan" && read(s, "documents/scan.pdf") == "the first invented scan")
        // What stayed is whole: the file keeps its record.
        #expect(record(s, "documents/scan.pdf")?["title"] == .str("Invented scan"))
        #expect(try turn.history.documentChanges(forTurn: turn.record.turnID)?.undone == false)
        // Once the place is free, Undo again takes it back.
        try FileManager.default.removeItem(at: s.folder.appendingPathComponent("intake/scan.pdf"))
        #expect(try ClaudeDocumentTools.undo(turn: turn.record.turnID, folder: s.folder, history: turn.history, writer: turn.writer).isEmpty)
        #expect(read(s, "intake/scan.pdf") == "the first invented scan" && read(s, "documents/scan.pdf") == nil)
        #expect(record(s, "documents/scan.pdf") == nil)
    }

    // A file where a folder of intake/ should be stops the return as well, before the record is touched.
    @Test func undoKeepsTheRecordWhenTheWayBackIsNotAFolder() throws {
        let s = try pSetup(), turn = try Turn(s)
        try drop(s, "intake/album/page.jpg", "an invented page")
        #expect(!turn.call("file_document", [("from", .str("intake/album/page.jpg")), ("path", .str("documents/page.jpg")), ("title", .str("Invented page"))]).refused)
        #expect(!FileManager.default.fileExists(atPath: s.folder.appendingPathComponent("intake/album").path))
        try drop(s, "intake/album", "a file where the folder was")
        #expect(try ClaudeDocumentTools.undo(turn: turn.record.turnID, folder: s.folder, history: turn.history, writer: turn.writer) == ["Invented page"])
        #expect(record(s, "documents/page.jpg") != nil && read(s, "documents/page.jpg") == "an invented page")
    }

    // A long recording: over what a turn's history copies (1 GiB), so it is tracked by name, size and time only. The
    // tool refused it and told the agent to send the person to the drop, which takes 512 MB. Sparse, so it takes no room.
    @Test func aFileLargerThanTheHistoryCopiesIsFiledAndUndoReturnsIt() async throws {
        let c = try await Conversation()
        let url = c.s.folder.appendingPathComponent("intake/recording.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: (1 << 30) + 1); try handle.close()
        func size(_ path: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: c.s.folder.appendingPathComponent(path).path))?[.size] as? Int }
        let (turn, done) = try await c.turn("File the recording I left in intake.") { tools in
            _ = tools?.call("file_document", .init([(key: "from", value: .str("intake/recording.mov")), (key: "path", value: .str("recordings/recording.mov")),
                                                    (key: "title", value: .str("Invented recording")), (key: "kind", value: .str("recording"))]))
        }
        #expect(done["changes"]?["summary"] == .str("Filed 1 document: Invented recording"), "\(String(describing: done["changes"]))")
        #expect(size("recordings/recording.mov") == (1 << 30) + 1 && size("intake/recording.mov") == nil)
        #expect(record(c.s, "recordings/recording.mov") != nil)
        #expect(try await c.request("chat_undo", [("turn_id", .str(turn))])["undone"] == .bool(true))
        #expect(size("intake/recording.mov") == (1 << 30) + 1 && size("recordings/recording.mov") == nil)
        #expect(record(c.s, "recordings/recording.mov") == nil)
    }

    @Test func theSessionIsToldIntakeIsItsToFile() {
        let rule = ClaudeConversationPolicy.documentRule(true)
        #expect(rule.contains("What the person leaves in intake/ is yours to file") && rule.contains("file_documents"))
        #expect(!rule.contains("Never file what is in intake"))
        #expect(rule.contains("never tell the person to file it themselves"))
        // The recipe that kept names whole in a check with invented archives: ditto for UTF-8 names, python3 for old code pages.
        #expect(rule.contains("ditto -x -k") && rule.contains("cp866") && rule.contains("cp1251") && rule.contains("0x800"))
        #expect(Set(ClaudeDocumentTools.tools.map(\.name)) == ClaudeDocumentTools.names)
    }
}
