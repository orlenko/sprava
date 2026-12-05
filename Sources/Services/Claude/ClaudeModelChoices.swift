import Brains
import Foundation

/// What each binder's conversation runs on, as the person last chose it (plan section 8 row 10: the model is a
/// setting, as it is in a terminal session). The app keeps the choice and sends it with every message; this holds
/// what the last message said, for the launch of that turn's session. Opus when nothing was said.
final class ClaudeModelChoices: @unchecked Sendable {
    /// One of Claude's models, or Codex on the model the person's own Codex is set to (decisions.md D62).
    enum Choice: Sendable, Equatable {
        case claude(ClaudeReadLaunch.Model), codex
        /// The word a message names Codex by, beside the four of Claude's models.
        static let codexName = "codex"
    }
    static let usual = ClaudeReadLaunch.Model.opus
    private let lock = NSLock()
    private var chosen: [UUID: Choice] = [:]

    func choice(for connection: UUID) -> Choice { lock.withLock { chosen[connection] ?? .claude(Self.usual) } }
    /// The Claude model a launch of Claude takes: the usual one when the binder is on Codex or said nothing.
    func model(for connection: UUID) -> ClaudeReadLaunch.Model { if case .claude(let model) = choice(for: connection) { model } else { Self.usual } }
    func choose(_ choice: Choice?, for connection: UUID) { lock.withLock { chosen[connection] = choice } }

    /// The choice a message names: nil when it names none, and a refusal when it names one a launch may not.
    static func named(_ value: String?) throws -> Choice? {
        guard let value else { return nil }
        if value == Choice.codexName { return .codex }
        guard let model = ClaudeReadLaunch.Model(rawValue: value) else { throw ClaudeConversationRuntime.Refused.invalidRequest }
        return .claude(model)
    }
}
