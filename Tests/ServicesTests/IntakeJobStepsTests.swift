import BinderFormat
import BinderStore
import Capture
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// The intake job takes its pass in steps, letting the command queue go between them, and counts what all of them
/// did. Invented data only.
@Suite(.serialized) struct IntakeJobStepsTests: BinderCommandFixture {
    final class Lines: @unchecked Sendable { var all: [String] = [] }

    @Test func aRunCardsEveryFileOverSeveralSteps() throws {
        let c = commands()
        let (folder, _) = try readyBinder(c)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("intake"), withIntermediateDirectories: true)
        let names = (1...5).map { "invented-note-\($0).txt" }
        for name in names {
            try Data("An invented note about \(name). Nothing here is real.".utf8).write(to: folder.appendingPathComponent("intake/" + name))
        }
        let lines = Lines()
        // The queue the runtime gives its jobs, with a count of the times anything ran on it.
        let queue = DispatchQueue(label: "sprava.test.intake-steps")
        let context = JobContext(support: c.support, commands: c, rows: { Shelf.rows(registry: nil, picked: [folder]) },
                                 commandQueue: queue, log: { lines.all.append($0) })
        // The first run sees the files; the next, finding them held still, reads and cards them: with no time for a
        // step, one card a step.
        #expect(IntakeJob.run(context, reader: .inProcess, now: now, stepSeconds: 0) == .ok)
        #expect(IntakeJob.run(context, reader: .inProcess, now: now, stepSeconds: 0) == .ok)
        let cards = ProposalStore.list(in: folder).map(\.0).filter { $0.state == "proposed" && $0.raw["provenance"]?["intake"] != nil }
        #expect(cards.compactMap { $0.raw["provenance"]?["intake"]?["name"]?.stringValue }.sorted() == names)
        #expect(lines.all.contains { $0.hasPrefix("intake carded=5 ") }, "\(lines.all)")
        // Nothing more to do: one step, and no line.
        lines.all = []
        #expect(IntakeJob.run(context, reader: .inProcess, now: now, stepSeconds: 0) == .ok)
        #expect(lines.all.isEmpty)
    }
}
