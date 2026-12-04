import CryptoKit
import Foundation
import SpravaKit

/// The devices the person let in through the remote door (docs/remote.md section 3, item 3), in a file of Sprava's
/// own state. A device is signed in with a key the app shows once; from then on it carries a cookie. Sprava keeps
/// the SHA-256 of each, never the key or the cookie, so nothing in its state signs a device in.
public struct RemoteDevices: Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var id: String
        /// As the person typed it. It stays in this file: no log and no answer to a device carries it.
        public var name: String
        var cookie: String
        public var added: Double
        public var lastUsed: Double?
    }

    struct Key: Codable, Equatable {
        var hash: String
        var name: String
        var expires: Double
    }

    struct Stored: Codable, Equatable {
        var devices: [Device] = []
        var keys: [Key] = []
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String { "Sprava's record of the devices let in cannot be read or written; it was left as it is" }
    }

    /// How long a key from the app works, in seconds.
    public static let keyLife: TimeInterval = 600
    /// A device's last use is recorded at most this often, so a page that polls does not rewrite the file each time.
    public static let useGrain: TimeInterval = 60
    public static let maximumDevices = 32, maximumName = 64

    public let url: URL
    private static let lock = NSLock()

    public init(support: URL) { url = support.appendingPathComponent("remote/devices.json") }

    static func hash(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 256 random bits, in letters a link and a cookie both carry as they are.
    static func secret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)   // the kernel generator; it cannot fail
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Empty only when the file is not there. One that cannot be read throws, so it is never saved over with less.
    func load() throws -> Stored {
        do { return try StateFile.read(Stored.self, from: url) ?? Stored() } catch { throw Failure() }
    }

    func save(_ stored: Stored) throws {
        do { try StateFile.write(try JSONEncoder().encode(stored), to: url) } catch { throw Failure() }
    }

    private func change<T>(_ body: (inout Stored) throws -> T) throws -> T {
        try Self.lock.withLock {
            var stored = try load()
            let before = stored
            let result = try body(&stored)
            if stored != before { try save(stored) }
            return result
        }
    }

    public func list() throws -> [Device] { try Self.lock.withLock { try load().devices } }

    /// The letters and digits of a sign-in code: none that reads as another (no 0, 1, I or O).
    static let codeLetters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let codeLength = 10
    static let longestTyped = 64

    /// A sign-in code: ten of those letters, 50 random bits, short enough to type on a device that has no camera
    /// to scan the link with. It is spent by one use, runs out in ten minutes, and is taken only from a request
    /// that already carries the person's tailnet identity (docs/remote.md section 3).
    static func code() -> String {
        var bytes = [UInt8](repeating: 0, count: codeLength)
        arc4random_buf(&bytes, bytes.count)   // the kernel generator; it cannot fail
        return String(bytes.map { codeLetters[Int($0 & 31)] })   // 32 letters: every one as likely as another
    }

    /// A code as the person typed or pasted it: in capitals, without the hyphen and spaces it is shown with.
    static func typed(_ text: String) -> String { String(text.uppercased().filter { codeLetters.contains($0) }) }

    /// A code as it is shown: two groups of five.
    public static func shown(_ code: String) -> String { code.prefix(5) + "-" + code.dropFirst(5) }

    /// A key for one new device, to show the person once: as a link, and as a code to type. It works once, for ten
    /// minutes. Keys that ran out are dropped here.
    public func newKey(name: String, now: Date = Date()) throws -> String {
        let key = Self.code()
        try change { stored in
            stored.keys.removeAll { $0.expires <= now.timeIntervalSince1970 }
            stored.keys.append(Key(hash: Self.hash(key), name: String(name.prefix(Self.maximumName)),
                                   expires: now.timeIntervalSince1970 + Self.keyLife))
            stored.keys = Array(stored.keys.suffix(8))
        }
        return key
    }

    /// Signs a device in with a key: the cookie to give it, or nil when the key is unknown, used or too old. The
    /// key is spent whether or not the device could be recorded.
    public func redeem(_ key: String, now: Date = Date()) throws -> String? {
        // A code as it is typed is a dozen characters; anything much longer is not one, and is not even read through.
        guard key.utf8.count <= Self.longestTyped else { return nil }
        let hash = Self.hash(Self.typed(key)), cookie = Self.secret()
        return try change { stored in
            guard let index = stored.keys.firstIndex(where: { $0.hash == hash }) else { return nil }
            let found = stored.keys.remove(at: index)
            guard found.expires > now.timeIntervalSince1970, stored.devices.count < Self.maximumDevices else { return nil }
            stored.devices.append(Device(id: UUID().uuidString.lowercased(), name: found.name, cookie: Self.hash(cookie),
                                         added: now.timeIntervalSince1970, lastUsed: now.timeIntervalSince1970))
            return cookie
        }
    }

    /// The device this cookie belongs to, if the person has not removed it; its use is recorded, coarsely. A record
    /// that cannot be read lets nobody in.
    public func device(cookie: String, now: Date = Date()) -> Device? {
        let hash = Self.hash(cookie)
        return try? change { stored in
            guard let index = stored.devices.firstIndex(where: { $0.cookie == hash }) else { return nil }
            if now.timeIntervalSince1970 - (stored.devices[index].lastUsed ?? 0) >= Self.useGrain {
                stored.devices[index].lastUsed = now.timeIntervalSince1970
            }
            return stored.devices[index]
        }
    }

    /// Removes a device: its cookie stops working at once. One that is not there is no error.
    public func remove(_ id: String) throws {
        try change { stored in stored.devices.removeAll { $0.id == id } }
    }
}
