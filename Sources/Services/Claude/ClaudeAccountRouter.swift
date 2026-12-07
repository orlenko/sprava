import Brains
import Darwin
import Foundation

/// What a Claude launch signs in with: one of Sprava's own tokens (decisions.md D34), or the person's account
/// router, which picks the account and its sign-in itself (decisions.md D61).
enum ClaudeLaunchCredential: Sendable, Equatable {
    case token(String)
    /// `next` asks the router for another account than the one the folder was on: that one met its limit.
    case router(next: Bool)
    case automatic(AssistantRoute)

    var token: String? { if case .token(let value) = self { value } else { nil } }
}

/// The person's account router as the runtime uses it (decisions.md D61): where it is, the launch's `Router` value,
/// and the one thing Sprava asks of it besides starting Claude, to read its accounts' quota now.
enum ClaudeAccountRouter {
    /// The key of the accounts store's setting that holds the router's path; absent, Sprava uses its own tokens.
    static let setting = "router"
    /// The name a routed launch goes by where a token's name would stand. It is never shown as an account's name,
    /// and no account can be called so: a name has no brackets (`ClaudeAccountName`).
    static let name = "(router)"
    /// How many times one turn is started when the account it lands on is at its limit.
    static let attempts = 3
    /// Where commands are looked for when the person's shell could not be asked.
    static func fallbackPath(home: String = NSHomeDirectory()) -> String {
        "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    }

    /// The router on this Mac, when it is where it is usually installed or on the person's path; nil when none is.
    static func located(home: String = NSHomeDirectory(), path: String? = nil) -> URL? {
        let folders = ["\(home)/.local/bin"] + (path ?? fallbackPath(home: home)).split(separator: ":").map(String.init)
        return folders.lazy.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).appendingPathComponent("aiq") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The launch's router: the person's home and name, and the path their shell exports, so the router finds the
    /// CLI where their terminal does.
    static func launch(program: URL, next: Bool, variables: [String: String], route: AssistantRoute? = nil) -> ClaudeReadLaunch.Router {
        .init(program: program, path: route?.path ?? variables["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackPath(), next: next,
              bindingArguments: route?.launchArguments, selectedModel: route?.model, selectedEffort: route?.effort,
              routingVariables: route?.routingVariables ?? [:])
    }

    /// Asks the router to read its accounts' quota now (`<router> account poll`), so the account that just met its
    /// limit is known to it before the turn starts again. It waits at most `seconds`, reads nothing the router
    /// prints and reports nothing: without it the next start still asks for another account.
    static func poll(_ program: URL, seconds: Double = 20) {
        let process = Process()
        process.executableURL = program
        process.arguments = ["account", "poll"]
        var environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(), "PATH": fallbackPath()]
        if let language = ProcessInfo.processInfo.environment["LANG"] { environment["LANG"] = language }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
