import BinderFormat
import BinderStore
import Darwin
import Foundation
@testable import Services
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// The remote door as the runtime runs it: off until turned on, the app's commands, and a signed-in device's
/// requests over a real loopback socket. Invented names only.
@Suite(.serialized) struct RemoteRuntimeTests {
    final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = [], requests: [JSONObject] = []
        func log(_ s: String) { lock.withLock { lines.append(s) } }
        func route(_ text: String) { lock.withLock { if case .object(let r)? = try? JSONParser.parse(text).value { requests.append(r) } } }
        var logged: [String] { lock.withLock { lines } }
        var routed: [JSONObject] { lock.withLock { requests } }
    }

    let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-remote-runtime-" + UUID().uuidString)
    let record = Record()
    let sockets = RemoteServerTests()
    let host = "mac.invented.example", login = "person@invented.example"

    var runtime: RemoteRuntime {
        let record = record
        let pages = ["/index.html": RemoteDoor.Page(type: "text/html; charset=utf-8", body: Data("<p>invented page</p>".utf8))]
        return RemoteRuntime(support: support, pages: pages, retryEvery: 0.05, log: { record.log($0) }, importFile: { _, _ in #"{"ok":false}"# }) { text in
            record.route(text)
            return #"{"ok":true,"from":"the runtime"}"#
        }
    }

    func ask(_ runtime: RemoteRuntime, _ command: String, _ fields: [(String, JSONValue)] = []) -> JSONObject {
        var request = JSONObject([(key: "command", value: .str(command))])
        for (key, value) in fields { request.set(key, value) }
        return runtime.handle(request)
    }

    /// Settings as a person who turned remote access on left them, on a port the system picks.
    func turnedOn() throws {
        var settings = RemoteRuntime.Settings()
        settings.enabled = true; settings.port = 0; settings.authority = host; settings.login = login
        try StateFile.write(try JSONEncoder().encode(settings), to: support.appendingPathComponent("remote/settings.json"))
    }

    func post(_ port: UInt16, _ path: String, _ body: String, host: String? = nil, cookie: String? = nil) async -> String? {
        let host = host ?? self.host
        var head = "POST \(path) HTTP/1.1\nHost: \(host)\nTailscale-User-Login: \(login)\nOrigin: https://\(host)\nContent-Type: application/json\n"
        if let cookie { head += "Cookie: \(RemoteGate.cookieName)=\(cookie)\n" }
        return await sockets.exchange(port, [head + "Content-Length: \(body.utf8.count)\n\n" + body])
    }

    func get(_ port: UInt16, host: String) async -> String? {
        await sockets.exchange(port, ["GET / HTTP/1.1\nHost: \(host)\nTailscale-User-Login: \(login)\n\n"])
    }

    @Test func itIsOffUntilThePersonTurnsItOnAndNeverOnWithoutNames() throws {
        let runtime = runtime
        runtime.start()
        let status = ask(runtime, "remote_status")
        #expect(status["ok"] == .bool(true) && status["enabled"] == .bool(false) && status["listening"] == .bool(false))
        #expect(status["port"] == .int(Int(RemoteRuntime.defaultPort)) && status["devices"] == .array([]))
        #expect(runtime.listeningPort == nil)

        let refused = ask(runtime, "remote_configure", [("enabled", .bool(true))])
        #expect(refused["ok"] == .bool(false) && refused["error"] == .str(RemoteRuntime.needsNames))
        let bad = ask(runtime, "remote_configure", [("enabled", .bool(true)), ("authority", .str("no dots")), ("login", .str(login))])
        #expect(bad["ok"] == .bool(false))
        #expect(ask(runtime, "remote_status")["enabled"] == .bool(false))
        #expect(ask(runtime, "remote_new_key", [("name", .str("Invented phone"))])["error"] == .str("Turn remote access on first."))
        #expect(ask(runtime, "remote_configure", [("port", .int(80))])["ok"] == .bool(false))
        #expect(ask(runtime, "chat_send")["ok"] == .bool(false))
        #expect(record.logged.isEmpty)

        // The names are saved as pasted, while it stays off.
        let named = ask(runtime, "remote_configure", [("authority", .str(" https://Mac.Invented.Example/ ")), ("login", .str("Person@Invented.Example"))])
        #expect(named["authority"] == .str(host) && named["login"] == .str(login) && named["listening"] == .bool(false))
    }

    @Test func aDeviceSignedInWithTheKeyReachesTheShelfAndTheListedCommands() async throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let folder = try makeTeka(fixture: "sprava-v0", folderName: "estate-example")
        try ShelfStore(supportDirectory: support).add(folder)
        var ids = BinderIDs()
        let id = ids.id(for: folder)
        try ids.save(support.appendingPathComponent("binder-ids.json"))
        try turnedOn()
        let runtime = runtime
        runtime.start()
        defer { runtime.stop() }
        let port = try #require(runtime.listeningPort)
        #expect(record.logged == ["remote listening port=\(port)"])

        // The page is served to the person's tailnet identity; nothing is answered without a device's cookie.
        #expect(try #require(await get(port, host: host)).hasSuffix("<p>invented page</p>"))
        #expect(try #require(await post(port, "/api/ask", #"{"command":"binders"}"#)).hasPrefix("HTTP/1.1 403 "))

        let made = ask(runtime, "remote_new_key", [("name", .str("Invented phone"))])
        let link = try #require(made["link"]?.stringValue)
        let prefix = "https://\(host)/#key="
        #expect(link.hasPrefix(prefix) && made["expires"]?.stringValue != nil)
        // The same key as a code to type, for a device that cannot scan the link.
        #expect(made["code"]?.stringValue == RemoteDevices.shown(String(link.dropFirst(prefix.count))))
        let signedIn = try #require(await post(port, "/api/sign-in", #"{"key":"\#(link.dropFirst(prefix.count))"}"#))
        #expect(signedIn.hasPrefix("HTTP/1.1 204 "))
        let cookie = try #require(signedIn.components(separatedBy: "\(RemoteGate.cookieName)=").dropFirst().first?.components(separatedBy: ";").first)
        // The key worked once.
        #expect(try #require(await post(port, "/api/sign-in", #"{"key":"\#(link.dropFirst(prefix.count))"}"#)).hasPrefix("HTTP/1.1 403 "))

        let listed = try #require(await post(port, "/api/ask", #"{"command":"binders"}"#, cookie: cookie))
        #expect(listed.hasPrefix("HTTP/1.1 200 ") && listed.contains(#""ok":true"#) && listed.contains(#""id":"\#(id)""#))
        #expect(!listed.contains(folder.path))
        let passed = try #require(await post(port, "/api/ask", #"{"command":"history","binder":"\#(id)"}"#, cookie: cookie))
        #expect(passed.hasSuffix(#"{"ok":true,"from":"the runtime"}"#))
        #expect(record.routed.map { $0["binder"] } == [.str(folder.path)])
        let other = try #require(await post(port, "/api/ask", #"{"command":"remote_new_key","name":"x"}"#, cookie: cookie))
        #expect(other.contains("This page cannot do that."))
        #expect(record.routed.count == 1)
        let lines = record.logged.dropFirst().map { $0.components(separatedBy: " ms=")[0] }
        #expect(lines.contains("job=remote_request command=binders ok=true") && lines.contains("job=remote_request command=history ok=true"))
        #expect(lines.contains("job=remote_request command=other ok=false"))
        #expect(!record.logged.contains { $0.contains(cookie) || $0.contains("estate") || $0.contains(host) })

        // The app sees the device, and removing it stops its cookie at once.
        let devices = try #require(ask(runtime, "remote_status")["devices"]?.arrayValue)
        #expect(devices.count == 1 && devices[0]["name"] == .str("Invented phone") && devices[0]["last_used"] != nil)
        let removed = ask(runtime, "remote_remove_device", [("id", devices[0]["id"] ?? .null)])
        #expect(removed["devices"] == .array([]))
        #expect(try #require(await post(port, "/api/ask", #"{"command":"binders"}"#, cookie: cookie)).hasPrefix("HTTP/1.1 403 "))
    }

    @Test func turningItOffStopsListeningAndNewNamesKeepThePort() async throws {
        try turnedOn()
        let runtime = runtime
        runtime.start()
        defer { runtime.stop() }
        let port = try #require(runtime.listeningPort)

        let renamed = ask(runtime, "remote_configure", [("authority", .str("other.invented.example"))])
        #expect(renamed["ok"] == .bool(true) && renamed["listening"] == .bool(true))
        #expect(runtime.listeningPort == port)
        #expect(try #require(await get(port, host: host)).hasPrefix("HTTP/1.1 403 "))
        #expect(try #require(await get(port, host: "other.invented.example")).hasPrefix("HTTP/1.1 200 "))

        let off = ask(runtime, "remote_configure", [("enabled", .bool(false))])
        #expect(off["enabled"] == .bool(false) && off["listening"] == .bool(false))
        #expect(runtime.listeningPort == nil)
        #expect(record.logged.last == "remote stopped")
        // What it was turned off with is what the next start finds.
        let again = self.runtime
        again.start()
        #expect(again.listeningPort == nil)
    }

    @Test func aDeviceRecordThatCannotBeReadIsSaidAndRemoteAccessCanStillBeTurnedOff() throws {
        try turnedOn()
        let folder = support.appendingPathComponent("remote")
        try Data("not a record".utf8).write(to: folder.appendingPathComponent("devices.json"))
        let runtime = runtime
        runtime.start()
        defer { runtime.stop() }
        let status = ask(runtime, "remote_status")
        #expect(status["ok"] == .bool(true) && status["listening"] == .bool(true) && status["devices"] == .array([]))
        #expect(status["problem"] == .str(RemoteRuntime.devicesUnreadable))
        #expect(ask(runtime, "remote_new_key", [("name", .str("Invented phone"))])["ok"] == .bool(false))
        let off = ask(runtime, "remote_configure", [("enabled", .bool(false))])
        #expect(off["ok"] == .bool(true) && off["enabled"] == .bool(false) && off["listening"] == .bool(false))
        #expect(runtime.listeningPort == nil)
        // The record itself was left as it is.
        #expect(try Data(contentsOf: folder.appendingPathComponent("devices.json")) == Data("not a record".utf8))
    }

    /// A listener of another program on a port the system picked, without the leave to share it.
    func otherListener() throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        guard bound, port >= 1024 else { close(fd); throw CocoaError(.fileNoSuchFile) }
        return (fd, port)
    }

    @Test func movedToAnotherPortItAnswersThere() async throws {
        try turnedOn()
        let runtime = runtime
        runtime.start()
        defer { runtime.stop() }
        let first = try #require(runtime.listeningPort)
        // A port that was free a moment ago.
        let other = try otherListener()
        close(other.fd)
        let moved = ask(runtime, "remote_configure", [("port", .int(other.port))])
        #expect(moved["ok"] == .bool(true) && moved["listening"] == .bool(true) && moved["port"] == .int(other.port))
        #expect(runtime.listeningPort == UInt16(other.port))
        #expect(try #require(await get(UInt16(other.port), host: host)).hasPrefix("HTTP/1.1 200 "))
        #expect(await get(first, host: host) == nil)
    }

    @Test func aPortAnotherProgramHoldsIsSaidAndNothingListens() throws {
        let (fd, taken) = try otherListener()
        defer { close(fd) }

        let runtime = runtime
        defer { runtime.stop() }
        let answer = ask(runtime, "remote_configure", [("enabled", .bool(true)), ("authority", .str(host)), ("login", .str(login)), ("port", .int(taken))])
        #expect(answer["ok"] == .bool(true) && answer["enabled"] == .bool(true) && answer["listening"] == .bool(false))
        #expect(answer["problem"] == .str(RemoteRuntime.portTaken))
        #expect(record.logged == ["remote failed reason=port"])
    }

    /// At an update the runtime that is leaving may still hold the port when the new one starts.
    @Test func aPortThatIsFreedLaterIsTakenThenWithoutThePerson() async throws {
        let (fd, taken) = try otherListener()
        var settings = RemoteRuntime.Settings()
        settings.enabled = true; settings.port = UInt16(taken); settings.authority = host; settings.login = login
        try StateFile.write(try JSONEncoder().encode(settings), to: support.appendingPathComponent("remote/settings.json"))
        let runtime = runtime
        runtime.start()
        defer { runtime.stop() }
        #expect(runtime.listeningPort == nil && ask(runtime, "remote_status")["problem"] == .str(RemoteRuntime.portTaken))
        // Tried again several times while the port is held, and said once.
        try await Task.sleep(for: .milliseconds(300))
        #expect(record.logged == ["remote failed reason=port"] && runtime.listeningPort == nil)
        close(fd)
        #expect(await sockets.until { runtime.listeningPort == UInt16(taken) })
        #expect(record.logged == ["remote failed reason=port", "remote listening port=\(taken)"])
        #expect(ask(runtime, "remote_status")["problem"] == nil)
        #expect(try #require(await get(UInt16(taken), host: host)).hasPrefix("HTTP/1.1 200 "))
    }

    @Test func turnedOffWhileThePortIsHeldItIsNotTriedAgain() async throws {
        let (fd, taken) = try otherListener()
        let runtime = runtime
        defer { runtime.stop() }
        _ = ask(runtime, "remote_configure", [("enabled", .bool(true)), ("authority", .str(host)), ("login", .str(login)), ("port", .int(taken))])
        #expect(ask(runtime, "remote_configure", [("enabled", .bool(false))])["listening"] == .bool(false))
        close(fd)
        try await Task.sleep(for: .milliseconds(300))
        #expect(runtime.listeningPort == nil && record.logged == ["remote failed reason=port"])
    }
}
