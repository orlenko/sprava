import Darwin
import Foundation

/// Each action has its own process group. Serialize killing and reaping so a recycled pid is never signalled.
/// Run on a utility queue, never the runtime state queue or the binder command queue.
final class ScriptRunner: @unchecked Sendable {
    static let shared = ScriptRunner()
    /// What a run that did its work is recorded as; every other answer of `run` is a failure.
    static let succeeded = "Succeeded"
    private let lock = NSLock()
    private var stopping = false
    private var children = Set<pid_t>()
    private let environment: @Sendable () -> [String: String]
    private let timeout: Duration

    init(timeout: Duration = .seconds(3600), environment: @escaping @Sendable () -> [String: String] = {
        PersonEnvironment.shared.forCommands()
    }) {
        self.timeout = timeout
        self.environment = environment
    }

    func stop() {
        lock.withLock {
            stopping = true
            for pid in children { kill(-pid, SIGKILL) }
        }
    }

    func run(_ settings: ScriptAction.Settings, in folder: URL, validate: () -> String?) -> String {
        var env = environment()
        env["PWD"] = folder.path
        if env["PATH"] == nil { env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" }
        if let failure = validate() { return failure }
        let path = "./" + settings.script
        let interpreters = ["py": "python3", "sh": "sh", "zsh": "zsh", "bash": "bash", "rb": "ruby",
                            "js": "node", "mjs": "node", "pl": "perl", "swift": "swift", "applescript": "osascript",
                            "lua": "lua", "php": "php", "r": "Rscript"]
        let tool = interpreters[(settings.script as NSString).pathExtension.lowercased()]
        let argv = (tool.map { [$0] } ?? []) + [path] + settings.arguments
        let sink = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard sink >= 0 else { return "Could not start the script." }
        defer { close(sink) }
        guard let pid = PersonEnvironment.start("/usr/bin/env", arguments: argv, environment: env,
                                                directory: folder.path, output: sink) else {
            return "Could not start the script."
        }
        let deadline = ContinuousClock.now + timeout
        let registered = lock.withLock {
            if stopping { return false }
            children.insert(pid)
            return true
        }
        guard registered else { PersonEnvironment.end(pid); return "Stopped with Sprava." }
        while true {
            let result: String? = lock.withLock {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == 0 || (waited < 0 && errno == EINTR) { return nil }
                children.remove(pid)
                guard waited == pid else { return "Could not check how the script finished." }
                if status & 0x7f != 0 { return "Stopped by a signal." }
                let code = (status >> 8) & 0xff
                return code == 0 ? Self.succeeded : "Failed (exit \(code))"
            }
            if let result { return result }
            if ContinuousClock.now >= deadline {
                _ = lock.withLock { children.remove(pid) }
                PersonEnvironment.end(pid)
                return "Stopped after reaching the time limit."
            }
            usleep(100_000)
        }
    }
}

extension ScriptActions {
    public static func stopAll() { ScriptRunner.shared.stop() }
}
