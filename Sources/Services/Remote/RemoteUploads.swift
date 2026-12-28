import BinderFormat
import BinderStore
import Capture
import Darwin
import Foundation
import SpravaKit

/// Files a page sends to a binder's `intake/` (docs/remote.md section 4). A file comes in parts, each a request of
/// its own, so none is larger than the door reads and a part lost on the way is sent again by itself. The parts
/// are kept in a file of Sprava's own state until the whole is here; then it goes to the runtime as an open file,
/// the way a file dropped on the app does, and the kept one is removed.
///
/// A phone's connection drops, and then the page cannot know whether its request arrived. So every step may be sent
/// again: a part that is already here is not added twice, and the last step is done once and answered again.
public final class RemoteUploads: @unchecked Sendable {
    /// Hands one whole file to the runtime: an `intake_drop` request, as the app sends it, and the open file.
    public typealias Import = @Sendable (_ request: String, _ file: FileHandle) async -> String

    /// How many files may be on their way at once, from every page together.
    static let maximumOpen = 16
    /// A file nothing more was sent of for this long is given up, in seconds.
    static let idleLife: TimeInterval = 3600

    static let unknown = RemoteCommands.refusal("the Mac no longer holds the part that was sent; add it again")
    static let busy = RemoteCommands.refusal("too many files are on their way to the Mac; try again when they are in")
    static let badName = RemoteCommands.refusal("its name cannot be used")
    static let notKept = RemoteCommands.refusal("the Mac could not keep it while it arrived")
    static let noSpace = RemoteCommands.refusal("the Mac's disk would have less than 5 GB free")
    static let incomplete = RemoteCommands.refusal("not all of it arrived; add it again")

    private struct Upload {
        let binder: String, name: String, size: Int, url: URL
        var received = 0
        var used: Date
        /// The last step, once it was asked for: a second request for it waits for the first one's answer.
        var finishing: Task<String, Never>?
    }

    private let lock = NSLock()
    private let folder: URL, support: URL
    private let importFile: Import
    private let freeSpace: @Sendable (URL) -> Int64?
    // Under `lock`.
    private var uploads: [String: Upload] = [:]

    public init(support: URL, freeSpace: @escaping @Sendable (URL) -> Int64? = { IntakeDrop.freeSpace($0) }, importFile: @escaping Import) {
        self.support = support
        folder = support.appendingPathComponent("remote/uploads", isDirectory: true)
        self.importFile = importFile
        self.freeSpace = freeSpace
    }

    /// Removes what an earlier run of the runtime was still receiving. Nothing here names those files any more, and
    /// only files named as this type names them are touched.
    func removeLeftovers() {
        lock.withLock {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                guard name.hasSuffix(".part"), UUID(uuidString: String(name.dropLast(5))) != nil,
                      uploads[String(name.dropLast(5))] == nil else { continue }
                unlink(folder.appendingPathComponent(name).path)
            }
        }
    }

    static func answer(_ fields: [(String, JSONValue)]) -> String { JSONWriter.compact(.obj([("ok", .bool(true))] + fields)) }

    /// The first step: the page's own id for the file, which binder, the file's name and its size. Asked again with
    /// the same id, it is the same file. What the runtime would refuse at the end for the
    /// name or the size is refused here, before any of it is sent.
    func start(_ id: String, binder: String, name: String, size: Int, now: Date) -> String {
        guard let given = UUID(uuidString: id), given.uuidString.lowercased() == id else { return Self.unknown }
        guard let target = RemoteReads.folder(of: binder, support: support) else { return RemoteCommands.unknownBinder }
        guard !name.isEmpty, name.utf8.count <= 1_024 else { return Self.badName }
        guard !DocumentPaths.isKeyFile(name), !DocumentPaths.isKeyFile(DocumentPaths.safeName(name)) else {
            return RemoteCommands.refusal(Commands.sentence(.keyFile))
        }
        guard size >= 0 else { return Self.badName }
        guard size <= IntakeDrop.fileLimit else { return RemoteCommands.refusal(Commands.sentence(.tooLarge)) }
        return lock.withLock {
            for (id, upload) in uploads where now.timeIntervalSince(upload.used) > Self.idleLife {
                unlink(upload.url.path)
                uploads[id] = nil
            }
            if let known = uploads[id] {
                return known.binder == binder && known.name == name && known.size == size ? Self.answer([]) : Self.unknown
            }
            let open = uploads.values.filter { $0.finishing == nil }
            guard open.count < Self.maximumOpen else { return Self.busy }
            let url = folder.appendingPathComponent(id + ".part")
            do { try AtomicFile.makePrivateFolder(folder) } catch { return Self.notKept }
            // Beside this file, what the others still have to bring.
            let coming = Int64(size) + open.reduce(0) { $0 + Int64($1.size - $1.received) }
            if let free = freeSpace(folder), free < coming + IntakeDrop.reserve { return Self.noSpace }
            if let free = freeSpace(target), free < Int64(size) + IntakeDrop.reserve { return RemoteCommands.refusal(Commands.sentence(.noSpace)) }
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return Self.notKept }
            close(fd)
            uploads[id] = Upload(binder: binder, name: name, size: size, url: url, used: now)
            return Self.answer([])
        }
    }

    /// One part, which begins at `offset`. The answer says how much is here, and the page goes on from there: a part
    /// that came before is passed over, and one that would leave a gap is not taken.
    func part(_ id: String, offset: Int, data: Data, now: Date = Date()) -> String {
        lock.withLock {
            guard var upload = uploads[id], upload.finishing == nil else { return Self.unknown }
            upload.used = now
            if offset == upload.received, !data.isEmpty {
                guard data.count <= upload.size - upload.received, Self.write(data, to: upload.url, at: offset) else {
                    unlink(upload.url.path)
                    uploads[id] = nil
                    return Self.notKept
                }
                upload.received += data.count
            }
            uploads[id] = upload
            return Self.answer([("received", .int(upload.received))])
        }
    }

    private static func write(_ data: Data, to url: URL, at offset: Int) -> Bool {
        let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let n = pwrite(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset + done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
    }

    /// The last step: the whole file goes to the binder. The binder is looked up again, since it may have left the
    /// shelf while the file was on its way.
    func finish(_ id: String, now: Date) async -> String {
        let task: Task<String, Never>? = lock.withLock {
            guard var upload = uploads[id] else { return nil }
            if let finishing = upload.finishing { return finishing }
            upload.used = now
            let kept = upload, support = support, importFile = importFile
            let task = Task {
                let answer = await Self.hand(kept, support: support, importFile: importFile)
                unlink(kept.url.path)
                return answer
            }
            upload.finishing = task
            uploads[id] = upload
            return task
        }
        return await task?.value ?? Self.unknown
    }

    private static func hand(_ upload: Upload, support: URL, importFile: Import) async -> String {
        guard upload.received == upload.size else { return incomplete }
        guard let target = RemoteReads.folder(of: upload.binder, support: support) else { return RemoteCommands.unknownBinder }
        let fd = Darwin.open(upload.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return notKept }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        return await importFile(JSONWriter.compact(.obj([("command", .str("intake_drop")), ("binder", .str(target.path)), ("name", .str(upload.name))])), file)
    }

    /// The person stopped it. One that is already on its way into the binder is left to finish.
    func cancel(_ id: String) -> String {
        lock.withLock {
            if let upload = uploads[id], upload.finishing == nil {
                unlink(upload.url.path)
                uploads[id] = nil
            }
            return Self.answer([])
        }
    }
}
