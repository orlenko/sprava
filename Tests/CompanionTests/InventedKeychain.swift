import Foundation
import LocalAuthentication
import Security
@testable import Companion
@testable import SpravaKit
import Testing

/// The two Keychains of a Mac, in memory, answering as the real ones were seen to (macOS 27): a process without the
/// entitlement is refused every change in the data-protection Keychain, and a read there finds nothing.
final class InventedKeychain: @unchecked Sendable {
    private let lock = NSLock()
    /// What the data-protection Keychain answers; `errSecMissingEntitlement` for a process without the entitlement.
    var protectedStatus = errSecSuccess
    /// What the login Keychain answers.
    var loginStatus = errSecSuccess
    /// A read that reports success and gives no bytes.
    var readGivesNothing = false
    private(set) var protected: [String: Data] = [:]
    private(set) var login: [String: Data] = [:]
    /// Every call: which Keychain, and the account.
    private(set) var calls: [(protected: Bool, account: String)] = []

    private func admit(_ query: [String: Any], read: Bool = false) -> (protected: Bool, account: String, status: OSStatus) {
        let protected = query[kSecUseDataProtectionKeychain as String] as? Bool == true
        let account = query[kSecAttrAccount as String] as? String ?? ""
        calls.append((protected, account))
        #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(query[kSecAttrService as String] as? String == "org.sprava.companion")
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
        #expect(query[kSecAttrAccess as String] == nil)
        var status = protected ? protectedStatus : loginStatus
        if read, protected, status == errSecMissingEntitlement { status = errSecItemNotFound }
        return (protected, account, status)
    }

    var store: CompanionKeychain {
        CompanionKeychain(item: LocalKeychainSecret(service: "org.sprava.companion", label: "Sprava companion credentials", operations: .init(
            read: { query in
                self.lock.withLock {
                    let (protected, account, status) = self.admit(query, read: true)
                    guard status == errSecSuccess else { return (status, nil) }
                    #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
                    guard let bytes = (protected ? self.protected : self.login)[account] else { return (errSecItemNotFound, nil) }
                    return (errSecSuccess, self.readGivesNothing ? nil : bytes)
                }
            }, update: { query, _ in
                self.lock.withLock {
                    let (protected, account, status) = self.admit(query)
                    guard status == errSecSuccess else { return status }
                    return (protected ? self.protected : self.login)[account] == nil ? errSecItemNotFound : errSecSuccess
                }
            }, add: { query in
                self.lock.withLock {
                    let (protected, account, status) = self.admit(query)
                    guard status == errSecSuccess else { return status }
                    #expect(query[kSecAttrLabel as String] as? String == "Sprava companion credentials")
                    let accessible = query[kSecAttrAccessible as String] as? String
                    #expect(accessible == (protected ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String : nil))
                    guard (protected ? self.protected : self.login)[account] == nil else { return errSecDuplicateItem }
                    let bytes = query[kSecValueData as String] as? Data
                    if protected { self.protected[account] = bytes } else { self.login[account] = bytes }
                    return errSecSuccess
                }
            }, remove: { query in
                self.lock.withLock {
                    let (protected, account, status) = self.admit(query)
                    guard status == errSecSuccess else { return status }
                    let removed = protected ? self.protected.removeValue(forKey: account) : self.login.removeValue(forKey: account)
                    return removed == nil ? errSecItemNotFound : errSecSuccess
                }
            })))
    }
}
