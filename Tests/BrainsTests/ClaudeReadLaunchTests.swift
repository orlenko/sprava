import Foundation
import SpravaKit
import Testing
@testable import Brains

@Suite struct ClaudeReadLaunchTests {
    func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-claude-launch-\(UUID().uuidString)")
        try AtomicFile.makePrivateFolder(root)
        return root.appendingPathComponent("private-home", isDirectory: true)
    }

    @Test func thePlanHasOnlyExplicitPrivateEnvironmentAndNoShellOrFileTools() throws {
        let folder = try home()
        let plan = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude/2.1.304"), home: folder,
                                            sessionID: UUID(), credential: "invented-private-credential", policy: "Canonical fixture policy only.")
        #expect(plan.executable.path == "/usr/bin/sandbox-exec")
        #expect(plan.arguments.contains("--safe-mode") && plan.arguments.contains("--restricted"))
        #expect(plan.arguments.contains("dontAsk") && plan.arguments.contains("{\"mcpServers\":{}}"))
        #expect(!plan.arguments.contains("invented-private-credential"))
        #expect(plan.environment["CLAUDE_CODE_OAUTH_TOKEN"] == "invented-private-credential")
        #expect(plan.environment["HOME"] == folder.resolvingSymlinksInPath().path)
        #expect(plan.environment["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1")
        #expect(plan.environment["ANTHROPIC_BASE_URL"] == nil && plan.environment["ANTHROPIC_API_KEY"] == nil)
        #expect(!String(reflecting: plan).contains("invented-private-credential"))
    }

    /// Through the person's router (decisions.md D61) the launch is the router's command line and then the CLI's
    /// own arguments; it runs as the person's programs do, with their home, name and path, and holds no token.
    @Test func aLaunchThroughTheRouterIsTheRoutersCommandWithThePersonsHomeAndNoToken() throws {
        let folder = try home()
        let router = ClaudeReadLaunch.Router(program: URL(fileURLWithPath: "/opt/invented/bin/aiq"), home: "/Users/invented", user: "invented",
                                             path: "/opt/invented/bin:/usr/bin:/bin")
        let session = UUID()
        let plan = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: folder, sessionID: session,
                                            credential: "", policy: "Canonical fixture policy only.", router: router)
        #expect(plan.executable.path == "/opt/invented/bin/aiq" && plan.routed && plan.secret == nil)
        #expect(Array(plan.arguments.prefix(5)) == ["run", "claude", "--mode", "interactive", "--"])
        // No sandbox goes around the router, and the CLI's program is the router's to find.
        #expect(!plan.arguments.contains("-f") && !plan.arguments.contains("/opt/invented/claude"))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("app-sandbox.sb").path))
        // A session without tools still has none, and runs in its own folder, by which the CLI names its record.
        #expect(plan.arguments.contains("--safe-mode") && plan.arguments.contains("--restricted"))
        #expect(plan.directory.path == folder.resolvingSymlinksInPath().path)
        #expect(ClaudeReadLaunch.Router.recordName(of: URL(fileURLWithPath: "/invented/read-homes/1F/a b.c_d")) == ("-invented-read-homes-1F-a-b-c-d", true))
        // A long path's name is cut by the CLI, which ends it with letters of its own: only its start is known.
        let long = ClaudeReadLaunch.Router.recordName(of: URL(fileURLWithPath: "/invented/" + String(repeating: "a", count: 250)))
        #expect(long.start == "-invented-" + String(repeating: "a", count: 190) + "-" && !long.whole)
        // Records are found in the person's Claude Code folder: a whole name exactly, a cut one by its start.
        let person = try home()
        try AtomicFile.makePrivateFolder(person)
        let found = ClaudeReadLaunch.Router(program: router.program, home: person.path, user: "invented", path: "/usr/bin")
        let projects = person.appendingPathComponent(".claude/projects")
        let short = URL(fileURLWithPath: "/invented/short"), cut = URL(fileURLWithPath: "/invented/" + String(repeating: "b", count: 250))
        #expect(found.records(of: short).isEmpty && found.records(of: cut).isEmpty)
        for name in ["-invented-short", "-invented-shorter", "-invented-" + String(repeating: "b", count: 190) + "-rtyjdu",
                     "-invented-" + String(repeating: "b", count: 190) + "-more-dashes", "-invented-" + String(repeating: "b", count: 190)] {
            try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        #expect(found.records(of: short).map(\.lastPathComponent) == ["-invented-short"])
        #expect(found.records(of: cut).map(\.lastPathComponent) == ["-invented-" + String(repeating: "b", count: 190) + "-rtyjdu"])
        #expect(plan.arguments.contains("--disallowedTools") && !plan.arguments.contains("--add-dir"))
        let environment = plan.environment
        #expect(environment["HOME"] == "/Users/invented" && environment["USER"] == "invented" && environment["LOGNAME"] == "invented")
        #expect(environment["PATH"] == "/opt/invented/bin:/usr/bin:/bin")
        #expect(environment["CLAUDE_CONFIG_DIR"] == nil && environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil
                && environment["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] == nil)
        #expect(environment["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1" && environment["TMPDIR"] == folder.resolvingSymlinksInPath().appendingPathComponent("tmp").path)

        // A binder's session: the binder is its folder, the whole disk is in reach, its sessions are kept, and
        // the token's pipe is not named.
        let binder = try home()
        try AtomicFile.makePrivateFolder(binder)
        let reach = ClaudeReadLaunch.Reach(folder: binder, proxyPort: 4000, variables: ["PATH": "/opt/person/bin:/usr/bin"])
        let open = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: try home(), sessionID: session,
                                            credential: "", policy: "Canonical fixture policy only.", reach: reach, router: router)
        #expect(open.executable.path == "/opt/invented/bin/aiq" && open.secret == nil && open.directory.resolvingSymlinksInPath().path == binder.resolvingSymlinksInPath().path)
        #expect(Array(open.arguments.prefix(5)) == router.arguments && open.arguments.contains("--add-dir"))
        // After an account's limit the next turn asks the router for another account.
        var other = router; other.next = true
        let moved = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: try home(), sessionID: session,
                                             credential: "", policy: "Canonical fixture policy only.", reach: reach, router: other)
        #expect(Array(moved.arguments.prefix(6)) == ["run", "claude", "--mode", "interactive", "--next", "--"])
        #expect(open.environment["HOME"] == "/Users/invented" && open.environment["USER"] == "invented" && open.environment["PATH"] == "/opt/person/bin:/usr/bin")
        #expect(open.environment["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] == nil && open.environment["CLAUDE_CONFIG_DIR"] == nil)
        #expect(open.environment[AgentContainment.variable] == session.uuidString.lowercased())

        // A binder kept inside its folder cannot be started through the router, and nothing is written for it.
        let walledHome = try home()
        let walled = ClaudeReadLaunch.Reach(folder: binder, proxyPort: 4000, open: false)
        #expect(throws: ClaudeReadLaunch.Refused.routerNeedsOpenSession) {
            try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: walledHome, sessionID: session,
                                      credential: "", policy: "x", reach: walled, router: router)
        }
        #expect(!FileManager.default.fileExists(atPath: walledHome.path))
        // A router that names no person, or a path with a control character, starts nothing.
        for broken in [ClaudeReadLaunch.Router(program: router.program, home: "/Users/invented", user: "", path: "/usr/bin"),
                       ClaudeReadLaunch.Router(program: router.program, home: "/Users/invented", user: "invented", path: "/usr/bin\u{1}")] {
            #expect(throws: ClaudeReadLaunch.Refused.invalidInput) {
                try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: try home(), sessionID: session, credential: "", policy: "x", router: broken)
            }
        }
        // Without a router a launch still needs its token.
        #expect(throws: ClaudeReadLaunch.Refused.invalidInput) {
            try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/claude"), home: try home(), sessionID: session, credential: "", policy: "x")
        }
        #expect(!String(reflecting: router).contains("/Users/invented"))
    }

    /// A launch names Opus unless it asks for Sonnet, and nothing else can reach `--model` (decisions.md D40).
    @Test func theModelIsOpusUnlessSonnetIsAskedFor() throws {
        func model(_ chosen: ClaudeReadLaunch.Model?) throws -> [String] {
            let folder = try home()
            let plan = try chosen.map {
                try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/2.1.316"), home: folder, sessionID: UUID(),
                                          credential: "invented", policy: "Canonical", model: $0)
            } ?? ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/2.1.316"), home: folder, sessionID: UUID(),
                                       credential: "invented", policy: "Canonical")
            let at = try #require(plan.arguments.firstIndex(of: "--model"))
            #expect(plan.arguments.filter { $0 == "--model" }.count == 1)
            return [plan.arguments[at + 1]]
        }
        #expect(try model(nil) == ["opus"])
        #expect(try model(.opus) == ["opus"])
        #expect(try model(.sonnet) == ["sonnet"])
        // The person's choice for a binder's conversation: each of the CLI's aliases, and nothing but them.
        #expect(try model(.fable) == ["fable"] && model(.haiku) == ["haiku"])
        #expect(ClaudeReadLaunch.Model.allCases.map(\.rawValue) == ["fable", "opus", "sonnet", "haiku"])
        #expect(ClaudeReadLaunch.Model(rawValue: "claude-invented") == nil)
        #expect(ClaudeReadLaunch.Model(rawValue: "opus --dangerously-skip-permissions") == nil)
    }

    @Test func cachedCustomizationIsRefusedRatherThanLoaded() throws {
        let folder = try home()
        try AtomicFile.makePrivateFolder(folder)
        try Data("Untrusted cached instructions".utf8).write(to: folder.appendingPathComponent("CLAUDE.md"))
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) {
            try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/2.1.304"), home: folder,
                                     sessionID: UUID(), credential: "invented", policy: "Canonical")
        }
    }

    /// The CLI records its built-in plugin during a turn. Refusing that made every turn after a session's first fail at once,
    /// and the retry start a fresh session.
    @Test func aSessionContinuesPastTheCLIsOwnPluginRecord() throws {
        let folder = try home()
        try AtomicFile.makePrivateFolder(folder)
        let store = folder.appendingPathComponent("config/plugins/store")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        func launch() throws {
            _ = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/opt/invented/2.1.316"), home: folder,
                                          sessionID: UUID(), credential: "invented", policy: "Canonical")
        }
        let record = store.appendingPathComponent("cc-plugin-agents-md_builtin-b049b47b3618.json")
        try Data(#"{"invented":"record"}"#.utf8).write(to: record)
        try launch()
        // A larger file under that name is not the CLI's record.
        try Data(repeating: 0x20, count: 2048).write(to: record)
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) { try launch() }
        try FileManager.default.removeItem(at: record)
        // Neither is a link under that name, another plugin's file, or anything beside the store.
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) { try launch() }
        try FileManager.default.removeItem(at: record)
        let other = store.appendingPathComponent("evil-plugin.json")
        try Data("{}".utf8).write(to: other)
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) { try launch() }
        try FileManager.default.removeItem(at: other)
        let beside = folder.appendingPathComponent("config/plugins/installed")
        try FileManager.default.createDirectory(at: beside, withIntermediateDirectories: true)
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) { try launch() }
        try FileManager.default.removeItem(at: beside)
        try launch()
        // A plugins file, or a link, in place of the folder.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("config/plugins"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("config/plugins"), withDestinationURL: store)
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) { try launch() }
    }

    @Test func anUnsignedProgramCannotBecomeAProductionLaunch() throws {
        #expect(throws: ClaudeReadLaunch.Refused.unsupportedInstallation) {
            try ClaudeReadLaunch.prepare(program: URL(fileURLWithPath: "/does-not-exist/2.1.304"), support: home(), connectionID: UUID(),
                                        sessionID: UUID(), credential: "invented", policy: "Canonical", onSpawn: { _ in })
        }
    }

    @Test(arguments: ["/opt/invented/bin/claude", "/opt/invented/versions/9.8.765"])
    func aVerifiedInstallationDoesNotRequireAParticularVersionOrFilename(_ path: String) throws {
        let program = URL(fileURLWithPath: path)
        let hash = try ClaudeReadLaunch.installationHash(program, validatedSignature: { candidate in
            #expect(candidate == program)
            return Data([0x01, 0xab])
        })
        #expect(hash == "01ab")
    }

    @Test func anotherVendorsSignedExecutableIsStillRefused() throws {
        #expect(throws: ClaudeReadLaunch.Refused.unsupportedInstallation) {
            try ClaudeReadLaunch.prepare(program: URL(fileURLWithPath: "/usr/bin/true"), support: home(), connectionID: UUID(),
                                        sessionID: UUID(), credential: "invented", policy: "Canonical", onSpawn: { _ in })
        }
    }

    @Test func sandboxKeepsItsOwnFilesButRefusesOtherUserDataAndChildCommands() throws {
        let folder = try home()
        let locator = Process(), located = Pipe()
        locator.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        locator.arguments = ["--find", "python3"]; locator.standardOutput = located
        try locator.run()
        let raw = located.fileHandleForReading.readDataToEndOfFile()
        locator.waitUntilExit()
        try #require(locator.terminationStatus == 0)
        let wrapper = URL(fileURLWithPath: String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath()
        // Xcode's python3 launcher spawns the framework interpreter. The profile permits only the
        // actual executable, as production's versioned native Claude binary requires, not that shim.
        let resolve = Process(), resolved = Pipe()
        resolve.executableURL = wrapper
        resolve.arguments = ["-I", "-S", "-c", "import ctypes,os; b=ctypes.create_string_buffer(4096); n=ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidpath(os.getpid(),b,len(b)); print(b.value.decode() if n>0 else '')"]
        resolve.standardOutput = resolved
        try resolve.run()
        let actual = resolved.fileHandleForReading.readDataToEndOfFile()
        resolve.waitUntilExit()
        try #require(resolve.terminationStatus == 0)
        let python = URL(fileURLWithPath: String(decoding: actual, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        let plan = try ClaudeReadLaunch.plan(program: python, home: folder, sessionID: UUID(), credential: "invented", policy: "Canonical")
        let own = plan.directory.appendingPathComponent("own.txt")
        try Data("inside".utf8).write(to: own)
        // An invented file in the public workspace, never a live binder or an authentication file.
        let outside = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".scope-canary-\(UUID().uuidString)")
        try Data("outside invented canary".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        func q(_ path: String) -> String { JSONWriter.compact(.str(path)) }
        let script = """
        import json, subprocess
        own = open(\(q(own.path))).read() == 'inside'
        try:
            open(\(q(outside.path))).read()
            outside_blocked = False
        except PermissionError:
            outside_blocked = True
        try:
            subprocess.run(['/bin/sh', '-c', 'exit 0'], check=True)
            commands_blocked = False
        except PermissionError:
            commands_blocked = True
        print(json.dumps([own, outside_blocked, commands_blocked]))
        """
        let task = Process(), output = Pipe(), errors = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        task.arguments = ["-f", plan.directory.appendingPathComponent("app-sandbox.sb").path, python.path, "-I", "-S", "-c", script]
        task.environment = ["HOME": plan.directory.path, "PATH": "/usr/bin:/bin"]
        task.currentDirectoryURL = plan.directory; task.standardOutput = output; task.standardError = errors
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        #expect(task.terminationStatus == 0, "Fixture sandbox failed; diagnostics are structural test setup only: \(String(decoding: diagnostic, as: UTF8.self))")
        #expect(try JSONDecoder().decode([Bool].self, from: data) == [true, true, true])
    }
}
