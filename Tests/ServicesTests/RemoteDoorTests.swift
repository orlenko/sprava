import Foundation
@testable import Services
import SpravaKit
import Testing

/// What the remote door answers, and to whom (docs/remote.md sections 3 to 5). Invented names only.
@Suite struct RemoteDoorTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = [], lines: [String] = []
        func ask(_ s: String) { lock.withLock { asked.append(s) } }
        func log(_ s: String) { lock.withLock { lines.append(s) } }
        var questions: [String] { lock.withLock { asked } }
        var logged: [String] { lock.withLock { lines } }
    }

    struct Setup {
        let door: RemoteDoor
        let devices: RemoteDevices
        let record: Record
    }

    func setup() throws -> Setup {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-door-\(UUID().uuidString)")
        let devices = RemoteDevices(support: support), record = Record()
        let gate = try #require(RemoteGate(authority: "mac.invented.example", login: "person@invented.example"))
        let pages = ["/index.html": RemoteDoor.Page(type: "text/html; charset=utf-8", body: Data("<p>invented page</p>".utf8)),
                     "/app.js": RemoteDoor.Page(type: "text/javascript", body: Data("// invented".utf8))]
        let door = RemoteDoor(gate: gate, devices: devices, pages: pages, refusals: RemoteRefusals(log: { record.log($0) }), part: { id, offset, data in
            record.ask("part \(id) at \(offset): \(data.count)")
            return #"{"ok":true}"#
        }) { request, device in
            record.ask("\(request["command"]?.stringValue ?? "?") from \(device.name)")
            return #"{"ok":true}"#
        }
        return Setup(door: door, devices: devices, record: record)
    }

    func request(_ method: String, _ path: String, host: String? = "mac.invented.example", login: String? = "person@invented.example",
                 origin: String? = "https://mac.invented.example", cookie: String? = nil, type: String? = "application/json",
                 body: String = "") -> RemoteRequest {
        var headers: [String: String] = [:]
        headers["host"] = host; headers["tailscale-user-login"] = login
        if method == "POST" { headers["origin"] = origin; headers["content-type"] = type }
        headers["cookie"] = cookie.map { "\(RemoteGate.cookieName)=\($0)" }
        return RemoteRequest(method: method, path: path, headers: headers, body: Data(body.utf8))
    }

    func signIn(_ s: Setup, name: String = "Invented phone") async throws -> String {
        let key = try s.devices.newKey(name: name, now: now)
        let answer = await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(key)"}"#), now: now)
        #expect(answer.status == 204 && answer.body.isEmpty)
        let header = try #require(answer.setCookie)
        #expect(header.hasPrefix(RemoteGate.cookieName + "=") && header.hasSuffix("; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=31536000"))
        return String(header.dropFirst(RemoteGate.cookieName.count + 1).prefix { $0 != ";" })
    }

    @Test func thePagesAreServedToThePersonsTailnetIdentityAndNothingElseIs() async throws {
        let s = try setup()
        let index = await s.door.answer(request("GET", "/"), now: now)
        #expect(index.status == 200 && index.contentType == "text/html; charset=utf-8" && index.body == Data("<p>invented page</p>".utf8))
        #expect(await s.door.answer(request("GET", "/app.js"), now: now).status == 200)
        #expect(await s.door.answer(request("GET", "/no-such-page"), now: now) == .refusal(404))
        // A page is not a way in to anything else: no GET reaches a binder, with a device's cookie or without.
        let cookie = try await signIn(s)
        for path in [RemoteDoor.askPath, RemoteDoor.signInPath] {
            #expect(await s.door.answer(request("GET", path, cookie: cookie), now: now) == .refusal(404))
        }
        // By another name, or with no identity or someone else's, not even a page.
        #expect(await s.door.answer(request("GET", "/", host: "other.example"), now: now) == .refusal(403))
        #expect(await s.door.answer(request("GET", "/", login: nil), now: now) == .refusal(403))
        #expect(await s.door.answer(request("GET", "/", login: "guest@other.example"), now: now) == .refusal(403))
        #expect(s.record.questions.isEmpty)
        #expect(s.record.logged == ["remote refused reason=host", "remote refused reason=login", "remote refused reason=login"])
    }

    @Test func aSignedInDeviceAsksAndIsAnswered() async throws {
        let s = try setup()
        let cookie = try await signIn(s)
        let answer = await s.door.answer(request("POST", RemoteDoor.askPath, cookie: cookie, body: #"{"command":"invented"}"#), now: now)
        #expect(answer == .json(#"{"ok":true}"#))
        #expect(s.record.questions == ["invented from Invented phone"])
        #expect(s.record.logged.isEmpty)
        // With a character set named, it is still JSON.
        #expect(await s.door.answer(request("POST", RemoteDoor.askPath, cookie: cookie, type: "application/json; charset=utf-8",
                                            body: #"{"command":"again"}"#), now: now).status == 200)
    }

    @Test func everyCheckRefusesByItselfAndSaysNothing() async throws {
        let s = try setup()
        let cookie = try await signIn(s)
        let body = #"{"command":"invented"}"#
        let refused: [(RemoteRequest, Int, String)] = [
            (request("POST", RemoteDoor.askPath, host: "other.example", cookie: cookie, body: body), 403, "host"),
            (request("POST", RemoteDoor.askPath, login: "guest@other.example", cookie: cookie, body: body), 403, "login"),
            (request("POST", RemoteDoor.askPath, origin: "https://other.invented.example", cookie: cookie, body: body), 403, "origin"),
            (request("POST", RemoteDoor.askPath, origin: nil, cookie: cookie, body: body), 403, "origin"),
            (request("POST", RemoteDoor.askPath, cookie: nil, body: body), 403, "device"),
            (request("POST", RemoteDoor.askPath, cookie: "not-a-device", body: body), 403, "device"),
            (request("POST", RemoteDoor.askPath, cookie: cookie, type: "text/plain", body: body), 400, "request"),
            (request("POST", RemoteDoor.askPath, cookie: cookie, type: nil, body: body), 400, "request"),
            (request("POST", RemoteDoor.askPath, cookie: cookie, body: "not json"), 400, "request"),
            (request("POST", RemoteDoor.askPath, cookie: cookie, body: "[1]"), 400, "request"),
        ]
        for (i, (asked, status, reason)) in refused.enumerated() {
            // Each in a minute of its own, so every line is written.
            let answer = await s.door.answer(asked, now: now.addingTimeInterval(Double(i) * 60))
            #expect(answer == .refusal(status), "\(reason)")
        }
        #expect(s.record.questions.isEmpty)
        #expect(s.record.logged == refused.map { "remote refused reason=\($0.2)" })
        #expect(await s.door.answer(request("POST", "/api/other", cookie: cookie, body: body), now: now) == .refusal(404))
    }

    /// A file's part is the one body that is not JSON, and passes the same checks.
    @Test func aPartOfAFileIsTakenOnlyFromASignedInDevicesPage() async throws {
        let s = try setup()
        let cookie = try await signIn(s)
        func part(origin: String? = "https://mac.invented.example", cookie: String?, type: String? = "application/octet-stream",
                  upload: String? = "u1", offset: String? = "1024") -> RemoteRequest {
            var one = request("POST", RemoteDoor.partPath, origin: origin, cookie: cookie, type: type, body: "\u{0}bytes, not JSON")
            one.headers[RemoteDoor.uploadHeader] = upload; one.headers[RemoteDoor.offsetHeader] = offset
            return one
        }
        #expect(await s.door.answer(part(cookie: cookie), now: now).status == 200)
        #expect(s.record.questions == ["part u1 at 1024: 16"])
        #expect(await s.door.answer(part(cookie: nil), now: now).status == 403)
        #expect(await s.door.answer(part(origin: "https://other.invented.example", cookie: cookie), now: now).status == 403)
        #expect(await s.door.answer(part(origin: nil, cookie: cookie), now: now).status == 403)
        #expect(await s.door.answer(part(cookie: cookie, type: "application/json"), now: now).status == 400)
        #expect(await s.door.answer(part(cookie: cookie, upload: nil), now: now).status == 400)
        for bad in [nil, "", "-1", "1e3", "99999999999"] { #expect(await s.door.answer(part(cookie: cookie, offset: bad), now: now).status == 400) }
        #expect(s.record.questions.count == 1)
    }

    @Test func aKeySignsInOnlyThroughTheDoorsOwnPage() async throws {
        let s = try setup()
        let key = try s.devices.newKey(name: "Invented phone", now: now)
        let body = #"{"key":"\#(key)"}"#
        // From another origin, or without the tailnet identity, the key is not even tried, so it is not spent.
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, origin: "https://other.invented.example", body: body), now: now).status == 403)
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, login: nil, body: body), now: now).status == 403)
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"wrong"}"#), now: now) == .refusal(403))
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":7}"#), now: now) == .refusal(403))
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: body), now: now).status == 204)
        // Once.
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: body), now: now) == .refusal(403))
        #expect(try s.devices.list().count == 1)
    }

    /// A device with no camera cannot scan the link, so its person types the key. It is short, of letters that do
    /// not read as one another, and is taken as it is shown or as it is typed.
    @Test func aKeyIsACodeThatCanBeTypedAsItIsShown() async throws {
        let s = try setup()
        let key = try s.devices.newKey(name: "Invented laptop", now: now)
        #expect(key.count == RemoteDevices.codeLength && key.allSatisfy { RemoteDevices.codeLetters.contains($0) })
        #expect(Set((0..<200).map { _ in RemoteDevices.code() }).count == 200)
        let shown = RemoteDevices.shown(key)
        #expect(shown.count == 11 && shown.dropFirst(5).first == "-" && RemoteDevices.typed(shown) == key)
        // One letter off is another code; then the code as a person types it: small letters, spaces, the hyphen.
        let other = String(key.dropLast()) + (key.last == "A" ? "B" : "A")
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(other)"}"#), now: now) == .refusal(403))
        let typed = " " + shown.lowercased().replacingOccurrences(of: "-", with: " - ") + " "
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(typed)"}"#), now: now).status == 204)
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(key)"}"#), now: now) == .refusal(403))
        #expect(try s.devices.list().map(\.name) == ["Invented laptop"])
        // Nothing typed is no code, whatever the record holds.
        _ = try s.devices.newKey(name: "Another", now: now)
        for nothing in ["", "-", "0101 io"] {
            #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(nothing)"}"#), now: now) == .refusal(403))
        }
        // Text far longer than a code is not one, even with the code in it.
        let long = try s.devices.newKey(name: "Long", now: now)
        #expect(try s.devices.redeem(long + String(repeating: " ", count: 64), now: now) == nil)
        #expect(try s.devices.redeem(long, now: now) != nil)
        // After ten minutes it is no longer taken.
        let late = try s.devices.newKey(name: "Late", now: now)
        #expect(await s.door.answer(request("POST", RemoteDoor.signInPath, body: #"{"key":"\#(late)"}"#), now: now.addingTimeInterval(RemoteDevices.keyLife)) == .refusal(403))
    }

    @Test func aRemovedDeviceIsRefusedAtOnce() async throws {
        let s = try setup()
        let phone = try await signIn(s), laptop = try await signIn(s, name: "Invented laptop")
        let body = #"{"command":"invented"}"#
        try s.devices.remove(try #require(s.devices.device(cookie: phone, now: now)).id)
        #expect(await s.door.answer(request("POST", RemoteDoor.askPath, cookie: phone, body: body), now: now) == .refusal(403))
        #expect(await s.door.answer(request("POST", RemoteDoor.askPath, cookie: laptop, body: body), now: now).status == 200)
        #expect(s.record.questions == ["invented from Invented laptop"])
    }

    @Test func refusalsAreLoggedByReasonOnlyAndOnlyAFewAMinute() {
        let record = Record()
        let refusals = RemoteRefusals(log: { record.log($0) })
        for _ in 0..<(RemoteRefusals.perMinute + 5) { refusals.record(.host, now: now) }
        #expect(record.logged == Array(repeating: "remote refused reason=host", count: RemoteRefusals.perMinute))
        // The next minute says how many more there were, then goes on.
        refusals.record(.device, now: now.addingTimeInterval(60))
        #expect(record.logged.suffix(2) == ["remote refused more=5", "remote refused reason=device"])
        refusals.record(.limit, now: now.addingTimeInterval(120))
        #expect(record.logged.last == "remote refused reason=limit" && record.logged.count == RemoteRefusals.perMinute + 3)
        #expect(RemoteRefusals.reason(status: 431) == .limit && RemoteRefusals.reason(status: 400) == .request)
    }
}
