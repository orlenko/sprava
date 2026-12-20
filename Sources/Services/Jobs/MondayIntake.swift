import Capture
import Foundation
import Security
import SpravaKit

/// One board per action. Only the board ID and a GraphQL query go out with the account token.
/// The token stays out of script settings, command arguments, binder files, errors and run history.
struct MondayIntake: Sendable {
    enum Problem: String, Error {
        case credential = "Check the Monday.com token in Edit and unlock this Mac’s Keychain."
        case access = "Check the board ID, token and permission to read board updates."
        case network = "Could not reach Monday.com. Try again later."
        case incomplete = "Monday.com returned an incomplete list. The import position was kept."
        case gap = "Could not find the previous update. Check the board before starting a new import."
        case publish = "Could not add all updates. Check the original binder and disk space, then retry."
    }

    struct Batch: Sendable {
        var files: [(String, Data)] = []
        var cursor: String?
    }

    let read: @Sendable (UUID) -> String?
    let write: @Sendable (UUID, String?) -> Bool
    let fetch: @Sendable (URLRequest) async throws -> Data
    let writer: DispatchQueue

    static func live(writer: DispatchQueue) -> Self {
        let item = LocalKeychainSecret(service: "org.sprava.monday", label: "Sprava Monday.com")
        return Self(read: { id in
            let (status, data) = item.read(account: id.uuidString)
            guard status == errSecSuccess, let data else { return nil }
            return String(data: data, encoding: .utf8)
        }, write: { id, token in
            item.write(token.map { Data($0.utf8) }, account: id.uuidString, allowInteraction: token != nil) == errSecSuccess
        }, fetch: download, writer: writer)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func download(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw Problem.network }
        if [401, 403].contains(http.statusCode) { throw Problem.access }
        guard http.statusCode == 200 else { throw Problem.network }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4 << 20 else { throw Problem.incomplete }
            data.append(byte)
        }
        return data
    }

    private struct Reply: Decodable {
        struct Payload: Decodable { let boards: [Board] }
        struct Board: Decodable { let id: String; let updates: [Update] }
        struct Update: Decodable {
            struct Author: Decodable { let name: String? }
            let id: String
            let item_id: String?
            let created_at: String
            let creator: Author?
            let text_body: String?
        }
        struct GraphError: Decodable {}
        let errors: [GraphError]?
        let data: Payload?
    }

    static func validID(_ value: String) -> Bool { value.wholeMatch(of: /[1-9][0-9]{0,24}/) != nil }

    static func validToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 8192 && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Read newest first, stop at the last committed update, publish oldest first. An empty initial board
    /// has a distinct cursor so the next run can import more than the initial page. Never skip a lost page.
    func load(board: String, action: UUID, after cursor: String?) async throws -> Batch {
        guard Self.validID(board) else { throw Problem.access }
        guard let token = read(action), Self.validToken(token) else { throw Problem.credential }
        let query = """
            query SpravaUpdates($board: ID!, $page: Int!) {
              boards(ids: [$board]) {
                id updates(limit: 25, page: $page) { id item_id created_at creator { name } text_body }
              }
            }
            """
        var batch = Batch()
        var seen = Set<String>()
        var size = 0
        func readPage(_ page: Int) async throws -> [Reply.Update] {
            var request = URLRequest(url: URL(string: "https://api.monday.com/v2")!)
            request.httpMethod = "POST"
            request.setValue(token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": ["board": board, "page": page]])
            let data = try await fetch(request)
            size += data.count
            guard size <= 16 << 20, let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw Problem.incomplete }
            guard reply.errors?.isEmpty != false, let boards = reply.data?.boards, boards.count == 1,
                  boards[0].id == board else { throw Problem.access }
            return boards[0].updates
        }
        var previous: [String] = []
        for page in 1...40 {
            let updates = try await readPage(page)
            // Numbered pages move if an update is inserted or removed. Confirm the preceding page
            // still ends at the same boundary before accepting even a page that contains our cursor.
            if page > 1 {
                let again = try await readPage(page - 1)
                guard again.map(\.id) == previous else { throw Problem.incomplete }
            }
            previous = updates.map(\.id)
            if page == 1 { batch.cursor = updates.first?.id ?? "0" }
            for update in updates {
                guard Self.validID(update.id) else { throw Problem.incomplete }
                if update.id == cursor { return batch }
                guard seen.insert(update.id).inserted else { continue }
                let body = update.text_body ?? ""
                let text = """
                    # Monday.com update \(update.id)

                    Board \(board) · Item \(update.item_id ?? "—")
                    \(update.creator?.name ?? "Unknown author") · \(update.created_at)

                    \(body.isEmpty ? "This update has no plain text. View the original in Monday.com." : body)
                    """
                batch.files.append(("monday-\(board)-\(update.id).md", Data(text.utf8)))
            }
            if cursor == nil { return batch }
            if updates.count < 25 {
                guard cursor == "0" else { throw Problem.gap }
                return batch
            }
        }
        throw Problem.gap
    }

    /// The same serial queue as intake drops and binder removal. Recheck identity here after network I/O.
    func publish(_ batch: Batch, folder: URL, ready: @escaping @Sendable () -> Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                do {
                    guard ready(), let root = try StateDirectory.open(folder),
                          let intake = try root.directory("intake", create: true) else { throw Problem.publish }
                    if let free = IntakeDrop.freeSpace(folder), free < IntakeDrop.reserve + Int64(batch.files.reduce(0) { $0 + $1.1.count }) {
                        throw Problem.publish
                    }
                    for (name, data) in batch.files.reversed() {
                        try intake.createImmutable(data, to: name)
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: Problem.publish) }
            }
        }
    }
}
