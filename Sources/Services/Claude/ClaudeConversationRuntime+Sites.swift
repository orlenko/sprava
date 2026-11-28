import BinderStore
import Brains
import Foundation
import SpravaKit

/// The binder's sites and the questions about new ones (conversation.md 18.3.1): a turn's gate reads and keeps the binder's
/// list, `chat_poll` carries its question, `chat_site_answer` takes the person's tap, and the binder's Claude settings list
/// and remove sites. Hosts go to the app and the binder's list only, never to a log.
extension ClaudeConversationRuntime {
    nonisolated func siteGate(scope: ClaudeReadConnections.Connection, asks: Bool) -> AgentSiteGate {
        let connections = self.connections
        return AgentSiteGate(asks: asks, listed: { host, caller in
            // Any site while the binder is open, which it is unless its person turned on asking (decisions.md D52).
            (try? connections.reachesSite(scope, host: host, caller: caller)) == true
        }, remember: { host, caller in
            (try? connections.allowSite(scope, host: host, commands: caller == .command)) != nil
        })
    }

    /// The turn's sites and searches, kept before its phase is reported so the line arrives with the reply. Once per turn.
    func noteSites(_ record: ConversationTurnStore.Record, gate: AgentSiteGate?, driver: Driver?) {
        guard let gate, (try? turnSites.line(turn: record.turnID)) == nil else { return }
        try? turnSites.note(conversation: record.conversationID, turn: record.turnID, uses: gate.uses, personDenied: gate.personDenied, searches: driver?.searches() ?? 0)
    }

    /// The turn's counts by code (decisions.md D47): the scripts its commands started and the sites refused. Once per
    /// turn, after it ended, whether it replied, failed or was stopped.
    func noteCounts(scope: ClaudeReadConnections.Connection, gate: AgentSiteGate?, driver: Driver?) async {
        let ran = driver?.ran() ?? []
        let refused = Set((gate?.uses ?? []).filter { $0.connections == 0 && $0.refused > 0 }.map(\.host)).count
        guard !ran.isEmpty || refused > 0, let folder = try? connections.currentFolder(scope) else { return }
        let counts = improvementCounts, writer = todoWriter
        await Task.detached(priority: .utility) {
            ClaudeScriptRuns.note(ran, refusedHosts: refused, folder: folder, counts: counts, writer: writer)
        }.value
    }

    static func siteQuestionJSON(_ question: AgentSiteGate.Question) -> JSONValue {
        .obj([("id", .str(question.id.uuidString)), ("host", .str(question.host)), ("by_command", .bool(question.caller == .command))])
    }

    /// The person's tap on the running turn's question; `answered` false when it was no longer asked.
    func answerSite(_ request: JSONObject, scope: ClaudeReadConnections.Connection, turn: UUID) -> JSONObject {
        guard let id = request["question_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
              let answer = request["answer"]?.stringValue.flatMap(AgentSiteGate.Answer.init(rawValue:)),
              let current = active[scope.id], current.turn == turn, let gate = current.gate else {
            return .init([(key: "answered", value: .bool(false))])
        }
        return .init([(key: "answered", value: .bool(gate.answer(id, answer)))])
    }

    /// `chat_sites` lists the binder's sites; `chat_site_remove` removes one and lists what is left; `chat_site_add`
    /// adds the one the person named or tapped Allow for, and lists them. An add answers `added`, with the site in its
    /// one form as `host`, or `refused`: `name` when what was typed names no site Sprava lists, `full` at the limit.
    /// `chat_sites_ask` turns asking before a new site on or off for the binder (`asks`); off is how a binder starts,
    /// and then every site is reached. Each of these replies says which it is, as `asks`.
    func sites(_ command: String, _ request: JSONObject, scope: ClaudeReadConnections.Connection) throws -> JSONObject {
        var reply = JSONObject()
        if command == "chat_sites_ask" {
            guard let asks = request["asks"]?.boolValue else { throw Refused.invalidRequest }
            try connections.setAsksAboutSites(scope, asks)
        }
        if command == "chat_site_remove" {
            guard let host = request["host"]?.stringValue, host.utf8.count <= 253 else { throw Refused.invalidRequest }
            try connections.removeSite(scope, host: host)
        }
        if command == "chat_site_add" {
            guard let typed = request["host"]?.stringValue, typed.utf8.count <= 4_096,
                  request["commands"] == nil || request["commands"]?.boolValue != nil else { throw Refused.invalidRequest }
            let commands = request["commands"] == .bool(true)
            if let host = ClaudeReadConnections.siteName(typed: typed) {
                do {
                    try connections.allowSite(scope, host: host, commands: commands)
                    // The replies that offered it stop offering it; a list that could not be changed only repeats the offer.
                    try? turnSites.forget(conversation: scope.id, host: host, commands: commands)
                    reply.set("added", .bool(true)); reply.set("host", .str(host))
                } catch ClaudeReadConnections.Refused.tooManySites {
                    reply.set("added", .bool(false)); reply.set("refused", .str("full"))
                }
            } else {
                reply.set("added", .bool(false)); reply.set("refused", .str("name"))
            }
        }
        let rows: [JSONValue] = try connections.sites(scope).map { site in
            .obj([("host", .str(site.host)), ("commands", .bool(site.commands)), ("added", .str(ISOTime.string(site.added)))])
        }
        reply.set("sites", .array(rows))
        reply.set("asks", .bool(try connections.asksAboutSites(scope)))
        return reply
    }

    /// The sites a turn was refused that the person can allow now, for its reply: `host`, and `commands` when a command
    /// asked. Hosts go to the app only.
    nonisolated func refusedSitesJSON(turn: UUID) -> JSONValue? {
        guard let refused = try? turnSites.refusals(turn: turn), !refused.isEmpty else { return nil }
        return .array(refused.map { .obj([("host", .str($0.host)), ("commands", .bool($0.commands))]) })
    }
}
