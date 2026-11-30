import Brains
import Foundation
import SpravaKit

/// What the person keeps for their own Claude Code sessions (plan section 8 row 10, decisions.md D57), read when a
/// binder's turn starts. From `~/.claude`: the folders of skills, agents and commands, which the launch links into
/// the session; the plugins they installed and turned on, which it loads from where they are; and their standing
/// instructions, which join the session's own. From `~/.claude.json` and the binder's own `.mcp.json`: their MCP
/// servers, for every project and for the binder's folder, which the launch names to the session's CLI. Nothing
/// else of these is read or kept: not the sign-in, the hooks, the other settings, the saved sessions or the history.
enum PersonClaudeSetup {
    /// More than any instructions file a person writes; a larger one is left out whole rather than cut mid-sentence.
    static let maximumInstructionBytes = 256 * 1024
    /// More than the CLI's own records hold; a larger file is not read.
    static let maximumRecordBytes = 16 * 1024 * 1024
    static let maximumPlugins = 64

    static func folder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".claude", isDirectory: true)
    }
    /// The CLI's record beside that folder, where it keeps the servers the person added for every project and for
    /// one folder.
    static func record(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".claude.json")
    }

    /// What an open session in `binder` loads; nil when the person keeps none of it.
    static func launch(binder: URL? = nil, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ClaudeReadLaunch.Setup? {
        let claude = folder(home: home), folders = ClaudeReadLaunch.Setup.found(in: claude)
        let setup = ClaudeReadLaunch.Setup(skills: folders?.skills, agents: folders?.agents, commands: folders?.commands,
                                           plugins: plugins(in: claude), servers: servers(in: record(home: home), binder: binder))
        return setup.isEmpty ? nil : setup
    }

    /// The folders of the plugins the person installed for all their projects and has turned on, in the order of
    /// their names. The CLI records an installation in `plugins/installed_plugins.json` under `name@source`, and the
    /// switch in `settings.json` (`enabledPlugins`). Left out: a plugin whose folder is gone, and one named `my`,
    /// the name the launch gives the person's own skills, agents and commands.
    static func plugins(in claude: URL) -> [URL] {
        guard let installed = object(claude.appendingPathComponent("plugins/installed_plugins.json"))?["plugins"]?.objectValue,
              let enabled = object(claude.appendingPathComponent("settings.json"))?["enabledPlugins"]?.objectValue else { return [] }
        var folders: [URL] = []
        for (name, entries) in installed.entries.sorted(by: { $0.key < $1.key }) where enabled[name] == .bool(true) && !name.hasPrefix("my@") && folders.count < maximumPlugins {
            let path = entries.arrayValue?.first { $0["scope"] == .str("user") }?["installPath"]?.stringValue
            var isFolder: ObjCBool = false
            guard let path, path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            if !folders.contains(folder) { folders.append(folder) }
        }
        return folders
    }

    /// The MCP servers a Claude Code session started in `binder` has, by name, each as it is written. As the CLI
    /// orders them when a name is used twice: the servers the person added for that folder alone (the folder's
    /// entry under `projects` in the record), then the ones the folder itself names (`.mcp.json` in it), then the
    /// ones for every project. The CLI asks before it starts a server from `.mcp.json`; a binder's session asks
    /// nothing (decisions.md D52), and leaves out only the ones the person turned off for the folder
    /// (`disabledMcpjsonServers`). A server's settings can hold a key: the launch writes them only into the
    /// session's own private folder.
    static func servers(in record: URL, binder: URL? = nil) -> JSONObject {
        let whole = object(record)
        var found: [(key: String, value: JSONValue)] = []
        func add(_ servers: JSONObject?, except: Set<String> = []) {
            for server in servers?.entries ?? [] where !except.contains(server.key) && !found.contains(where: { $0.key == server.key }) { found.append(server) }
        }
        if let binder {
            // The CLI names a folder by the path it was started in, which a volume or a link can spell two ways.
            let projects = whole?["projects"]?.objectValue
            let folder = [binder.path, binder.resolvingSymlinksInPath().path].lazy.compactMap { projects?[$0]?.objectValue }.first
            add(folder?["mcpServers"]?.objectValue)
            let off = Set((folder?["disabledMcpjsonServers"]?.arrayValue ?? []).compactMap(\.stringValue))
            add(object(binder.appendingPathComponent(".mcp.json"))?["mcpServers"]?.objectValue, except: off)
        }
        add(whole?["mcpServers"]?.objectValue)
        return JSONObject(found)
    }

    /// The text of `CLAUDE.md`; nil when there is none, or it is empty, too long or not text. A line that takes in
    /// another file (`@path`) stays as written: the session can read that file itself.
    static func instructions(in claude: URL = folder()) -> String? {
        let file = claude.appendingPathComponent("CLAUDE.md")
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])).flatMap({ $0.isRegularFile == true ? $0.fileSize : nil }),
              size > 0, size <= maximumInstructionBytes, let data = try? Data(contentsOf: file), data.count <= maximumInstructionBytes,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// One of the CLI's records as JSON; nil when it is absent, no regular file, too large or not a JSON object.
    private static func object(_ file: URL) -> JSONObject? {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])).flatMap({ $0.isRegularFile == true ? $0.fileSize : nil }),
              size <= maximumRecordBytes, let data = try? Data(contentsOf: file), data.count <= maximumRecordBytes else { return nil }
        return (try? JSONParser.parse(data))?.value.objectValue
    }
}
