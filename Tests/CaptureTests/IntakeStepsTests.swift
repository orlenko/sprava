import BinderFormat
import BinderStore
@testable import Capture
import CaptureTestSupport
import Clerk
import Foundation
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// An intake pass with a time limit is one step: it stops once the limit is spent and leaves the rest exactly as
/// the cursor has it, so the caller can let the command queue go between steps. Some hundreds of files changing
/// together used to be carded, or have their cards withdrawn, in one hold of the queue that lasted minutes.
/// Invented data only.
@Suite(.serialized) struct IntakeStepsTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)   // 2026-10-07

    struct Setup {
        let support: URL
        let commands: Commands
        let folder: URL
        let watcher: IntakeWatcher
    }

    func setup() throws -> Setup {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-steps-\(UUID().uuidString)")
        let commands = Commands(support: support, deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        try adoptAsCommand(folder, commands: commands, now: now, today: today)
        for (p, _) in ProposalStore.list(in: folder) { try TekaStore(folder: folder).reject(p, now: now) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("intake"), withIntermediateDirectories: true)
        return Setup(support: support, commands: commands, folder: folder, watcher: IntakeWatcher(support: support))
    }

    func rows(_ s: Setup) -> [ShelfRow] { [ShelfRow(folder: s.folder, source: .picked, archived: false, teka: Teka.read(s.folder))] }

    func open(_ s: Setup) -> [Proposal] { ProposalStore.list(in: s.folder).map(\.0).filter { $0.state == "proposed" } }

    func names(_ cards: [Proposal]) -> [String] {
        cards.compactMap { $0.raw["provenance"]?["intake"]?["name"]?.stringValue }.sorted()
    }

    let files = ["a.txt", "b.txt", "c.txt", "d.txt"]

    func write(_ s: Setup, _ suffix: String = "") throws {
        for (i, name) in files.enumerated() {
            try Data("INVENTED NOTICE \(i). The invented levy of $45\(i).00 is due November 1, 2026.\(suffix)".utf8)
                .write(to: s.folder.appendingPathComponent("intake/" + name))
        }
    }

    /// Steps with no time at all: each makes or withdraws exactly one card, the least a step does.
    func steps(_ s: Setup, _ prepared: IntakeWatcher.Prepared, limit: Int = 20) -> [IntakeWatcher.ScanResult] {
        var out: [IntakeWatcher.ScanResult] = []
        repeat {
            out.append(s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared, requireReading: true, budget: 0))
        } while out.last?.unfinished == true && out.count < limit
        return out
    }

    func prepared(_ s: Setup) -> IntakeWatcher.Prepared {
        s.watcher.prepare(binders: rows(s), deviceID: "dev", reader: .inProcess, now: now)
    }

    @Test func aPassOutOfTimeLeavesTheRestForTheNextStep() throws {
        let s = try setup()
        try write(s)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        let read = prepared(s)

        let first = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: read, requireReading: true, budget: 0)
        #expect(first.carded == 1 && first.unfinished && first.changed)
        #expect(names(open(s)) == ["a.txt"])

        let rest = steps(s, read)
        #expect(rest.map(\.carded) == [1, 1, 1])
        #expect(rest.map(\.unfinished) == [true, true, false])
        // One card for each file, none made twice, and each with its reading.
        #expect(names(open(s)) == files)
        #expect(IntakeReadings(support: s.support).all().count == 4)

        // Nothing left to do: a step is a whole pass.
        let quiet = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared(s), requireReading: true, budget: 0)
        #expect(quiet.carded == 0 && !quiet.unfinished && !quiet.changed)
        #expect(open(s).count == 4)
    }

    @Test func cardsOfChangedFilesAreWithdrawnInSteps() throws {
        let s = try setup()
        try write(s)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared(s), requireReading: true)
        #expect(open(s).count == 4)

        // Every file rewritten at once, as a script does.
        try write(s, " Rewritten, with more words than before.")
        let withdrawn = steps(s, IntakeWatcher.Prepared())
        #expect(withdrawn.map(\.replaced) == [1, 1, 1, 1])
        #expect(withdrawn.map(\.unfinished) == [true, true, true, false])
        #expect(open(s).isEmpty)

        // Held still, they are carded again, in steps, once each.
        let again = steps(s, prepared(s))
        #expect(again.map(\.carded).reduce(0, +) == 4)
        #expect(names(open(s)) == files)
    }

    @Test func cardsOfFilesThatWentAreWithdrawnInSteps() throws {
        let s = try setup()
        try write(s)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared(s), requireReading: true)
        #expect(open(s).count == 4)
        for name in files { try FileManager.default.removeItem(at: s.folder.appendingPathComponent("intake/" + name)) }

        let first = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true, budget: 0)
        #expect(first.unfinished && first.changed)
        #expect(names(open(s)) == ["b.txt", "c.txt", "d.txt"])
        let rest = steps(s, IntakeWatcher.Prepared())
        #expect(rest.map(\.unfinished) == [true, true, false])
        #expect(open(s).isEmpty)
    }

    @Test func aStepThatLeavesTheCursorAloneSaysNothingChanged() throws {
        let s = try setup()
        try write(s)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: prepared(s), requireReading: true)
        for name in files { try FileManager.default.removeItem(at: s.folder.appendingPathComponent("intake/" + name)) }
        // Another Mac's binder now: the pass leaves it and its cards alone, so a caller taking steps stops.
        let before = rows(s)
        try Data(#"{"device_id":"another"}"#.utf8).write(to: s.folder.appendingPathComponent(".sprava/owner.json"))
        let stuck = s.watcher.scan(binders: before, commands: s.commands, now: now, requireReading: true, budget: 0)
        #expect(!stuck.changed && !stuck.unfinished)
        #expect(open(s).count == 4)
    }

    @Test func aCardShowsTheFactsFoundWhileReading() throws {
        let s = try setup()
        try write(s)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, requireReading: true)
        var read = prepared(s)
        let path = s.folder.appendingPathComponent("intake/a.txt").path
        let reading = try #require(read.readings[path])
        let found = try #require(read.facts[path])
        #expect(found.json == IntakeFacts.of(reading, anchor: CalendarDate.today(now: now)).json)
        #expect(found.json["dates"]?.arrayValue == [.str("2026-11-01")])

        // What the reading found is what the card shows: the facts are not found a second time on the command queue.
        let marked = JSONValue.obj([("dates", .array([.str("2031-01-01")]))])
        read.facts[path] = IntakeWatcher.Prepared.Facts(anchor: found.anchor, json: marked)
        // Found from another day, they are not this card's: its relative dates would resolve differently.
        let other = s.folder.appendingPathComponent("intake/b.txt").path
        read.facts[other] = IntakeWatcher.Prepared.Facts(anchor: CalendarDate.today(now: now.addingTimeInterval(86_400 * 40)), json: marked)
        _ = s.watcher.scan(binders: rows(s), commands: s.commands, now: now, prepared: read, requireReading: true)
        func facts(_ name: String) -> JSONValue? {
            open(s).first { $0.raw["provenance"]?["intake"]?["name"] == .str(name) }?.raw["provenance"]?["intake"]?["facts"]
        }
        #expect(facts("a.txt") == marked)
        #expect(facts("b.txt")?["dates"]?.arrayValue == [.str("2026-11-01")])
        #expect(facts("c.txt")?["dates"]?.arrayValue == [.str("2026-11-01")])
    }
}
