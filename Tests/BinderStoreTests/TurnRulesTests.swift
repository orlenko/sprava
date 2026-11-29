@testable import BinderStore
import BinderFormat
import Foundation
import SpravaKit
import Testing

/// A turn's record of the rules it learned, and what Undo of it leaves in the person's part of the instructions
/// (decisions.md D55). Invented text only.
@Suite struct TurnRulesTests {
    let day = CalendarDate.strict("2026-11-28")!
    let first = "Notices from the building manager go in notices/."
    let second = "Name a scan by its date and sender."
    let start = "Bills go in bills.\n\n## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n\n## People\n\nAn invented neighbour.\n"

    @Test func undoOfAnUntouchedPartPutsItBackByteForByte() {
        for before in ["", "Bills go in bills.", start] {
            let after = LearnedRules.adding(second, on: day, to: LearnedRules.adding(first, on: day, to: before))
            #expect(after != before)
            #expect(LearnedRules.undoing(before: before, after: after, in: after) == before)
        }
    }

    @Test func undoKeepsWhatThePersonWroteSince() {
        let after = LearnedRules.adding(first, on: day, to: start)
        // Edited outside the section: the section goes back, the edit stays.
        let outside = after.replacingOccurrences(of: "An invented neighbour.", with: "An invented neighbour, and a caretaker.")
        #expect(LearnedRules.undoing(before: start, after: after, in: outside) == start.replacingOccurrences(of: "An invented neighbour.", with: "An invented neighbour, and a caretaker."))
        // A rule of the person's own added under the heading since: only the turn's line goes.
        let own = LearnedRules.adding("Ask before filing anything from the bank.", on: day, to: after)
        let undone = LearnedRules.undoing(before: start, after: after, in: own)
        #expect(undone.map(LearnedRules.section) == ["- 2026-10-01: Keep receipts for a year.", "- 2026-11-28: Ask before filing anything from the bank."])
        #expect(undone?.contains("## People\n\nAn invented neighbour.\n") == true)
        // The person already removed the turn's line: nothing more to take out, nothing else touched.
        #expect(LearnedRules.undoing(before: start, after: after, in: start) == start)
        // The turn made the heading; the person then wrote under it. Their line stays under the heading.
        let fresh = LearnedRules.adding(first, on: day, to: "Bills go in bills.\n")
        let more = LearnedRules.adding("Keep manuals.", on: day, to: fresh)
        #expect(LearnedRules.undoing(before: "Bills go in bills.\n", after: fresh, in: more).map(LearnedRules.section) == ["- 2026-11-28: Keep manuals."])
    }

    @Test func undoOfARewriteGoesBackOnlyWhileTheSectionIsAsTheTurnLeftIt() {
        let two = LearnedRules.adding(second, on: CalendarDate.strict("2026-10-09")!, to: start)
        let rewritten = LearnedRules.replacing(with: ["Keep receipts a year; name scans by date and sender."], on: day, in: two)
        // The old lines come back as written, with their own dates.
        #expect(LearnedRules.undoing(before: two, after: rewritten, in: rewritten) == two)
        let outside = rewritten.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/.")
        #expect(LearnedRules.undoing(before: two, after: rewritten, in: outside).map(LearnedRules.section) == LearnedRules.section(of: two))
        // The section changed after a rewrite: whose lines are whose cannot be told, so nothing changes.
        let since = LearnedRules.adding("Keep manuals.", on: day, to: rewritten)
        #expect(LearnedRules.undoing(before: two, after: rewritten, in: since) == nil)
    }

    @Test func theTurnsRecordKeepsTheFirstBeforeAndTheLastAfter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-turn-rules-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = TurnHistory(support: root.appendingPathComponent("support"), binder: UUID()), turn = UUID()
        #expect(try history.rulesChange(forTurn: turn) == nil)
        let one = LearnedRules.adding(first, on: day, to: start), two = LearnedRules.adding(second, on: day, to: one)
        try history.noteRulesChange(before: start, after: one, rule: first, turn: turn)
        try history.noteRulesChange(before: one, after: two, rule: second, turn: turn)
        var record = try #require(try history.rulesChange(forTurn: turn))
        #expect(record.before == start && record.after == two && record.added == [first, second] && !record.rewrote && !record.undone)
        #expect(record.summary == "Learned 2 rules: \(first); \(second)")
        let rewritten = LearnedRules.replacing(with: ["One merged rule."], on: day, in: two)
        try history.noteRulesChange(before: two, after: rewritten, rule: nil, turn: turn)
        record = try #require(try history.rulesChange(forTurn: turn))
        #expect(record.before == start && record.after == rewritten && record.rewrote)
        #expect(record.summary == "Learned 2 rules: \(first); \(second). Rewrote the learned rules: now 1")
        try history.markRulesUndone(forTurn: turn)
        #expect(try history.rulesChange(forTurn: turn)?.undone == true)
        // A long rule is cut in the line, never in the record.
        let long = String(repeating: "r", count: 200), other = UUID()
        try history.noteRulesChange(before: "", after: LearnedRules.adding(long, on: day, to: ""), rule: long, turn: other)
        #expect(try history.rulesChange(forTurn: other)?.summary.count == "Learned 1 rule: ".count + 80)
    }
}
