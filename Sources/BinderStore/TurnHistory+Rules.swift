import Foundation
import SpravaKit

/// What a conversation turn did to the learned rules in the binder's instructions (decisions.md D55), which the turn's
/// file entry does not cover: `AGENTS.md` has one writer, Sprava. Written before the change, so a change with no way
/// back cannot happen. It holds the person's part of the instructions as it was and as the turn left it, in the
/// support folder beside the turn's other records, and nowhere else.
extension TurnHistory {
    public struct TurnRules: Codable, Equatable, Sendable {
        public let at: Date
        public let before: String
        public var after: String
        /// The rules the turn added, in order, and whether it rewrote the whole section.
        public var added: [String]
        public var rewrote: Bool
        public var undone = false

        /// One line for the conversation: what was learned, with up to three rules cut to a line's length.
        public var summary: String {
            var parts: [String] = []
            if !added.isEmpty {
                let shown = added.prefix(3).map { $0.count > 80 ? String($0.prefix(79)) + "…" : $0 }
                parts.append("Learned \(added.count) rule\(added.count == 1 ? "" : "s"): " + shown.joined(separator: "; ") + (added.count > 3 ? "; …" : ""))
            }
            if rewrote { parts.append("Rewrote the learned rules: now \(LearnedRules.section(of: after).count)") }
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
        var next = record ?? TurnRules(at: now, before: before, after: after, added: [], rewrote: false)
        next.after = after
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
