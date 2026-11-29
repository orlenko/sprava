import Foundation
import Testing
@testable import BinderStore

/// A turn's Undo never deletes the only copy of a file. Key files and files too large to copy are tracked by name and
/// never kept, so when a turn moved one, the file at its new place is all there is of it. Files are invented.
@Suite struct UndoKeepsMovedFilesTests {
    typealias Fixture = TurnHistoryTests.Fixture

    func move(_ f: Fixture, _ from: String, _ to: String) throws {
        let target = f.folder.appendingPathComponent(to)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: f.folder.appendingPathComponent(from), to: target)
    }

    // Undo removed the file at its new place as one the turn made, and had no copy to put back at the old one.
    @Test func aKeyFileATurnMovedIsStillThereAfterUndo() throws {
        for to in ["old/.env", "scripts/env-backup.txt"] {
            let f = try Fixture()
            try f.write("INVENTED_SECRET=1", "scripts/.env"); try f.write("plain", "notes.md")
            try f.history.record(f.folder)
            let turn = UUID()
            try move(f, "scripts/.env", to); try f.write("changed", "notes.md"); try f.write("made by the turn", "summary.md")
            let entry = try #require(try f.history.record(f.folder, turn: turn))
            #expect(entry.notRestorable == ["scripts/.env"])
            #expect(try f.history.undo(turn: turn, in: f.folder) == .undone)
            #expect(f.read(to) == "INVENTED_SECRET=1", "moved to \(to)")
            // What Undo can give back, it does.
            #expect(f.read("notes.md") == "plain")
        }
    }

    @Test func aFileTooLargeToKeepThatATurnMovedIsStillThereAfterUndo() throws {
        let f = try Fixture()
        let url = f.folder.appendingPathComponent("intake/huge.bin")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        #expect(truncate(url.path, 1 << 40) == 0)
        try f.history.record(f.folder)
        let turn = UUID()
        try move(f, "intake/huge.bin", "documents/huge.bin")
        let entry = try #require(try f.history.record(f.folder, turn: turn))
        #expect(entry.notRestorable == ["intake/huge.bin"])
        #expect(entry.summary.contains("Undo leaves"))
        #expect(try f.history.undo(turn: turn, in: f.folder) == .undone)
        #expect(f.exists("documents/huge.bin"))
    }

    // With nothing lost to Undo, a file the turn made goes with the turn, as before.
    @Test func aFileATurnMadeStillGoesWhenNothingElseWasLost() throws {
        let f = try Fixture()
        try f.write("plain", "notes.md"); try f.history.record(f.folder)
        let turn = UUID()
        try f.write("made by the turn", "summary.md")
        _ = try #require(try f.history.record(f.folder, turn: turn))
        #expect(try f.history.undo(turn: turn, in: f.folder) == .undone)
        #expect(!f.exists("summary.md"))
    }
}
