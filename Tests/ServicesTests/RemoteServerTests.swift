import Darwin
import Foundation
@testable import Services
import Testing

/// The remote door's listener over a real loopback socket: one request per connection, refusals before the handler,
/// a caller that stalls, and the limit on connections. Invented names only.
///
/// The server answers from a task, so a test never blocks a thread tasks run on: every socket call that can wait is
/// made on another queue (`exchange`, `finish`), and a test waits for a state (`until`) instead of for a time. A
/// test run with hundreds of other tests beside it then only gets slower.
@Suite(.serialized) struct RemoteServerTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [RemoteRequest] = [], statuses: [Int] = []
        func add(_ r: RemoteRequest) { lock.withLock { requests.append(r) } }
        func refuse(_ s: Int) { lock.withLock { statuses.append(s) } }
        var all: [RemoteRequest] { lock.withLock { requests } }
        var refusals: [Int] { lock.withLock { statuses } }
    }

    /// How long a read waits for the server, and a test for a state, on a busy machine.
    static let wait = 30

    /// A connection to the loopback port, or -1.
    static func connect(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: wait, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result != 0 { close(fd); return -1 }
        return fd
    }

    static func write(_ fd: Int32, _ text: String) {
        let bytes = Array(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, bytes.count) }
    }

    /// Everything the server sends until it closes the connection; nil when it did not close in time, or reset it.
    static func readToEnd(_ fd: Int32) -> String? {
        var all = [UInt8](), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { return String(decoding: all, as: UTF8.self) }
            if n < 0 { return nil }
            all.append(contentsOf: buffer[..<n])
        }
    }

    /// Runs `work`, which may wait on a socket, off the threads tasks run on.
    func elsewhere<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in DispatchQueue.global().async { continuation.resume(returning: work()) } }
    }

    /// Sends the pieces on a new connection and returns what the server answered before it closed.
    func exchange(_ port: UInt16, _ pieces: [String]) async -> String? {
        await elsewhere {
            let fd = Self.connect(port)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            for (i, piece) in pieces.enumerated() {
                if i > 0 { usleep(50_000) }
                Self.write(fd, piece)
            }
            return Self.readToEnd(fd)
        }
    }

    /// Sends the rest of a request on a connection already open and returns the answer.
    func finish(_ fd: Int32, _ text: String) async -> String? {
        await elsewhere { Self.write(fd, text); return Self.readToEnd(fd) }
    }

    /// Whether `condition` came true in time.
    func until(_ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(Self.wait))
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    @Test func aRequestIsAnsweredOnceAndTheConnectionClosed() async throws {
        let seen = Seen()
        let server = try RemoteServer(refused: { seen.refuse($0) }) { request in
            seen.add(request)
            return .json(#"{"path":"\#(request.path)","bytes":\#(request.body.count)}"#)
        }
        defer { server.stop() }
        #expect(server.port != 0)

        let got = try #require(await exchange(server.port, ["GET /index.html HTTP/1.1\nHost: mac.invented.example\n\n"]))
        #expect(got.hasPrefix("HTTP/1.1 200 OK\r\n") && got.hasSuffix(#"{"path":"/index.html","bytes":0}"#))
        #expect(got.contains("\r\nConnection: close\r\n") && got.contains("\r\nCache-Control: no-store\r\n"))

        // A request that arrives in pieces is one request.
        let body = #"{"command":"invented"}"#
        let posted = try #require(await exchange(server.port, ["POST /api HTTP/1.1\nHost: mac.inven", "ted.example\nContent-Length: \(body.utf8.count)\n\n{\"comm", "and\":\"invented\"}"]))
        #expect(posted.hasSuffix(#"{"path":"/api","bytes":\#(body.utf8.count)}"#))
        #expect(seen.all.map(\.method) == ["GET", "POST"])
        #expect(seen.all.last?.body == Data(body.utf8))
        #expect(seen.refusals.isEmpty)
    }

    @Test func whatIsNotARequestNeverReachesTheHandler() async throws {
        let seen = Seen()
        let server = try RemoteServer(refused: { seen.refuse($0) }) { request in seen.add(request); return .json("{}") }
        defer { server.stop() }
        let bad = try #require(await exchange(server.port, ["DELETE /x HTTP/1.1\nHost: mac.invented.example\n\n"]))
        #expect(bad.hasPrefix("HTTP/1.1 405 ") && bad.hasSuffix("\r\n\r\n"))
        let second = try #require(await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\nGET /y HTTP/1.1\nHost: mac.invented.example\n\n"]))
        #expect(second.hasPrefix("HTTP/1.1 400 "))
        let huge = try #require(await exchange(server.port, ["GET /x HTTP/1.1\nX-Filler: " + String(repeating: "a", count: RemoteHTTP.maximumHead + 10)]))
        #expect(huge.hasPrefix("HTTP/1.1 431 "))
        #expect(seen.all.isEmpty)
        #expect(seen.refusals == [405, 400, 431])
        // The door still answers.
        #expect(try #require(await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\n"])).hasPrefix("HTTP/1.1 200 "))
    }

    @Test func aCallerThatStallsIsTurnedAway() async throws {
        let seen = Seen()
        let server = try RemoteServer(patience: 0.3, refused: { seen.refuse($0) }) { request in seen.add(request); return .json("{}") }
        defer { server.stop() }
        // Well within what a read waits: the answer is the server's refusal, not the test giving up.
        let got = try #require(await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.inv"]))
        #expect(got.hasPrefix("HTTP/1.1 408 "))
        #expect(seen.all.isEmpty && seen.refusals == [408])
        #expect(await until { server.openConnections == 0 })
        // A caller that leaves without a word frees its place and is no refusal.
        let fd = Self.connect(server.port)
        #expect(fd >= 0)
        #expect(await until { server.openConnections == 1 })
        close(fd)
        #expect(await until { server.openConnections == 0 })
        #expect(seen.refusals == [408])
        #expect(try #require(await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\n"])).hasPrefix("HTTP/1.1 200 "))
    }

    @Test func onlySoManyConnectionsAtOnce() async throws {
        let seen = Seen()
        // Patience longer than this test: no caller that holds a place is turned away for stalling meanwhile.
        let server = try RemoteServer(patience: 600, refused: { seen.refuse($0) }) { request in seen.add(request); return .json("{}") }
        defer { server.stop() }
        // Callers that hold a place without finishing a request.
        let held = (0..<RemoteServer.maximumConnections).map { _ in Self.connect(server.port) }
        defer { for fd in held where fd >= 0 { close(fd) } }
        #expect(held.allSatisfy { $0 >= 0 })
        for fd in held { Self.write(fd, "GET /x HTTP/1.1\n") }
        #expect(await until { server.openConnections == RemoteServer.maximumConnections })
        // One more is closed at once, with nothing read from it and nothing sent: the caller sees the end of the
        // connection or its reset, where a caller let in would see an answer.
        #expect((await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\n"]) ?? "") == "")
        #expect(await until { seen.refusals == [503] })
        #expect(seen.all.isEmpty)
        // When one of them finishes, its place is free again.
        #expect(await finish(held[0], "Host: mac.invented.example\n\n")?.hasPrefix("HTTP/1.1 200 ") == true)
        #expect(await until { server.openConnections == RemoteServer.maximumConnections - 1 })
        #expect(try #require(await exchange(server.port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\n"])).hasPrefix("HTTP/1.1 200 "))
        #expect(seen.refusals == [503])
    }

    @Test func itListensOnTheLoopbackAddressOnlyAndStops() async throws {
        let server = try RemoteServer { _ in .json("{}") }
        let port = server.port
        #expect(try #require(await exchange(port, ["GET /x HTTP/1.1\nHost: mac.invented.example\n\n"])).hasPrefix("HTTP/1.1 200 "))
        // A port already taken is a failure to start, said as one.
        #expect(throws: RemoteServer.Failure.self) { _ = try RemoteServer(port: port) { _ in .json("{}") } }
        server.stop()
        #expect(await until {
            let fd = Self.connect(port)
            if fd >= 0 { close(fd) }
            return fd < 0
        })
    }
}
