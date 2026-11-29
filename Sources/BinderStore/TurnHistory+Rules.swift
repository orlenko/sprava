import Foundation
import SpravaKit

/// What a conversation turn did to the learned rules in the binder's instructions (decisions.md D55), which the turn's
/// file entry does not cover: `AGENTS.md` has one writer, Sprava. Written before the change, so a change with no way
/// back cannot happen. It holds the lines the turn wrote and the ones a rewrite replaced, and, while nothing but the
/// turn has written the part, the part as it was and as the turn left it; all of it in the support folder beside the
/// turn's other records, and nowhere else.
extension TurnHistory {
    public struct TurnRules: Codable, Equatable, Sendable {
        public let at: Date
        /// The person's part as the turn found it and as it left it, kept only while each change of the turn started
        /// from what its last one left. Once the person saved something in between, both are dropped: Undo then works
        /// from `changes` alone, so their edit cannot be taken back with the turn's.
        public var before: String?
        public var after: String?
        /// Each change, in order (`LearnedRules.Change`).
        public var changes: [LearnedRules.Change]
        /// The rules the turn added, in order, and whether it rewrote the whole section.
        public var added: [String]
        public var rewrote: Bool
        /// How many lines the section held after the turn's last change, for the turn's line.
        public var count: Int
        public var undone = false

        /// The person's part as Undo leaves it, given the part now; nil when Undo cannot tell the turn's lines from
        /// the person's and so changes nothing. Untouched since the turn's last write, and written by nothing but the
        /// turn, it goes back byte for byte. Otherwise only the turn's own lines are taken back.
        public func undoing(in current: String) -> String? {
            if let before, let after, current == after { return before }
            return LearnedRules.undoing(changes, in: current)
        }

        /// One line for the conversation: what was learned, with up to three rules cut to a line's length.
        public var summary: String {
            var parts: [String] = []
            if !added.isEmpty {
                let shown = added.prefix(3).map { $0.count > 80 ? String($0.prefix(79)) + "…" : $0 }
                parts.append("Learned \(added.count) rule\(added.count == 1 ? "" : "s"): " + shown.joined(separator: "; ") + (added.count > 3 ? "; …" : ""))
            }
            if rewrote { parts.append("Rewrote the learned rules: now \(count)") }
            return parts.joined(separator: ". ")
        }
    }

    private var rules: URL { root.appendingPathComponent("rules", isDirectory: true) }
    private func rulesFile(_ turn: UUID) -> URL { rules.appendingPathComponent("turn-\(turn.uuidString).json") }

    /// A turn's first change sets what Undo goes back to; later ones only what it expects to find. `rule` is the rule
    /// this change added; nil for a rewrite of the section.
    public func noteRulesChange(before: String, after: String, rule: String?, turn: UUID, now: Date = Date()) throws {
        try AtomicFile.makePrivateFolder(root); try AtomicFile.makePrivateFolder(rules)
        var record = try rulesChange(forTurn: turn)
        if record == nil { pruneRules(now: now) }
        var next = record ?? TurnRules(at: now, before: before, after: after, changes: [], added: [], rewrote: false, count: 0)
        // The person saved the instructions between two changes of this turn: the whole-part copies no longer span
        // only the turn's work.
        if record != nil, next.after != before { next.before = nil; next.after = nil } else if next.after != nil { next.after = after }
        next.changes.append(LearnedRules.change(from: before, to: after, rewrote: rule == nil))
        next.count = LearnedRules.section(of: after).count
        if let rule { next.added.append(rule) } else { next.rewrote = true }
        record = next
        try AtomicFile.write(try JSONEncoder().encode(record), to: rulesFile(turn))
    }

    public func rulesChange(forTurn turn: UUID) throws -> TurnRules? {
        guard let data = try? Data(contentsOf: rulesFile(turn)) else { return nil }
        guard let record = try? JSONDecoder().decode(TurnRules.self, from: data) else { throw Refused.damaged }
        return record
    }

    public func markRulesUndone(forTurn turn: UUID) throws {
        guard var record = try rulesChange(forTurn: turn) else { return }
        record.undone = true
        try AtomicFile.write(try JSONEncoder().encode(record), to: rulesFile(turn))
    }

    private func pruneRules(now: Date) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: rules.path)) ?? [] {
            let url = rules.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(TurnRules.self, from: data),
                  now.timeIntervalSince(record.at) > TimeInterval(Self.keepDays * 86_400) else { continue }
            try? manager.removeItem(at: url)
        }
    }
}
