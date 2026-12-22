import Darwin
import Foundation
import Security
import SpravaKit

/// The supported installed-CLI launch, not permission to send binder data. The runtime
/// still authenticates/consents the read connection and verifies its effective account/setup first.
/// No personal Claude profile is read and no surrounding process environment is inherited.
/// With `Reach` it has file and shell tools inside one binder, walled by the operating system (`sandbox`), never by
/// asking the model; without, it has no tools at all, as the setup check needs.
package enum ClaudeReadLaunch {
    /// What a binder's agent may touch: the folder, and the one loopback port that leads out.
    package struct Reach: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        package let folder: URL
        package let proxyPort: UInt16
        /// The person's environment for this binder's commands, already cut to what `CommandVariables.passable` keeps (decisions.md D50).
        package let variables: [String: String]
        /// Whether the session is open (decisions.md D52): it reaches what the person can, as an agent started in the
        /// binder's folder from a terminal would. False keeps it inside the binder, behind the walls of `walledSandbox`.
        package let open: Bool
        /// The person's own Claude Code setup, which an open session loads as their terminal sessions do; nil for none.
        package let setup: Setup?
        package init(folder: URL, proxyPort: UInt16, variables: [String: String] = [:], open: Bool = true, setup: Setup? = nil) {
            self.folder = folder; self.proxyPort = proxyPort; self.variables = variables; self.open = open; self.setup = setup
        }
        /// How many variables, never a name or a value: a description can end up in an error or a log.
        package var description: String { "Reach(folder: \(folder.path), proxyPort: \(proxyPort), variables: \(variables.count))" }
        package var debugDescription: String { description }
        package var customMirror: Mirror { Mirror(self, children: ["folder": folder.path, "proxyPort": proxyPort, "variables": variables.count]) }
    }
    static let tools = ["Read", "Write", "Edit", "Glob", "Grep", "Bash", "WebSearch", "WebFetch", "Task", "NotebookEdit"]
    static let backgroundTools = ["TaskStop", "TaskOutput"]
    /// What only Sprava writes in a binder, and the person in the two instruction files: the CLI's rules that
    /// refuse its file tools there. A rule names a path from the root of the disk with two slashes and reads it as
    /// a pattern, so the characters a pattern gives a meaning are escaped; a rule written from the working folder
    /// with one slash was not applied (CLI 2.1.332, 2026-11-30).
    static func ownFileRules(binder: URL) -> [String] {
        var path = ""
        for character in binder.path { if "\\*?[]".contains(character) { path.append("\\") }; path.append(character) }
        return ["/.sprava/**", "/catalog.json", "/DASHBOARD.md", "/AGENTS.md", "/CLAUDE.md"].map { "Edit(/\(path)\($0))" }
    }
    /// How long one command of a binder's session may run, in seconds: by default, and at most when Claude asks for
    /// longer. A turn's own limit on silence has to be longer than `most` (`ClaudeNativeConversation`).
    package static let commandSeconds = (usual: 30 * 60, most: 2 * 60 * 60)
    /// The agent's shell is a whole one (decisions.md D36): what holds it is the sandbox, not a list of commands. Its programs are those
    /// the system or Homebrew installed (`programFolders`), and nothing written to the binder or the session's home can run or load. It can
    /// start other programs, and through a program able to make arbitrary system calls read what the person's other programs show in their
    /// environment, which no sandbox rule stops (kern.procargs2, seen 2026-11-02). The author accepted that.
    /// WebSearch runs on Anthropic's side; WebFetch and commands reach a site only through the proxy, which asks the person
    /// the first time a site is used in the binder (conversation.md 18.3.1, D42).
    /// Task is the CLI's subagents (its built-in ones: Explore, general-purpose, Plan), as a terminal session has them
    /// (plan section 8 row 10): they run inside the session's own process, with its tools and its reach, and the
    /// stream names their work "Agent". NotebookEdit is the file tool for notebooks.
    static let allowedTools = ["Read", "Write", "Edit", "Glob", "Grep", "Bash", "WebSearch", "WebFetch", "Task", "NotebookEdit"]
    /// Where a program may run from. Homebrew's links lead into its Cellar, and the sandbox compares the path they lead to.
    static let programFolders = ["/bin", "/usr/bin", "/usr/sbin", "/sbin", "/usr/libexec", "/Library/Developer/CommandLineTools",
                                 "/opt/homebrew/bin", "/opt/homebrew/sbin", "/opt/homebrew/Cellar", "/opt/homebrew/opt", "/usr/local/bin", "/usr/local/Cellar", "/usr/local/opt"]
    /// The only system services the shell can talk to. A system service works outside the sandbox on the caller's behalf, so with a whole
    /// shell each one is a way out: Launch Services and Apple events reach the person's apps, preferences and Spotlight read and write beyond the binder.
    /// The system log is closed too: what a command writes there would be binder text outside the binder.
    static let systemServices = ["com.apple.system.opendirectoryd.libinfo", "com.apple.system.notification_center"]
    package enum Refused: Error, Equatable { case unsupportedInstallation, managedPolicy, unsafeHome, invalidInput, routerNeedsOpenSession }

    /// The person's account router (decisions.md D61): a program of theirs, `aiq`, that keeps their Claude accounts
    /// and starts Claude Code on one that has quota. With a router Sprava holds no token and names no account: the
    /// launch is `<router> run claude --mode interactive -- <the CLI's arguments>`, the router picks the account
    /// and becomes the CLI, keeping the process's id, and the account's sign-in is the one Claude Code keeps in
    /// the Keychain for that account's configuration folder, which the router names to it.
    ///
    /// So the router and the CLI run as the person's own programs do: with their home (where the router keeps its
    /// registry and the CLI its sessions), their name (the Keychain entry is found by it: without `USER` the CLI
    /// answers "Not logged in", seen with CLI 2.1.336 and aiq 0.9.2 on 2026-12-04) and their path (where the router
    /// looks for the CLI). No sandbox goes around them: a profile that keeps a session inside its binder cannot
    /// read the router's registry or an account's folder, so a binder kept inside its folder is refused.
    package struct Router: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        package let program: URL
        package let home: String, user: String, path: String
        /// Start on another account than the one this folder was on: the turn before met that account's limit.
        package var next = false
        /// A launch already selected by aiq across providers, before the native transport was prepared.
        package let bindingArguments: [String]?
        package let selectedModel: String?
        package let selectedEffort: String?
        package static let routingKeys: Set<String> = ["AIQ_CONFIG", "AIQ_DATA_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME"]
        private let routingVariables: [String: String]
        package init(program: URL, home: String = NSHomeDirectory(), user: String = NSUserName(), path: String, next: Bool = false,
                     bindingArguments: [String]? = nil, selectedModel: String? = nil, selectedEffort: String? = nil,
                     routingVariables: [String: String] = [:]) {
            self.program = program; self.home = home; self.user = user; self.path = path; self.next = next; self.bindingArguments = bindingArguments
            self.selectedModel = selectedModel
            self.selectedEffort = selectedEffort
            self.routingVariables = routingVariables
        }
        /// The first words of every launch through the router. `interactive` is the router's word for a launch
        /// that keeps a folder on its account until that one runs low, which keeps a conversation's prompt cache;
        /// its other mode runs the CLI as a child and may start it again, which a turn fed through a pipe cannot be.
        var arguments: [String] { arguments(for: "claude") }
        /// The same for another of the router's providers (`codex`): the CLI the router starts differs, nothing else.
        func arguments(for provider: String) -> [String] {
            bindingArguments ?? (["run", provider, "--mode", "interactive"] + (next ? ["--next"] : []) + ["--"])
        }
        func useSelectedStore(in environment: inout [String: String]) {
            guard bindingArguments != nil else { return }
            for key in Self.routingKeys { environment[key] = routingVariables[key] }
            environment["PATH"] = path
            // This is a fresh, explicitly routed launch. A shell's aiq bypass or shim chain cannot select its account.
            environment["AIQ_BYPASS"] = nil
            environment["AIQ_CHAIN"] = nil
        }
        /// The longest name the CLI gives a folder's record. A longer one is cut there and ends with a dash and a few
        /// letters the CLI makes from the whole path (seen with CLI 2.1.336: 200, then a dash and six letters).
        static let recordNameLimit = 200
        /// The name of a folder's record: the folder's path with every UTF-16 unit but ASCII letters and digits
        /// turned into a dash, as the CLI does it. `whole` is false when the CLI cuts it: then `start` is how the
        /// record's name begins, up to and with the dash before the CLI's own letters.
        package static func recordName(of directory: URL) -> (start: String, whole: Bool) {
            let name = String(directory.path.utf16.map { unit -> Character in
                let scalar = Unicode.Scalar(unit).flatMap { $0.isASCII ? $0 : nil }
                return scalar.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" } ?? "-"
            })
            return name.count <= recordNameLimit ? (name, true) : (String(name.prefix(recordNameLimit)) + "-", false)
        }
        /// Where the CLI keeps the sessions it ran in a folder, when it has: in the person's Claude Code folder,
        /// under `recordName`. A binder's sessions are the person's to keep, as their terminal sessions there are.
        /// A session without tools runs in a folder of Sprava's own, and its record is Sprava's to remove with
        /// that folder. A name the CLI cut is found by its start, so two folders whose paths begin alike for 200
        /// characters are not told apart: the caller decides whether that start is its own.
        package func records(of directory: URL) -> [URL] {
            let projects = URL(fileURLWithPath: home).appendingPathComponent(".claude/projects"), name = Self.recordName(of: directory)
            let names = name.whole ? [name.start] : ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).filter {
                $0.hasPrefix(name.start) && $0.count <= name.start.count + 16 && !$0.dropFirst(name.start.count).contains("-")
            }
            return names.map { projects.appendingPathComponent($0) }.filter {
                var info = stat()
                return lstat($0.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        }
        /// The program's path only: a description can end up in an error or a log.
        package var description: String { "Router(\(program.lastPathComponent))" }
        package var debugDescription: String { description }
        var usable: Bool {
            program.isFileURL && !user.isEmpty && home.hasPrefix("/") && !path.isEmpty
                && [program.path, home, user, path].allSatisfy { !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }
        }
    }
    /// What stands for the program's signature in a launch through the router: the router finds the CLI itself.
    package static let routerHash = "router"
    /// What the person keeps for their own Claude Code sessions (plan section 8 row 10, decisions.md D57): the folders
    /// of skills, agents and commands in `~/.claude`, the plugins they installed and turned on, and their MCP
    /// servers. A session started in a binder's folder from a terminal has them, so an open session does too.
    /// The folders reach the CLI as one plugin of links in the session's home (`personPlugin`), named `my`, so a
    /// skill `letters` is `my:letters` there; each installed plugin is loaded from its own folder; the servers go
    /// into a configuration file written for the session (`personServers`). The session's own configuration
    /// folder stays Sprava's: the person's settings and hooks are not loaded, a plugin's hooks included.
    package struct Setup: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        static let parts = ["skills", "agents", "commands"]
        package let skills: URL?, agents: URL?, commands: URL?
        /// The folders of the plugins the person installed and turned on.
        package let plugins: [URL]
        /// The person's MCP servers by name, each as their configuration writes it. A server's settings can hold a
        /// key, so this is never described, logged or put on a command line.
        package let servers: JSONObject
        package init(skills: URL? = nil, agents: URL? = nil, commands: URL? = nil, plugins: [URL] = [], servers: JSONObject = JSONObject()) {
            self.skills = skills; self.agents = agents; self.commands = commands; self.plugins = plugins; self.servers = servers
        }
        func folder(_ part: String) -> URL? { part == "skills" ? skills : part == "agents" ? agents : commands }
        var linked: Bool { skills != nil || agents != nil || commands != nil }
        package var isEmpty: Bool { !linked && plugins.isEmpty && servers.entries.isEmpty }
        /// Counts, never a server's name or settings: a description can end up in an error or a log.
        package var description: String { "Setup(folders: \(Self.parts.filter { folder($0) != nil }.count), plugins: \(plugins.count), servers: \(servers.entries.count))" }
        package var debugDescription: String { description }
        package var customMirror: Mirror { Mirror(self, children: ["plugins": plugins.count, "servers": servers.entries.count]) }
        /// What `claude`, the person's Claude Code folder, holds of the three folders; nil when it holds none. A part
        /// is a folder, or a link to one, as a person who keeps theirs in another place has it.
        package static func found(in claude: URL) -> Setup? {
            func folder(_ name: String) -> URL? {
                let url = claude.appendingPathComponent(name, isDirectory: true)
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue,
                      !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return url
            }
            let setup = Setup(skills: folder("skills"), agents: folder("agents"), commands: folder("commands"))
            return setup.isEmpty ? nil : setup
        }
    }

    /// The names a person's MCP server may have: what `claude mcp add` accepts. The CLI names a server's tools
    /// `mcp__<name>__<tool>`, so a name with another character would not be the one its tools carry.
    static func serverName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 64 && name != ClaudeAppTools.server
            && name.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45 }
            && !name.contains("__")
    }
    static let maximumServers = 32

    /// The person's MCP servers as the session's CLI is given them, and their names. A server the CLI starts as a
    /// program inherits the CLI's environment, which is the session's and not the person's: its home is the
    /// session's folder and its traffic is sent to Sprava's proxy. So each such server is started by a shell line
    /// that takes the proxy names out and then becomes the server's program, whatever its name, and is given the
    /// environment the session's commands get (the person's home, path and exported variables), under whatever its
    /// own settings name. `${NAME}` and `${NAME:-default}` in a server's settings are filled in from that
    /// environment here, since the CLI would fill them from its own. `marked` is added last: the session's mark, by
    /// which a turn's end finds the server and what it started.
    static func personServers(_ servers: JSONObject, variables: [String: String], marked: [String: String] = [:]) -> (configuration: JSONValue, names: [String]) {
        func filled(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let text): return .string(filledIn(text, from: variables))
            case .array(let items): return .array(items.map(filled))
            case .object(let object): return .object(JSONObject(object.entries.map { ($0.key, filled($0.value)) }))
            default: return value
            }
        }
        var kept: [(String, JSONValue)] = [], names: [String] = []
        for (name, value) in servers.entries where names.count < maximumServers && serverName(name) && !names.contains(name) {
            guard case .object(let written) = filled(value) else { continue }
            var entries = written.entries
            if let command = written["command"]?.stringValue, !command.isEmpty {
                let arguments = written["args"]?.arrayValue ?? []
                var environment = variables
                for (key, value) in written["env"]?.objectValue?.entries ?? [] { if let value = value.stringValue { environment[key] = value } }
                environment.merge(marked) { _, mark in mark }
                entries.removeAll { ["command", "args", "env"].contains($0.key) }
                entries.append(("command", .str("/bin/sh")))
                entries.append(("args", .array([.str("-c"), .str("unset \(proxyNames.joined(separator: " ")); exec \"$@\""), .str("sprava-server"), .str(command)] + arguments)))
                entries.append(("env", .obj(environment.keys.sorted().map { ($0, .str(environment[$0]!)) })))
            }
            kept.append((name, .object(JSONObject(entries)))); names.append(name)
        }
        return (.obj([("mcpServers", .obj(kept))]), names)
    }
    /// What the session's CLI is told of Sprava's proxy; a session's commands and the person's servers connect
    /// directly, so these are taken out of what they inherit.
    static let proxyNames = ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy", "NODE_USE_ENV_PROXY", "NO_PROXY", "no_proxy"]

    /// `${NAME}` and `${NAME:-default}` filled in; a name that is not set and has no default stays as written.
    static func filledIn(_ text: String, from variables: [String: String]) -> String {
        guard text.contains("${") else { return text }
        return text.replacing(/\$\{([A-Za-z_][A-Za-z0-9_]*)(:-([^}]*))?\}/) { match in
            variables[String(match.1)] ?? match.3.map(String.init) ?? String(match.0)
        }
    }

    /// Makes the plugin of links an open session loads the person's setup through: `person/my` in the session's
    /// home, with the manifest the CLI asks for and one link for each part the person has. Written again for every
    /// turn, so a part added or removed since the last one is followed. Only a link is ever removed here.
    static func personPlugin(_ setup: Setup, home: URL, directory: StateDirectory) throws -> String {
        guard let person = try directory.directory("person", create: true), let plugin = try person.directory("my", create: true),
              let manifest = try plugin.directory(".claude-plugin", create: true) else { throw Refused.unsafeHome }
        try manifest.write(Data(#"{"name":"my","version":"1.0.0","description":"The person's own skills, agents and commands"}"#.utf8), to: "plugin.json")
        let root = home.appendingPathComponent("person/my")
        for part in Setup.parts {
            let link = root.appendingPathComponent(part).path, target = setup.folder(part)?.path
            var info = stat()
            if lstat(link, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFLNK else { throw Refused.unsafeHome }
                if let target, (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == target { continue }
                guard unlink(link) == 0 else { throw Refused.unsafeHome }
            } else if errno != ENOENT {
                throw Refused.unsafeHome
            }
            if let target, symlink(target, link) != 0 { throw Refused.unsafeHome }
        }
        return root.path
    }

    /// The models a launch may name, by the CLI's own aliases for the latest of each. A binder's conversation is Opus
    /// unless the person chose another (plan section 8 row 10: the model is a setting, as it is in a terminal
    /// session); reading one intake document in the clerk's place is Sonnet (decisions.md D40). A type, not a
    /// string, so nothing else reaches the command line.
    package enum Model: String, Sendable, CaseIterable { case fable, opus, sonnet, haiku }
    package struct Prepared: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        package let launch: ClaudeReadOnlyTurn.Launch
        package let programHash: String
        /// Whether the launch goes through the person's router, which picks the account and its sign-in.
        package var routed: Bool { launch.routed }
        package var description: String { "<private Claude launch>" }
        package var debugDescription: String { description }
    }

    /// Verify the vendor signature on every preparation. Connection setup checks the installed
    /// CLI's protocol instead of requiring a particular release or executable filename.
    /// With a `router` the credential is not used and the program is the router's to find: its signature is not
    /// asked for here, since what runs is the person's own choice of program, as in their terminal.
    package static func prepare(program: URL, support: URL, connectionID: UUID, sessionID: UUID, credential: String,
                                policy: String, reach: Reach? = nil, appTools: ClaudeAppTools? = nil, model: Model = .opus,
                                router: Router? = nil, onSpawn: @escaping @Sendable (pid_t) throws -> Void) throws -> Prepared {
        let program = program.resolvingSymlinksInPath()
        let hash = try router == nil ? installationHash(program) : routerHash
        try refuseManagedPolicy()
        let home = support.appendingPathComponent("brains/read-homes/\(connectionID.uuidString)/\(sessionID.uuidString)", isDirectory: true)
        let launch = try plan(program: program, home: home, sessionID: sessionID,
                              credential: credential, policy: policy, reach: reach, appTools: appTools, model: model, router: router, onSpawn: onSpawn)
        return Prepared(launch: launch, programHash: hash)
    }

    /// Also used by deterministic fixture tests. Production callers cannot bypass prepare's signature
    /// and managed-source checks: this plan builder is internal to Brains, not a package API.
    /// The CLI records its built-in plugin here during a turn (`plugins/store/cc-plugin-agents-md_builtin-<hex>.json`, 92 bytes
    /// in 2.1.316), so a session's next turn finds it. That record is not customization and is allowed. Anything else under
    /// `plugins`, a link or a larger file included, is refused as before.
    static func holdsOnlyTheCLIsOwnRecords(plugins: URL) -> Bool {
        var info = stat()
        guard lstat(plugins.path, &info) == 0 else { return errno == ENOENT }
        let manager = FileManager.default
        guard info.st_mode & S_IFMT == S_IFDIR, let top = try? manager.contentsOfDirectory(atPath: plugins.path), top.allSatisfy({ $0 == "store" }) else { return false }
        guard !top.isEmpty else { return true }
        let store = plugins.appendingPathComponent("store")
        guard lstat(store.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, let records = try? manager.contentsOfDirectory(atPath: store.path) else { return false }
        return records.allSatisfy { name in
            name.wholeMatch(of: /cc-plugin-[a-z0-9-]+_builtin-[0-9a-f]+\.json/) != nil
                && lstat(store.appendingPathComponent(name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size <= 1024
        }
    }

    static func plan(program: URL, home: URL, sessionID: UUID, credential: String, policy: String, reach: Reach? = nil, appTools: ClaudeAppTools? = nil,
                     model: Model = .opus, router: Router? = nil, onSpawn: @escaping @Sendable (pid_t) throws -> Void = { _ in }) throws -> ClaudeReadOnlyTurn.Launch {
        if let router {
            guard router.usable else { throw Refused.invalidInput }
            // Before anything is written: a binder kept inside its folder cannot be started through the router.
            if let reach, !reach.open { throw Refused.routerNeedsOpenSession }
        }
        // The real path, which is what the sandbox compares: resolvingSymlinksInPath would strip /private from /private/var.
        let reach = try reach.map { reach -> Reach in
            guard let real = realpath(reach.folder.path, nil) else { throw Refused.invalidInput }
            defer { free(real) }
            // Checked here, before anything is written: a set that is not usable starts no session.
            guard CommandVariables.usable(reach.variables) else { throw Refused.invalidInput }
            // A session kept inside its binder cannot read the person's folders, so it is given none of their setup.
            return Reach(folder: URL(fileURLWithPath: String(cString: real), isDirectory: true), proxyPort: reach.proxyPort, variables: reach.variables,
                         open: reach.open, setup: reach.open ? reach.setup : nil)
        }
        guard program.isFileURL, home.isFileURL, router != nil || !credential.isEmpty, credential.utf8.count <= 16_384,
              !credential.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              policy.utf8.count <= 1024 * 1024,
              [program.path, home.path, reach?.folder.path ?? ""].allSatisfy({ !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else {
            throw Refused.invalidInput
        }
        try AtomicFile.makePrivateFolder(home)
        let home = home.resolvingSymlinksInPath()
        guard let directory = try StateDirectory.open(home) else { throw Refused.unsafeHome }
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw Refused.unsafeHome
        }
        _ = try directory.directory("config", create: true)
        _ = try directory.directory("tmp", create: true)
        // Customization is never recovered from a native cache. Terminal sessions are not offered by this pilot.
        for name in ["CLAUDE.md", "AGENTS.md", ".claude", ".mcp.json", "settings.json", "settings.local.json", "plugins", "hooks", "agents", "skills"] {
            if lstat(home.appendingPathComponent(name).path, &info) == 0 || errno != ENOENT { throw Refused.unsafeHome }
        }
        // The two checks of the CLI's configuration folder are for a session that must load no customization. One
        // given the person's setup loads it on purpose and runs without the CLI's safe mode, where the CLI may keep
        // more records of its own there than the one it kept before. Refusing over such a record would end every later
        // turn of that session, and nothing found there is loaded anyway: restricted mode and the empty setting
        // sources leave out the settings, skills, agents and commands of that folder (seen with CLI 2.1.332).
        if reach?.setup == nil {
            for name in ["CLAUDE.md", "AGENTS.md", ".mcp.json", "settings.json", "settings.local.json", "hooks", "agents", "skills"] {
                if lstat(home.appendingPathComponent("config/" + name).path, &info) == 0 || errno != ENOENT { throw Refused.unsafeHome }
            }
            guard holdsOnlyTheCLIsOwnRecords(plugins: home.appendingPathComponent("config/plugins")) else { throw Refused.unsafeHome }
        }
        try directory.write(Data(policy.utf8), to: "app-policy.txt")
        // An open session is started as it is, with no sandbox around it (decisions.md D58), and so is every launch
        // through the router, a session without tools too.
        let unwrapped = reach?.open == true || router != nil
        if !unwrapped {
            try directory.write(Data((reach.map { walledSandbox(home: home, program: program, reach: $0, session: sessionID) } ?? sandbox(home: home, program: program)).utf8), to: "app-sandbox.sb")
        }
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "HOME": home.path, "CLAUDE_CONFIG_DIR": home.appendingPathComponent("config").path,
            "CLAUDE_CODE_TMPDIR": home.appendingPathComponent("tmp").path, "TMPDIR": home.appendingPathComponent("tmp").path,
            "CLAUDE_CODE_OAUTH_TOKEN": credential, "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_TELEMETRY": "1"
        ]
        if let router {
            // The person's home, name and path (see `Router`). The configuration folder is the router's to name,
            // and there is no token: the account's sign-in is in the Keychain.
            environment["HOME"] = router.home
            environment["USER"] = router.user
            environment["LOGNAME"] = router.user
            environment["PATH"] = router.path
            environment["CLAUDE_CONFIG_DIR"] = nil
            environment["CLAUDE_CODE_OAUTH_TOKEN"] = nil
        }
        // With the person's setup the session is offered the tool that runs a skill, and is started without the
        // CLI's safe mode, which would leave every skill, agent, command and plugin out. What that mode also turned
        // off stays off by its own switch below: settings files, hooks (a plugin's too), CLAUDE.md files, and every MCP
        // server but Sprava's and the person's own, which are named to the CLI one by one.
        let setup = reach?.setup
        let links = try setup.map { try personPlugin($0, home: home, directory: directory) }
        let plugins = setup.map { setup in
            (setup.linked ? [links!] : []) + setup.plugins.filter { url in
                url.isFileURL && !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            }.map(\.path)
        } ?? []
        // Written for every session with a folder, so a server the person has since removed, and whatever key its
        // settings held, does not stay in the session's home.
        // What marks the session's processes for `AgentContainment`: the CLI, its commands and the person's servers
        // are each started with it.
        let mark = sessionID.uuidString.lowercased()
        let person = personServers(setup?.servers ?? JSONObject(), variables: reach.map { CommandVariables.given($0.variables, open: $0.open) } ?? [:],
                                   marked: [AgentContainment.variable: mark])
        if reach != nil { try directory.write(Data(JSONWriter.compact(person.configuration).utf8), to: "person-servers.json") }
        // Disabling background tasks also removes run_in_background from Bash and Agent.
        // Leave native task control available during an open binder turn.
        let background = reach?.open == true ? backgroundTools : []
        if background.isEmpty { environment["CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"] = "1" }
        let offered = tools + background + (setup == nil ? [] : ["Skill"])
        let toolList = offered.joined(separator: ",")
        let appNames = appTools?.names ?? []
        let toolArguments = reach == nil
            ? (appNames.isEmpty ? ["--tools", "", "--disallowedTools", "*"] : ["--tools", "", "--allowedTools", appNames.joined(separator: ",")])
            : ["--tools", toolList, "--allowedTools", (allowedTools + background + (setup == nil ? [] : ["Skill"]) + appNames + person.names.map { "mcp__" + $0 }).joined(separator: ",")]
        let servers = appTools == nil ? "{\"mcpServers\":{}}" : JSONWriter.compact(.obj([("mcpServers", .obj([(ClaudeAppTools.server, .obj([("type", .str("sdk")), ("name", .str(ClaudeAppTools.server))]))]))]))
        if let reach {
            environment[AgentContainment.variable] = mark
            if router == nil { environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" }
            if reach.open {
                // The person's own path, so what they installed is found; the rest of their places reach commands
                // through the file below.
                if let path = reach.variables["PATH"] { environment["PATH"] = path }
            } else {
                // `git` and `python3` in /usr/bin ask which developer folder to use, and the person's choice may be one the sandbox does not reach.
                environment["DEVELOPER_DIR"] = "/Library/Developer/CommandLineTools"
            }
            let proxy = "http://127.0.0.1:\(reach.proxyPort)"
            // Every spelling clients read, and Node's switch to read them; a program that ignores them cannot connect at all.
            for name in ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"] { environment[name] = proxy }
            environment["NODE_USE_ENV_PROXY"] = "1"
            // The proxy passes only public hosts. An open session reaches a server on this Mac directly, as its
            // commands do: with the names above alone the CLI could not reach an MCP server the person runs here
            // (seen with CLI 2.1.332 and an invented server on loopback, 2026-11-29).
            if reach.open { for name in ["NO_PROXY", "no_proxy"] { environment[name] = "127.0.0.1,localhost,::1" } }
            // A command runs as long as it would in the person's terminal session (decisions.md D52): thirty minutes
            // unless Claude asks for more, and up to two hours when it does. The person stops a turn that should end.
            environment["BASH_DEFAULT_TIMEOUT_MS"] = String(commandSeconds.usual * 1000)
            environment["BASH_MAX_TIMEOUT_MS"] = String(commandSeconds.most * 1000)
            // The person's token stays with the agent process. A process's environment can be read by another of the same user
            // whatever the sandbox says, so with commands running it arrives by pipe and is in no environment; the CLI also
            // strips such names from what its commands inherit.
            environment["CLAUDE_CODE_OAUTH_TOKEN"] = nil
            if router == nil { environment["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] = String(ClaudeTurnProcess.secretDescriptor) }
            environment["CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"] = "1"
            // The person's environment for this binder's commands (`CommandVariables`). The scrub above takes a name
            // that looks like a key out of what commands inherit, so it is not put in this environment: the CLI runs
            // this file before each command instead (seen with 2.1.332 on 2026-11-27). The file is written every time,
            // so values the person has since removed do not stay in the session's home.
            // An open session's commands also get the person's home, path and ssh agent, and connect directly: the
            // proxy names are taken out for them, since the proxy passes only https to public hosts on port 443, and
            // a local server, another port or ssh would fail through it. Claude's own WebFetch keeps the proxy, so
            // the turn's line still says what it read.
            var script = CommandVariables.script(CommandVariables.given(reach.variables, open: reach.open))
            // The session's mark is written here too, so a command has it whatever the CLI passes on.
            if reach.open { script += "unset \(proxyNames.joined(separator: " "))\nexport \(AgentContainment.variable)='\(mark)'\n" }
            try directory.write(Data(script.utf8), to: "command-env.sh")
            if !script.isEmpty { environment["CLAUDE_ENV_FILE"] = home.appendingPathComponent("command-env.sh").path }
        }
        // `--restricted` confines the CLI's own Read, Write and Edit to its working folders: in a real turn (CLI
        // 2.1.332, 2026-11-29) each was refused on a path outside the binder, so a PDF in Downloads could be read
        // only through the shell, which shows no pages. An open session reads and writes where the person can
        // (plan section 8 row 3), so the whole disk is a working folder.
        let outside = reach?.open == true ? ["--add-dir", "/"] : []
        // Sprava's own files in the binder have one writer, so the op log stays whole. A session kept inside its
        // binder is held to that by its sandbox. An open one has none, so the CLI is told to refuse its own file
        // tools there, and its commands' redirections and the file commands it recognizes; a script can still write
        // them, and Sprava then takes the change as it takes any other program's (`TekaStore+Recovery`).
        let rules = reach.flatMap { $0.open ? ownFileRules(binder: $0.folder) : nil } ?? []
        let settings = JSONWriter.compact(.obj([("disableAllHooks", .bool(true))] + (rules.isEmpty ? [] : [("permissions", .obj([("deny", .array(rules.map { .str($0) }))]))])))
        router?.useSelectedStore(in: &environment)
        let args = (router.map(\.arguments) ?? (unwrapped ? [] : ["-f", home.appendingPathComponent("app-sandbox.sb").path, program.path]))
                    + (setup == nil ? ["--safe-mode"] : []) + [
                    "--restricted", "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--verbose", "--replay-user-messages"] + toolArguments + outside + plugins.flatMap { ["--plugin-dir", $0] } + [
                    "--permission-mode", "dontAsk", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", servers]
                    + (person.names.isEmpty ? [] : [home.appendingPathComponent("person-servers.json").path]) + [
                    "--settings", settings, "--model", router?.selectedModel ?? model.rawValue]
                    + (router?.selectedEffort.map { ["--effort", $0] } ?? [])
                    + (reach == nil ? ["--max-budget-usd", "2"] : []) + [
                    "--append-system-prompt-file", home.appendingPathComponent("app-policy.txt").path]
        return ClaudeReadOnlyTurn.Launch(executable: router?.program ?? (unwrapped ? program : URL(fileURLWithPath: "/usr/bin/sandbox-exec")), arguments: args,
                                        environment: environment, directory: reach?.folder ?? home, sessionID: sessionID,
                                        tools: Set((reach == nil ? [] : offered) + appNames), secret: reach == nil || router != nil ? nil : credential,
                                        appTools: appTools, routed: router != nil, onSpawn: onSpawn)
    }

    /// The walls of a session kept inside its binder (conversation.md 18.3), which is what every session had before D52
    /// and what a binder gets when its person asks for it. An open session has no profile at all (decisions.md D58).
    /// It reads and writes its binder and its own home, and nothing else of the person's: reads are closed except
    /// for those and the folders of system files, programs and libraries. `.sprava`, the catalog and the dashboard
    /// have one writer, Sprava, and the instruction files one, the person: the agent may only read them. It runs
    /// only what is in `programFolders`, which the rules below keep from the person's other apps, clipboard and
    /// Keychain, and no program or library from a writable folder can run or load. Its only way out is the proxy's
    /// port: name lookups, direct connections and listening on a port fail whatever a command tries, so nothing read
    /// can leave except to the model. A key file can be deleted without being read. Renaming one first would get
    /// past that name rule: it stops an accidental read, it is not a wall.
    static func walledSandbox(home: URL, program: URL, reach: Reach, session: UUID) -> String {
        func q(_ value: String) -> String { JSONWriter.compact(.str(value)) }
        let binder = reach.folder.path
        var escaped = ""
        for character in binder { if "\\^$.|?*+()[]{}".contains(character) { escaped.append("\\") }; escaped.append(character) }
        let keyFiles = "^" + escaped + "/(.*/)?(\\.env(\\..*)?|\\.netrc|id_rsa[^/]*|id_ecdsa[^/]*|id_ed25519[^/]*|age-identity[^/]*|[^/]*credentials[^/]*|[^/]*\\.keychain[^/]*|token[^/]*\\.json|[^/]*\\.(pem|key|p12|pfx|age))$"
        return """
        (version 1)
        (allow default)
        (deny file-read*)
        (allow file-read-metadata)
        (allow file-read* (literal "/") (subpath "/usr") (subpath "/bin") (subpath "/sbin") (subpath "/System") (subpath "/Library/Apple") (subpath "/Library/Developer/CommandLineTools") (subpath "/private/etc") (subpath "/private/var/db/timezone") (subpath "/dev/fd") (literal "/dev/null") (literal "/dev/zero") (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/tty") (literal "/dev/dtracehelper"))
        (allow file-read* (subpath "/opt/homebrew/bin") (subpath "/opt/homebrew/sbin") (subpath "/opt/homebrew/lib") (subpath "/opt/homebrew/opt") (subpath "/opt/homebrew/Cellar") (subpath "/opt/homebrew/share"))
        (deny file-read* (subpath "/usr/local/var") (subpath "/usr/local/etc") (subpath "/private/etc/ssh"))
        (allow file-read* (subpath \(q(home.path))) (subpath \(q(binder))) (literal \(q(program.path))))
        (deny file-read-data (regex \(q(keyFiles))))
        (deny file-write* (require-all (require-not (subpath \(q(home.path)))) (require-not (subpath \(q(binder)))) (require-not (subpath "/dev/fd")) (require-not (literal "/dev/null")) (require-not (literal "/dev/tty"))))
        (deny file-write* (subpath \(q(binder + "/.sprava"))) (literal \(q(binder + "/catalog.json"))) (literal \(q(binder + "/DASHBOARD.md"))) (literal \(q(binder + "/AGENTS.md"))) (literal \(q(binder + "/CLAUDE.md"))))
        (deny file-write-mode (literal \(q(binder))))
        (deny file-write-flags (literal \(q(binder))))
        (deny mach-lookup)
        (allow mach-lookup \(systemServices.map { "(global-name \(q($0)))" }.joined(separator: " ")))
        (deny appleevent-send)
        (deny job-creation)
        (deny file-map-executable (subpath \(q(binder))) (subpath \(q(home.path))))
        (deny process-exec*)
        (allow process-exec (literal \(q(program.path))) \(programFolders.map { "(subpath \(q($0)))" }.joined(separator: " ")))
        (deny signal)
        (allow signal (target same-sandbox))
        (deny network-outbound)
        (allow network-outbound (remote ip \(q("localhost:\(reach.proxyPort)"))))
        (deny network-bind)
        (deny network-inbound)
        (deny ipc-sysv*)
        \(AgentContainment.rule(session: session))
        """
    }

    static func sandbox(home: URL, program: URL) -> String {
        func q(_ value: String) -> String { JSONWriter.compact(.str(value)) }
        return """
        (version 1)
        (allow default)
        (deny file-read* (require-all (subpath "/Users") (require-not (subpath \(q(home.path)))) (require-not (literal \(q(program.path))))))
        (deny file-read* (subpath "/Volumes") (subpath "/Library/Keychains"))
        (deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc"))
        (deny file-write* (require-all (require-not (subpath \(q(home.path)))) (require-not (subpath "/dev/fd")) (require-not (literal "/dev/null"))))
        (deny process-exec (require-not (literal \(q(program.path)))))
        (deny process-fork)
        """
    }

    static func installationHash(_ program: URL, validatedSignature: (URL) throws -> Data = signedInstallationHash) throws -> String {
        let hash = try validatedSignature(program)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    package static func isNativeInstallation(_ program: URL) -> Bool {
        (try? signedInstallationHash(program)) != nil
    }

    private static func signedInstallationHash(_ program: URL) throws -> Data {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess else { throw Refused.unsupportedInstallation }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as NSDictionary?, values[kSecCodeInfoTeamIdentifier as String] as? String == "Q6L2SF6YDW",
              let hash = values[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty else { throw Refused.unsupportedInstallation }
        return hash
    }

    private static func refuseManagedPolicy() throws {
        // Presence only, never contents of a managed/profile/credential file. Unknown access fails closed.
        let paths = ["/Library/Application Support/ClaudeCode/managed-settings.json",
                     "/Library/Application Support/ClaudeCode/managed-settings.d",
                     "/Library/Application Support/ClaudeCode/managed-mcp.json",
                     "/Library/Managed Preferences/com.anthropic.claudecode.plist",
                     "/Library/Managed Preferences/\(NSUserName())/com.anthropic.claudecode.plist",
                     "/Library/Preferences/com.anthropic.claudecode.plist"]
        for path in paths {
            var info = stat()
            if lstat(path, &info) == 0 || errno != ENOENT { throw Refused.managedPolicy }
        }
    }
}
