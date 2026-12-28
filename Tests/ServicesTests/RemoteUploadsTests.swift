import BinderFormat
import BinderStore
import Capture
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// Files a page sends to a binder: in parts, each of which may be sent again, then through the runtime's one way in
/// for a dropped file. Invented files only.
@Suite struct RemoteUploadsTests {
    final class Taken: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [(request: String, bytes: Data)] = []
        func add(_ request: String, _ bytes: Data) { lock.withLock { files.append((request, bytes)) } }
        var all: [(request: String, bytes: Data)] { lock.withLock { files } }
    }

    let now = Date(timeIntervalSince1970: 1_791_374_400)
    let taken = Taken()
    let commands: Commands, folder: URL
    var support: URL { commands.support }
    var kept: URL { support.appendingPathComponent("remote/uploads") }
    var keptNames: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: kept.path)) ?? []).sorted() }

    init() throws {
        (commands, folder) = try DirectAddTests().adopted()
        try ShelfStore(supportDirectory: support).add(folder)
        var ids = BinderIDs()
        _ = ids.id(for: folder)
        try ids.save(support.appendingPathComponent("binder-ids.json"))
    }

    /// With the runtime's own way in behind it: the command that copies a dropped file.
    func uploads(free: Int64? = nil) -> RemoteUploads {
        let commands = commands, taken = taken, support = support
        return RemoteUploads(support: support, freeSpace: { _ in free }) { request, file in
            taken.add(request, (try? FileHandle(fileDescriptor: dup(file.fileDescriptor), closeOnDealloc: true).readToEnd()) ?? Data())
            try? file.seek(toOffset: 0)
            return commands.dropIntake(request, file: file, listed: { try ListedBinder.accepts($0, support: support) })
        }
    }

    var fresh: String { UUID().uuidString.lowercased() }

    func read(_ answer: String) throws -> JSONObject { try #require(try JSONParser.parse(answer).value.objectValue) }

    func started(_ uploads: RemoteUploads, _ name: String, _ size: Int, now: Date? = nil) throws -> String {
        let id = UUID().uuidString.lowercased()
        #expect(try read(uploads.start(id, binder: "b1", name: name, size: size, now: now ?? self.now))["ok"] == .bool(true))
        return id
    }

    @Test func aFileSentInPartsArrivesWholeInTheBindersIntake() async throws {
        let uploads = uploads(), bytes = Data((0..<5000).map { UInt8($0 % 251) })
        let id = try started(uploads, "Invented letter.pdf", bytes.count)
        for from in stride(from: 0, to: bytes.count, by: 1999) {
            let part = bytes[from..<min(from + 1999, bytes.count)]
            #expect(try read(uploads.part(id, offset: from, data: Data(part), now: now))["received"] == .int(from + part.count))
        }
        #expect(keptNames == [id + ".part"])
        let answer = try read(await uploads.finish(id, now: now))
        #expect(answer["ok"] == .bool(true) && answer["path"] == .str("intake/Invented letter.pdf"))
        #expect(try Data(contentsOf: folder.appendingPathComponent("intake/Invented letter.pdf")) == bytes)
        #expect(IntakeWatcher.candidates(in: folder).contains { $0.name == "Invented letter.pdf" })
        #expect(keptNames.isEmpty)
    }

    @Test func aStepWhoseAnswerWasLostMayBeSentAgain() async throws {
        let uploads = uploads()
        let id = try started(uploads, "photo.jpg", 6)
        _ = uploads.part(id, offset: 0, data: Data("abc".utf8), now: now)
        // The first step again is the same file, with what is here of it; the same id for another file is not.
        #expect(try read(uploads.start(id, binder: "b1", name: "photo.jpg", size: 6, now: now))["ok"] == .bool(true))
        #expect(uploads.start(id, binder: "b1", name: "other.jpg", size: 6, now: now) == RemoteUploads.unknown)
        #expect(keptNames == [id + ".part"])
        // The same part again, a part that begins inside what is here, and one that would leave a gap.
        #expect(try read(uploads.part(id, offset: 0, data: Data("abc".utf8), now: now))["received"] == .int(3))
        #expect(try read(uploads.part(id, offset: 1, data: Data("zzz".utf8), now: now))["received"] == .int(3))
        #expect(try read(uploads.part(id, offset: 5, data: Data("f".utf8), now: now))["received"] == .int(3))
        #expect(try read(uploads.part(id, offset: 3, data: Data("def".utf8), now: now))["received"] == .int(6))
        // The last step asked twice at once, and once more later, copies the file once.
        async let first = uploads.finish(id, now: now)
        async let second = uploads.finish(id, now: now)
        let answers = await [first, second, uploads.finish(id, now: now)]
        #expect(Set(answers).count == 1 && answers[0].contains("intake"))
        #expect(taken.all.map(\.bytes) == [Data("abcdef".utf8)])
        // One on its way into the binder can be neither added to nor taken back.
        #expect(uploads.part(id, offset: 6, data: Data("g".utf8), now: now) == RemoteUploads.unknown)
        _ = uploads.cancel(id)
        #expect(await uploads.finish(id, now: now) == answers[0])
    }

    @Test func anEmptyFileArrivesAndAnIncompleteOneDoesNot() async throws {
        let uploads = uploads()
        #expect(try read(await uploads.finish(try started(uploads, "empty.txt", 0), now: now))["ok"] == .bool(true))
        let half = try started(uploads, "half.txt", 4)
        _ = uploads.part(half, offset: 0, data: Data("ab".utf8), now: now)
        #expect(await uploads.finish(half, now: now) == RemoteUploads.incomplete)
        #expect(taken.all.count == 1 && keptNames.isEmpty)
        // More than was announced is not kept either.
        let more = try started(uploads, "more.txt", 2)
        #expect(uploads.part(more, offset: 0, data: Data("abc".utf8), now: now) == RemoteUploads.notKept)
        #expect(await uploads.finish(more, now: now) == RemoteUploads.unknown)
        #expect(keptNames.isEmpty)
    }

    @Test func whatCannotBeTakenIsRefusedBeforeItIsSent() throws {
        let uploads = uploads()
        #expect(uploads.start(fresh, binder: "b9", name: "a.txt", size: 1, now: now) == RemoteCommands.unknownBinder)
        #expect(uploads.start(fresh, binder: folder.path, name: "a.txt", size: 1, now: now) == RemoteCommands.unknownBinder)
        for name in ["", String(repeating: "n", count: 1_025)] {
            #expect(uploads.start(fresh, binder: "b1", name: name, size: 1, now: now) == RemoteUploads.badName)
        }
        for id in ["", "../devices", UUID().uuidString.uppercased()] {
            #expect(uploads.start(id, binder: "b1", name: "a.txt", size: 1, now: now) == RemoteUploads.unknown)
        }
        #expect(uploads.start(fresh, binder: "b1", name: "a.txt", size: -1, now: now) == RemoteUploads.badName)
        #expect(uploads.start(fresh, binder: "b1", name: "server.pem", size: 1, now: now).contains("key or credential"))
        #expect(uploads.start(fresh, binder: "b1", name: "film.mov", size: IntakeDrop.fileLimit + 1, now: now).contains("larger than 512 MB"))
        #expect(self.uploads(free: IntakeDrop.reserve + 9).start(fresh, binder: "b1", name: "a.txt", size: 10, now: now) == RemoteUploads.noSpace)
        #expect(keptNames.isEmpty)
    }

    @Test func filesGivenUpMakeRoomAndLeaveNothing() async throws {
        let uploads = uploads()
        var ids: [String] = []
        for n in 0..<RemoteUploads.maximumOpen { ids.append(try started(uploads, "\(n).txt", 1)) }
        #expect(uploads.start(fresh, binder: "b1", name: "one more.txt", size: 1, now: now) == RemoteUploads.busy)
        _ = uploads.cancel(ids[0])
        _ = try started(uploads, "one more.txt", 1)
        #expect(keptNames.count == RemoteUploads.maximumOpen)
        // An hour with nothing sent: they are given up, and the one that was still being sent is not.
        let later = now.addingTimeInterval(RemoteUploads.idleLife + 1)
        _ = uploads.part(ids[1], offset: 0, data: Data("x".utf8), now: later)
        let last = try started(uploads, "later.txt", 1, now: later)
        #expect(keptNames == [ids[1] + ".part", last + ".part"].sorted())
        #expect(await uploads.finish(ids[2], now: later) == RemoteUploads.unknown)
    }

    @Test func aNewRunRemovesWhatTheLastOneWasReceivingAndNothingElse() throws {
        let id = try started(uploads(), "a.txt", 1)
        let other = kept.appendingPathComponent("invented notes.part")
        try Data("not ours".utf8).write(to: other)
        #expect(keptNames.contains(id + ".part"))
        uploads().removeLeftovers()
        #expect(keptNames == ["invented notes.part"])
    }
}
