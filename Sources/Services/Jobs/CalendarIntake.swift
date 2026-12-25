import Foundation
import Security
import SpravaKit

/// One subscribed calendar per action, read at its iCalendar address. Anyone who has the address can read the calendar,
/// so it is kept as a password is: in the Keychain, and out of settings, binder files, errors and run history.
struct CalendarIntake: Sendable {
    enum Problem: String, Error {
        case credential = "Check the calendar address in Edit and unlock this Mac’s Keychain."
        case access = "The calendar did not open at its address. Copy the address again and save it in Edit."
        case network = "Could not reach the calendar. Try again later."
        case notACalendar = "That address did not answer with a calendar. Use the iCal address, not the calendar’s web page."
        case incomplete = "The calendar arrived incomplete. Nothing was imported."
        case tooLarge = "This calendar is too large to import: over 16 MB, or over 5,000 events coming up."
        case publish = "Could not add the calendar file. Check the original binder and disk space, then retry."
    }

    struct Batch: Sendable {
        var files: [(String, Data)] = []
        var seen: [String: CalendarListing.Seen]
        var result: String
    }

    static let limit = 16 << 20

    let read: @Sendable (UUID) -> String?
    let write: @Sendable (UUID, String?) -> Bool
    let fetch: @Sendable (URLRequest) async throws -> Data
    let writer: DispatchQueue

    static func live(writer: DispatchQueue) -> Self {
        let item = LocalKeychainSecret(service: "org.sprava.calendar", label: "Sprava Calendar")
        return Self(read: { id in
            let (status, data) = item.read(account: id.uuidString)
            guard status == errSecSuccess, let data else { return nil }
            return String(data: data, encoding: .utf8)
        }, write: { id, address in
            item.write(address.map { Data($0.utf8) }, account: id.uuidString, allowInteraction: address != nil) == errSecSuccess
        }, fetch: download, writer: writer)
    }

    /// A calendar service may answer from another of its hosts, so a redirect is followed, but never off https.
    private final class SecureRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
        }
    }

    private static func download(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: SecureRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw Problem.network }
        if [400, 401, 403, 404, 410].contains(http.statusCode) { throw Problem.access }
        guard http.statusCode == 200 else { throw Problem.network }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw Problem.tooLarge }
            data.append(byte)
        }
        return data
    }

    /// The address as the person pasted it: https, or webcal, which is https by another name.
    static func address(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096, !text.contains(where: \.isWhitespace), var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["https", "webcal", "webcals"].contains(scheme),
              parts.host?.isEmpty == false else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    /// Reads the calendar and compares it with what the last read left. The file is named for its day and its text, so a
    /// run repeated after a crash finds its own file, and a later change the same day makes another.
    func load(action: UUID, name: String, after seen: [String: CalendarListing.Seen]?, now: Date = Date(),
              zone: TimeZone = .current) async throws -> Batch {
        guard let url = read(action).flatMap(Self.address) else { throw Problem.credential }
        var request = URLRequest(url: url)
        request.setValue("text/calendar", forHTTPHeaderField: "Accept")
        let data = try await fetch(request)
        let feed: CalendarFeed
        do { feed = try CalendarFeed(data) }
        catch CalendarFeed.Unreadable.incomplete { throw Problem.incomplete }
        catch { throw Problem.notACalendar }
        let listing = CalendarListing(feed, today: CalendarDate.today(in: zone, now: now), zone: zone)
        guard !listing.tooMany else { throw Problem.tooLarge }
        let changes = listing.changes(since: seen)
        var batch = Batch(seen: listing.seen, result: seen == nil ? "Nothing coming up" : "No changes")
        guard let text = listing.markdown(name: name, changes: changes) else { return batch }
        batch.files = [("calendar-\(listing.today)-\(CalendarListing.hash(text).prefix(8)).md", Data(text.utf8))]
        let count = listing.coming.count + listing.unclear.count
        batch.result = changes.map { "\($0.new.count) new or changed, \($0.gone.count) gone: added to intake" }
            ?? "Listed \(count) event\(count == 1 ? "" : "s") in intake"
        return batch
    }

    func publish(_ batch: Batch, folder: URL, ready: @escaping @Sendable () -> Bool) async throws {
        do { try await IntakePublishing.publish(batch.files, folder: folder, writer: writer, ready: ready) }
        catch { throw Problem.publish }
    }
}
