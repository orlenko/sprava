@testable import BinderStore
import BinderFormat
import Foundation
import SpravaKit
import Testing

/// A turn's record of the rules it learned, and what Undo of it leaves in the person's part of the instructions
/// (decisions.md D55). Undo takes back the turn's own lines and nothing else. Invented text only.
@Suite struct TurnRulesTests {
    let day = CalendarDate.strict("2026-11-28")!
    let first = "Notices from the building manager go in notices/."
    let second = "Name a scan by its date and sender."
    let start = "Bills go in bills.\n\n## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n\n## People\n\nAn invented neighbour.\n"

    final class History {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-turn-rules-\(UUID().uuidString)")
        lazy var history = TurnHistory(support: root.appendingPathComponent("support"), binder: UUID())
        let turn = UUID()
        deinit { try? FileManager.default.removeItem(at: root) }
        /// Adds `rule` to `text` as the turn would, recording it; the text after.
        func learn(_ rule: String, in text: String, on day: CalendarDate) throws -> String {
            let after = LearnedRules.adding(rule, on: day, to: text)
            try history.noteRulesChange(before: text, after: after, rule: rule, turn: turn)
            return after
        }
        func rewrite(_ rules: [String], in text: String, on day: CalendarDate) throws -> String {
            let after = LearnedRules.replacing(with: rules, on: day, in: text)
            try history.noteRulesChange(before: text, after: after, rule: nil, turn: turn)
            return after
        }
        func undo(in current: String) throws -> String? { try #require(try history.rulesChange(forTurn: turn)).undoing(in: current) }
    }

    @Test func undoOfAnUntouchedPartPutsItBackByteForByte() throws {
        for before in ["", "Bills go in bills.", "Bills go in bills.\n\n\n", start] {
            let h = History()
            let after = try h.learn(second, in: try h.learn(first, in: before, on: day), on: day)
            #expect(after != before)
            #expect(try h.undo(in: after) == before)
        }
    }

    // The cloud review's case: Undo wrote a tidied copy of the section back, so an indented example and its empty
    // lines lost their shape when the person had only edited another section.
    @Test func undoTakesOutOnlyTheTurnsLinesAndRetypesNothing() throws {
        let shaped = "Bills go in bills.\n\n## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n\n    An example, indented:\n\n    2026-01 rent.pdf\n\n## People\n\nAn invented neighbour.\n"
        let h = History()
        let after = try h.learn(first, in: shaped, on: day)
        let edited = after.replacingOccurrences(of: "An invented neighbour.", with: "An invented neighbour, and a caretaker.")
        let undone = try #require(try h.undo(in: edited))
        #expect(undone.contains("\n\n    An example, indented:\n\n    2026-01 rent.pdf\n"))
        #expect(undone.contains("An invented neighbour, and a caretaker.") && !undone.contains(first))
        // A rule of the person's own, written under the heading since, with its own indentation, stays as typed.
        let own = after.replacingOccurrences(of: "- 2026-11-28: \(first)", with: "- 2026-11-28: \(first)\n  - 2026-11-28: Ask before filing anything from the bank.")
        let kept = try #require(try h.undo(in: own))
        #expect(kept.contains("\n  - 2026-11-28: Ask before filing anything from the bank.\n") && !kept.contains(first))
        // The person already removed or reworded the turn's line: it is left alone, and so is everything else.
        #expect(try h.undo(in: shaped) == shaped)
        let reworded = after.replacingOccurrences(of: first, with: "Notices go in notices/, by year.")
        #expect(try h.undo(in: reworded) == reworded)
    }

    // Both reviews' case: the turn saves a rule, the person saves an edit, the same turn saves another rule. Undo
    // went back to the text from before the first rule and took the person's edit with it.
    @Test func anEditThePersonSavedBetweenTwoRulesOfOneTurnSurvivesUndo() throws {
        let h = History()
        let one = try h.learn(first, in: start, on: day)
        let edited = one.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/, by year.")
        let two = try h.learn(second, in: edited, on: day)
        let record = try #require(try h.history.rulesChange(forTurn: h.turn))
        #expect(record.before == nil && record.after == nil && record.changes.count == 2 && record.added == [first, second])
        #expect(try h.undo(in: two) == start.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/, by year."))
    }

    @Test func aHeadingTheTurnMadeGoesWithItsLastLineUnlessThePersonWroteUnderIt() throws {
        let h = History()
        let fresh = try h.learn(first, in: "Bills go in bills.\n", on: day)
        let edited = fresh.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/.")
        #expect(try h.undo(in: edited) == "Bills go in bills/.\n")
        let more = LearnedRules.adding("Keep manuals.", on: day, to: fresh)
        #expect(try h.undo(in: more).map(LearnedRules.section) == ["- 2026-11-28: Keep manuals."])
        // The person deleted the whole section since.
        #expect(try h.undo(in: "Bills go in bills.\n") == "Bills go in bills.\n")
    }

    @Test func undoOfARewriteGoesBackOnlyWhileTheSectionIsAsTheTurnLeftIt() throws {
        let two = "Bills go in bills.\n\n## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n  - 2026-10-09: Name scans by date.\n\n## People\n\nAn invented neighbour.\n"
        let h = History()
        let rewritten = try h.rewrite(["Keep receipts a year; name scans by date."], in: two, on: day)
        #expect(try h.undo(in: rewritten) == two)
        // Edited outside the section: the replaced lines come back as they were written, indentation and dates too.
        let outside = rewritten.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/.")
        #expect(try h.undo(in: outside) == two.replacingOccurrences(of: "Bills go in bills.", with: "Bills go in bills/."))
        // The section changed after the rewrite: whose lines are whose cannot be told, so nothing changes.
        #expect(try h.undo(in: LearnedRules.adding("Keep manuals.", on: day, to: rewritten)) == nil)
        #expect(try h.undo(in: "Bills go in bills.\n") == nil)
        // The cloud review's case: the person only indented a rewritten rule, or set it apart with an empty line. That
        // is a change of theirs, so the rewrite stays, where Undo used to put the old lines over it.
        let line = "- 2026-11-28: Keep receipts a year; name scans by date."
        #expect(rewritten.contains("\n\(line)\n"))
        #expect(try h.undo(in: rewritten.replacingOccurrences(of: "\n\(line)\n", with: "\n    \(line)\n")) == nil)
        #expect(try h.undo(in: rewritten.replacingOccurrences(of: "## Learned rules\n\n", with: "## Learned rules\n\n\n")) == nil)
        // A heading added right after the section moves only the empty lines at its end: the rewrite still goes back.
        let noEnd = "## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n- 2026-10-09: Name scans by date.\n", last = History()
        let merged = try last.rewrite(["Keep receipts a year; name scans by date."], in: noEnd, on: day)
        #expect(try last.undo(in: merged + "\n## People\n\nAn invented neighbour.\n").map(LearnedRules.section) == LearnedRules.section(of: noEnd))
        // A record written before the section was kept line for line is still read, and compared by its text.
        let old = LearnedRules.Change(written: [line], replaced: ["", "- 2026-10-01: Keep receipts for a year.", ""], madeHeading: false, left: nil)
        #expect(LearnedRules.undoing([old], in: rewritten).map(LearnedRules.section) == ["- 2026-10-01: Keep receipts for a year."])
        #expect(try JSONDecoder().decode(LearnedRules.Change.self, from: Data(#"{"written":["a"],"madeHeading":false}"#.utf8)).left == nil)
        // A rule the same turn added after its rewrite is taken out first, and then the rewrite goes back.
        let then = try h.learn(first, in: rewritten, on: day)
        #expect(try h.undo(in: then.replacingOccurrences(of: "An invented neighbour.", with: "A caretaker.")) == two.replacingOccurrences(of: "An invented neighbour.", with: "A caretaker."))
    }

    @Test func theTurnsRecordAndItsLine() throws {
        let h = History()
        #expect(try h.history.rulesChange(forTurn: h.turn) == nil)
        let two = try h.learn(second, in: try h.learn(first, in: start, on: day), on: day)
        var record = try #require(try h.history.rulesChange(forTurn: h.turn))
        #expect(record.before == start && record.after == two && record.added == [first, second] && !record.rewrote && !record.undone)
        #expect(record.changes.map(\.written) == [["- 2026-11-28: \(first)"], ["- 2026-11-28: \(second)"]])
        #expect(record.summary == "Learned 2 rules: \(first); \(second)")
        _ = try h.rewrite(["One merged rule."], in: two, on: day)
        record = try #require(try h.history.rulesChange(forTurn: h.turn))
        #expect(record.rewrote && record.changes.last?.replaced?.filter { !$0.isEmpty }.count == 3)
        #expect(record.summary == "Learned 2 rules: \(first); \(second). Rewrote the learned rules: now 1")
        try h.history.markRulesUndone(forTurn: h.turn)
        #expect(try h.history.rulesChange(forTurn: h.turn)?.undone == true)
        // A long rule is cut in the line, never in the record.
        let long = String(repeating: "r", count: 200), other = History()
        _ = try other.learn(long, in: "", on: day)
        #expect(try other.history.rulesChange(forTurn: other.turn)?.summary.count == "Learned 1 rule: ".count + 80)
    }
}
