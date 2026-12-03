@testable import BinderStore
import Foundation
import SpravaKit
import SpravaTestSupport
import Testing

/// A card's bytes are parsed once and read every time: a list of a binder's cards hashes each file and takes the
/// parsed form it already has, so what it returns is always what the files hold now. Invented data only.
@Suite(.serialized) struct CardParseOnceTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    func card(_ title: String) -> Proposal {
        let actor = JSONObject([(key: "kind", value: .str("clerk")), (key: "client", value: .str("t"))])
        let item = JSONValue.obj([("id", .str("$new:1")), ("title", .str(title)), ("status", .str("open")),
                                  ("priority", .str("normal")), ("no_deadline", .bool(true))])
        return Proposal.make(title: "Invented card: \(title)", actor: actor,
                             ops: [JSONObject([(key: "op", value: .str("add_item")), (key: "args", value: .obj([("item", item)]))])],
                             provenance: JSONObject(), now: now)
    }

    func titles(_ cards: [(Proposal, String)]) -> [String] { cards.map(\.0.title).sorted() }

    @Test func aListKeepsWhatItParsedAndStillSeesEveryChange() throws {
        let folder = try makeTeka(fixture: "sprava-v0")
        let cards = (1...3).map { card("Invented task \($0)") }
        for card in cards { try ProposalStore.save(card, in: folder) }
        let dir = ProposalStore.dir(folder)

        let first = ProposalStore.list(in: folder)
        #expect(first.count == 3)
        #expect(first.allSatisfy { ProposalStore.keepsParsed($0.1) })
        // Read again, by either reader, the cards and their digests are the same.
        let second = ProposalStore.list(in: folder), bounded = try ProposalStore.boundedList(in: folder)
        #expect(second.map(\.1) == first.map(\.1) && bounded.map(\.1) == first.map(\.1))
        #expect(titles(second) == titles(first) && titles(bounded) == titles(first))

        // A card changed on disk by any route is what the next list returns, with its new digest.
        let changed = dir.appendingPathComponent("\(cards[0].id).json")
        var raw = try #require(try JSONParser.parse(try Data(contentsOf: changed)).value.objectValue)
        raw.set("title", .str("Invented card, changed outside"))
        try Data(JSONWriter.pretty(.object(raw)).utf8).write(to: changed)
        let third = ProposalStore.list(in: folder)
        #expect(third.contains { $0.0.id == cards[0].id && $0.0.title == "Invented card, changed outside" })
        #expect(third.first { $0.0.id == cards[0].id }?.1 != first.first { $0.0.id == cards[0].id }?.1)
        #expect(try ProposalStore.load(cards[0].id, in: folder, expectedDigest: nil).title == "Invented card, changed outside")
        #expect(ProposalStore.digest(of: cards[0].id, in: folder) == third.first { $0.0.id == cards[0].id }?.1)

        // Put back byte for byte, it is the first card again.
        let original = try #require(first.first { $0.0.id == cards[0].id })
        try ProposalStore.save(original.0, in: folder)
        #expect(ProposalStore.list(in: folder).map(\.1) == first.map(\.1))

        // The same bytes under another card's name are still not that card.
        let stray = UUID().uuidString.lowercased()
        try Data(contentsOf: dir.appendingPathComponent("\(cards[1].id).json")).write(to: dir.appendingPathComponent("\(stray).json"))
        #expect(!ProposalStore.list(in: folder).contains { $0.0.id == stray })
        #expect(ProposalStore.digest(of: stray, in: folder) == nil)
        #expect(throws: (any Error).self) { try ProposalStore.boundedList(in: folder) }
        #expect(throws: (any Error).self) { try ProposalStore.load(stray, in: folder, expectedDigest: nil) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("\(stray).json"))

        // Bytes that do not parse are refused each time and never kept.
        let broken = Data("{ not a card".utf8)
        try broken.write(to: changed)
        #expect(ProposalStore.list(in: folder).count == 2)
        #expect(!ProposalStore.keepsParsed(ProposalStore.digest(broken)))
        #expect(throws: (any Error).self) { try ProposalStore.boundedList(in: folder) }
        #expect(throws: (any Error).self) { try ProposalStore.load(cards[0].id, in: folder, expectedDigest: nil) }
    }

    @Test func pastItsLimitTheParsedCardsAreForgottenAndReadAgain() throws {
        // More bytes than are kept at once: the earlier ones go, and are parsed again when read.
        let filler = String(repeating: "invented words ", count: 70_000)   // about 1 MiB
        var digests: [String] = []
        for i in 0..<(ProposalStore.parsedLimit >> 20) + 2 {
            let data = Data(JSONWriter.compact(.obj([("id", .string("invented-\(i)")), ("text", .string(filler))])).utf8)
            let (value, digest) = try ProposalStore.parse(data)
            #expect(value["id"] == .string("invented-\(i)"))
            digests.append(digest)
        }
        #expect(!ProposalStore.keepsParsed(digests[0]))
        #expect(ProposalStore.keepsParsed(digests[digests.count - 1]))
        let again = Data(JSONWriter.compact(.obj([("id", .str("invented-0")), ("text", .string(filler))])).utf8)
        #expect(try ProposalStore.parse(again).digest == digests[0])
        #expect(ProposalStore.keepsParsed(digests[0]))
    }

    @Test func aCardTooLargeToKeepIsParsedEachTimeAndCostsTheOthersNothing() throws {
        let small = Data(JSONWriter.compact(.obj([("id", .str("invented-small")), ("text", .str("invented words"))])).utf8)
        let kept = try ProposalStore.parse(small).digest
        #expect(ProposalStore.keepsParsed(kept))

        // One card larger than everything that is kept at once, and one just past what a single card may be.
        for size in [ProposalStore.parsedLimit + 1, ProposalStore.parsedCardLimit + 1] {
            let text = String(repeating: "x", count: size)
            let data = Data(JSONWriter.compact(.obj([("id", .str("invented-large")), ("text", .string(text))])).utf8)
            for _ in 0..<2 {
                let (value, digest) = try ProposalStore.parse(data)
                #expect(value["id"] == .str("invented-large") && value["text"]?.stringValue?.utf8.count == size)
                #expect(digest == ProposalStore.digest(data))
                #expect(!ProposalStore.keepsParsed(digest))
            }
            #expect(ProposalStore.keepsParsed(kept))
        }
    }
}
