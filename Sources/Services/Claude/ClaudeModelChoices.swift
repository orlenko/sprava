import Brains
import Foundation

/// The model each binder's conversation runs on, as the person last chose it (plan section 8 row 10: the model is a
/// setting, as it is in a terminal session). The app keeps the choice and sends it with every message; this holds
/// what the last message said, for the launch of that turn's session. Opus when nothing was said.
final class ClaudeModelChoices: @unchecked Sendable {
    static let usual = ClaudeReadLaunch.Model.opus
    private let lock = NSLock()
    private var chosen: [UUID: ClaudeReadLaunch.Model] = [:]

    func model(for connection: UUID) -> ClaudeReadLaunch.Model { lock.withLock { chosen[connection] ?? Self.usual } }
    func choose(_ model: ClaudeReadLaunch.Model?, for connection: UUID) { lock.withLock { chosen[connection] = model } }

    /// The model a message names: nil when it names none, and a refusal when it names one a launch may not.
    static func named(_ value: String?) throws -> ClaudeReadLaunch.Model? {
        guard let value else { return nil }
        guard let model = ClaudeReadLaunch.Model(rawValue: value) else { throw ClaudeConversationRuntime.Refused.invalidRequest }
        return model
    }
}
