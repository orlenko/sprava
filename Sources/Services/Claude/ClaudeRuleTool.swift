import BinderFormat
import BinderStore
import Brains
import Foundation
import SpravaKit

/// The conversation's tools for what a binder learns (decisions.md D46, amended by D55;
/// docs/binder-instructions.md §4.4). A rule is saved at once, as a dated line under `## Learned rules` in the
/// person's part of `AGENTS.md`, by the Instructions tab's save; the turn's line says what was learned, and Undo of the
/// turn takes it out. Until D55 a rule was a card the person had to accept first. What a rule may hold is
/// `LearnedRules`' to say. The session still cannot write `AGENTS.md` with its file tools: Sprava is its one writer.
enum ClaudeRuleTool {
    typealias Refusal = ClaudeTodoTools.Refusal
    static let name = "learn_rule"
    /// The rules one turn may add: more than any real turn learns, a turn that takes a list of them from an old
    /// manual included (plan section 8, row 9). It was 20 until 2026-11-30.
    static let maximumPerTurn = 200

    private static func save(folder: URL, turn: UUID, history: TurnHistory, writer: ClaudeTodoWriter, rule: String?,
                             change: @escaping (String) throws -> String) throws {
        do {
            try writer.perform { commands in
                try commands.changeTurnRules(folder: folder, change: change) { before, after in
                    try history.noteRulesChange(before: before, after: after, rule: rule, turn: turn)
                }
            }
        } catch let refusal as Refusal { throw refusal }
        catch let failure as Commands.Failure { throw Refusal.invalid("The rules were not saved: \(failure.message). Nothing changed; tell the person.") }
        catch { throw Refusal.invalid("The rules could not be saved because of an error writing AGENTS.md. Nothing changed; tell the person.") }
    }

    /// `learn_rule`: adds one rule under Learned rules, now.
    static func learn(_ args: JSONObject, folder: URL, turn: UUID, history: TurnHistory, writer: ClaudeTodoWriter) throws -> JSONValue {
        guard let rule = args["rule"]?.stringValue?.trimmingCharacters(in: .whitespaces) else {
            throw Refusal.invalid("Give the rule, as one plain line. Nothing was saved.")
        }
        if let problem = LearnedRules.problem(rule) { throw Refusal.invalid(problem + " Nothing was saved.") }
        let today = CalendarDate.today()
        try save(folder: folder, turn: turn, history: history, writer: writer, rule: rule) { text in
            let added = LearnedRules.adding(rule, on: today, to: text)
            guard added != text else { throw Refusal.invalid("This binder's instructions already hold that rule. Nothing was saved.") }
            return added
        }
        return .obj([("ok", .bool(true)),
                     ("message", .str("The rule is saved under Learned rules in this binder's instructions and holds from now on. Tell the person, in a few words, what you saved; Undo on this turn takes it out, and they can edit it on the Instructions tab."))])
    }

    static let rewriteName = "rewrite_rules"

    /// `rewrite_rules`: replaces everything under Learned rules with `rules`, now. For rules that repeat or disagree; it
    /// never adds one. Once a turn.
    static func rewrite(_ args: JSONObject, folder: URL, turn: UUID, history: TurnHistory, writer: ClaudeTodoWriter) throws -> JSONValue {
        guard let given = args["rules"]?.arrayValue else {
            throw Refusal.invalid("Give the rules as they should read, one line each. Nothing was changed.")
        }
        let rules = given.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespaces) }
        guard rules.count == given.count else { throw Refusal.invalid("Each rule is one line of text. Nothing was changed.") }
        let today = CalendarDate.today()
        try save(folder: folder, turn: turn, history: history, writer: writer, rule: nil) { text in
            // The same checks a rewrite on a card had: each line a rule, and no more lines than there are now.
            do { _ = try RulesRewrite(rules: rules, reason: "merged", replaces: LearnedRules.section(of: text)).checked() }
            catch let refused as RuleCard.Refused { throw Refusal.invalid(refused.description + " Nothing was changed.") }
            guard !LearnedRules.holds(rules, in: text) else { throw Refusal.invalid("The learned rules already read that way. Nothing was changed.") }
            return LearnedRules.replacing(with: rules, on: today, in: text)
        }
        return .obj([("ok", .bool(true)),
                     ("message", .str("The learned rules now read as you gave them. Tell the person what you merged or removed; Undo on this turn puts the earlier rules back."))])
    }

    /// Takes a turn's rules back out of the instructions: the lines the turn wrote, and nothing the person wrote
    /// (`LearnedRules.undoing`). False when the turn rewrote the section and it changed since: the rules stay as they are.
    static func undo(turn: UUID, folder: URL, history: TurnHistory, writer: ClaudeTodoWriter) throws -> Bool {
        guard let record = try history.rulesChange(forTurn: turn), !record.undone else { return true }
        return try writer.perform { commands in
            guard try commands.restoreTurnRules(record, folder: folder) else { return false }
            try history.markRulesUndone(forTurn: turn)
            return true
        }
    }

    static let rewriteTool = ClaudeAppTools.Tool(
        name: rewriteName,
        description: "Replaces every line under Learned rules in this binder's instructions with a shorter or merged set, at once. It never adds a rule. Undo of the turn puts the earlier rules back.",
        schema: .obj([("type", .str("object")), ("properties", .obj([
            ("rules", .obj([("type", .str("array")), ("items", .obj([("type", .str("string"))])), ("minItems", .int(1)), ("maxItems", .int(LearnedRules.maxRules)),
                            ("description", .str("Every rule as it should read afterwards, one plain line each, without its date. No more lines than there are now."))])),
        ])), ("required", .array([.str("rules")])), ("additionalProperties", .bool(false))]))

    static let tool = ClaudeAppTools.Tool(
        name: name,
        description: "Saves one rule in this binder's instructions, under Learned rules, at once: it holds from now on, in this conversation and the next. Undo of the turn takes it out.",
        schema: .obj([("type", .str("object")), ("properties", .obj([
            ("rule", .obj([("type", .str("string")), ("description", .str("The rule as one plain line of at most \(LearnedRules.maxRule) characters, as the person would write it."))])),
        ])), ("required", .array([.str("rule")])), ("additionalProperties", .bool(false))]))
}
