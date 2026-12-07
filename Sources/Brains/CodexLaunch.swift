import Foundation
import SpravaKit

/// One Codex turn in a binder, started through the person's account router (decisions.md D62):
/// `<router> run codex --mode interactive [--next] -- exec [resume <thread>] --json … -`, with the person's line
/// on its standard input. The router picks the account, as it does for Claude (D61), and becomes the CLI.
///
/// A Codex session is an open session and nothing less (decisions.md D52, D58): it runs in the binder's folder
/// with no sandbox and no question, as the person's `codex --yolo` in that folder does, with their own Codex
/// setup. Codex has no way to run with no tools at all, so there is no session without tools here.
package enum CodexLaunch {
    package enum Refused: Error, Equatable { case invalidInput }

    /// The most of Sprava's instructions a launch carries: they go in an argument, which has a limit of its own.
    static let maximumPolicyBytes = 128 * 1024
    /// The program that joins the CLI to Sprava's tools: it copies its input to a socket and the socket to its output.
    static let relay = "/usr/bin/nc"

    /// A thread's id as the CLI prints it, a UUID. Anything else is not passed on as an argument.
    package static func isThread(_ id: String) -> Bool { id.utf8.count == 36 && UUID(uuidString: id) != nil }

    /// A string as a TOML basic string, which is how the CLI reads the value of `-c key=value`.
    static func toml(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += String(format: "\\u%04X", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// `thread` continues that thread; nil starts one. `policy` is Sprava's instructions for the session, given
    /// as the CLI's developer instructions beside its own. They go in an argument, which other accounts on the Mac
    /// can read while the CLI runs: the caller gives Sprava's own fixed words here and nothing of the person's or
    /// of a document. What the person wrote for their Codex sessions the CLI reads itself, from its own files. `socket` is where Sprava's tools answer (`AgentToolSocket`).
    /// `variables` is what the person's shell exports, as a binder's commands get it (decisions.md D50).
    static func plan(router: ClaudeReadLaunch.Router, sessionID: UUID, thread: String?, policy: String, folder: URL, variables: [String: String] = [:],
                     model: String? = nil, appTools: ClaudeAppTools? = nil, socket: String? = nil,
                     onSpawn: @escaping @Sendable (pid_t) throws -> Void = { _ in }) throws -> ClaudeReadOnlyTurn.Launch {
        let model = router.selectedModel ?? model
        guard router.usable, folder.isFileURL, policy.utf8.count <= maximumPolicyBytes, !policy.contains("\0"),
              thread.map(isThread) ?? true, (appTools == nil) == (socket == nil),
              model.map({ !$0.isEmpty && $0.utf8.count <= 64 && $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-._".unicodeScalars.contains($0) } }) ?? true,
              socket.map({ $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count < 104 }) ?? true else { throw Refused.invalidInput }
        var arguments = router.arguments(for: "codex") + ["exec"] + (thread.map { ["resume", $0] } ?? [])
        // No sandbox and no question (see above); a folder that is no repository is a binder like any other; the
        // menu the CLI shows near a limit has nobody to answer it.
        arguments += ["--json", "--skip-git-repo-check", "--dangerously-bypass-approvals-and-sandbox", "-c", "notice.hide_rate_limit_model_nudge=true"]
        if let model { arguments += ["-m", model] }
        if let effort = router.selectedEffort { arguments += ["-c", "model_reasoning_effort=" + toml(effort)] }
        if !policy.isEmpty { arguments += ["-c", "developer_instructions=" + toml(policy)] }
        if let socket {
            arguments += ["-c", "mcp_servers.\(ClaudeAppTools.server).command=" + toml(relay),
                          "-c", "mcp_servers.\(ClaudeAppTools.server).args=[\"-U\"," + toml(socket) + "]"]
        }
        // The person's line is read from standard input, so no line is ever taken for an option.
        arguments.append("-")
        // What the person's shell exports, then the person's home, name and path over it, and the session's mark,
        // by which what the turn's commands leave running is found (`AgentContainment`).
        var environment = variables.filter { !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }
        environment["HOME"] = router.home
        environment["USER"] = router.user
        environment["LOGNAME"] = router.user
        environment["PATH"] = variables["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? router.path
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        // The router names the account's folder itself.
        environment["CODEX_HOME"] = nil
        router.useSelectedStore(in: &environment)
        environment[AgentContainment.variable] = sessionID.uuidString.lowercased()
        let names = ["shell"] + (appTools?.names ?? [])
        return ClaudeReadOnlyTurn.Launch(executable: router.program, arguments: arguments, environment: environment, directory: folder,
                                        sessionID: sessionID, tools: Set(names), secret: nil, appTools: appTools, routed: true, onSpawn: onSpawn)
    }
}
