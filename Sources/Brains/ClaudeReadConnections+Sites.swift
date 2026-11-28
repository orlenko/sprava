import Foundation
import SpravaKit

/// A binder's sites (conversation.md 18.3.1, decisions.md D52). A binder's Claude and its commands reach any site unless
/// the person turned on asking for that binder; then they reach the hosts kept here without a question, one row per
/// connection and host, with whether its commands may use it too. Changing the sharing choices keeps them; disconnecting
/// clears the hosts and keeps the choice to be asked.
extension ClaudeReadConnections {
    package struct Site: Sendable, Equatable {
        package let host: String
        /// Whether a command may reach it, or only Claude itself, reading.
        package let commands: Bool
        package let added: Date
    }
    package static let maximumSites = 200

    /// The site a person named, in the one form every list and check uses, or nil when what they typed names no site
    /// Sprava can list. They may type a name (`Docs.Example.test`) or paste a page's address
    /// (`https://docs.example.test/guide?x=1`): the scheme, the path, the query and port 443 are dropped. Nil
    /// for an address that is not https, another port, a name with a user or password in front, an IP address, a
    /// local name, a pattern such as `*.example.test`, and the vendor's own hosts, which are never listed.
    package static func siteName(typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...2_048).contains(text.utf8.count), !text.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7F }) else { return nil }
        if let scheme = text.range(of: "://") {
            guard text[..<scheme.lowerBound].lowercased() == "https" else { return nil }
            text = String(text[scheme.upperBound...])
        }
        // The authority ends at the first of these; nothing after it names the site.
        if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
        guard !text.contains("@") else { return nil }
        if let colon = text.lastIndex(of: ":") {
            guard text[text.index(after: colon)...] == "443" else { return nil }
            text = String(text[..<colon])
        }
        guard let host = AgentEgressProxy.canonical(text), !AgentEgressProxy.isVendor(host) else { return nil }
        return host
    }
    static let sitesTable = "CREATE TABLE IF NOT EXISTS claude_allowed_sites (id TEXT NOT NULL, host TEXT NOT NULL, commands INTEGER NOT NULL CHECK(commands IN (0, 1)), added REAL NOT NULL, PRIMARY KEY (id, host)) STRICT"

    package func sites(_ connection: Connection) throws -> [Site] {
        try state.read { t in
            try t.rows("SELECT host, commands, added FROM claude_allowed_sites WHERE id = ? ORDER BY host", .text(connection.id.uuidString)).map { row in
                guard row.count == 3, let host = row[0].text, AgentEgressProxy.canonical(host) == host,
                      let commands = row[1].integer, [0, 1].contains(commands), let added = row[2].real else { throw Refused.damagedState }
                return Site(host: host, commands: commands == 1, added: Date(timeIntervalSince1970: added))
            }
        }
    }

    /// The binders whose person wants a question before a new site. A binder with no row here is open: every site is
    /// reached without one. A table of its own, so every binder connected before it is open.
    static let askingTable = "CREATE TABLE IF NOT EXISTS claude_site_asking (id TEXT PRIMARY KEY NOT NULL) STRICT"

    /// Whether this binder asks before a site that is not on its list. False unless the person turned it on.
    package func asksAboutSites(_ connection: Connection) throws -> Bool {
        try state.read { try !$0.rows("SELECT 1 FROM claude_site_asking WHERE id = ?", .text(connection.id.uuidString)).isEmpty }
    }

    package func setAsksAboutSites(_ connection: Connection, _ asks: Bool) throws {
        let id = connection.id.uuidString
        _ = try state.write { t in
            try asks ? t.execute("INSERT OR IGNORE INTO claude_site_asking VALUES (?)", .text(id))
                     : t.execute("DELETE FROM claude_site_asking WHERE id = ?", .text(id))
        }
    }

    /// Whether `caller` may reach `host` in this binder without a question: any host while the binder is open, and
    /// the hosts on its list once the person turned on asking. This is what a turn's gate reads.
    package func reachesSite(_ connection: Connection, host: String, caller: AgentEgressProxy.Caller) throws -> Bool {
        try !asksAboutSites(connection) || allowsSite(connection, host: host, caller: caller)
    }

    /// Whether `host` is on this binder's list for `caller`.
    package func allowsSite(_ connection: Connection, host: String, caller: AgentEgressProxy.Caller) throws -> Bool {
        try state.read { t in
            try !t.rows("SELECT 1 FROM claude_allowed_sites WHERE id = ? AND host = ? AND commands >= ?",
                        .text(connection.id.uuidString), .text(host), .integer(caller == .command ? 1 : 0)).isEmpty
        }
    }

    /// Always for this binder. A grant for commands covers Claude too, and one for Claude alone never narrows it.
    package func allowSite(_ connection: Connection, host: String, commands: Bool, now: Date = Date()) throws {
        guard AgentEgressProxy.canonical(host) == host, !AgentEgressProxy.isVendor(host) else { throw Refused.damagedState }
        try state.write { t in
            let id = connection.id.uuidString
            guard try t.rows("SELECT 1 FROM claude_read_connections WHERE id = ? AND generation = ? AND enabled = 1",
                             .text(id), .text(connection.generation.uuidString)).count == 1 else { throw Refused.changed }
            let existing = try t.rows("SELECT 1 FROM claude_allowed_sites WHERE id = ? AND host = ?", .text(id), .text(host))
            if existing.isEmpty {
                guard let count = try t.rows("SELECT count(*) FROM claude_allowed_sites WHERE id = ?", .text(id)).first?.first?.integer,
                      count < Self.maximumSites else { throw Refused.tooManySites }
            }
            try t.execute("""
                INSERT INTO claude_allowed_sites VALUES (?, ?, ?, ?)
                ON CONFLICT(id, host) DO UPDATE SET commands = max(commands, excluded.commands)
                """, .text(id), .text(host), .integer(commands ? 1 : 0), .real(now.timeIntervalSince1970))
        }
    }

    package func removeSite(_ connection: Connection, host: String) throws {
        _ = try state.write { try $0.execute("DELETE FROM claude_allowed_sites WHERE id = ? AND host = ?", .text(connection.id.uuidString), .text(host)) }
    }
}
