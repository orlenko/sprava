@testable import Backup
import BinderFormat
import BinderStore
import Foundation
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// iCloud's "Optimize Mac Storage" may evict any file of the mirror (docs/backup.md §3.4). A file restic may not open
/// stands in for one that is not on this Mac. Invented files only, in temporary folders.
@Suite(.serialized) struct BackupEvictedFilesTests {
    enum File: String, CaseIterable, Sendable { case config, keys, index, snapshots, trees, documents }
    /// The small files requested before every pass, and before the weekly work (`waitingForMetadata`, `prepareMaintenance`).
    static let everyPass: Set<File> = [.config, .keys]
    static let weekly = everyPass.union([.index, .snapshots, .trees])

    /// A restic command and the files it needs from the mirror, with restic's own cache in place.
    struct Command: Sendable, CustomTestStringConvertible {
        let name: String
        let needs: Set<File>
        var unattended = true
        let run: @Sendable (Restic, URL, String) throws -> Void
        var testDescription: String { name }
    }
    static let commands = [
        Command(name: "snapshots", needs: everyPass) { r, _, _ in _ = try r.snapshots() },
        Command(name: "backup", needs: everyPass) { r, base, _ in
            try Data("changed".utf8).write(to: base.appendingPathComponent("source/note"))
            #expect(try r.backup(base.appendingPathComponent("source"), tags: ["fixture"], excludes: []).snapshot != nil)
        },
        Command(name: "list locks", needs: everyPass) { r, _, _ in try r.checked(["list", "locks"]) },
        Command(name: "forget", needs: everyPass) { r, _, _ in
            try r.forget(tag: "fixture", hosts: ["sprava"], keepLast: 1, keepWithinDays: 0, keepMonthly: 0, keepYearly: 0, prune: false)
        },
        Command(name: "prune, some packs only in iCloud", needs: everyPass) { r, _, _ in try r.prune(repackCacheableOnly: true) },
        Command(name: "prune, every pack here", needs: everyPass.union([.documents])) { r, _, _ in try r.prune() },
        Command(name: "check", needs: weekly) { r, _, _ in try r.check() },
        Command(name: "check that reads back", needs: weekly.union([.documents])) { r, _, _ in try r.check(readDataSubset: "1/1") },
        // Started by the person, who waits for the download.
        Command(name: "tag", needs: everyPass, unattended: false) { r, _, latest in try r.addTag("kept", to: latest) },
        Command(name: "restore", needs: everyPass.union([.documents]), unattended: false) { r, base, latest in
            try r.restore(latest, into: base.appendingPathComponent("restored"))
        },
    ]

    /// The files of one mirror, by kind. restic's cache holds the packs of folder listings, never those of documents.
    struct Files {
        let repository: URL, cache: URL

        private static func list(_ root: URL, under name: String) -> [URL] {
            let all = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
            return all.filter { $0.pathComponents.contains(name) && $0.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil }
        }

        func of(_ kind: File) -> [URL] {
            let trees = Set(Self.list(cache, under: "data").map(\.lastPathComponent))
            return switch kind {
            case .config: [repository.appendingPathComponent("config")]
            case .keys, .index, .snapshots: Self.list(repository, under: kind.rawValue)
            case .trees: Self.list(repository, under: "data").filter { trees.contains($0.lastPathComponent) }
            case .documents: Self.list(repository, under: "data").filter { !trees.contains($0.lastPathComponent) }
            }
        }

        func evict(_ kinds: Set<File>) throws { try setMode(0o000, kinds) }
        func deliver(_ kinds: Set<File>) throws { try setMode(0o600, kinds) }
        private func setMode(_ mode: Int, _ kinds: Set<File>) throws {
            for kind in kinds {
                let files = of(kind)
                try #require(!files.isEmpty, "\(kind.rawValue)")
                for file in files { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
            }
        }
    }

    /// A mirror whose older snapshot was forgotten, so its one pack of documents is partly unused.
    struct Mirror {
        let base: URL, restic: Restic, latest: String, files: Files

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-evicted-\(UUID().uuidString)", isDirectory: true)
            let source = base.appendingPathComponent("source"), support = base.appendingPathComponent("support")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            restic = Restic(binary: try #require(Restic.locate()), repository: base.appendingPathComponent("mirror"), key: "invented-key", support: support)
            try restic.initRepository()
            var bytes = Data(count: 256 * 1024)
            bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            try bytes.prefix(64 * 1024).write(to: source.appendingPathComponent("kept"))
            try bytes.dropFirst(64 * 1024).write(to: source.appendingPathComponent("expired"))
            let first = try #require(try restic.backup(source, tags: ["fixture"], excludes: []).snapshot)
            try FileManager.default.removeItem(at: source.appendingPathComponent("expired"))
            latest = try #require(try restic.backup(source, tags: ["fixture"], excludes: []).snapshot)
            try restic.checked(["forget", first])
            files = Files(repository: restic.repository, cache: support.appendingPathComponent("backup/cache"))
        }

        func clean() { try? FileManager.default.removeItem(at: base) }
    }

    @Test(.enabled(if: Restic.locate() != nil), arguments: commands)
    func aCommandNeedsExactlyTheFilesListed(_ command: Command) throws {
        let mirror = try Mirror()
        defer { mirror.clean() }
        for kind in File.allCases where command.needs.contains(kind) {
            try mirror.files.evict([kind])
            #expect(throws: (any Error).self, "\(command.name) without \(kind.rawValue)") { try command.run(mirror.restic, mirror.base, mirror.latest) }
            try mirror.files.deliver([kind])
        }
        // All the others at once: one run shows none of them is read.
        try mirror.files.evict(Set(File.allCases).subtracting(command.needs))
        try command.run(mirror.restic, mirror.base, mirror.latest)
    }

    /// Nothing asks iCloud for the packs of documents, so the monthly read-back waits until they are here. The weekly
    /// check does not need them and still counts; before, it failed with the read-back, every pass.
    @Test(.enabled(if: Restic.locate() != nil)) func theWeeklyCheckPassesWhileTheReadBackWaitsForEvictedPacks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-read-back-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 1_791_360_000)
        var b = Backup(support: base.appendingPathComponent("support"), key: "TEST-KEY-AAAAA-BBBBB",
                       uploadCheck: { _ in .uploaded }, secondLocationCheck: { _ in true })
        let mirror = base.appendingPathComponent("mirror")
        try b.setUp(primary: mirror, iCloudKeychain: false, deviceID: "dev")
        let folder = try makeTeka(fixture: "sprava-v0")
        try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([(key: "device", value: .string("dev"))]), now: now)
        let files = Files(repository: mirror, cache: b.dir.appendingPathComponent("cache"))
        b.mirrorHasCloudOnlyPacks = { _ in files.of(.documents).contains { !FileManager.default.isReadableFile(atPath: $0.path) } }
        func maintain(day: Double) -> Backup.Maintenance {
            b.maintain(rows: Shelf.rows(registry: nil, picked: [folder]), deviceID: "dev", nameCollides: { _ in false }, now: now.addingTimeInterval(day * 86_400))
        }
        func at(day: Double) -> String { ISOTime.string(now.addingTimeInterval(day * 86_400)) }
        #expect(maintain(day: 0).failed == 0)
        #expect(try b.state().lastReadData == at(day: 0))

        // The part read back next is one that holds a pack of documents: restic parts packs by their id's first byte.
        let pack = try #require(files.of(.documents).first?.lastPathComponent)
        var state = try b.state()
        state.readDataPart = try #require(Int(pack.prefix(2), radix: 16)) % 12
        let part = state.readDataPart + 1
        try b.save(state)
        try files.evict([.documents])
        let waiting = maintain(day: 31)
        #expect(waiting.failed == 0 && waiting.checked && waiting.retention && waiting.readBackWaiting, "\(waiting)")
        #expect(try b.state().lastCheck == at(day: 31))
        #expect(try b.state().lastReadData == at(day: 0))

        try files.deliver([.documents])
        let done = maintain(day: 39)
        #expect(done.failed == 0 && done.checked && !done.readBackWaiting, "\(done)")
        #expect(try b.state().lastReadData == at(day: 39))
        #expect(try b.state().readDataPart == part)
    }
}
