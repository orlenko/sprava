import Darwin
import Foundation
import SpravaKit

/// Sprava's own tools for an agent that takes its tools from a program it starts (Codex's `mcp_servers`), where
/// Claude takes them on the turn's own pipe. The agent is told to start a relay (`nc -U <path>`) that joins it to
/// this socket; each line is one JSON-RPC message, answered by the same `ClaudeAppTools` that answers Claude.
///
/// The socket is in a folder only the person can enter, under a short path (a socket's path has 103 bytes at
/// most), and only a process of the person's is answered. A tool runs only while `open` says the turn is under way.
/// One socket serves one turn: its owner closes it when the turn ends.
package final class AgentToolSocket: @unchecked Sendable {
    package enum Refused: Error { case unavailable }
    package let path: String
    private let folder: String
    private let listener: Int32
    private let lock = NSLock()
    private var closed = false
    private let tools: ClaudeAppTools
    private let open: @Sendable () -> Bool
    /// The longest line read from an agent: a tool's arguments, not a document.
    static let maximumLineBytes = 2 * 1024 * 1024
    /// How long an answer waits for a relay that takes nothing.
    static let writeWaitMilliseconds = 30_000

    package init(tools: ClaudeAppTools, base: String = NSTemporaryDirectory(), open: @escaping @Sendable () -> Bool) throws {
        self.tools = tools; self.open = open
        // The person's own temporary folder, or /tmp when that one's path is too long for a socket.
        let name = "sprava-tools-" + UUID().uuidString.prefix(8).lowercased()
        var folder = (base as NSString).appendingPathComponent(name)
        if (folder as NSString).appendingPathComponent("t").utf8.count >= 100 { folder = "/tmp/" + name }
        guard mkdir(folder, 0o700) == 0 else { throw Refused.unavailable }
        let path = (folder as NSString).appendingPathComponent("t")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard fd >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { if fd >= 0 { Darwin.close(fd) }; rmdir(folder); throw Refused.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(fd); unlink(path); rmdir(folder); throw Refused.unavailable
        }
        self.path = path; self.folder = folder; listener = fd
        Thread.detachNewThread { [self] in accept() }
    }

    /// Ends it: no new relay is answered, the ones joined are dropped, and the socket's file and folder are removed.
    package func close() {
        let first = lock.withLock { () -> Bool in let was = closed; closed = true; return !was }
        guard first else { return }
        unlink(path); rmdir(folder)
    }
    deinit { close() }
    private var isClosed: Bool { lock.withLock { closed } }

    private func accept() {
        defer { Darwin.close(listener) }
        while !isClosed {
            var poll = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&poll, 1, 200) > 0, poll.revents & Int16(POLLIN) != 0 else { continue }
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else { continue }
            // Only a process of the person's own: the folder already keeps others out, and this says so again.
            var user: uid_t = 0, group: gid_t = 0
            let flags = fcntl(fd, F_GETFL)
            guard getpeereid(fd, &user, &group) == 0, user == getuid(), fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
                  flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { Darwin.close(fd); continue }
            Thread.detachNewThread { [self] in serve(fd) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var pending = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while !isClosed {
            var poll = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&poll, 1, 200)
            if ready == 0 { continue }
            guard ready > 0 else { if errno == EINTR { continue }; return }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return }
            pending.append(contentsOf: buffer.prefix(count))
            while let end = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[pending.index(after: end)...])
                guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { continue }
                // A line that is no JSON object ends this relay: the agent starts another when it needs one.
                guard let parsed = try? JSONParser.parse(Data(line)), parsed.safety.isSafe, let message = parsed.value.objectValue else { return }
                // A notification is not answered.
                guard message["id"] != nil else { continue }
                let answer = Data((JSONWriter.compact(tools.answer(message, open: open() && !isClosed)) + "\n").utf8)
                // A relay that stops reading is dropped: at the session's end, or after a while with nothing taken.
                var sent = 0, waited = 0
                while sent < answer.count {
                    var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    guard Darwin.poll(&ready, 1, 200) > 0 else {
                        waited += 200
                        guard !isClosed, waited < Self.writeWaitMilliseconds else { return }
                        continue
                    }
                    let wrote = answer.withUnsafeBytes { write(fd, $0.baseAddress!.advanced(by: sent), answer.count - sent) }
                    if wrote > 0 { sent += wrote; waited = 0 } else if errno != EINTR && errno != EAGAIN { return }
                }
            }
            guard pending.count <= Self.maximumLineBytes else { return }
        }
    }
}
