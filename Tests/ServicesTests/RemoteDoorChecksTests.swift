import Foundation
@testable import Services
import Testing

/// The remote door's reading of a request, who it lets in, and its record of devices (docs/remote.md sections 2
/// and 3). Invented names only.
@Suite struct RemoteDoorChecksTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)

    func bytes(_ text: String) -> Data { Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

    func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-\(UUID().uuidString)")
    }

    // MARK: - Reading a request

    @Test func aRequestIsReadWholeOrNotAtAll() throws {
        let get = bytes("GET /index.html HTTP/1.1\nHost: mac.invented.example\nAccept: text/html\n\n")
        #expect(RemoteHTTP.parse(get) == .request(RemoteRequest(method: "GET", path: "/index.html",
                                                               headers: ["host": "mac.invented.example", "accept": "text/html"])))
        // Every shorter piece of it is not a request yet, and never a different one.
        for cut in 0..<get.count { #expect(RemoteHTTP.parse(get.prefix(cut)) == .incomplete) }
        // A piece of a longer buffer reads the same as the bytes by themselves.
        #expect(RemoteHTTP.parse((Data("xx".utf8) + get).dropFirst(2)) == RemoteHTTP.parse(get))

        let body = #"{"command":"invented"}"#
        let post = bytes("POST /api HTTP/1.1\nHost: mac.invented.example\nContent-Type: application/json\nContent-Length: \(body.utf8.count)\n\n") + Data(body.utf8)
        guard case .request(let read) = RemoteHTTP.parse(post) else { Issue.record("not read"); return }
        #expect(read.method == "POST" && read.path == "/api" && read.body == Data(body.utf8))
        #expect(read.header("Content-Type") == "application/json")
        #expect(RemoteHTTP.parse(post.dropLast()) == .incomplete)
        // One request per connection: anything after it is refused, never taken for a second one.
        #expect(RemoteHTTP.parse(post + Data("G".utf8)) == .refused(400))
    }

    @Test func whatIsNotAPlainRequestIsRefused() {
        func refused(_ text: String) -> RemoteHTTP.Parsed { RemoteHTTP.parse(bytes(text)) }
        #expect(refused("DELETE /x HTTP/1.1\nHost: a.example\n\n") == .refused(405))
        #expect(refused("GET /x HTTP/1.0\nHost: a.example\n\n") == .refused(505))
        #expect(refused("GET /x\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET x HTTP/1.1\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET //other.example/x HTTP/1.1\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET /a/../b HTTP/1.1\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET /a?b=c HTTP/1.1\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET /a%2e%2e HTTP/1.1\nHost: a.example\n\n") == .refused(400))
        #expect(refused("GET /x HTTP/1.1\nHost a.example\n\n") == .refused(400))
        #expect(refused("GET /x HTTP/1.1\nHost: a.example\n folded\n\n") == .refused(400))
        #expect(refused("GET /x HTTP/1.1\nHost: a.example\nContent-Length: 3\n\nabc") == .refused(400))
        #expect(refused("POST /x HTTP/1.1\nHost: a.example\n\n") == .refused(411))
        #expect(refused("POST /x HTTP/1.1\nHost: a.example\nTransfer-Encoding: chunked\n\n") == .refused(501))
        #expect(refused("POST /x HTTP/1.1\nHost: a.example\nContent-Length: -1\n\n") == .refused(400))
        #expect(refused("POST /x HTTP/1.1\nHost: a.example\nContent-Length: 1e3\n\n") == .refused(400))
        #expect(refused("POST /x HTTP/1.1\nHost: a.example\nContent-Length: \(RemoteHTTP.maximumBody + 1)\n\n") == .refused(413))
        // A header a check reads never arrives twice; any other is joined.
        for name in ["Host", "Origin", "Cookie", "Content-Length", "Tailscale-User-Login"] {
            #expect(refused("POST /x HTTP/1.1\nHost: a.example\n\(name): 0\n\(name): 0\n\n") == .refused(400))
        }
        guard case .request(let joined) = refused("GET /x HTTP/1.1\nHost: a.example\nAccept: a\nAccept: b\n\n") else { Issue.record("not read"); return }
        #expect(joined.header("accept") == "a, b")
        // No byte outside printable ASCII in the head, and no line break of another kind.
        #expect(RemoteHTTP.parse(Data("GET /x HTTP/1.1\r\nHost: a.ex\u{e4}mple\r\n\r\n".utf8)) == .refused(400))
        #expect(RemoteHTTP.parse(Data("GET /x HTTP/1.1\nHost: a.example\n\r\n\r\n".utf8)) == .refused(400))
        #expect(RemoteHTTP.parse(Data("GET /x HTTP/1.1\r\nHost: a.example\r\nX: a\u{0}b\r\n\r\n".utf8)) == .refused(400))
    }

    @Test func aHeadThatNeverEndsIsRefusedAtItsLimit() {
        let start = "GET /x HTTP/1.1\r\nHost: a.example\r\nX-Filler: "
        let full = Data((start + String(repeating: "a", count: RemoteHTTP.maximumHead - start.utf8.count)).utf8)
        #expect(full.count == RemoteHTTP.maximumHead)
        #expect(RemoteHTTP.parse(full.dropLast()) == .incomplete)
        #expect(RemoteHTTP.parse(full) == .refused(431))
        // A head of exactly the limit, its closing blank line included, is read; one byte more is refused, and the
        // same whether the bytes came at once or the closing line came later.
        let fits = full.dropLast(4) + Data("\r\n\r\n".utf8)
        guard case .request = RemoteHTTP.parse(fits) else { Issue.record("not read"); return }
        for cut in 1...4 { #expect(RemoteHTTP.parse(fits.dropLast(cut)) == .incomplete) }
        let over = full.dropLast(3) + Data("\r\n\r\n".utf8)
        #expect(over.count == RemoteHTTP.maximumHead + 1 && RemoteHTTP.parse(over) == .refused(431))
        #expect(RemoteHTTP.parse(over.dropLast(1)) == .refused(431))
        #expect(RemoteHTTP.parse(full + Data("aaaaaaaa\r\n\r\n".utf8)) == .refused(431))
    }

    @Test func anAnswerClosesAndMayNotBeKept() {
        let text = String(decoding: RemoteHTTP.encode(.json(#"{"ok":true}"#)), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nContent-Type: application/json\r\n"))
        for line in ["Cache-Control: no-store", "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Connection: close"] {
            #expect(text.contains("\r\n\(line)\r\n"))
        }
        #expect(text.hasSuffix("\r\n\r\n{\"ok\":true}"))
        let refusal = String(decoding: RemoteHTTP.encode(.refusal(403)), as: UTF8.self)
        #expect(refusal.hasPrefix("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n") && refusal.hasSuffix("\r\n\r\n"))
        let signedIn = String(decoding: RemoteHTTP.encode(RemoteResponse(status: 204, setCookie: RemoteGate.setCookie("invented"))), as: UTF8.self)
        #expect(signedIn.contains("\r\nSet-Cookie: __Host-sprava-device=invented; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=31536000\r\n"))
    }

    // MARK: - Who is let in

    func request(_ method: String = "POST", host: String? = "mac.invented.example", login: String? = "person@invented.example",
                 origin: String? = "https://mac.invented.example", cookie: String? = nil) -> RemoteRequest {
        var headers: [String: String] = [:]
        headers["host"] = host; headers["tailscale-user-login"] = login; headers["origin"] = origin; headers["cookie"] = cookie
        return RemoteRequest(method: method, path: "/api", headers: headers)
    }

    @Test func aRequestArrivesOnlyByTheDoorsNameAndThePersonsLogin() throws {
        let gate = try #require(RemoteGate(authority: "Mac.Invented.Example", login: "Person@Invented.Example"))
        #expect(gate.arrival(request()) == nil)
        #expect(gate.arrival(request(host: "MAC.invented.example", login: "PERSON@invented.example")) == nil)
        // Another name for the same port: a page elsewhere that points its own name at the Mac.
        #expect(gate.arrival(request(host: "other.example")) == .host)
        #expect(gate.arrival(request(host: "mac.invented.example:8443")) == .host)
        #expect(gate.arrival(request(host: "127.0.0.1")) == .host)
        #expect(gate.arrival(request(host: nil)) == .host)
        // No identity (a tagged device, Funnel, a direct caller), someone else's, or one in an encoded form.
        #expect(gate.arrival(request(login: nil)) == .login)
        #expect(gate.arrival(request(login: "")) == .login)
        #expect(gate.arrival(request(login: "guest@other.example")) == .login)
        #expect(gate.arrival(request(login: "=?utf-8?q?person@invented.example?=")) == .login)
        #expect(gate.arrival(request(login: "person@invented.example, guest@other.example")) == .login)

        // A door on another port is named with it, in the host and in the origin.
        let ported = try #require(RemoteGate(authority: "mac.invented.example:8443", login: "person@invented.example"))
        #expect(ported.arrival(request(host: "mac.invented.example:8443")) == nil)
        #expect(ported.arrival(request()) == .host)
        #expect(ported.sameOrigin(request(origin: "https://mac.invented.example:8443")))
        #expect(!ported.sameOrigin(request()))
    }

    @Test func onlyTheDoorsOwnPageMayAsk() throws {
        let gate = try #require(RemoteGate(authority: "mac.invented.example", login: "person@invented.example"))
        #expect(gate.sameOrigin(request()))
        for other in [nil, "", "null", "http://mac.invented.example", "https://mac.invented.example:8443", "https://other.invented.example",
                      "https://mac.invented.example.other.example", "https://mac.invented.example/"] as [String?] {
            #expect(!gate.sameOrigin(request(origin: other)))
        }
    }

    @Test func aDoorIsNotSetUpWithANameOrLoginThatCannotBeCompared() {
        #expect(RemoteGate(authority: "mac.invented.example", login: "person@invented.example") != nil)
        for name in ["", "mac", ".example", "mac.example.", "mac.example:", "mac.example:port", "mac.example:1:2", "mac example.org",
                     "https://mac.example", "mac.example/path", "m\u{e4}c.example", "-mac.example"] {
            #expect(RemoteGate(authority: name, login: "person@invented.example") == nil)
        }
        for login in ["", "person @invented.example", "p\u{e9}rson@invented.example"] {
            #expect(RemoteGate(authority: "mac.invented.example", login: login) == nil)
        }
    }

    @Test func aDevicesCookieIsReadOnlyWhenThereIsOne() {
        let name = RemoteGate.cookieName
        #expect(RemoteGate.cookie(of: request(cookie: "\(name)=invented")) == "invented")
        #expect(RemoteGate.cookie(of: request(cookie: "other=1; \(name)=invented; more=2")) == "invented")
        #expect(RemoteGate.cookie(of: request(cookie: nil)) == nil)
        #expect(RemoteGate.cookie(of: request(cookie: "\(name)=")) == nil)
        #expect(RemoteGate.cookie(of: request(cookie: "x\(name)=invented")) == nil)
        #expect(RemoteGate.cookie(of: request(cookie: "\(name)=one; \(name)=two")) == nil)
    }

    // MARK: - Devices

    @Test func aKeySignsOneDeviceInOnceAndForTenMinutes() throws {
        let devices = RemoteDevices(support: temp())
        #expect(try devices.list().isEmpty)
        let key = try devices.newKey(name: "Invented phone", now: now)
        #expect(try devices.redeem("not a key", now: now) == nil)
        let cookie = try #require(try devices.redeem(key, now: now.addingTimeInterval(RemoteDevices.keyLife - 1)))
        #expect(cookie != key && cookie.utf8.count >= 43)
        #expect(try devices.redeem(key, now: now) == nil)
        let listed = try devices.list()
        #expect(listed.map(\.name) == ["Invented phone"])
        #expect(devices.device(cookie: cookie, now: now)?.id == listed[0].id)
        #expect(devices.device(cookie: key, now: now) == nil)
        #expect(devices.device(cookie: "", now: now) == nil)

        // Too late, the key signs nobody in, and it is spent all the same.
        let late = try devices.newKey(name: "Invented laptop", now: now)
        #expect(try devices.redeem(late, now: now.addingTimeInterval(RemoteDevices.keyLife)) == nil)
        #expect(try devices.redeem(late, now: now) == nil)
        #expect(try devices.list().count == 1)

        // Nothing in Sprava's state signs a device in: neither the key nor the cookie is in the file.
        let stored = try String(contentsOf: devices.url, encoding: .utf8)
        #expect(!stored.contains(key) && !stored.contains(cookie) && !stored.contains(late))
    }

    @Test func aRemovedDeviceIsOutAtOnceAndTheOthersStay() throws {
        let devices = RemoteDevices(support: temp())
        let first = try #require(try devices.redeem(try devices.newKey(name: "Invented phone", now: now), now: now))
        let second = try #require(try devices.redeem(try devices.newKey(name: "Invented laptop", now: now), now: now))
        let phone = try #require(devices.device(cookie: first, now: now))
        try devices.remove(phone.id)
        try devices.remove("no such device")
        #expect(devices.device(cookie: first, now: now) == nil)
        #expect(devices.device(cookie: second, now: now)?.name == "Invented laptop")
        #expect(try devices.list().map(\.name) == ["Invented laptop"])
    }

    @Test func aDevicesUseIsRecordedCoarsely() throws {
        let devices = RemoteDevices(support: temp())
        let cookie = try #require(try devices.redeem(try devices.newKey(name: "Invented phone", now: now), now: now))
        func written() throws -> Date? { try FileManager.default.attributesOfItem(atPath: devices.url.path)[.modificationDate] as? Date }
        let before = try written()
        #expect(devices.device(cookie: cookie, now: now.addingTimeInterval(RemoteDevices.useGrain - 1))?.lastUsed == now.timeIntervalSince1970)
        #expect(try written() == before)
        let later = now.addingTimeInterval(RemoteDevices.useGrain)
        #expect(devices.device(cookie: cookie, now: later)?.lastUsed == later.timeIntervalSince1970)
        #expect(try devices.list()[0].lastUsed == later.timeIntervalSince1970)
    }

    @Test func aRecordThatCannotBeReadLetsNobodyInAndIsLeftAsItIs() throws {
        let devices = RemoteDevices(support: temp())
        let cookie = try #require(try devices.redeem(try devices.newKey(name: "Invented phone", now: now), now: now))
        try Data("not a record".utf8).write(to: devices.url)
        #expect(devices.device(cookie: cookie, now: now) == nil)
        #expect(throws: RemoteDevices.Failure.self) { try devices.newKey(name: "Invented laptop", now: now) }
        #expect(throws: RemoteDevices.Failure.self) { try devices.list() }
        #expect(try Data(contentsOf: devices.url) == Data("not a record".utf8))
    }

    @Test func noMoreDevicesThanTheLimitAndNamesAreCut() throws {
        let devices = RemoteDevices(support: temp())
        for i in 0..<RemoteDevices.maximumDevices {
            #expect(try devices.redeem(try devices.newKey(name: "Invented device \(i)", now: now), now: now) != nil)
        }
        #expect(try devices.redeem(try devices.newKey(name: "One more", now: now), now: now) == nil)
        try devices.remove(try devices.list()[0].id)
        let long = String(repeating: "n", count: 200)
        #expect(try devices.redeem(try devices.newKey(name: long, now: now), now: now) != nil)
        #expect(try devices.list().last?.name.count == RemoteDevices.maximumName)
    }
}
