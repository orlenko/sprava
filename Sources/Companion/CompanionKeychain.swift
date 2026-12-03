import Foundation
import Security
import SpravaKit

/// Explicit production backend; constructing it performs no Keychain access. companion-v0 §9.1.
///
/// The items are local to this Mac, never synchronized, and never ask: a background task fails closed while the
/// Keychain is locked, rather than hanging on a dialog. Like Sprava's other secrets they are kept in the
/// data-protection Keychain by a provisioned app, and in the Mac login Keychain by one without the entitlement
/// (`LocalKeychainSecret`): the background part has none, and a store that refused it left the phone list unable to
/// connect at all.
public struct CompanionKeychain: CompanionCredentialStorage {
    private let item: LocalKeychainSecret
    public init() { item = LocalKeychainSecret(service: "org.sprava.companion", label: "Sprava companion credentials") }
    init(item: LocalKeychainSecret) { self.item = item }

    public func read(account: String) throws -> Data? {
        let (status, bytes) = item.read(account: account)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes, bytes.count <= 4096 else { throw CompanionCredentialError.unavailable }
        return bytes
    }
    /// An item is written once: one that is there is left as it is, and the answer is false.
    public func insert(account: String, bytes: Data) throws -> Bool {
        guard bytes.count <= 4096 else { throw CompanionCredentialError.invalid }
        let status = item.insert(bytes, account: account)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw CompanionCredentialError.unavailable }
        return true
    }
    public func remove(account: String) throws {
        guard item.write(nil, account: account) == errSecSuccess else { throw CompanionCredentialError.unavailable }
    }
}
