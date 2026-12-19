import Foundation
import Shelf
import SpravaKit
import Testing

struct GeneralBinderTests {
    func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("general-binding-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func readingIsLazyAndConcurrentRequestsKeepOneFolder() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support"), folder = root.appendingPathComponent("general")
        let binding = GeneralBinder(support: support)
        #expect(try !binding.protects(folder))
        #expect(!FileManager.default.fileExists(atPath: support.path))
        let results = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try GeneralBinder(support: support).ensure {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                        return folder
                    }
                }
            }
            var paths: [URL] = []
            for try await result in group { paths.append(result) }
            return paths
        }
        #expect(results.count == 8 && Set(results.map(\.path)) == [folder.resolvingSymlinksInPath().path])
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        #expect(try binding.protects(alias))
        #expect(try binding.protects(folder))
    }

    @Test func aMissingOrReplacedFolderIsNeverSilentlyRecreated() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let binding = GeneralBinder(support: root.appendingPathComponent("support")), folder = root.appendingPathComponent("general")
        _ = try binding.ensure { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false); return folder }
        let original = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: folder, to: original)
        #expect(throws: GeneralBinder.Unavailable.self) { try binding.ensure { Issue.record("must not recreate"); return folder } }
        #expect(try binding.protects(folder))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(throws: GeneralBinder.Unavailable.self) { try binding.ensure { Issue.record("must not replace"); return folder } }
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: original, to: folder)
        #expect(try binding.ensure { Issue.record("must reuse"); return folder } == folder.resolvingSymlinksInPath())
    }

    @Test func unreadableStateRefusesRetirementInsteadOfTreatingItAsAbsent() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support"), state = support.appendingPathComponent("shelf/general.sqlite")
        _ = try StateDirectory.open(state.deletingLastPathComponent(), create: true)
        try Data("damaged".utf8).write(to: state)
        #expect(throws: (any Error).self) { try GeneralBinder(support: support).protects(root.appendingPathComponent("general")) }
        #expect(try Data(contentsOf: state) == Data("damaged".utf8))
    }

    /// Each built-in binder has its own binding in the one store: neither stands in for the other.
    @Test func eachBuiltInBinderKeepsItsOwnFolder() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support")
        let general = root.appendingPathComponent("general"), improvements = root.appendingPathComponent("improvements")
        #expect(BuiltInBinder.Kind.allCases == [.general, .improvements])
        #expect(try BuiltInBinder.kind(of: general, support: support) == nil)
        _ = try BuiltInBinder(.general, support: support).ensure { try FileManager.default.createDirectory(at: general, withIntermediateDirectories: false); return general }
        #expect(try !BuiltInBinder(.improvements, support: support).protects(general))
        _ = try BuiltInBinder(.improvements, support: support).ensure { try FileManager.default.createDirectory(at: improvements, withIntermediateDirectories: false); return improvements }
        #expect(try BuiltInBinder(.improvements, support: support).ensure { Issue.record("must reuse"); return general } == improvements.resolvingSymlinksInPath())
        #expect(try GeneralBinder(support: support).ensure { Issue.record("must reuse"); return improvements } == general.resolvingSymlinksInPath())
        #expect(try BuiltInBinder.kind(of: general, support: support) == .general)
        #expect(try BuiltInBinder.kind(of: improvements, support: support) == .improvements)
        #expect(try BuiltInBinder.kind(of: root.appendingPathComponent("other"), support: support) == nil)
        // Its folder can be read without making anything.
        #expect(try BuiltInBinder(.improvements, support: support).folder() == improvements.resolvingSymlinksInPath())
        #expect(try BuiltInBinder(.general, support: root.appendingPathComponent("no-support")).folder() == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("no-support").path))
        // A missing one says which.
        try FileManager.default.removeItem(at: improvements)
        #expect(throws: BuiltInBinder.Unavailable.self) { try BuiltInBinder(.improvements, support: support).folder() }
        #expect { try BuiltInBinder(.improvements, support: support).ensure { improvements } } throws: { "\($0)".hasPrefix("Improvements\u{2019}s folder is missing") }
    }
}

extension GeneralBinderTests {
    @Test(arguments: BuiltInBinder.Kind.allCases)
    func aRemountPreservesTheFolderAndUpgradesItsLegacyRegistration(kind: BuiltInBinder.Kind) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support")
        let binding = BuiltInBinder(kind, support: support)
        let original = try binding.ensure {
            let folder = root.appendingPathComponent(kind.rawValue)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
        let db = try StateStore.open(support.appendingPathComponent("shelf/general.sqlite"),
                                     schema: .init(version: 1, statements: []))
        func change(_ edit: (inout [String: Any]) -> Void) throws {
            try db.write { t in
                let data = try #require(try t.rows("SELECT value FROM sprava_documents WHERE key = ?", .text(kind.rawValue)).first?.first?.blob)
                var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                edit(&fields)
                let updated = try JSONSerialization.data(withJSONObject: fields)
                _ = try t.execute("UPDATE sprava_documents SET value = ? WHERE key = ?", .blob(updated), .text(kind.rawValue))
            }
        }
        try change { $0["device"] = -1; $0["volume"] = nil }
        #expect(try binding.folder() == original)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        #expect(try binding.protects(alias))
        #expect(try binding.ensure { Issue.record("must reuse"); return original } == original)
        try change { fields in
            #expect(fields["volume"] != nil)
            fields["device"] = -2
        }
        #expect(try binding.folder() == original)
        try change { $0["volume"] = UUID().uuidString }
        #expect(throws: BuiltInBinder.Unavailable.self) { try binding.folder() }
        try change { $0["volume"] = nil; $0["nanos"] = -1 }
        #expect(throws: BuiltInBinder.Unavailable.self) { try binding.ensure { original } }
    }
}
