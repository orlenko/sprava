import Foundation

/// The model a binder's conversation runs on, as the person chose it (plan section 8 row 10: the model is a setting,
/// as it is in a terminal session). Kept per binder in the app's preferences and sent with every message; the
/// runtime takes these words and no other: four of Claude's models, and Codex (decisions.md D62).
struct BinderModelChoice {
    static let claude: [(id: String, name: String)] = [("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku")]
    /// Codex, on the model the person's own Codex is set to. It is started through aiq.
    static let codex = (id: "codex", name: "Codex")
    static let all = claude + [codex]
    static let usual = "opus"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private static func key(_ binder: String) -> String { "claude.model." + binder }

    /// The binder's model: the usual one when none was chosen, or when what is kept is not one of these.
    func model(for binder: String) -> String {
        guard let kept = defaults.string(forKey: Self.key(binder)), Self.all.contains(where: { $0.id == kept }) else { return Self.usual }
        return kept
    }

    func choose(_ model: String, for binder: String) {
        guard Self.all.contains(where: { $0.id == model }) else { return }
        if model == Self.usual { defaults.removeObject(forKey: Self.key(binder)) } else { defaults.set(model, forKey: Self.key(binder)) }
    }

    static func name(_ model: String) -> String { all.first { $0.id == model }?.name ?? model }
}
