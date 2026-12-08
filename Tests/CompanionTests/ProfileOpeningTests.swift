import Foundation
import Testing
@testable import Companion
import SpravaKit

private enum OpeningFixtureError: Error { case unexpectedCredentialAccess }
private struct OpeningForbiddenSecrets: CompanionCredentialStorage {
    func read(account: String) throws -> Data? { throw OpeningFixtureError.unexpectedCredentialAccess }
    func insert(account: String, bytes: Data) throws -> Bool { throw OpeningFixtureError.unexpectedCredentialAccess }
    func remove(account: String) throws { throw OpeningFixtureError.unexpectedCredentialAccess }
}
private final class OpeningFixtureSecrets: CompanionCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func insert(account: String, bytes: Data) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard values[account] == nil else { return false }; values[account] = bytes; return true
    }
}
private struct OpeningFixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-profile-opening-" + UUID().uuidString)
    var database: URL { folder.appendingPathComponent("state.sqlite") }
    func prepare(origin: String = "https://relay.example") throws -> CompanionProfile {
        let p = try CompanionProfile(database: database,
            relay: CompanionRelayIdentity(origin: origin, instance: "0123456789abcdef0123456789abcdef"),
            secrets: OpeningFixtureSecrets())
        _ = try p.prepareAccount(); try p.recordClaimState(.checkingRefusal)
        return p
    }
}

@Test func anUnconfiguredProfileOpensWithoutTouchingCredentials() throws {
    let f = OpeningFixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
    #expect(try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets()) == nil)
    _ = try f.prepare()
    #expect(try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets()) != nil)
}

@Test(arguments: [13, 14, 15]) func olderPhoneStoresUpgradeInPlace(version: Int) throws {
    let additions = [
        (14, "rotation_state"), (14, "device_removals"), (15, "binder_cleanup"),
        (16, "rotation_keys"), (16, "discard_epochs")
    ]
    // These versions added empty tables only. Recreate the historical schema, with and without a relay.
    let missing = additions.filter { $0.0 > version }.map { $0.1 }
    let statements = CompanionProfile.schema.statements.filter { sql in
        !missing.contains(where: { sql.hasPrefix("CREATE TABLE \($0) (") })
    }
    for configured in [false, true] {
        let f = OpeningFixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let old = try StateStore.open(f.database, schema: .init(version: Int32(version), statements: statements))
        if configured {
            try old.write { try $0.execute("INSERT INTO profile (slot, origin, instance, epoch, claim_state) " +
                "VALUES (1, 'https://relay.example', '0123456789abcdef0123456789abcdef', 2, 'claimed')") }
        }
        let profile = try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets())
        #expect(try profile?.ownerClaimState() == (configured ? .claimed : nil))
        #expect(try old.read { try $0.rows("PRAGMA user_version") } == [[.integer(16)]])
        for (_, table) in additions {
            #expect(try old.read { try $0.rows("SELECT count(*) FROM \(table)") } == [[.integer(0)]])
        }
    }
}

@Test func reopeningUsesTheSavedRelayAndPreservesClaimAdmissionWithoutAccessingKeys() throws {
    for origin in ["https://relay.example", "http://localhost:9451"] {
        let f = OpeningFixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        _ = try f.prepare(origin: origin)
        let reopened = try #require(try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets()))
        #expect(reopened.relay.origin == origin && reopened.relay.instance == "0123456789abcdef0123456789abcdef")
        #expect(try reopened.ownerClaimState() == .checkingRefusal)
        // Credentials are deliberately unavailable: opening metadata cannot pretend the account has usable keys.
        #expect(throws: OpeningFixtureError.self) { try reopened.currentAccount() }
    }
}

@Test func corruptRelayMetadataIsRefusedWithoutOverwritingTheSavedBinding() throws {
    for (column, invalid) in [("origin", "http://relay.example"), ("instance", "not-an-instance")] {
        let f = OpeningFixture(); defer { try? FileManager.default.removeItem(at: f.folder) }; let p = try f.prepare()
        _ = try p.store.write { try $0.execute("UPDATE profile SET \(column) = ? WHERE slot = 1", .text(invalid)) }
        let before = try p.store.read { try $0.rows("SELECT origin, instance, epoch, claim_state FROM profile") }
        #expect(throws: CompanionCredentialError.invalid) {
            try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets())
        }
        #expect(try p.store.read { try $0.rows("SELECT origin, instance, epoch, claim_state FROM profile") } == before)
    }
}

@Test func anUnreadableExistingProfileThrowsInsteadOfReturningAnUnconfiguredResult() throws {
    let f = OpeningFixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
    try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true)
    let bytes = Data("Invented invalid SQLite file".utf8)
    try bytes.write(to: f.database)
    #expect(throws: (any Error).self) {
        try CompanionProfile.openConfigured(database: f.database, secrets: OpeningForbiddenSecrets())
    }
    #expect(try Data(contentsOf: f.database) == bytes)
}
