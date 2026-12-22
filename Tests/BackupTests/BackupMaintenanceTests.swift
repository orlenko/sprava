@testable import Backup
import BinderFormat
import BinderStore
import Foundation
import Shelf
import SpravaKit
import SpravaTestSupport
import Testing

/// The backup job's scheduled work: what is due, what is left alone, and how a failure stays due and is counted.
/// restic runs against repositories in temporary folders only; those tests are skipped without it. Invented binders
/// only.
@Suite(.serialized) struct BackupMaintenanceTests {
    let now = Date(timeIntervalSince1970: 1_791_360_000)
    static let hasRestic = Restic.locate() != nil

    func temp(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-maintain-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func backup(_ support: URL, key: String? = "TEST-KEY-AAAAA-BBBBB") -> Backup {
        Backup(support: support, key: key, uploadCheck: { _ in .uploaded }, secondLocationCheck: { _ in true })
    }

    func adopted(device: String = "dev") throws -> URL {
        let folder = try makeTeka(fixture: "sprava-v0")
        try TekaStore(folder: folder).adopt(survey: JSONObject(), owner: JSONObject([(key: "device", value: .string(device))]), now: now)
        return folder
    }

    func maintain(_ b: Backup, _ folders: [URL], at: Date? = nil) -> Backup.Maintenance {
        b.maintain(rows: Shelf.rows(registry: nil, picked: folders), deviceID: "dev", nameCollides: { _ in false }, now: at ?? now)
    }

    @Test func cloudMaintenanceRequestsOnlyOfflineMetadataAndMatchingPacks() throws {
        let base = try temp("hints").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let mirror = base.appendingPathComponent("repo")
        let cache = base.appendingPathComponent("cache")
        let name = String(repeating: "a", count: 64)
        let uncached = "aa" + String(repeating: "b", count: 62)
        let pack = "data/aa/" + name
        func make(_ root: URL, _ path: String) throws -> URL {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("placeholder".utf8).write(to: file)
            return file
        }
        let tree = try make(mirror, pack)
        let index = try make(mirror, "index/" + name)
        let snapshot = try make(mirror, "snapshots/" + name)
        let local = try make(mirror, "index/" + uncached)
        _ = try make(mirror, "data/aa/" + uncached)
        _ = try make(cache, name + "/" + pack)
        _ = try make(mirror, "snapshots/misc")
        try FileManager.default.createSymbolicLink(at: mirror.appendingPathComponent("snapshots/" + uncached), withDestinationURL: local)
        var requested = Set<URL>()
        let pending = try Backup.prepareMaintenance(in: mirror, cache: cache, isCloudOnly: { file, _ in file.lastPathComponent != local.lastPathComponent },
                                                    download: { requested.insert($0) })
        #expect(pending)
        // Foundation may return /private/var for a directory enumerated under /var.
        let names = Set(requested.map { $0.resolvingSymlinksInPath().path })
        let expected = Set([tree, index, snapshot].map { $0.resolvingSymlinksInPath().path })
        #expect(names == expected, "got \(names), expected \(expected)")
        #expect(try !Backup.prepareMaintenance(in: mirror, cache: cache, isCloudOnly: { _, _ in false },
                                              download: { _ in Issue.record("already local") }))
    }

    @Test(.enabled(if: hasRestic)) func cloudRetentionPreservesMixedPacksUntilLocal() throws {
        let base = try temp("retention")
        defer { try? FileManager.default.removeItem(at: base) }
        let mirror = base.appendingPathComponent("mirror")
        var b = backup(base.appendingPathComponent("support"))
        try b.setUp(primary: mirror, iCloudKeychain: false, deviceID: "dev")
        let r = try b.engine(b.settings().primary)
        let source = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        // The first pack holds both files. Forgetting the first snapshot leaves one unused blob.
        var bytes = Data(count: 128 * 1024)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        let kept = bytes.prefix(32 * 1024)
        try kept.write(to: source.appendingPathComponent("keep"))
        let expired = source.appendingPathComponent("expire")
        try bytes.dropFirst(kept.count).write(to: expired)
        let first = try #require(r.backup(source, tags: ["fixture"], excludes: []).snapshot)
        try FileManager.default.removeItem(at: expired)
        let latest = try #require(r.backup(source, tags: ["fixture"], excludes: []).snapshot)
        try r.checked(["forget", first])

        // Simulate the dataless flag on the mixed pack. Only names and file attributes are needed.
        b.mirrorHasCloudOnlyPacks = { repo in
            Backup.hasCloudOnlyPack(in: repo) { file, _ in
                ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 100_000
            }
        }
        #expect(b.mirrorHasCloudOnlyPacks(mirror))
        try b.applyRetention(now: now)
        #expect(b.mirrorHasCloudOnlyPacks(mirror))
        #expect(try b.state().lastForget == ISOTime.string(now))
        let restored = base.appendingPathComponent("restored")
        try r.restore(latest, into: restored)
        #expect(try Data(contentsOf: restored.appendingPathComponent("keep")) == kept)

        // A later run on a fully local mirror can reclaim the unused bytes.
        let local = backup(base.appendingPathComponent("support"))
        try local.applyRetention(now: now.addingTimeInterval(Backup.weekly))
        #expect(!b.mirrorHasCloudOnlyPacks(mirror))
        try r.check(readDataSubset: "1/1")
    }

    @Test func cloudMaintenanceBoundsEachDownloadBatch() throws {
        let base = try temp("batch")
        defer { try? FileManager.default.removeItem(at: base) }
        let index = base.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        for i in 0..<260 {
            try Data([0]).write(to: index.appendingPathComponent(String(format: "%064x", i)))
        }
        var downloaded = Set<URL>()
        let cache = base.appendingPathComponent("empty")
        func run() throws -> Bool {
            try Backup.prepareMaintenance(in: base, cache: cache, isCloudOnly: { file, _ in !downloaded.contains(file) },
                                          download: { downloaded.insert($0) })
        }
        #expect(try run())
        #expect(downloaded.count == 256)
        #expect(try run())
        #expect(downloaded.count == 260)
        #expect(try !run())
    }

    @Test(.enabled(if: hasRestic)) func cloudMaintenanceLeavesChecksDueButStillSavesFreshSnapshots() throws {
        let base = try temp("cloud")
        defer { try? FileManager.default.removeItem(at: base) }
        var b = backup(base.appendingPathComponent("support"))
        try b.setUp(primary: base.appendingPathComponent("mirror"), iCloudKeychain: false, deviceID: "dev")
        let folder = try adopted()
        b.maintenancePending = { _, _ in true }
        let first = maintain(b, [folder])
        #expect(first.waitingForCloudMaintenance && first.failed == 0 && first.failedParts.isEmpty)
        #expect(first.stateSnapshot && first.snapshots == 1 && !first.retention && !first.checked)
        #expect(try b.state().lastCheck == nil)
        #expect(try b.state().lastForget == nil)
        b.maintenancePending = { _, _ in false }
        let next = maintain(b, [folder], at: now.addingTimeInterval(60))
        #expect(!next.waitingForCloudMaintenance)
        #expect(next.failed == 0 && next.retention && next.checked && next.snapshots == 0)
    }

    @Test func backupNotSetUpIsNoWork() throws {
        let support = try temp("not-set-up")
        #expect(maintain(backup(support), [try adopted()]) == Backup.Maintenance())
        #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent("backup/state.json").path))
    }

    @Test func settingsThatCannotBeReadAreAFailureNotNotSetUp() throws {
        let support = try temp("unreadable")
        let b = backup(support)
        try AtomicFile.makePrivateFolder(b.dir)
        try Data("{broken".utf8).write(to: b.settingsURL)
        let m = maintain(b, [try adopted()])
        #expect(m.failed == 1 && m.failedParts == ["backup_settings"])
        #expect(try String(contentsOf: b.settingsURL, encoding: .utf8) == "{broken")
    }

    @Test(.enabled(if: hasRestic)) func aMissingKeyStopsTheWorkAsAFailure() throws {
        let base = try temp("no-key")
        let support = base.appendingPathComponent("support")
        try backup(support).setUp(primary: base.appendingPathComponent("icloud/Sprava Backup"), iCloudKeychain: false, deviceID: "dev")
        let m = maintain(backup(support, key: nil), [try adopted()])
        #expect(m.failedParts == ["backup_key"] && m.snapshots == 0)
    }

    @Test(.enabled(if: hasRestic)) func whatIsDueRunsOnceAndWaitsItsTurn() throws {
        let base = try temp("due")
        let support = base.appendingPathComponent("support")
        let b = backup(support)
        try b.setUp(primary: base.appendingPathComponent("icloud/Sprava Backup"), iCloudKeychain: false, deviceID: "dev")
        let mine = try adopted(), another = try adopted(device: "another-mac")
        let first = maintain(b, [mine, another])
        #expect(first.snapshots == 1 && first.failed == 0, "\(first)")
        #expect(first.stateSnapshot && first.retention && first.checked)
        // Another Mac's binder is not this Mac's to back up.
        #expect(Backup.existingBackupID(another) == nil)
        // Within the hour nothing is due again.
        let soon = maintain(b, [mine, another], at: now.addingTimeInterval(600))
        #expect(soon == Backup.Maintenance())
        // After the hour the binder is due; unchanged, it takes no snapshot. The state, retention and check wait.
        let later = maintain(b, [mine], at: now.addingTimeInterval(3700))
        #expect(later.unchanged == 1 && later.snapshots == 0 && !later.stateSnapshot && !later.retention && !later.checked)
    }

    @Test(.enabled(if: hasRestic)) func aBinderWhoseWritesAreBlockedIsCountedNotBackedUp() throws {
        let base = try temp("blocked")
        let support = base.appendingPathComponent("support")
        let b = backup(support)
        try b.setUp(primary: base.appendingPathComponent("icloud/Sprava Backup"), iCloudKeychain: false, deviceID: "dev")
        let folder = try adopted()
        // A duplicate key makes the catalog unsafe JSON, which blocks every write until it is repaired.
        let catalog = folder.appendingPathComponent("catalog.json")
        let text = try String(contentsOf: catalog, encoding: .utf8)
        try text.replacingOccurrences(of: "{", with: #"{"invented": 1, "invented": 2,"#, options: [], range: text.range(of: "{"))
            .write(to: catalog, atomically: true, encoding: .utf8)
        #expect(Teka.read(folder).writesBlocked)
        let m = maintain(b, [folder])
        #expect(m.blockedBinders == [folder.standardizedFileURL.path] && m.failed == 1 && m.snapshots == 0)
        #expect(Backup.existingBackupID(folder) == nil)
    }
}
