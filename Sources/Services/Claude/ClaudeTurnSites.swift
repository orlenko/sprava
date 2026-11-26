import Brains
import Foundation
import SpravaKit

/// What each turn reached on the web, as the line its summary shows (conversation.md 18.3.1): the hosts, who reached them
/// and the bytes each way, the ones refused, and the searches. Kept by turn in `runtime/turn-sites.sqlite`, beside the
/// conversation it belongs to, and cleared with it. Hosts are for the binder's page, never a log.
final class ClaudeTurnSites: Sendable {
    private let store: StateStore
    private static let schema = StateStore.Schema(version: 1, statements: [
        "CREATE TABLE turn_sites (turn TEXT PRIMARY KEY NOT NULL, conversation TEXT NOT NULL, line TEXT NOT NULL) STRICT",
        "CREATE INDEX turn_sites_conversation ON turn_sites (conversation)"
    ])
    /// The sites a turn was refused without the person saying no, kept so the reply can offer to allow them
    /// (conversation.md 18.3.1, "Allowing afterwards"). In a file of its own beside the lines: a store's schema cannot
    /// change once it exists (A14), and the lines' store does.
    private let refusals: StateStore
    private static let refusalSchema = StateStore.Schema(version: 1, statements: [
        "CREATE TABLE turn_refusals (turn TEXT NOT NULL, conversation TEXT NOT NULL, host TEXT NOT NULL, commands INTEGER NOT NULL CHECK(commands IN (0, 1)), PRIMARY KEY (turn, host, commands)) STRICT",
        "CREATE INDEX turn_refusals_conversation ON turn_refusals (conversation)"
    ])
    /// The most refused sites kept for one turn; a script cycling through names fills no more.
    static let maximumRefusals = 20
    /// Which documents a turn's searches could not read in full, as the line its summary shows. In a file of its own
    /// for the same reason.
    private let coverage: StateStore
    private static let coverageSchema = StateStore.Schema(version: 1, statements: [
        "CREATE TABLE turn_coverage (turn TEXT PRIMARY KEY NOT NULL, conversation TEXT NOT NULL, line TEXT NOT NULL) STRICT",
        "CREATE INDEX turn_coverage_conversation ON turn_coverage (conversation)"
    ])

    func noteCoverage(conversation: UUID, turn: UUID, line: String) throws {
        _ = try coverage.write { try $0.execute("INSERT OR REPLACE INTO turn_coverage VALUES (?, ?, ?)", .text(turn.uuidString), .text(conversation.uuidString), .text(line)) }
    }

    func coverageLine(turn: UUID) throws -> String? {
        try coverage.read { try $0.rows("SELECT line FROM turn_coverage WHERE turn = ?", .text(turn.uuidString)).first?.first?.text }
    }

    struct Refusal: Sendable, Equatable {
        let host: String
        /// Whether a command asked for it; allowing it then lets commands use it too.
        let commands: Bool
    }

    init(at url: URL) throws {
        store = try StateStore.open(url, schema: Self.schema)
        refusals = try StateStore.open(url.deletingLastPathComponent().appendingPathComponent("turn-site-refusals.sqlite"), schema: Self.refusalSchema)
        coverage = try StateStore.open(url.deletingLastPathComponent().appendingPathComponent("turn-coverage.sqlite"), schema: Self.coverageSchema)
    }

    /// What of a turn's uses the person can still allow: a site never reached in the turn and refused with no answer
    /// of theirs (nobody watching, no answer in time, the turn's limits). One they denied is not offered again, for
    /// Claude or for a command: the gate's Deny is for the host, whoever asked.
    /// `personDenied` is the gate's own record of the hosts they said Deny to; a use that reads denied counts as well.
    static func refusals(_ uses: [AgentSiteGate.Use], personDenied: Set<String> = []) -> [Refusal] {
        let denied = personDenied.union(uses.filter { $0.how == .denied }.map(\.host))
        var found: [Refusal] = []
        for use in uses where use.connections == 0 && use.refused > 0 && (use.how == .refused || use.how == .unanswered) && !denied.contains(use.host) {
            let refusal = Refusal(host: use.host, commands: use.caller == .command)
            if !found.contains(refusal) { found.append(refusal) }
        }
        return Array(found.sorted { ($0.host, $0.commands ? 1 : 0) < ($1.host, $1.commands ? 1 : 0) }.prefix(maximumRefusals))
    }

    func refusals(turn: UUID) throws -> [Refusal] {
        try refusals.read { t in
            try t.rows("SELECT host, commands FROM turn_refusals WHERE turn = ? ORDER BY host, commands LIMIT ?", .text(turn.uuidString), .integer(Int64(Self.maximumRefusals))).compactMap { row in
                guard row.count == 2, let host = row[0].text, let commands = row[1].integer else { return nil }
                return Refusal(host: host, commands: commands == 1)
            }
        }
    }

    /// The person allowed `host` for the binder: no reply of this conversation offers it any more. Allowed for Claude
    /// alone, a command's refusal of it stays, since a command would still be asked.
    func forget(conversation: UUID, host: String, commands: Bool) throws {
        _ = try refusals.write {
            try $0.execute("DELETE FROM turn_refusals WHERE conversation = ? AND host = ? AND commands <= ?",
                           .text(conversation.uuidString), .text(host), .integer(commands ? 1 : 0))
        }
    }

    func note(conversation: UUID, turn: UUID, uses: [AgentSiteGate.Use], personDenied: Set<String> = [], searches: Int) throws {
        guard let line = Self.line(uses, searches: searches) else { return }
        try store.write { t in
            try t.execute("INSERT OR REPLACE INTO turn_sites VALUES (?, ?, ?)", .text(turn.uuidString), .text(conversation.uuidString), .text(line))
        }
        let refused = Self.refusals(uses, personDenied: personDenied)
        guard !refused.isEmpty else { return }
        try refusals.write { t in
            for refusal in refused {
                try t.execute("INSERT OR REPLACE INTO turn_refusals VALUES (?, ?, ?, ?)", .text(turn.uuidString), .text(conversation.uuidString),
                              .text(refusal.host), .integer(refusal.commands ? 1 : 0))
            }
        }
    }

    func line(turn: UUID) throws -> String? {
        try store.read { t in try t.rows("SELECT line FROM turn_sites WHERE turn = ?", .text(turn.uuidString)).first?.first?.text }
    }

    func clear(conversation: UUID) throws {
        _ = try store.write { try $0.execute("DELETE FROM turn_sites WHERE conversation = ?", .text(conversation.uuidString)) }
        _ = try refusals.write { try $0.execute("DELETE FROM turn_refusals WHERE conversation = ?", .text(conversation.uuidString)) }
        _ = try coverage.write { try $0.execute("DELETE FROM turn_coverage WHERE conversation = ?", .text(conversation.uuidString)) }
    }

    /// "Reached docs.example.test (Claude, 14 KB in); api.example.test (a command, 3 KB out, 1 KB in). Refused
    /// tracker.example.test. Searched the web 2 times." Nil when the turn reached nothing and searched nothing.
    static func line(_ uses: [AgentSiteGate.Use], searches: Int) -> String? {
        func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        let reached = uses.filter { $0.connections > 0 }.map { use in
            var parts = [use.caller == .agent ? "Claude" : "a command"]
            if use.sent > 0 { parts.append("\(size(use.sent)) out") }
            if use.received > 0 { parts.append("\(size(use.received)) in") }
            return "\(use.host) (\(parts.joined(separator: ", ")))"
        }
        let refused = Array(Set(uses.filter { $0.connections == 0 && $0.refused > 0 }.map(\.host))).sorted()
        var sentences: [String] = []
        if !reached.isEmpty { sentences.append("Reached " + reached.joined(separator: "; ")) }
        if !refused.isEmpty { sentences.append("Refused " + refused.joined(separator: ", ")) }
        if searches > 0 { sentences.append("Searched the web \(searches) time\(searches == 1 ? "" : "s")") }
        return sentences.isEmpty ? nil : sentences.joined(separator: ". ")
    }
}
