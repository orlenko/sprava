import Backup
import BinderStore
import Capture
import Foundation
import Shelf
import SpravaKit

/// What the app's Health page shows, read in the app's own process so it works while the runtime is stopped
/// (architecture 3.3). Everything here only reads: no device id, backup id or state file is made or repaired, and
/// the backup key is never loaded. The app reads Sprava's support files through this, never directly.
public enum HealthSnapshot {
    /// The runtime's own records, cheap enough to read every few seconds.
    public struct Runtime: Sendable {
        public var heartbeat: Result<Heartbeat, Heartbeat.ReadError> = .failure(.missing)
        /// Starts recorded today in `runtime/state.json`, which rises even when no heartbeat is written.
        public var startsToday = 0
        /// The outside watcher's record (`runtime/watch.json`), as written.
        public var watchRecord: String?
        /// The last few lease refusals.
        public var refusals: [String] = []
        /// The person turned background work off.
        public var backgroundOff = false

        public init() {}
    }

    /// One binder's backup record, by name.
    public struct BackupLine: Sendable, Equatable {
        public let name: String
        public let at: Date?
        public let error: String?
    }

    /// The doctor and the backup records: slower, read about once a minute.
    public struct Checks: Sendable {
        public var findings: [Doctor.Finding] = []
        /// Why local ownership is unknown. Read-only privacy checks continue with every binder foreign-owned.
        public var deviceIDError: String?
        public var backupConfigured = false
        /// Why the backup settings cannot be read, if they cannot: not the same as backup not set up.
        public var backupSettingsError: String?
        /// Why the backup's records cannot be read, if they cannot: then no binder's line says anything (#574).
        public var backupStateError: String?
        /// Each adopted binder on the Shelf that this Mac backs up, with its last backup, if any. A binder another Mac
        /// owns is left out: this Mac does not back it up, and an old record of it here is no fault (#577).
        public var backups: [BackupLine] = []

        public init() {}
    }

    public static func runtimeDirectory(support: URL) -> URL { support.appendingPathComponent("runtime", isDirectory: true) }

    public static func runtime(support: URL, today: String = CalendarDate.today().description) -> Runtime {
        let dir = runtimeDirectory(support: support)
        var out = Runtime()
        out.heartbeat = Heartbeat.read(dir.appendingPathComponent(Heartbeat.fileName))
        if case .ok(let data) = SafeFile.read(dir.appendingPathComponent("watch.json"), limit: 64 * 1024) {
            out.watchRecord = String(data: data, encoding: .utf8)
        }
        if case .ok(let data) = SafeFile.read(dir.appendingPathComponent("lease-refusals.log")), let log = String(data: data, encoding: .utf8) {
            out.refusals = Array(log.split(separator: "\n").suffix(3).map(String.init))
        }
        // A state file from another day counts nothing today; one that cannot be read counts nothing either.
        out.startsToday = (try? RuntimeState.read(dir, today: today))?.startsToday ?? 0
        out.backgroundOff = FileManager.default.fileExists(atPath: dir.appendingPathComponent("background-off").path)
        return out
    }

    /// Ownership checks use the existing local id; missing/copied ids still allow read-only slice checks.
    /// A spool comes from setup, never this caller's shell environment. Without one the check is unavailable.
    public static func doctorFindings(support: URL, deviceID: String? = nil,
                                      registryURL: URL? = nil,
                                      spool: URL? = nil) throws -> [Doctor.Finding] {
        let id = try deviceID ?? DeviceID.existing(support: support)
        return readDoctorFindings(support: support, deviceID: id, registryURL: registryURL, spool: spool)
    }

    private static func readDoctorFindings(support: URL, deviceID: String?, registryURL: URL?,
                                           spool: URL?) -> [Doctor.Finding] {
        var registry: LifeprojRegistry?
        var registryUnreadable = false
        if let registryURL {
            do { registry = try LifeprojRegistry.load(from: registryURL) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { }
            catch { registryUnreadable = true }
        }
        let shelf = ShelfStore(supportDirectory: support)
        let rows: [ShelfRow]
        do { rows = Shelf.rows(registry: shelf.showsRegistry ? registry : nil, picked: try shelf.readFolders()) }
        catch {
            return [Doctor.Finding(level: .fix, binder: nil,
                text: "the Shelf cannot be read; binder and hub privacy checks are unavailable", next: Doctor.noFix)]
        }
        var findings = Doctor.run(rows: rows, deviceID: deviceID, registry: registry, support: support, spool: spool)
        if registryURL == nil {
            findings.append(Doctor.Finding(level: rows.contains { $0.teka.isAdopted } ? .fix : .note, binder: nil,
                text: "lifeproj's registry path has not been configured here; coexistence privacy checks are unavailable",
                next: Doctor.noFix, unavailableCheck: true))
        }
        if registryUnreadable {
            findings.append(Doctor.Finding(level: .note, binder: nil,
                text: "lifeproj's registry cannot be read; Health could not check which binders it can still publish",
                next: Doctor.noFix))
        }
        return findings
    }

    public static func checks(support: URL, spool: URL? = nil,
                              registryURL: URL? = nil) -> Checks {
        var out = Checks()
        var id: String?
        do { id = try DeviceID.existing(support: support) } catch { out.deviceIDError = "\(error)" }
        out.findings = readDoctorFindings(support: support, deviceID: id, registryURL: registryURL, spool: spool)
        // The backup's records only; the key stays with the runtime (docs/backup.md §7).
        let backup = Backup(support: support, key: nil)
        do {
            out.backupConfigured = try backup.settings().primary != nil
        } catch {
            out.backupSettingsError = "\(error)"
        }
        let status = backup.status(checkUpload: false)
        out.backupStateError = status.stateError
        let records = Dictionary(status.binders.map { ($0.id, ($0.at, $0.error)) }, uniquingKeysWith: { a, _ in a })
        // Backup maintenance backs up only the binders whose owner record names this Mac. With this Mac's id unknown,
        // which is reported on its own, every adopted binder is listed as before.
        let mine = { (folder: URL) in id.map { Owner.device(of: folder) == $0 } ?? true }
        let rows = ShelfStore(supportDirectory: support).rows().filter { $0.teka.isAdopted && mine($0.folder) }
        out.findings += rows.filter { !$0.teka.writesBlocked }.flatMap { unattendedFailures($0, support: support) }
        out.backups = rows.map { row in
            let record = Backup.existingBackupID(row.folder).flatMap { records[$0] }
            return BackupLine(name: row.displayName, at: record?.0.flatMap { ISOTime.date($0) }, error: record?.1)
        }
        return out
    }

    /// What Sprava was to do in a binder with nobody watching, and did not: a daily script or import, or placing an
    /// approved email draft. Each is said until it works or the person removes it, where `next` says.
    private static func unattendedFailures(_ row: ShelfRow, support: URL) -> [Doctor.Finding] {
        func fix(_ text: String, _ next: String) -> Doctor.Finding { .init(level: .fix, binder: row.displayName, text: text, next: next) }
        var out: [Doctor.Finding] = []
        do {
            out += try ScriptActions.failing(in: row.folder, support: support).map {
                fix("the daily action “\($0.name)” did not work the last time it ran. \($0.result)",
                    "Open the binder’s settings and choose Manage Actions to run, edit or remove it.")
            }
        } catch {
            out.append(fix("its daily actions cannot be read, so Health cannot say whether they work", Doctor.noFix))
        }
        let drafts = DraftRequests(support: support).all().filter { $0.state == .failed && $0.belongs(to: row.folder) }.count
        if drafts > 0 {
            out.append(fix("\(drafts == 1 ? "an approved email draft" : "\(drafts) approved email drafts") could not be placed in the Drafts folder",
                           "Open the binder to try again or discard \(drafts == 1 ? "it" : "them")."))
        }
        return out
    }
}
