import Foundation
import SpravaKit

/// The log lines of requests the remote door refused (docs/remote.md section 5): a reason code and nothing the
/// request offered, since a name or a login in it is whatever a caller typed; and only a few lines a minute, with
/// a count of the rest, so a caller that keeps knocking cannot fill the log.
public final class RemoteRefusals: @unchecked Sendable {
    public enum Reason: String, Sendable { case host, login, origin, device, request, limit }

    public static let perMinute = 6

    private let lock = NSLock()
    private let log: @Sendable (String) -> Void
    private var minute = 0, written = 0, dropped = 0

    public init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    public func record(_ reason: Reason, now: Date = Date()) {
        let lines: [String] = lock.withLock {
            var lines: [String] = []
            let current = Int(now.timeIntervalSince1970 / 60)
            if current != minute {
                if dropped > 0 { lines.append("remote refused more=\(dropped)") }
                minute = current; written = 0; dropped = 0
            }
            if written < Self.perMinute {
                written += 1
                lines.append("remote refused reason=\(reason.rawValue)")
            } else {
                dropped += 1
            }
            return lines
        }
        lines.forEach(log)
    }

    /// The reason for a request the listener itself refused, by the status it answered.
    public static func reason(status: Int) -> Reason { [408, 413, 431, 503].contains(status) ? .limit : .request }
}

/// What the remote door answers to a request it has read (docs/remote.md sections 3 and 4). `GET` serves the door's
/// own pages and nothing else. Everything that reads or changes a binder is a `POST` of JSON from the door's own
/// page, by a device the person let in; what it is answered with is `ask`'s to say. A refusal is a bare status.
public struct RemoteDoor: Sendable {
    public struct Page: Equatable, Sendable {
        public var type: String
        public var body: Data
        public init(type: String, body: Data) { self.type = type; self.body = body }
    }

    /// Answers one request of a device that is let in: a JSON object in, the text of a JSON answer out.
    public typealias Ask = @Sendable (_ request: JSONObject, _ device: RemoteDevices.Device) async -> String

    /// Takes one part of a file (`RemoteUploads.part`): which file, where in it the part begins, and its bytes.
    public typealias Part = @Sendable (_ upload: String, _ offset: Int, _ data: Data) async -> String

    public static let signInPath = "/api/sign-in", askPath = "/api/ask", partPath = "/api/part"
    /// The headers that name a part, since its body is the file's bytes and nothing else.
    public static let uploadHeader = "x-sprava-upload", offsetHeader = "x-sprava-offset"

    public let gate: RemoteGate
    public let devices: RemoteDevices
    /// The door's pages by path; `/` is `/index.html`.
    public let pages: [String: Page]
    public let refusals: RemoteRefusals
    public let ask: Ask
    public let part: Part

    public init(gate: RemoteGate, devices: RemoteDevices, pages: [String: Page], refusals: RemoteRefusals, part: @escaping Part, ask: @escaping Ask) {
        self.gate = gate; self.devices = devices; self.pages = pages; self.refusals = refusals; self.part = part; self.ask = ask
    }

    private func refuse(_ reason: RemoteRefusals.Reason, now: Date) -> RemoteResponse {
        refusals.record(reason, now: now)
        return .refusal(403)
    }

    public func answer(_ request: RemoteRequest, now: Date = Date()) async -> RemoteResponse {
        // Checks 1 and 2, before anything else is looked at.
        if let refusal = gate.arrival(request) { return refuse(refusal == .host ? .host : .login, now: now) }
        if request.method == "GET" {
            guard let page = pages[request.path == "/" ? "/index.html" : request.path] else { return .refusal(404) }
            return RemoteResponse(status: 200, contentType: page.type, body: page.body)
        }
        // Check 4, then the body: JSON said to be JSON, which no form on another site can send. A part of a file is
        // the one other body there is.
        guard gate.sameOrigin(request) else { return refuse(.origin, now: now) }
        if request.path == Self.partPath { return await takePart(request, now: now) }
        guard let type = request.header("content-type")?.lowercased(),
              type == "application/json" || type.hasPrefix("application/json;"),
              let parsed = try? JSONParser.parse(request.body), parsed.safety.isSafe, case .object(let body) = parsed.value else {
            refusals.record(.request, now: now)
            return .refusal(400)
        }
        switch request.path {
        case Self.signInPath:
            // Check 3, first time: the key the app showed once becomes this device's cookie.
            guard case .string(let key)? = body["key"], let cookie = try? devices.redeem(key, now: now) else {
                return refuse(.device, now: now)
            }
            return RemoteResponse(status: 204, setCookie: RemoteGate.setCookie(cookie))
        case Self.askPath:
            // Check 3, every time after.
            guard let cookie = RemoteGate.cookie(of: request), let device = devices.device(cookie: cookie, now: now) else {
                return refuse(.device, now: now)
            }
            return .json(await ask(body, device))
        default:
            return .refusal(404)
        }
    }

    private func takePart(_ request: RemoteRequest, now: Date) async -> RemoteResponse {
        guard let cookie = RemoteGate.cookie(of: request), devices.device(cookie: cookie, now: now) != nil else {
            return refuse(.device, now: now)
        }
        guard request.header("content-type")?.lowercased() == "application/octet-stream",
              let id = request.header(Self.uploadHeader), let stated = request.header(Self.offsetHeader),
              !stated.isEmpty, stated.utf8.count <= 10, stated.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let offset = Int(stated) else {
            refusals.record(.request, now: now)
            return .refusal(400)
        }
        return .json(await part(id, offset, request.body))
    }
}
