@testable import BinderStore
import Foundation
import SpravaKit
import SpravaTestSupport
import Testing

/// A card Sprava made and takes back by itself is removed, with nothing of it kept: only a card that still waits,
/// and never one the person approved or rejected. Invented data only.
@Suite(.serialized) struct DiscardCardTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    func temp(_ label: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sprava-discard-\(label)-\(UUID().uuidString)")
    }

    func card(_ title: String) -> Proposal {
        let actor = JSONObject([(key: "kind", value: .str("clerk")), (key: "client", value: .str("t"))])
        let item = JSONValue.obj([("id", .str("$new:1")), ("title", .str(title)), ("status", .str("open")),
                                  ("priority", .str("normal")), ("no_deadline", .bool(true))])
        return Proposal.make(title: "Invented card: \(title)", actor: actor,
                             ops: [JSONObject([(key: "op", value: .str("add_item")), (key: "args", value: .obj([("item", item)]))])],
                             provenance: JSONObject(), now: now)
    }

    func file(_ card: Proposal, in folder: URL) -> URL { ProposalStore.dir(folder).appendingPathComponent("\(card.id).json") }

    func ids(_ folder: URL) -> Set<String> { Set(ProposalStore.list(in: folder).map(\.0.id)) }

    @Test func aWaitingCardIsRemovedAndTheOthersStay() throws {
        let c = Commands(support: temp("support"), deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        let store = TekaStore(folder: folder)
        let before = ids(folder)
        let first = card("Invented task one"), second = card("Invented task two")
        try ProposalStore.save(first, in: folder)
        try ProposalStore.save(second, in: folder)
        try c.trustProposals([first.id, second.id], in: folder)

        try store.discard(first.id)
        #expect(!FileManager.default.fileExists(atPath: file(first, in: folder).path))
        #expect(ids(folder) == before.union([second.id]))
        #expect(ProposalStore.writtenDigest(first.id, in: folder) == nil)
        #expect(c.isTrusted(second.id, in: folder))
        #expect(try ProposalStore.load(second.id, in: folder, expectedDigest: nil).state == "proposed")
        // Again, a card that never was, and a name that is not a card's: the first two are no error.
        try store.discard(first.id)
        try store.discard(UUID().uuidString.lowercased())
        #expect(throws: (any Error).self) { try store.discard("../catalog") }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("catalog.json").path))
        #expect(ids(folder) == before.union([second.id]))
    }

    @Test func aCardThePersonDecidedIsLeftAsItIs() throws {
        let c = Commands(support: temp("support"), deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        let store = TekaStore(folder: folder)
        try store.adopt(survey: JSONObject(), owner: JSONObject([(key: "device", value: .str("dev"))]), now: now)
        let approved = card("Invented task, approved"), rejected = card("Invented task, rejected")
        try ProposalStore.save(approved, in: folder)
        try ProposalStore.save(rejected, in: folder)
        try c.trustProposals([approved.id, rejected.id], in: folder)
        try store.approve(try c.loadTrusted(approved.id, in: folder), now: now)
        try store.reject(rejected, reason: "invented reason", now: now)

        try store.discard(approved.id)
        try store.discard(rejected.id)
        #expect(try ProposalStore.load(approved.id, in: folder, expectedDigest: nil).state == "applied")
        let kept = try ProposalStore.load(rejected.id, in: folder, expectedDigest: nil)
        #expect(kept.state == "rejected" && kept.raw["rejected_reason"] == .str("invented reason"))

        // Its file says it still waits, but its batch is in the log: it was applied, and it is left.
        try ProposalStore.save(approved, in: folder)
        #expect(try ProposalStore.load(approved.id, in: folder, expectedDigest: nil).state == "proposed")
        try store.discard(approved.id)
        #expect(FileManager.default.fileExists(atPath: file(approved, in: folder).path))
    }

    @Test func aLinkInACardsPlaceGoesAndWhatItPointsAtStays() throws {
        let folder = try makeTeka(fixture: "sprava-v0")
        let waiting = card("Invented task")
        try ProposalStore.save(waiting, in: folder)
        let place = file(waiting, in: folder)
        let aside = folder.appendingPathComponent("aside.txt")
        try FileManager.default.moveItem(at: place, to: aside)
        try FileManager.default.createSymbolicLink(at: place, withDestinationURL: aside)

        try TekaStore(folder: folder).discard(waiting.id)
        #expect((try? FileManager.default.attributesOfItem(atPath: place.path)) == nil)
        #expect(FileManager.default.fileExists(atPath: aside.path))
    }

    @Test func theDigestsOfRemovedCardsAreForgotten() throws {
        let c = Commands(support: temp("support"), deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        let first = card("Invented task one"), second = card("Invented task two")
        try ProposalStore.save(first, in: folder)
        try ProposalStore.save(second, in: folder)
        try c.trustProposals([first.id, second.id], in: folder)
        let recorded = try c.loadDigests().count

        try c.forgetProposals([first.id], in: folder)
        #expect(try c.loadDigests().count == recorded - 1)
        #expect(!c.isTrusted(first.id, in: folder))
        #expect(c.isTrusted(second.id, in: folder))

        // Nothing recorded for it: nothing is written.
        let written = try FileManager.default.attributesOfItem(atPath: c.digestsURL.path)[.modificationDate] as? Date
        try c.forgetProposals([first.id, UUID().uuidString.lowercased()], in: folder)
        try c.forgetProposals([], in: folder)
        #expect(try FileManager.default.attributesOfItem(atPath: c.digestsURL.path)[.modificationDate] as? Date == written)
        #expect(try c.loadDigests().count == recorded - 1)
    }
}
