import AgentSandboxProbe
import Darwin
import Foundation
import os

/// Finds and ends the processes a binder agent started. A shell command can fork, start a new session and close its
/// streams, so neither its parent nor its process group says whose it is.
///
/// - A session kept inside its binder runs in a sandbox, the one thing a command cannot leave. Its profile denies a
///   service name of its own, and the kernel can be asked which processes that holds for.
/// - An open session has no sandbox (decisions.md D58): a process inside one cannot give itself another, so a
///   browser, `swift build` and every other program that sandboxes itself failed there. Its processes are found by
///   descent. The kernel numbers every process once, keeps the number when the process becomes another program, and
///   keeps for each process the number of the one that started it, also after that one has ended. So a process
///   belongs to a session when the one that started it did, and `follow` learns the numbers while a turn runs: the
///   kernel tells it of each fork, and it reads the new process's number at once. A process is missed only when
///   the one that started it began and ended between a fork and that reading, and was itself started by a command;
///   the session's id in what a process was started with (`variable`) still finds such a one, unless it is a
///   program of the system's, whose environment macOS shows to nobody. The numbers are kept in memory: after
///   Sprava's runtime starts again, what an earlier turn left running is found by `variable` alone. A process not
///   found is the person's to end, as one they left running from a terminal is.
///
/// What a turn's commands still run when the turn reaches its reply is left running, as it is in a terminal session
/// (plan section 8 row 11, decisions.md D56): a server, a long download, a watcher. Everything is ended when a turn
/// is stopped or fails, when the session is given up (the conversation cleared, the binder disconnected), and when
/// the person asks. What such a process changes after its turn is no part of that turn's Undo.
package enum AgentContainment {
    static func marker(session: UUID) -> String { "ca.orlenko.sprava.agent.\(session.uuidString.lowercased())" }

    /// The sandbox rule that marks a session's processes.
    static func rule(session: UUID) -> String {
        let marker = marker(session: session)
        return "(allow mach-lookup (global-name \"\(marker).allow\"))\n(deny mach-lookup (global-name \"\(marker).deny\"))"
    }

    /// The name every process of a session is started with, holding the session's id.
    package static let variable = "SPRAVA_AGENT_SESSION"
    static func entry(session: UUID) -> String { "\(variable)=\(session.uuidString.lowercased())" }

    /// The kernel's numbers of the processes each session is known to have had, the ended ones too: a process
    /// started by one of them is the session's.
    private static let known = OSAllocatedUnfairLock<[UUID: Set<UInt64>]>(initialState: [:])

    /// The processes of this session that are running: those in its sandbox, those started with its id in their
    /// environment, those `follow` was told of, and whatever any of them started. Another sandbox denies names it
    /// never heard of too, so the marker's sibling, which only a deny-by-default sandbox would refuse, must be allowed.
    package static func running(session: UUID) -> [pid_t] {
        let marker = marker(session: session), entry = Array(entry(session: session).utf8), me = getpid(), uid = getuid()
        let capacity = proc_listallpids(nil, 0) * 2
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity))
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var numbers = known.withLock { $0[session] ?? [] }, room = [UInt8](repeating: 0, count: argumentBytes)
        var found: [pid_t] = [], others: [(pid: pid_t, own: UInt64, parent: UInt64)] = []
        for pid in pids.prefix(Int(count)) where pid > 0 && pid != me {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { continue }
            let line = lineage(pid)
            let marked = (sprava_is_sandboxed(pid) == 1 && sprava_sandbox_denies_name(pid, marker + ".deny") == 1 && sprava_sandbox_denies_name(pid, marker + ".allow") == 0)
                || started(pid, with: entry, room: &room)
            if marked || line.map({ numbers.contains($0.own) }) == true {
                found.append(pid)
                if let line { numbers.insert(line.own) }
            } else if let line {
                others.append((pid, line.own, line.parent))
            }
        }
        // Whatever one of them started, and what that started: until a pass adds nothing.
        var added = true
        while added {
            added = false
            others.removeAll { other in
                guard numbers.contains(other.parent) else { return false }
                found.append(other.pid); numbers.insert(other.own); added = true
                return true
            }
        }
        let learned = numbers
        if !learned.isEmpty { known.withLock { $0[session, default: []].formUnion(learned) } }
        return found
    }

    /// The number the kernel gave `pid`, which no other process gets and which stays when the process becomes
    /// another program, and the number of the process that started it, which stays after that one has ended. Nil
    /// when the process is gone or another user's. (`PROC_PIDUNIQIDENTIFIERINFO`; its record is sixteen bytes of
    /// identifier, then the two numbers.)
    static func lineage(_ pid: pid_t) -> (own: UInt64, parent: UInt64)? {
        var record = [UInt8](repeating: 0, count: 56)
        guard proc_pidinfo(pid, 17, 0, &record, Int32(record.count)) == Int32(record.count) else { return nil }
        let own = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self) }
        let parent = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt64.self) }
        return own == 0 ? nil : (own, parent)
    }

    /// Learns the processes a turn starts, from the one Sprava started for it, for as long as the turn runs. Without
    /// it a command left running is found only while the one that started it is running too, or by `variable`.
    package static func follow(session: UUID, root: pid_t) -> Following { Following(session: session, root: root) }

    package final class Following: @unchecked Sendable {
        private let session: UUID
        private let stopped = OSAllocatedUnfairLock(initialState: false)

        fileprivate init(session: UUID, root: pid_t) {
            self.session = session
            let queue = kqueue(), stopped = stopped
            // Before the thread starts, so a turn that ends at once has still been seen.
            var watched = Set<pid_t>()
            Self.learn([root], session: session, queue: queue, watched: &watched)
            let first = watched
            let thread = Thread {
                var watched = first, event = kevent()
                while !stopped.withLock({ $0 }) {
                    // A fork is read at once; a look at everything twice a second catches what an event missed.
                    var wait = timespec(tv_sec: 0, tv_nsec: 500_000_000)
                    let got = kevent(queue, nil, 0, &event, 1, &wait)
                    if got > 0, event.filter == Int16(EVFILT_PROC), event.fflags & UInt32(NOTE_FORK) != 0 {
                        var children = [pid_t](repeating: 0, count: 256)
                        let count = children.withUnsafeMutableBytes { proc_listchildpids(pid_t(event.ident), $0.baseAddress, Int32($0.count)) }
                        Self.learn(Array(children.prefix(max(0, min(Int(count), children.count)))), session: session, queue: queue, watched: &watched)
                    } else if got == 0 {
                        watched = watched.filter { kill($0, 0) == 0 || errno != ESRCH }
                        Self.learn(AgentContainment.running(session: session), session: session, queue: queue, watched: &watched)
                    } else if got < 0, errno != EINTR {
                        break
                    }
                }
                close(queue)
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }

        /// Remembers each process's number and asks the kernel to tell of its forks.
        private static func learn(_ pids: [pid_t], session: UUID, queue: Int32, watched: inout Set<pid_t>) {
            for pid in pids where pid > 0 && !watched.contains(pid) {
                guard let line = lineage(pid) else { continue }
                known.withLock { _ = $0[session, default: []].insert(line.own) }
                var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: UInt32(NOTE_FORK), data: 0, udata: nil)
                if kevent(queue, &change, 1, nil, 0, nil) == 0 { watched.insert(pid) }
            }
        }

        /// The turn's process has ended: one last look, and no more.
        package func stop() {
            let first = stopped.withLock { (was: inout Bool) -> Bool in
                defer { was = true }
                return !was
            }
            guard first else { return }
            _ = AgentContainment.running(session: session)
        }
    }

    /// The most bytes of arguments and environment the kernel keeps for one process.
    static let argumentBytes: Int = {
        var mib = [CTL_KERN, KERN_ARGMAX], value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctl(&mib, 2, &value, &size, nil, 0) == 0 && value > 0 ? Int(value) : 1024 * 1024
    }()

    /// Whether `pid` was started with this entry in its environment. The kernel gives, for a process of the same
    /// user that is no program of the system's: how many arguments, the program's path, the arguments, then the
    /// environment, each ended by a zero byte.
    static func started(_ pid: pid_t, with entry: [UInt8], room: inout [UInt8]) -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = room.count
        guard sysctl(&mib, 3, &room, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size, size <= room.count else { return false }
        let arguments = room.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, room[index] != 0 { index += 1 }
        while index < size, room[index] == 0 { index += 1 }
        var passed: Int32 = 0
        while passed < arguments, index < size {
            while index < size, room[index] != 0 { index += 1 }
            index += 1; passed += 1
        }
        while index < size {
            let start = index
            while index < size, room[index] != 0 { index += 1 }
            if index == start { return false }
            if index - start == entry.count, room[start..<index].elementsEqual(entry) { return true }
            index += 1
        }
        return false
    }

    /// Kills them until none is left, a fork in flight included. False when some would not go, which the caller treats like a
    /// process whose exit it could not confirm.
    @discardableResult
    package static func sweep(session: UUID) -> Bool {
        for _ in 0..<100 {
            let left = running(session: session)
            if left.isEmpty { known.withLock { $0[session] = nil }; return true }
            for pid in left { kill(pid, SIGKILL) }
            usleep(20_000)
        }
        return running(session: session).isEmpty
    }
}
