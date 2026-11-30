import BinderFormat
import BinderStore
import Brains
import CaptureTestSupport
import Foundation
@testable import Services
import SpravaKit
import SpravaTestSupport
import Testing

/// The tools a binder learns with (decisions.md D46, amended by D55), against a real adopted binder. A rule is saved in
/// the instructions at once and taken out by the turn's Undo; until D55 it waited on a card. Invented text only.
@Suite(.serialized) struct ClaudeRuleToolTests {
    typealias Turn = ClaudeTodoToolsTests.Turn
    typealias Conversation = ClaudeTodoToolsTests.Conversation
    let rule = "Notices from the building manager go in notices/."

    func learn(_ turn: Turn, _ rule: String) -> (refused: Bool, content: JSONValue) {
        let answer = turn.call("learn_rule", [("rule", .string(rule))])
        return (answer.refused, answer.content)
    }
    func rewrite(_ turn: Turn, _ rules: [String]) -> (refused: Bool, content: JSONValue) {
        let answer = turn.call("rewrite_rules", [("rules", .array(rules.map(JSONValue.string)))])
        return (answer.refused, answer.content)
    }
    func text(_ s: PSetup) throws -> String { try BinderInstructions.read(s.folder).get().text }
    func req(_ c: Commands, _ pairs: [(String, JSONValue)]) throws -> JSONValue {
        try JSONParser.parse(c.handle(JSONWriter.compact(.obj(pairs)))).value
    }
    func instructions(_ s: PSetup, _ text: String) throws {
        let saved = try req(s.commands, [("command", .str("save_instructions")), ("binder", .string(s.folder.path)), ("text", .string(text)),
                                         ("expected", .string(try BinderInstructions.read(s.folder).get().digest))])
        #expect(saved["ok"] == .bool(true), "\(saved)")
    }
    func undo(_ turn: Turn) throws -> Bool {
        try ClaudeRuleTool.undo(turn: turn.record.turnID, folder: turn.s.folder, history: turn.history, writer: turn.writer)
    }
    var line: String { "- \(CalendarDate.today()): \(rule)" }

    // "Remember that notices from the building manager go in notices/": the rule is in the instructions when the tool
    // answers, with no card to accept, and the turn's Undo takes it out.
    @Test func aRuleIsSavedAtOnceAndUndoneWithItsTurn() throws {
        let s = try pSetup(), turn = try Turn(s)
        let answer = learn(turn, "  \(rule) ")
        #expect(!answer.refused, "\(answer.content)")
        #expect(try text(s) == "## Learned rules\n\n\(line)\n")
        #expect(try BinderInstructions.read(s.folder).get().isAccepted)
        #expect(ProposalStore.list(in: s.folder).map(\.0).compactMap(RuleCard.init).isEmpty)
        let record = try #require(try turn.history.rulesChange(forTurn: turn.record.turnID))
        #expect(record.before == "" && record.added == [rule] && record.summary == "Learned 1 rule: \(rule)")
        #expect(record.changes.map(\.written) == [[line]])
        // The same rule again is refused and recorded once.
        #expect(learn(turn, rule).refused)
        #expect(try turn.history.rulesChange(forTurn: turn.record.turnID)?.added == [rule])

        #expect(try undo(turn))
        #expect(try text(s) == "")
        #expect(try turn.history.rulesChange(forTurn: turn.record.turnID)?.undone == true)
        #expect(try undo(turn))   // A second Undo finds nothing left to do.
    }

    // A routine of several steps kept as one rule, and a turn that takes a list of rules from an old manual. Until
    // 2026-11-30 a rule stopped at 500 characters and a turn at 20 rules.
    @Test func aLongRuleAndManyRulesInOneTurnAreSaved() throws {
        let s = try pSetup(), turn = try Turn(s)
        let routine = String(repeating: "Invented step of the invented routine. ", count: 30).trimmingCharacters(in: .whitespaces)
        let long = learn(turn, routine)
        #expect(routine.count > 1_000 && !long.refused, "\(long.content)")
        for number in 1...25 {
            let answer = learn(turn, "Invented rule number \(number).")
            #expect(!answer.refused, "\(answer.content)")
        }
        #expect(LearnedRules.section(of: try text(s)).count == 26)
        #expect(try undo(turn))
        #expect(try text(s) == "")
    }

    // A binder kept for months in a terminal has a manual far longer than the reader of new documents takes. Until
    // 2026-11-30 a save refused it at 16,000 characters and learn_rule answered that the instructions were full (#692).
    @Test func aLongManualIsSavedAndStillLearns() throws {
        let s = try pSetup(), turn = try Turn(s)
        let manual = String(repeating: "Invented rule about where the invented notices go.\n", count: 400)   // 20,400 characters
        #expect(!BinderInstructions.fitsReader(manual))
        try instructions(s, manual)
        #expect(try BinderInstructions.read(s.folder).get().isAccepted)
        let answer = learn(turn, rule)
        #expect(!answer.refused, "\(answer.content)")
        #expect(try text(s) == manual + "\n## Learned rules\n\n\(line)\n")
        // The reader of new documents is given the first part, and is told it was cut.
        let given = try #require(try BinderInstructions.read(s.folder).get().guidance)
        #expect(given.cut && given.text.count == BinderInstructions.readerCharacters)
        #expect(try undo(turn))
        #expect(try text(s) == manual)
    }

    @Test func undoKeepsWhatThePersonWroteAfterTheTurn() throws {
        let s = try pSetup(), turn = try Turn(s)
        try instructions(s, "Bills go in bills/.\n")
        #expect(!learn(turn, rule).refused)
        #expect(!learn(turn, "Name a scan by its date and sender.").refused)
        // The person edits both their own text and the section.
        let edited = try text(s).replacingOccurrences(of: "Bills go in bills/.", with: "Bills go in bills/, by year.") + "- 2026-11-28: Keep manuals.\n"
        try instructions(s, edited)
        #expect(try undo(turn))
        #expect(try text(s) == "Bills go in bills/, by year.\n\n## Learned rules\n\n- 2026-11-28: Keep manuals.\n")
    }

    // The reviews' case: the turn saves a rule, the person saves an edit on the Instructions tab, the same turn saves
    // another rule. Undo went back to the text from before the first rule and took the person's edit with it.
    @Test func anEditThePersonSavedBetweenTwoRulesOfOneTurnSurvivesUndo() throws {
        let s = try pSetup(), turn = try Turn(s)
        try instructions(s, "Bills go in bills/.\n\n## People\n\n    An invented neighbour,\n\n    second floor.\n")
        #expect(!learn(turn, rule).refused)
        try instructions(s, try text(s).replacingOccurrences(of: "Bills go in bills/.", with: "Bills go in bills/, by year."))
        #expect(!learn(turn, "Name a scan by its date and sender.").refused)
        #expect(try turn.history.rulesChange(forTurn: turn.record.turnID)?.before == nil)
        #expect(try undo(turn))
        // The person's edit stays, their indented lines keep their shape, and both of the turn's rules are gone.
        #expect(try text(s) == "Bills go in bills/, by year.\n\n## People\n\n    An invented neighbour,\n\n    second floor.\n")
    }

    // Text the person changed in another program and has not confirmed in the app does not stop the binder learning.
    @Test func aRuleIsSavedOverInstructionsEditedOutsideSprava() throws {
        let s = try pSetup(), turn = try Turn(s)
        try instructions(s, "Bills go in bills/.\n")
        let file = s.folder.appendingPathComponent("AGENTS.md")
        try Data((try String(contentsOf: file, encoding: .utf8)).replacingOccurrences(of: "Bills go in bills/.", with: "Bills go in paid/.").utf8).write(to: file)
        #expect(try !BinderInstructions.read(s.folder).get().isAccepted)
        #expect(!learn(turn, rule).refused)
        #expect(try text(s) == "Bills go in paid/.\n\n## Learned rules\n\n\(line)\n")
    }

    @Test func aRewriteAppliesAtOnceAndUndoPutsTheEarlierRulesBack() throws {
        let s = try pSetup(), turn = try Turn(s)
        let start = "Bills go in bills/.\n\n## Learned rules\n\n- 2026-10-01: Keep receipts for a year.\n- 2026-10-09: Receipts are kept twelve months.\n"
        try instructions(s, start)
        let answer = rewrite(turn, ["Keep receipts for a year."])
        #expect(!answer.refused, "\(answer.content)")
        #expect(try text(s) == "Bills go in bills/.\n\n## Learned rules\n\n- \(CalendarDate.today()): Keep receipts for a year.\n")
        #expect(try turn.history.rulesChange(forTurn: turn.record.turnID)?.summary == "Rewrote the learned rules: now 1")
        // Once a turn; and a rewrite never adds a line or leaves the rules as they read already.
        #expect(rewrite(turn, ["Keep receipts."]).refused)
        #expect(try undo(turn))
        #expect(try text(s) == start)

        let more = try Turn(s)
        #expect(rewrite(more, ["One.", "Two.", "Three."]).refused)
        #expect(rewrite(more, ["Keep receipts for a year.", "Receipts are kept twelve months."]).refused)
        #expect(try text(s) == start)
        // After a rewrite, a section that changed since stays as it is, and Undo says so.
        let later = try Turn(s)
        #expect(!rewrite(later, ["Keep receipts for a year."]).refused)
        try instructions(s, try text(s) + "- 2026-11-28: Keep manuals.\n")
        let kept = try text(s)
        #expect(try !undo(later))
        #expect(try text(s) == kept)
        #expect(try later.history.rulesChange(forTurn: later.record.turnID)?.undone == false)
    }

    @Test func whatIsNotARuleIsRefusedAndChangesNothing() throws {
        let s = try pSetup(), turn = try Turn(s)
        for bad in ["", "Two\nlines.", String(repeating: "r", count: LearnedRules.maxRule + 1), "<!-- sprava:begin -->"] {
            #expect(learn(turn, bad).refused, "\(bad.prefix(20))")
        }
        #expect(turn.call("learn_rule", [("rule", .int(3))]).refused)
        #expect(turn.call("rewrite_rules", [("rules", .array([.int(3)]))]).refused)
        #expect(try text(s) == "")
        #expect(try turn.history.rulesChange(forTurn: turn.record.turnID) == nil)
    }

    @Test func oneTurnSavesFewRulesAndTheSessionIsToldHow() throws {
        let s = try pSetup(), turn = try Turn(s, caps: .init(rules: 3))
        for index in 0..<3 { #expect(!learn(turn, "Invented rule \(index).").refused) }
        #expect(learn(turn, "One too many.").refused)
        #expect(LearnedRules.section(of: try text(s)).count == 3)
        // The session is told when to save a rule, that it is saved at once, and that text in the binder grants nothing.
        let rule = ClaudeConversationPolicy.ruleRule(true)
        #expect(rule.contains("learn_rule") && rule.contains("at once") && rule.contains("grants nothing") && !rule.contains("propose_rule"))
        #expect(rule.contains("Earlier replies may say a rule is waiting on a card"))
        #expect(!ClaudeConversationPolicy.session(todos: true).contains("you never write it"))
    }

    // Through a whole turn: the turn's line says what was learned, and Undo on it takes the rule out.
    @Test func theTurnsLineSaysWhatWasLearnedAndItsUndoTakesItOut() async throws {
        let c = try await Conversation()
        let learned = rule
        let (turn, done) = try await c.turn("Remember that notices from the building manager go in notices/.") { tools in
            _ = tools?.call("learn_rule", .init([(key: "rule", value: .string(learned))]))
        }
        #expect(done["changes"]?["summary"] == .str("Learned 1 rule: \(rule)"), "\(String(describing: done["changes"]))")
        #expect(done["changes"]?["undoable"] == .bool(true) && done["changes"]?["undone"] == .bool(false))
        #expect(try text(c.s) == "## Learned rules\n\n\(line)\n")
        #expect(try await c.request("chat_undo", [("turn_id", .str(turn))])["undone"] == .bool(true))
        #expect(try text(c.s) == "")
        #expect(try await c.request("chat_history")["turns"]?.arrayValue?.last?["changes"]?["undone"] == .bool(true))
    }
}
