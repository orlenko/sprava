import Foundation

/// One HTTP/1.1 request as the remote door reads it (docs/remote.md section 2): a method, a path, its headers by
/// lower-case name, and a body whose length the request stated.
public struct RemoteRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method; self.path = path; self.headers = headers; self.body = body
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// An answer of the remote door. Every answer closes its connection and forbids keeping a copy.
public struct RemoteResponse: Equatable, Sendable {
    public var status: Int
    public var contentType: String?
    public var setCookie: String?
    public var body: Data

    public init(status: Int, contentType: String? = nil, setCookie: String? = nil, body: Data = Data()) {
        self.status = status; self.contentType = contentType; self.setCookie = setCookie; self.body = body
    }

    /// A refusal says nothing but its number: what was wrong with the request is not the caller's to learn.
    public static func refusal(_ status: Int) -> RemoteResponse { RemoteResponse(status: status) }

    public static func json(_ text: String, status: Int = 200) -> RemoteResponse {
        RemoteResponse(status: status, contentType: "application/json", body: Data(text.utf8))
    }
}

/// The reading and writing of HTTP/1.1 for the remote door: one request per connection, nothing kept alive, nothing
/// chunked, and limits that hold before a byte is taken for a request. It is the door's own, and small, because
/// every byte it reads comes from outside the Mac's runtime.
public enum RemoteHTTP {
    public static let maximumHead = 16 * 1024
    /// The conversation's own limit on a request (`ClaudeConversationRuntime.respond`).
    public static let maximumBody = 5 * 1024 * 1024

    public enum Parsed: Equatable, Sendable {
        /// Not all of it has arrived yet.
        case incomplete
        case request(RemoteRequest)
        /// Refused with this status; the connection is closed.
        case refused(Int)
    }

    /// The headers a check reads: one that arrives twice could be read one way by a proxy and another way here.
    static let single: Set<String> = ["host", "origin", "cookie", "content-length", "content-type", "transfer-encoding",
                                      "tailscale-user-login"]

    /// Reads the bytes received so far on a connection.
    public static func parse(_ bytes: Data) -> Parsed {
        let bytes = Data(bytes)   // from index zero
        let end = Data("\r\n\r\n".utf8)
        // The head, its closing blank line included, fits the limit or is refused: however the bytes arrived.
        guard let headEnd = bytes.prefix(maximumHead).range(of: end) else {
            return bytes.count >= maximumHead ? .refused(431) : .incomplete
        }
        let head = bytes[..<headEnd.lowerBound]
        // Printable ASCII and the line breaks only: no header is read through another encoding.
        guard head.allSatisfy({ (0x20...0x7e).contains($0) || $0 == 0x0d || $0 == 0x0a || $0 == 0x09 }) else { return .refused(400) }
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard first.count == 3, !lines.contains(where: { $0.contains("\r") || $0.contains("\n") }) else { return .refused(400) }
        guard first[2] == "HTTP/1.1" else { return .refused(505) }
        guard ["GET", "POST"].contains(first[0]) else { return .refused(405) }
        guard let path = Self.path(first[1]) else { return .refused(400) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .refused(400) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d || $0 == 0x5f }) else {
                return .refused(400)
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if let earlier = headers[name] {
                guard !single.contains(name) else { return .refused(400) }
                headers[name] = earlier + ", " + value
            } else {
                headers[name] = value
            }
        }
        guard headers["transfer-encoding"] == nil else { return .refused(501) }
        var length = 0
        if let stated = headers["content-length"] {
            guard !stated.isEmpty, stated.utf8.count <= 9, stated.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = Int(stated) else {
                return .refused(400)
            }
            guard n <= maximumBody else { return .refused(413) }
            length = n
        } else if first[0] == "POST" {
            return .refused(411)
        }
        guard first[0] == "POST" || length == 0 else { return .refused(400) }
        let received = bytes.count - headEnd.upperBound
        if received < length { return .incomplete }
        // One request per connection: bytes after it are a second request, which this door does not take.
        guard received == length else { return .refused(400) }
        return .request(RemoteRequest(method: first[0], path: path, headers: headers, body: Data(bytes[headEnd.upperBound...])))
    }

    /// The path of a request's target: plain names under the root, with no query, no step upward and no escape.
    static func path(_ target: String) -> String? {
        guard target.hasPrefix("/"), !target.hasPrefix("//"), target.utf8.count <= 1024,
              target.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x30 && $0 <= 0x39)
                  || $0 == 0x2f || $0 == 0x2e || $0 == 0x2d || $0 == 0x5f }),
              !target.components(separatedBy: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return target
    }

    static let reasons: [Int: String] = [
        200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
        408: "Request Timeout", 411: "Length Required", 413: "Content Too Large", 429: "Too Many Requests",
        431: "Request Header Fields Too Large", 500: "Internal Server Error", 501: "Not Implemented",
        503: "Service Unavailable", 505: "HTTP Version Not Supported",
    ]

    /// What a page of the door may load and reach: its own files and its own address, and nothing else.
    static let contentPolicy = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; "
        + "manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

    /// The bytes of an answer. Nothing in it may be kept by a browser or a proxy, shown in a frame, read as another
    /// type than the one stated, or named to another site as where a link came from.
    public static func encode(_ response: RemoteResponse) -> Data {
        var head = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Status")\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        if let type = response.contentType { head += "Content-Type: \(type)\r\n" }
        if let cookie = response.setCookie { head += "Set-Cookie: \(cookie)\r\n" }
        head += "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
        head += "X-Frame-Options: DENY\r\nContent-Security-Policy: \(contentPolicy)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + response.body
    }
}
