@testable import BinderStore
import Darwin
import Foundation
import SpravaKit
import SpravaTestSupport
import Testing

/// A question about one card reads that card's file and no other. Asked once per waiting intake file on the command
/// queue, a check that read and parsed every card in the binder held the queue for minutes, and with it the app's
/// requests and every job that writes. Invented data only.
@Suite(.serialized) struct TrustOneCardTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    func temp(_ label: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sprava-trust-one-\(label)-\(UUID().uuidString)")
    }

    func card(_ title: String) -> Proposal {
        let actor = JSONObject([(key: "kind", value: .str("clerk")), (key: "client", value: .str("t"))])
        let item = JSONValue.obj([("id", .str("$new:1")), ("title", .str(title)), ("status", .str("open")),
                                  ("priority", .str("normal")), ("no_deadline", .bool(true))])
        return Proposal.make(title: "Invented card: \(title)", actor: actor,
                             ops: [JSONObject([(key: "op", value: .str("add_item")), (key: "args", value: .obj([("item", item)]))])],
                             provenance: JSONObject(), now: now)
    }

    @Test func aTrustCheckReadsOnlyTheCardItAsksAbout() throws {
        let c = Commands(support: temp("support"), deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        let first = card("Invented task one"), second = card("Invented task two")
        try ProposalStore.save(first, in: folder)
        try ProposalStore.save(second, in: folder)
        try c.trustProposals([first.id], in: folder)
        let listed = Dictionary(uniqueKeysWithValues: ProposalStore.list(in: folder).map { ($0.0.id, $0.1) })

        // With the folder of cards closed to listing, nothing that reads every card can answer.
        let dir = ProposalStore.dir(folder).path
        #expect(chmod(dir, 0o300) == 0)
        defer { _ = chmod(dir, 0o700) }
        #expect(ProposalStore.list(in: folder).isEmpty)

        #expect(ProposalStore.digest(of: first.id, in: folder) == listed[first.id])
        #expect(c.isTrusted(first.id, in: folder))
        #expect(try c.loadTrusted(first.id, in: folder).id == first.id)
        // A card Sprava did not record is still not trusted, and is still read by its own name.
        #expect(ProposalStore.digest(of: second.id, in: folder) == listed[second.id])
        #expect(!c.isTrusted(second.id, in: folder))
    }

    @Test func theDigestOfOneCardIsTheOneTheListGives() throws {
        let c = Commands(support: temp("support"), deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        let cards = (1...3).map { card("Invented task \($0)") }
        for card in cards { try ProposalStore.save(card, in: folder) }
        try c.trustProposals(cards.map(\.id), in: folder)
        let dir = ProposalStore.dir(folder)

        for (listed, digest) in ProposalStore.list(in: folder) {
            #expect(ProposalStore.digest(of: listed.id, in: folder) == digest)
        }
        #expect(cards.allSatisfy { c.isTrusted($0.id, in: folder) })

        // No such card, and a name that is not a card's id.
        #expect(ProposalStore.digest(of: UUID().uuidString.lowercased(), in: folder) == nil)
        #expect(ProposalStore.digest(of: "../catalog", in: folder) == nil)
        #expect(!c.isTrusted(UUID().uuidString.lowercased(), in: folder))

        // A file under one id that holds another card is not that card, as the list has it.
        let stray = UUID().uuidString.lowercased()
        try Data(contentsOf: dir.appendingPathComponent("\(cards[0].id).json")).write(to: dir.appendingPathComponent("\(stray).json"))
        #expect(ProposalStore.digest(of: stray, in: folder) == nil)
        #expect(!ProposalStore.list(in: folder).contains { $0.0.id == stray })

        // A link in a card's place is never followed.
        let linked = dir.appendingPathComponent("\(cards[1].id).json")
        let aside = dir.appendingPathComponent("aside.txt")
        try FileManager.default.moveItem(at: linked, to: aside)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: aside)
        #expect(ProposalStore.digest(of: cards[1].id, in: folder) == nil)
        #expect(!c.isTrusted(cards[1].id, in: folder))

        // A card changed by another program is not trusted; the others are unaffected.
        let changed = dir.appendingPathComponent("\(cards[2].id).json")
        var raw = try #require(try JSONParser.parse(try Data(contentsOf: changed)).value.objectValue)
        raw.set("title", .str("Invented card, changed outside"))
        try Data(JSONWriter.pretty(.object(raw)).utf8).write(to: changed)
        #expect(!c.isTrusted(cards[2].id, in: folder))
        #expect(c.isTrusted(cards[0].id, in: folder))
    }
}
