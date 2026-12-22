import BinderFormat
import Darwin
import Foundation
import SpravaKit

/// Backing up: binder snapshots, Sprava's own state, retention, checks and the restore drill (docs/backup.md §3, §8).
extension Backup {
    // MARK: - Snapshots

    /// A mark for everything restic is to read. Comparing only the catalog and op log misses a document or intake
    /// file written while restic is traversing another directory, and could call that partial snapshot current.
    /// The binder folder's own metadata is part of it too (`keepRootMetadata`), so a change to it during the run
    /// leaves the binder due as well.
    static func writeMark(_ folder: URL) throws -> String { digest(try manifest(folder)) + " " + (try rootMetadata(folder)).entry }

    @discardableResult
    public func backUp(_ folder: URL, now: Date = Date()) throws -> Restic.BackupResult {
        let teka = Teka.read(folder)
        guard !teka.writesBlocked else {
            throw Failure(message: "this binder cannot be backed up until it is repaired: " + teka.reasons.joined(separator: "; "))
        }
        let s = try settings()
        for path in [s.primary, s.second].compactMap({ $0 }) {
            try Self.refuseRepositoryOverlap(URL(fileURLWithPath: path), binders: [folder])
        }
        var st = try state()
        let id = try claim(folder, &st)
        // The claim and repository are saved before restic writes anything under the id: a snapshot never exists
        // without an owner, nor without a durable record of every repository that may hold it.
        st.rememberRepositories([s.primary], for: id)
        try save(st)
        step("backup.claimed")
        do {
            let root = try Self.keepRootMetadata(folder)
            let before = try Self.writeMark(folder)
            let r = try engine(s.primary)
            // restic chooses the parent as of the run's start, so the lookup below uses the same moment.
            let started = Date()
            let result = try r.backup(folder, tags: ["sprava", "binder:\(id)"], excludes: Self.excludes)
            afterSnapshot?()
            step("backup.snapshotted")
            var rec = st.binders[id] ?? State.BinderRecord()
            if let snap = result.snapshot {
                rec.snapshot = snap
            } else {
                // Nothing changed since the parent restic compared with, which may be one a run cut off before its
                // record was saved. Restic chooses it as this folder's latest snapshot (this Mac's host, same absolute
                // path) not dated in the future (a clock that was ahead); the same rule finds it here.
                let path = realpath(folder.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? Self.realPath(folder)
                if let parent = try r.snapshots(tag: "binder:\(id)")
                    .filter({ $0.hostname == r.host && $0.paths == [path] && ($0.date ?? .distantFuture) <= started })
                    .max(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) {
                    rec.snapshot = parent.id
                }
            }
            // restic reads one file at a time, so a write that landed during the run may be only partly in this
            // snapshot. The binder then stays due, and the next run takes another.
            // The folder's own settings must also still be those kept in the snapshot's metadata file.
            if try Self.writeMark(folder) == before, try Self.rootMetadata(folder) == root { rec.at = ISOTime.string(now) }
            rec.bytes = result.bytes
            rec.error = nil
            st.binders[id] = rec
            try save(st)
            return result
        } catch {
            st.binders[id, default: State.BinderRecord()].error = "\(error)"
            try? save(st)
            throw error
        }
    }

    /// Sprava's own state, staged with consistent database copies and the exclusions of §3.2.
    /// `withStateSnapshot` omits working folders and logs before restic reads the stable copy.
    func writeStateSnapshot() throws {
        try withStateSnapshot { snapshot in
            _ = try engine(settings().primary).backup(snapshot, tags: ["sprava", "sprava-state"],
                                                       excludes: Self.excludes)
        }
    }

    public func backUpState(now: Date = Date()) throws {
        var st = try state()
        try writeStateSnapshot()
        st.stateSnapshotAt = ISOTime.string(now)
        try save(st)
    }

    /// Weekly forget and prune per binder, by the retention rule; offloaded snapshots are always kept. Only this Mac's
    /// snapshots, and those of Macs whose repository it took over, are forgotten: never another Mac's. Those taken
    /// before D44, whose Mac cannot be told, only in a repository whose they are (`adoptsLegacy`; decisions.md D44).
    public func applyRetention(now: Date = Date()) throws {
        let s = try settings()
        var st = try state()
        guard let mac = s.mac else { throw Failure(message: "the backup folder is not yet marked as this Mac's; the next backup run marks it") }
        let macs = ([mac] + (s.formerMacs ?? [])).map(Self.host)
        // Sprava's own state snapshots follow the same rule as the binders', so a capture attachment deleted long ago
        // does not stay in them for ever.
        let tags = st.binders.keys.sorted().map { "binder:\($0)" } + ["sprava-state"]
        func apply(_ r: Restic, mirror: Bool) throws {
            let hosts = macs + (Self.adoptsLegacy(s, r.repository) ? [Self.legacyHost] : [])
            for tag in tags {
                try r.forget(tag: tag, hosts: hosts, keepLast: s.keepLast, keepWithinDays: s.keepWithinDays,
                             keepMonthly: s.keepMonthly, keepYearly: s.keepYearly, prune: false)
            }
            // Still reclaim whole unused packs. Rewriting partially used data packs would have
            // to read archived documents back from the cloud just to run weekly cleanup.
            try r.prune(repackCacheableOnly: mirror && mirrorHasCloudOnlyPacks(r.repository))
        }
        try apply(engine(s.primary), mirror: true)
        st.lastForget = ISOTime.string(now)
        try save(st)
        // The second backup holds pinned copies (always kept) and its own drill snapshots, which follow the rule too.
        // One that is away fails here and is tried with the next weekly run; the mirror's retention still counts.
        if s.second != nil {
            do { try apply(engine(s.second), mirror: false) } catch {
                throw Failure(message: "retention could not run on the second backup (\(error))")
            }
        }
    }

    /// Weekly structure check; monthly, one twelfth of the data read back, rotating. The second backup holds the only
    /// other copy of an offloaded binder, so it is checked too (§5), with its own date: one that is away or damaged
    /// stays due and fails the check, while the mirror's check still counts.
    public func check(readData: Bool, now: Date = Date()) throws {
        try check(readPrimaryData: readData, readSecondData: readData, primary: true, second: true, now: now)
    }

    func check(readPrimaryData: Bool, readSecondData: Bool, primary: Bool, second: Bool, now: Date) throws {
        let s = try settings()
        var st = try state()
        func run(_ r: Restic, readData: Bool, part: Int) throws {
            if readData { try r.check(readDataSubset: "\(part)/12") } else { try r.check() }
        }
        var failure: Error?
        if primary {
            let part = st.readDataPart % 12 + 1
            do {
                try run(try engine(s.primary), readData: readPrimaryData, part: part)
                if readPrimaryData {
                    st.readDataPart = part
                    st.lastReadData = ISOTime.string(now)
                }
                st.lastCheck = ISOTime.string(now)
            } catch { failure = error }
        }
        if second, s.second != nil {
            let part = st.secondReadDataPart % 12 + 1
            do {
                try run(try engine(s.second), readData: readSecondData, part: part)
                if readSecondData {
                    st.secondReadDataPart = part
                    st.lastSecondReadData = ISOTime.string(now)
                }
                st.lastSecondCheck = ISOTime.string(now)
            } catch { failure = failure ?? Failure(message: "the second backup failed its check (\(error))") }
        }
        try save(st)
        if let failure { throw failure }
    }


    // MARK: - Restore drill (§8)

    public enum DrillRepository: String, Codable, Sendable { case primary, second }

    /// Backs the binder up, restores the snapshot into a private temporary folder, compares, and cleans up.
    public func drill(_ folder: URL, repository choice: DrillRepository = .primary, now: Date = Date()) throws {
        let teka = Teka.read(folder)
        guard !teka.writesBlocked else {
            throw Failure(message: "this binder cannot be used for a restore drill until it is repaired: " + teka.reasons.joined(separator: "; "))
        }
        let s = try settings()
        let path: String?
        switch choice {
        case .primary: path = s.primary
        case .second:
            guard s.second != nil else { throw Failure(message: "the second backup is not set up") }
            path = s.second
        }
        let repository = try engine(path)
        var claimed = try state()
        let id = try claim(folder, &claimed)
        claimed.rememberRepositories([path], for: id)
        try save(claimed)
        let root = try Self.keepRootMetadata(folder)
        // The snapshot this drill just took, by its id: the latest by time may be an older one taken under a clock
        // that was ahead.
        let taken = try repository.backup(folder, tags: ["sprava", "binder:\(id)"], excludes: Self.excludes, skipIfUnchanged: false)
        afterSnapshot?()
        guard let snap = taken.snapshot else { throw Failure(message: "no snapshot to restore") }
        let target = dir.appendingPathComponent("verify/drill-\(id)", isDirectory: true)
        try? FileManager.default.removeItem(at: target)
        try AtomicFile.makePrivateFolder(target)
        defer { try? FileManager.default.removeItem(at: target) }
        try repository.restore(snap, into: target)
        // The folder's own settings are compared too: the snapshot holds them as they were kept before it.
        guard try Self.manifest(target) == Self.manifest(folder), try Self.rootMetadata(folder) == root else {
            throw Failure(message: "the restored copy differs from the binder")
        }
        var st = try state()
        switch choice {
        case .primary:
            st.lastDrill = ISOTime.string(now)
            // The restored copy matched the binder as it is, so this snapshot in the mirror is the binder's backup.
            var record = st.binders[id] ?? State.BinderRecord()
            record.snapshot = snap
            record.at = ISOTime.string(now)
            record.bytes = taken.bytes
            record.error = nil
            st.binders[id] = record
        case .second: st.lastSecondDrill = ISOTime.string(now)
        }
        try save(st)
    }
}
