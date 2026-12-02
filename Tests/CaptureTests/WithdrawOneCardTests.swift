import BinderFormat
import BinderStore
@testable import Capture
import CaptureTestSupport
import Darwin
import Foundation
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// Withdrawing one intake card reads that card and its reading, never every card and every reading. A pass that
/// withdrew some hundreds of cards, each by parsing all the cards and all the readings, held the command queue for
/// minutes: the app could not reach the runtime and the watchdog restarted it. Invented data only.
@Suite(.serialized) struct WithdrawOneCardTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    struct Setup {
        let support: URL
        let commands: Commands
        let folder: URL
        let watcher: IntakeWatcher
    }

    func setup() throws -> Setup {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-withdraw-\(UUID().uuidString)")
        let commands = Commands(support: support, deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        try adoptAsCommand(folder, commands: commands, now: now, today: today)
        for (p, _) in ProposalStore.list(in: folder) { try TekaStore(folder: folder).reject(p, now: now) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("intake"), withIntermediateDirectories: true)
        return Setup(support: support, commands: commands, folder: folder, watcher: IntakeWatcher(support: support))
    }

    func rows(_ s: Setup) -> [ShelfRow] { [ShelfRow(folder: s.folder, source: .picked, archived: false, teka: Teka.read(s.folder))] }

    func open(_ s: Setup) -> [Proposal] { ProposalStore.list(in: s.folder).map(\.0).filter { $0.state == "proposed" } }

    /// Two scans with a reading between them, as the runtime does.
    func card(_ s: Setup) {
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        let prepared = s.watcher.prepare(binders: rows(s), deviceID: "dev", reader: .inProcess)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared, requireReading: true)
    }

    func twoCards(_ s: Setup) throws -> (first: Proposal, second: Proposal) {
        try Data("INVENTED NOTICE one. The invented levy of $450.00 is due November 1, 2026.".utf8)
            .write(to: s.folder.appendingPathComponent("intake/one.txt"))
        try Data("INVENTED NOTICE two. The invented meeting is on October 20, 2026.".utf8)
            .write(to: s.folder.appendingPathComponent("intake/two.txt"))
        card(s)
        let cards = open(s)
        func named(_ name: String) throws -> Proposal {
            try #require(cards.first { $0.raw["provenance"]?["intake"]?["name"] == .str(name) })
        }
        return (try named("one.txt"), try named("two.txt"))
    }

    @Test func withdrawingACardLeavesTheOthersAlone() throws {
        let s = try setup()
        let (first, second) = try twoCards(s)
        let readings = IntakeReadings(support: s.support)
        #expect(readings.forCard(first.id)?.state == "pending")
        #expect(readings.forCard(second.id)?.state == "pending")

        #expect(s.watcher.withdraw(first.id, in: s.folder, deviceID: "dev", now: now))
        #expect(try ProposalStore.load(first.id, in: s.folder, expectedDigest: nil).state == "rejected")
        #expect(readings.forCard(first.id)?.state == "gone")
        // The other card and its reading are as they were.
        #expect(open(s).map(\.id) == [second.id])
        #expect(readings.forCard(second.id)?.state == "pending")
        // Withdrawn again, it is still withdrawn; a card that was never there is no obstacle.
        #expect(s.watcher.withdraw(first.id, in: s.folder, deviceID: "dev", now: now))
        #expect(s.watcher.withdraw(UUID().uuidString.lowercased(), in: s.folder, deviceID: "dev", now: now))
    }

    @Test func aCardThePersonApprovedIsFoundByItsOwnFileAndKeepsItsReading() throws {
        let s = try setup()
        let (first, _) = try twoCards(s)
        let trusted = try s.commands.loadTrusted(first.id, in: s.folder)
        try TekaStore(folder: s.folder).approve(trusted, now: now)
        #expect(try ProposalStore.load(first.id, in: s.folder, expectedDigest: nil).state == "applied")

        // With the folder of cards closed to listing, nothing that reads every card can tell this one was approved:
        // the card is found by its own file.
        let dir = ProposalStore.dir(s.folder).path
        #expect(chmod(dir, 0o300) == 0)
        #expect(ProposalStore.list(in: s.folder).isEmpty)
        let withdrawn = s.watcher.withdraw(first.id, in: s.folder, deviceID: "dev", now: now)
        #expect(chmod(dir, 0o700) == 0)

        #expect(withdrawn)
        #expect(IntakeReadings(support: s.support).forCard(first.id)?.state == "pending")
    }

    @Test func aReadingIsReadAgainWheneverItsFileChanges() throws {
        let s = try setup()
        let (first, second) = try twoCards(s)
        let readings = IntakeReadings(support: s.support)
        var entry = try #require(readings.forCard(first.id))
        let other = try #require(readings.forCard(second.id))
        #expect(readings.all().count == 2)

        // Saved by Sprava: the next question sees what was saved.
        entry.state = "read"
        try readings.save(entry)
        #expect(readings.load(entry.id)?.state == "read")
        #expect(readings.forCard(first.id)?.state == "read")

        // Changed in place, by any other route.
        let file = readings.url(entry.id)
        entry.state = "kept"
        try Data(JSONWriter.pretty(.object(entry.json)).utf8).write(to: file, options: [])
        #expect(readings.load(entry.id)?.state == "kept")

        // Not a reading any more: no answer, and no answer from memory either.
        try Data("not a reading".utf8).write(to: file, options: [])
        #expect(readings.load(entry.id) == nil)
        #expect(readings.forCard(first.id) == nil)
        #expect(readings.all().map(\.id) == [other.id])

        // A reading again.
        try readings.save(entry)
        #expect(readings.forCard(first.id)?.state == "kept")

        // Gone: not listed, not loaded, and the other one is untouched.
        try FileManager.default.removeItem(at: file)
        #expect(readings.load(entry.id) == nil)
        #expect(readings.forCard(first.id) == nil)
        #expect(readings.all().map(\.id) == [other.id])
        #expect(readings.forCard(second.id)?.state == "pending")
    }
}
