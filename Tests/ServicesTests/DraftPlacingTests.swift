import BinderFormat
import BinderStore
import Capture
import Foundation
@testable import Services
import SpravaKit
import SpravaTestSupport
import Testing

/// An approved draft card leaves a request with its message; the runtime places it in the account's Drafts folder, and
/// only then removes it (decisions.md D41, integrations.md §5.2). Invented binders, accounts and mail; no server.
@Suite(.serialized) struct DraftPlacingTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)
    let actor = JSONObject([(key: "kind", value: .str("brain")), (key: "client", value: .str("claude"))])

    func setup(connected: Bool = true) throws -> (Commands, URL, BinderIMAPConnections) {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-drafts-\(UUID().uuidString)")
        let c = Commands(support: support, deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        _ = c.handle(JSONWriter.compact(.obj([("command", .str("adopt")), ("binder", .string(folder.path))])), now: now, today: today)
        let connections = try BinderIMAPConnections(support: support, hash: { "fixture" })
        if connected {
            let account = try #require(IMAPAccount(host: "mail.example.invalid", port: 993, security: .tls, user: "me@example.invalid"))
            _ = try connections.configure(folder: folder, account: account, mailbox: "INBOX")
        }
        return (c, folder, connections)
    }

    func card(_ c: Commands, _ folder: URL) throws -> (Proposal, JSONValue) {
        let draft = DraftCard(to: ["supplier@example.com"], subject: "Invoice for October", body: "Hello,\n\nCould you send the invoice?\n")
        let card = try draft.proposal(actor: actor, catalog: Teka.read(folder).catalog, now: now)
        try ProposalStore.save(card, in: folder)
        try c.trustProposals([card.id], in: folder)
        try c.recordDraftCard(card.id, in: folder)
        let listed = try JSONParser.parse(c.handle(JSONWriter.compact(.obj([("command", .str("proposals")), ("binder", .string(folder.path))])), now: now, today: today)).value
        return (card, try #require(listed["proposals"]?.arrayValue?.first { $0["id"] == .string(card.id) }?["digest"]))
    }

    func approve(_ c: Commands, _ folder: URL, _ card: Proposal, _ digest: JSONValue) throws -> JSONValue {
        try JSONParser.parse(c.handle(JSONWriter.compact(.obj([("command", .str("approve")), ("binder", .string(folder.path)),
                                                               ("proposal", .string(card.id)), ("digest", digest)])), now: now, today: today)).value
    }

    @Test func approvingADraftLeavesItsMessageReadyAndALogEntryWithoutTheBody() throws {
        let (c, folder, _) = try setup()
        let (card, digest) = try card(c, folder)
        #expect(try approve(c, folder, card, digest)["ok"] == .bool(true))
        let requests = DraftRequests(support: c.support)
        #expect(requests.all().map(\.state) == [.ready])
        let message = String(decoding: try requests.message(id: card.id), as: UTF8.self)
        #expect(message.contains("From: me@example.invalid\r\n") && message.contains("Message-ID: \(DraftCard.messageID(card: card.id))\r\n"))
        let log = Teka.read(folder).catalog?["processing_log"]?.arrayValue ?? []
        #expect(log.contains { $0["action"] == .str("Email draft to supplier@example.com: Invoice for October") })
        #expect(!JSONWriter.compact(.array(log)).contains("Could you send"))
    }

    @Test func aBinderWithNoEmailConnectionApprovesNoDraft() throws {
        let (c, folder, _) = try setup(connected: false)
        let (card, digest) = try card(c, folder)
        let r = try approve(c, folder, card, digest)
        #expect(r["ok"] == .bool(false))
        #expect(r["error"]?.stringValue?.contains("no email connection") == true)
        #expect(DraftRequests(support: c.support).all().isEmpty)
        #expect(ProposalStore.list(in: folder).first { $0.0.id == card.id }?.0.state == "proposed")
    }

    /// Only a draft card Sprava wrote, in exactly its shape, is approved as one: another card holding a draft is not.
    @Test func aDraftSpravaDidNotWriteIsNeverApproved() throws {
        let (c, folder, _) = try setup()
        let draft = DraftCard(to: ["supplier@example.com"], subject: "Invoice", body: "Invented.")
        // Trusted as a card, but not recorded as a draft Sprava wrote.
        let unrecorded = try draft.proposal(actor: actor, catalog: Teka.read(folder).catalog, now: now)
        try ProposalStore.save(unrecorded, in: folder)
        try c.trustProposals([unrecorded.id], in: folder)
        // Ordinary ops with a draft riding along in its provenance.
        var raw = unrecorded.raw
        raw.set("id", .string(UUIDv7.make(now: now.addingTimeInterval(1))))
        raw.set("ops", .array(unrecorded.raw["ops"]!.arrayValue! + [.obj([("op", .str("add_log_entry")), ("args", .obj([("entry", .obj([("action", .str("Invented"))]))]))])]))
        let riding = Proposal(raw: raw)
        try ProposalStore.save(riding, in: folder)
        try c.trustProposals([riding.id], in: folder)
        try c.recordDraftCard(riding.id, in: folder)
        #expect(DraftCard(riding) == nil)
        let listed = try JSONParser.parse(c.handle(JSONWriter.compact(.obj([("command", .str("proposals")), ("binder", .string(folder.path))])), now: now, today: today)).value
        for card in [unrecorded, riding] {
            let digest = try #require(listed["proposals"]?.arrayValue?.first { $0["id"] == .string(card.id) }?["digest"])
            let r = try approve(c, folder, card, digest)
            #expect(r["ok"] == .bool(false))
            #expect(r["error"]?.stringValue?.contains("Sprava did not write") == true)
        }
        #expect(DraftRequests(support: c.support).all().isEmpty)
    }

    final class Placer: @unchecked Sendable {
        let lock = NSLock()
        var messages: [Data] = []
        var folders: [String?] = []
        var failure: (any Error)?
        func place(_ config: BinderIMAPConnections.Configuration, _ folder: String?, _ password: String, _ message: Data, _ dir: URL) throws -> IMAPDraftAppend.Placed {
            try lock.withLock {
                if let failure { throw failure }
                messages.append(message)
                folders.append(folder)
                let header = String(decoding: message, as: UTF8.self).components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("Message-ID: ") } ?? ""
                let approved = IMAPDraftAppend.Approved(messageID: String(header.dropFirst("Message-ID: ".count)), to: ["supplier@example.com"],
                                                       cc: [], subject: "Invoice for October", bodyHash: String(repeating: "0", count: 64),
                                                       attachmentHashes: [])
                return .init(folder: "Drafts", uid: 7, present: false, approved: approved)
            }
        }
    }

    func run(_ c: Commands, _ connections: BinderIMAPConnections, _ placer: Placer, password: String? = "invented", at: Date? = nil) -> DraftPlacing.Outcome {
        DraftPlacing.run(support: c.support, connections: connections, password: { _ in password }, available: { _ in true },
                         place: { try placer.place($0, $1, $2, $3, $4) }, now: at ?? now)
    }

    /// With no folder chosen the server's marked one is used; once the person chooses one, the draft goes there (#623).
    @Test func aDraftGoesToTheFolderThePersonChose() throws {
        let (c, folder, connections) = try setup()
        let placer = Placer()
        let (first, firstDigest) = try card(c, folder)
        _ = try approve(c, folder, first, firstDigest)
        #expect(run(c, connections, placer) == .placed)
        let account = try #require(IMAPAccount(host: "mail.example.invalid", port: 993, security: .tls, user: "me@example.invalid"))
        _ = try connections.configure(folder: folder, account: account, mailbox: "INBOX", draftsFolder: "Brouillons/Sprava")
        let (second, secondDigest) = try card(c, folder)
        _ = try approve(c, folder, second, secondDigest)
        #expect(run(c, connections, placer) == .placed)
        #expect(placer.folders == [nil, "Brouillons/Sprava"])
    }

    @Test func theRuntimePlacesAnApprovedDraftOnceAndThenItIsGone() throws {
        let (c, folder, connections) = try setup()
        let (card, digest) = try card(c, folder)
        _ = try approve(c, folder, card, digest)
        let placer = Placer()
        // No password here: it waits, and the server is never tried.
        #expect(run(c, connections, placer, password: nil) == .waiting)
        #expect(placer.messages.isEmpty)
        #expect(run(c, connections, placer) == .placed)
        #expect(placer.messages.count == 1)
        #expect(String(decoding: placer.messages[0], as: UTF8.self).contains(DraftCard.messageID(card: card.id)))
        #expect(DraftRequests(support: c.support).all().isEmpty)
        #expect(run(c, connections, placer) == .none)
        // Each attempt's private folder is gone afterwards.
        let attempts = (try? FileManager.default.contentsOfDirectory(atPath: c.support.appendingPathComponent("capture/draft-attempts").path)) ?? []
        #expect(attempts.isEmpty)
    }

    @Test func aReceiptOutlivesQueueCleanupAndExpiresWithoutAMailConnection() throws {
        let (c, folder, connections) = try setup()
        let (card, approval) = try card(c, folder)
        _ = try approve(c, folder, card, approval)
        let requests = DraftRequests(support: c.support)
        let pending = try #require(requests.all().first)
        let message = try requests.message(id: card.id)
        let placer = Placer()
        #expect(run(c, connections, placer) == .placed)
        let history = try PlacedDrafts(support: c.support)
        let receipt = try #require(try history.record(for: pending))
        #expect(receipt.placedAt == now && receipt.account == pending.account && receipt.binder == pending.binder)
        #expect(receipt.result.approved.messageID == DraftCard.messageID(card: card.id))
        #expect(receipt.result.folder == "Drafts" && receipt.result.uid == 7)
        #expect(!String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self).contains("Could you send"))

        // Restore the post-commit, pre-cleanup state, then return with an expired receipt and no password.
        try requests.begin(id: card.id, binder: folder, account: pending.account, message: message, now: now)
        try requests.ready(id: card.id)
        #expect(run(c, connections, placer, password: nil, at: now.addingTimeInterval(PlacedDrafts.lifetime)) == .none)
        #expect(requests.all().isEmpty && placer.messages.count == 1)
        #expect(try history.record(for: pending) == nil)
    }

    @Test func readBackUsesThePlacedFolderAndReportsOnlyToItsConnection() throws {
        let (c, folder, connections) = try setup()
        let (card, digest) = try card(c, folder)
        _ = try approve(c, folder, card, digest)
        let placer = Placer()
        #expect(run(c, connections, placer) == .placed)
        let config = try #require(try connections.configuration(for: folder))
        let history = try PlacedDrafts(support: c.support)
        #expect(try history.comparisons(for: config, at: now).first?.result == nil)
        let filtered = try connections.configure(folder: folder, account: config.account, mailbox: "Invented receipts", subject: "garden")
        #expect(filtered.id != config.id)
        #expect(try history.comparisons(for: filtered, at: now).first?.card == card.id)
        _ = DraftPlacing.run(support: c.support, connections: connections, password: { _ in "invented" }, available: { _ in true },
                             place: { try placer.place($0, $1, $2, $3, $4) }, readBack: { _, _, target, approved, _ in
            #expect(target == "Drafts" && approved.messageID == DraftCard.messageID(card: card.id))
            return .init(status: .matched, differences: [.recipients])
        }, now: now)
        let comparison = try #require(try history.comparisons(for: filtered, at: now).first)
        #expect(comparison.result == .init(status: .matched, differences: [.recipients]))
        #expect(placer.messages.count == 1)
        let next = try #require(IMAPAccount(host: "mail.example.invalid", port: 993, security: .tls, user: "other@example.invalid"))
        let changed = try connections.configure(folder: folder, account: next, mailbox: "INBOX")
        #expect(try history.comparisons(for: changed, at: now).isEmpty)
    }

    @Test func anUnavailableReceiptStoreLeavesTheApprovedMessageAndShowsWhy() throws {
        let (c, folder, connections) = try setup()
        let (card, digest) = try card(c, folder)
        _ = try approve(c, folder, card, digest)
        let receipts = c.support.appendingPathComponent("capture/placed-drafts")
        try AtomicFile.makePrivateFolder(receipts)
        try AtomicFile.write(Data("invented unreadable receipt store".utf8), to: receipts.appendingPathComponent("records.sqlite"))
        let requests = DraftRequests(support: c.support)
        let message = try requests.message(id: card.id)
        let placer = Placer()
        #expect(run(c, connections, placer) == .failed)
        let entry = try #require(requests.all().first)
        #expect(entry.state == .failed && entry.failure?.contains("Placement history") == true)
        #expect(placer.messages.isEmpty)
        #expect(try requests.message(id: card.id) == message)
    }

    @Test func aFailureThatWillNotPassWaitsForThePersonAndOneThatMayIsTriedAgain() throws {
        let (c, folder, connections) = try setup()
        let (card, digest) = try card(c, folder)
        _ = try approve(c, folder, card, digest)
        let requests = DraftRequests(support: c.support)
        let placer = Placer()
        placer.failure = IMAPIntakeImport.Refused.unavailable
        #expect(run(c, connections, placer) == .waiting)
        #expect(requests.all().map(\.state) == [.ready])
        for (failure, reason) in [(IMAPDraftAppend.Refused.noDraftsFolder as any Error, "no drafts folder"),
                                  (IMAPIntakeImport.Refused.authentication, "sign-in refused"), (IMAPIntakeImport.Refused.untrusted, "certificate changed")] {
            try requests.ready(id: card.id)
            placer.failure = failure
            #expect(run(c, connections, placer) == .failed)
            #expect(requests.all().first?.failure == reason)
        }
        // Failed stays failed until the person chooses Try again; nothing is placed meanwhile.
        placer.failure = nil
        #expect(run(c, connections, placer) == .none)
        #expect(placer.messages.isEmpty)
        // The binder's connection moved to another account since approval: the draft goes nowhere.
        try requests.ready(id: card.id)
        let other = try #require(IMAPAccount(host: "mail.example.invalid", port: 993, security: .tls, user: "someone-else@example.invalid"))
        _ = try connections.configure(folder: folder, account: other, mailbox: "INBOX")
        #expect(run(c, connections, placer) == .waiting || requests.all().first?.failure == "account changed")
        #expect(requests.all().first?.failure == "account changed" && placer.messages.isEmpty)
        // A binder whose email connection was removed fails at once.
        try requests.ready(id: card.id)
        try connections.disable(folder: folder)
        _ = run(c, connections, placer)
        #expect(placer.messages.isEmpty || requests.all().isEmpty)
    }

    /// An approval that did not finish: long after, its request is placed when the card is approved, and removed when not.
    @Test func aRequestLeftByAnUnfinishedApprovalIsSettled() throws {
        let (c, folder, connections) = try setup()
        let requests = DraftRequests(support: c.support)
        let (card, _) = try card(c, folder)
        try requests.begin(id: card.id, binder: folder, account: "me@example.invalid@mail.example.invalid:993", message: Data("Message-ID: <a@b>\r\n\r\nx".utf8), now: now)
        let placer = Placer()
        // Recent: an approval may be writing it now, so it is left alone.
        #expect(run(c, connections, placer, at: now.addingTimeInterval(60)) == .none)
        #expect(requests.all().map(\.state) == [.approving])
        // Long after, with the card never approved: removed, never placed.
        #expect(run(c, connections, placer, at: now.addingTimeInterval(3600)) == .none)
        #expect(requests.all().isEmpty && placer.messages.isEmpty)
        // With the card's ops written but the card not yet marked, as a stop between the two leaves it: placed.
        try requests.begin(id: card.id, binder: folder, account: "me@example.invalid@mail.example.invalid:993", message: Data("Message-ID: <a@b>\r\n\r\nx".utf8), now: now)
        _ = try TekaStore(folder: folder).approve(card, now: now)
        var unmarked = try #require(ProposalStore.list(in: folder).first { $0.0.id == card.id }?.0).raw
        unmarked.set("state", .str("proposed"))
        try ProposalStore.save(Proposal(raw: unmarked), in: folder)
        #expect(run(c, connections, placer, at: now.addingTimeInterval(3600)) == .placed)
        #expect(placer.messages.count == 1)
    }
}

/// The binder's page lists its approved drafts not placed yet, and the person may try a failed one again or discard it;
/// only a draft of that binder (integrations.md §5.2).
@Suite(.serialized) struct DraftCommandTests {
    @Test func aDraftStaysWithItsPhysicalBinderWhenTheOldLocationIsReused() async throws {
        let t = DraftPlacingTests()
        let (c, folder, connections) = try t.setup()
        let (card, digest) = try t.card(c, folder)
        _ = try t.approve(c, folder, card, digest)
        let moved = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.copyItem(at: moved, to: folder)
        let originalConfig = try #require(try connections.configuration(for: moved))
        _ = try connections.configure(folder: folder, account: originalConfig.account, mailbox: "INBOX")
        let runtime = BinderIMAPRuntime(support: c.support, connections: connections, passwords: BinderIMAPRuntimeTests.passwords(),
                                       fetch: { _, _, _ in throw IMAPIntakeImport.Refused.unavailable })
        func call(_ name: String, _ target: URL) async throws -> JSONValue {
            try JSONParser.parse(await runtime.respond(BinderIMAPRuntimeTests.request(name, target, [("id", .str(card.id))]))).value
        }
        #expect(try await call("imap_drafts", folder)["drafts"] == .array([]))
        #expect(try await call("imap_draft_discard", folder)["ok"] == .bool(false))
        #expect(try await call("imap_draft_retry", folder)["ok"] == .bool(false))
        #expect(try await call("imap_drafts", moved)["drafts"]?.arrayValue?.first?["id"] == .str(card.id))
        let placer = DraftPlacingTests.Placer()
        #expect(try await call("imap_draft_reconnect", folder)["ok"] == .bool(false))
        #expect(t.run(c, connections, placer) == .placed && placer.messages.count == 1)
        let (next, nextDigest) = try t.card(c, moved)
        let approved = try t.approve(c, moved, next, nextDigest)
        try #require(approved["ok"] == .bool(true), "\(approved)")
        #expect(t.run(c, connections, placer) == .placed && placer.messages.count == 2)
    }

    @Test func aRestoredCopyCanExplicitlyReconnectItsOwnAppliedDraft() async throws {
        let t = DraftPlacingTests()
        let (c, original, connections) = try t.setup()
        let (card, digest) = try t.card(c, original)
        _ = try t.approve(c, original, card, digest)
        let config = try #require(try connections.configuration(for: original))
        let copy = original.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: original, to: copy)
        try FileManager.default.removeItem(at: original)
        _ = try connections.configure(folder: copy, account: config.account, mailbox: "INBOX")
        let runtime = BinderIMAPRuntime(support: c.support, connections: connections, passwords: BinderIMAPRuntimeTests.passwords(),
                                       fetch: { _, _, _ in throw IMAPIntakeImport.Refused.unavailable })
        func call(_ command: String) async throws -> JSONValue {
            try JSONParser.parse(await runtime.respond(BinderIMAPRuntimeTests.request(command, copy, [("id", .str(card.id))]))).value
        }
        let requests = DraftRequests(support: c.support)
        let originalMessage = try requests.message(id: card.id)
        #expect(try await call("imap_drafts")["drafts"]?.arrayValue?.first?["state"] == .str("reconnect"))
        #expect(try await call("imap_draft_retry")["ok"] == .bool(false))
        #expect(try await call("imap_draft_reconnect")["drafts"]?.arrayValue?.first?["state"] == .str("failed"))
        let placer = DraftPlacingTests.Placer()
        #expect(t.run(c, connections, placer) == .none && placer.messages.isEmpty)
        #expect(try await call("imap_draft_retry")["ok"] == .bool(true))
        #expect(t.run(c, connections, placer) == .placed && placer.messages == [originalMessage])
    }

    @Test func aRequestWithoutPhysicalOwnershipKeepsItsMessageAndWaits() async throws {
        let t = DraftPlacingTests()
        let (c, folder, connections) = try t.setup()
        let (card, digest) = try t.card(c, folder)
        _ = try t.approve(c, folder, card, digest)
        let file = c.support.appendingPathComponent("capture/draft-requests/").appendingPathComponent(card.id).appendingPathComponent("request.json")
        var metadata = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        metadata.removeValue(forKey: "binder_instance")
        try AtomicFile.write(JSONSerialization.data(withJSONObject: metadata), to: file)
        let requests = DraftRequests(support: c.support)
        let message = try requests.message(id: card.id)
        let entry = try #require(requests.all().first)
        #expect(!entry.belongs(to: folder))
        let placer = DraftPlacingTests.Placer()
        #expect(t.run(c, connections, placer) == .waiting && placer.messages.isEmpty)
        #expect(try requests.message(id: card.id) == message)
    }

    @Test func thePageListsRetriesAndDiscardsOnlyItsOwnDrafts() async throws {
        let outer = DraftPlacingTests()
        let (c, folder, connections) = try outer.setup()
        let (other, otherFolder, _) = try outer.setup()
        _ = other
        let requests = DraftRequests(support: c.support)
        let mine = UUIDv7.make(now: outer.now), theirs = UUIDv7.make(now: outer.now.addingTimeInterval(1))
        try requests.begin(id: mine, binder: folder, account: "x", message: Data("x".utf8), subject: "Invented invoice", now: outer.now)
        try requests.failed(id: mine, reason: "no drafts folder")
        try requests.begin(id: theirs, binder: otherFolder, account: "x", message: Data("x".utf8), now: outer.now)
        let runtime = BinderIMAPRuntime(support: c.support, connections: connections, passwords: BinderIMAPRuntimeTests.passwords(),
                                        fetch: { _, _, _ in throw IMAPIntakeImport.Refused.unavailable })
        func ask(_ command: String, _ fields: [(String, JSONValue)] = []) async throws -> JSONValue {
            try JSONParser.parse(await runtime.respond(BinderIMAPRuntimeTests.request(command, folder, fields))).value
        }
        let listed = try await ask("imap_drafts")
        #expect(listed["drafts"]?.arrayValue?.map { $0["id"] } == [.string(mine)])
        #expect(listed["drafts"]?.arrayValue?.first?["failure"] == .str("no drafts folder"))
        #expect(try await ask("imap_draft_retry", [("id", .string(mine))])["drafts"]?.arrayValue?.first?["state"] == .str("ready"))
        #expect(listed["drafts"]?.arrayValue?.first?["subject"] == .str("Invented invoice"))
        // A failed-row button clicked after the draft was retried leaves the ready request alone.
        #expect(try await ask("imap_draft_discard", [("id", .string(mine)), ("if_failed", .bool(true))])["drafts"]?.arrayValue?.first?["state"] == .str("ready"))
        // Another binder's draft is never touched from this one.
        #expect(try await ask("imap_draft_discard", [("id", .string(theirs))])["ok"] == .bool(false))
        #expect(requests.all().contains { $0.id == theirs })
        #expect(try await ask("imap_draft_discard", [("id", .string(mine))])["drafts"]?.arrayValue?.isEmpty == true)
        #expect(requests.all().map(\.id) == [theirs])
    }
}

/// What the bug hunt found, each kept from coming back (decisions.md D41).
@Suite(.serialized) struct DraftPlacingHuntTests {
    let t = DraftPlacingTests()

    @Test func anAppliedDraftCardIsNeverQueuedAgain() throws {
        let (c, folder, connections) = try t.setup()
        let (card, digest) = try t.card(c, folder)
        _ = try t.approve(c, folder, card, digest)
        let placer = DraftPlacingTests.Placer()
        #expect(t.run(c, connections, placer) == .placed)
        // The same approval again, with the digest recorded after the first: refused, and nothing is queued.
        let again = try #require(try c.loadDigests()[c.key(folder, card.id)])
        #expect(JSONValue.string(again) != digest)
        let r = try t.approve(c, folder, card, .string(again))
        #expect(r["ok"] == .bool(false))
        #expect(r["error"]?.stringValue?.contains("applied") == true)
        #expect(DraftRequests(support: c.support).all().isEmpty)
        #expect(t.run(c, connections, placer, at: t.now.addingTimeInterval(3600)) == .none && placer.messages.count == 1)
    }

    @Test func aDraftWithNoKnownAnswerIsSpacedOutThenToldAndHoldsUpNoOther() throws {
        let (c, folder, connections) = try t.setup()
        let (first, d1) = try t.card(c, folder)
        _ = try t.approve(c, folder, first, d1)
        let requests = DraftRequests(support: c.support)
        let placer = DraftPlacingTests.Placer()
        placer.failure = IMAPIntakeImport.Refused.unavailable
        var at = t.now
        #expect(t.run(c, connections, placer, at: at) == .waiting)
        // Within the spacing it is not tried again.
        #expect(t.run(c, connections, placer, at: at.addingTimeInterval(60)) == .waiting)
        #expect(requests.all().first?.attempts == 1)
        at = at.addingTimeInterval(DraftPlacing.retryAfter + 1)
        #expect(t.run(c, connections, placer, at: at) == .waiting)
        at = at.addingTimeInterval(DraftPlacing.retryAfter + 1)
        #expect(t.run(c, connections, placer, at: at) == .failed)
        #expect(requests.all().first?.failure == "not placed: the server refused it or did not answer")
    }

    /// The card file is not proof: only the binder's op log says an approval went through.
    @Test func aCardFileSayingAppliedIsNoApproval() throws {
        let (c, folder, connections) = try t.setup()
        let (card, _) = try t.card(c, folder)
        let requests = DraftRequests(support: c.support)
        try requests.begin(id: card.id, binder: folder, account: "me@example.invalid@mail.example.invalid:993", message: Data("Message-ID: <a@b>\r\n\r\nx".utf8), now: t.now)
        var forged = card.raw
        forged.set("state", .str("applied"))
        try ProposalStore.save(Proposal(raw: forged), in: folder)
        let placer = DraftPlacingTests.Placer()
        #expect(t.run(c, connections, placer, at: t.now.addingTimeInterval(3600)) == .none)
        #expect(requests.all().isEmpty && placer.messages.isEmpty)
    }

    @Test func aBinderPutAwayKeepsItsDraftsFromGoingLater() async throws {
        let (c, folder, connections) = try t.setup()
        let (card, digest) = try t.card(c, folder)
        _ = try t.approve(c, folder, card, digest)
        let runtime = BinderIMAPRuntime(support: c.support, connections: connections, passwords: BinderIMAPRuntimeTests.passwords(),
                                        fetch: { _, _, _ in throw IMAPIntakeImport.Refused.unavailable })
        try await runtime.retire(folder)
        #expect(DraftRequests(support: c.support).all().first?.failure == "binder put away")
        #expect(t.run(c, connections, DraftPlacingTests.Placer()) == .none)
    }
}
