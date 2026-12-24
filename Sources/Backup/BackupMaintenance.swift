import BinderFormat
import BinderStore
import Foundation
import Shelf
import SpravaKit

/// The backup job's scheduled work (docs/backup.md §3.3): each live binder this Mac manages hourly (a run that finds
/// nothing changed takes no snapshot), Sprava's own state daily, retention and a structure check weekly, a rotating
/// read-back monthly. Restore bookkeeping, forgetting and peeks join with their slices.
extension Backup {
    public struct Maintenance: Sendable, Equatable {
        public var snapshots = 0
        public var unchanged = 0
        public var failed = 0
        public var stateSnapshot = false
        public var retention = false
        public var checked = false
        /// Downloads were requested successfully. Retention and the primary check remain due.
        public var waitingForCloudMaintenance = false
        /// The monthly read-back is due but some packs are only in iCloud. It stays due; the weekly check ran without it.
        public var readBackWaiting = false
        /// What failed apart from the binders, by name (`backup_settings`, `backup_state`, `backup_key`, `other_mac`,
        /// `ownership_check`, `cloud_metadata`, `cloud_maintenance`, `repository_lock`, `offload`, `state_snapshot`, `retention`, `check`): each also counts in `failed` and stays due, so the next
        /// run tries it again.
        public var failedParts: [String] = []
        public private(set) var maintenanceErrors: [String] = []

        mutating func record(_ stage: String, error: Error) {
            let code = (error as? Restic.Failure)?.reason.rawValue ?? "unavailable"
            maintenanceErrors.append(stage + "=" + code)
        }

        /// Folders not backed up because they hold another binder's backup id (`SharedBackupID`); each also counts in
        /// `failed`.
        public var sharedBackupIDs: [String] = []
        /// Folders of binders whose writes are blocked until the person approves a repair (`Teka.writesBlocked`): a
        /// backup writes into the binder (its backup id, its folder's metadata), so none is taken; each counts in
        /// `failed` until it is put right, so backups never stop in silence.
        public var blockedBinders: [String] = []

        public init() {}
    }

    static let hourly: TimeInterval = 3600
    static let daily: TimeInterval = 86_400
    static let weekly: TimeInterval = 7 * 86_400
    static let monthly: TimeInterval = 30 * 86_400

    /// Every restic command opens the configuration and an encrypted key record. Request these small
    /// files once per pass, leaving the archive unpinned. Only restic reads the encrypted records.
    static func waitingForMetadata(in repository: URL,
                                   request: (URL) throws -> Bool = requestMetadataDownload) throws -> Bool {
        var pending = try request(repository.appendingPathComponent("config"))
        let keys = repository.appendingPathComponent("keys", isDirectory: true)
        guard SafeFile.isTrustedFolder(keys),
              let entries = FileManager.default.enumerator(at: keys, includingPropertiesForKeys: [],
                                                           options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return pending }
        for case let file as URL in entries where file.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil {
            if try request(file) { pending = true }
        }
        return pending
    }

    /// Runs whatever is due. No binder lock is held through a restic run, which would hold up approvals for minutes;
    /// a write that lands during a run leaves the binder due, so the next run snapshots it again (`backUp`).
    /// Settings, state or a key that cannot be read stop all of it, as a failure; backup not set up is no work.
    /// `nameCollides` is the offload's question, for an offload that stopped while its binder was leaving.
    public func maintain(rows: [ShelfRow], deviceID: String, nameCollides: (URL) -> Bool, now: Date = Date()) -> Maintenance {
        var m = Maintenance()
        func older(_ iso: String?, than seconds: TimeInterval) -> Bool {
            guard let iso, let d = ISOTime.date(iso) else { return true }
            return now.timeIntervalSince(d) > seconds
        }
        func fail(_ part: String) {
            m.failed += 1
            if !m.failedParts.contains(part) { m.failedParts.append(part) }
        }
        let configured: Settings
        do { configured = try settings() } catch {
            fail("backup_settings")
            return m
        }
        guard let primary = configured.primary else { return m }
        guard key != nil else {
            fail("backup_key")
            return m
        }
        guard var st = try? state() else {
            fail("backup_state")
            return m
        }
        // A repository another Mac writes to, or settings made on another Mac: nothing runs, nothing is pruned, and
        // Backup's status says why until the person takes the backups over (decisions.md D44).
        do {
            try confirmThisMac(deviceID)
            if st.otherMac != nil {
                st.otherMac = nil
                try save(st)
            }
        } catch let other as OtherMac {
            st.otherMac = other
            try? save(st)
            fail("other_mac")
            return m
        } catch {
            fail("ownership_check")
            return m
        }
        // A missing download affects every binder. Leave snapshots, retention and checks due for the
        // next pass instead of waiting through the same restic retry loop for each one.
        let mirror = URL(fileURLWithPath: primary, isDirectory: true)
        guard (try? Self.waitingForMetadata(in: mirror)) == false else {
            fail("cloud_metadata")
            return m
        }
        let mark = Self.macMark(deviceID)
        for (_, repository) in repositories(configured) {
            do { try recoverAbandonedLocks(in: repository, mark: mark) }
            catch { fail("repository_lock") }
        }
        // An offload interrupted while its binder was leaving is finished here, whatever became of its request.
        for (id, job) in st.offloads.sorted(by: { $0.key < $1.key }) where job.stage == "leaving" {
            if (try? continueOffload(id, now: now, nameCollides: nameCollides)) == nil { fail("offload") }
        }
        for row in rows where row.teka.isAdopted && Owner.device(of: row.folder) == deviceID {
            guard !row.teka.writesBlocked else {
                m.failed += 1
                m.blockedBinders.append(row.folder.standardizedFileURL.path)
                continue
            }
            // Read only, never through a link: `backUp` claims the id when it runs.
            if let id = Self.existingBackupID(row.folder) {
                // Only a binder on its way out is left alone. One whose offload failed or waits for iCloud is still
                // live and still changing, so it is backed up as usual; a change starts its offload over anyway.
                if st.offloads[id]?.stage == "leaving" { continue }
                guard older(st.binders[id]?.at, than: Self.hourly) else { continue }
            }
            do {
                let r = try backUp(row.folder, now: now)
                if r.snapshot == nil { m.unchanged += 1 } else { m.snapshots += 1 }
            } catch let shared as SharedBackupID {
                m.failed += 1
                m.sharedBackupIDs.append(shared.folder)
            } catch {
                m.failed += 1
            }
        }
        func due(_ field: (State) -> String?, _ seconds: TimeInterval) -> Bool {
            guard let current = try? state() else { return false }
            return older(field(current), than: seconds)
        }
        // Sprava's own state holds the offload records and other recovery state: a failed snapshot of it is a
        // failure like a binder's, and so is a failed retention run. Neither moves its date, so both stay due.
        if due(\.stateSnapshotAt, Self.daily) {
            if (try? backUpState(now: now)) != nil { m.stateSnapshot = true } else { fail("state_snapshot") }
        }
        let retentionDue = due(\.lastForget, Self.weekly)
        var primaryDue = due(\.lastCheck, Self.weekly)
        // Snapshot work above can succeed even when older packs are cloud-only. Never mark a deferred
        // retention or verification as complete. Keep the independent second check on its own schedule.
        var readyForMaintenance = false
        if retentionDue || primaryDue {
            do {
                m.waitingForCloudMaintenance = try maintenancePending(mirror, dir.appendingPathComponent("cache"))
                readyForMaintenance = !m.waitingForCloudMaintenance
            } catch {
                fail("cloud_maintenance")
            }
            if !readyForMaintenance { primaryDue = false }
        }
        if retentionDue && readyForMaintenance {
            do {
                try applyRetention(now: now)
                m.retention = true
            } catch {
                fail("retention")
                m.record("retention", error: error)
            }
        }
        // Each repository keeps its own dates, so a second backup that is away stays due while the mirror's check
        // still counts.
        let secondDue = configured.second != nil && due(\.lastSecondCheck, Self.weekly)
        if primaryDue || secondDue {
            // Reading back opens packs of documents, which nothing asks iCloud for. With some of them only in iCloud it
            // would fail, and the structure check with it, on every pass; the structure check alone never opens them.
            m.readBackWaiting = primaryDue && due(\.lastReadData, Self.monthly) && mirrorHasCloudOnlyPacks(mirror)
            let primaryReadData = primaryDue && !m.readBackWaiting && due(\.lastReadData, Self.monthly)
            let secondReadData = secondDue && due(\.lastSecondReadData, Self.monthly)
            do {
                try check(readPrimaryData: primaryReadData, readSecondData: secondReadData,
                          primary: primaryDue, second: secondDue, now: now)
                m.checked = true
            } catch {
                fail("check")
                m.record("check", error: error)
            }
        }
        return m
    }
}
