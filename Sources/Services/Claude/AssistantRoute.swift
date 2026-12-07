import Brains
import Darwin
import Foundation
import SpravaKit

/// The account and model aiq selected for a turn. No sign-in material is read by Sprava.
struct AssistantRoute: Sendable, Equatable {
    enum Provider: String, Sendable, CaseIterable {
        case claude, codex, agy

        var sessionHash: String {
            switch self {
            case .claude: ClaudeReadLaunch.routerHash
            case .codex: CodexNativeConversation.hash
            case .agy: ClaudeReadLaunch.routerHash + "-agy"
            }
        }

        var needsFiles: Bool { self != .claude }
    }

    let provider: Provider
    let account: String
    let model: String
    let effort: String?
    let launchArguments: [String]
    var routingVariables: [String: String] = [:]
    var path: String?

    enum Failure: Error {
        case noQuota, needsLogin, noAccounts, noProvider, unavailable, updateRouter
    }

    static func select(program: URL, folder: URL, providers: [Provider], excluding: Set<String>,
                       environment: @escaping @Sendable () -> [String: String] = { PersonEnvironment.shared.forCommands() }) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            try select(program: program, folder: folder, providers: providers, excluding: excluding, variables: environment())
        }.value
    }

    private static func select(program: URL, folder: URL, providers: [Provider], excluding: Set<String>,
                               variables: [String: String]) throws -> Self {
        let process = Process(), output = Pipe(), exited = DispatchSemaphore(value: 0)
        process.executableURL = program
        process.currentDirectoryURL = folder
        process.arguments = ["route", "--supported", providers.map(\.rawValue).joined(separator: ",")]
            + excluding.sorted().flatMap { ["--exclude", $0] }
        var variables = variables.filter { $0.key == "PATH" || ClaudeReadLaunch.Router.routingKeys.contains($0.key) }
        for key in ClaudeReadLaunch.Router.routingKeys {
            if let path = variables[key], !path.hasPrefix("/") {
                variables[key] = folder.appendingPathComponent(path).standardizedFileURL.path
            }
        }
        variables["HOME"] = NSHomeDirectory()
        variables["USER"] = NSUserName()
        variables["LOGNAME"] = NSUserName()
        if variables["PATH"]?.isEmpty != false { variables["PATH"] = ClaudeAccountRouter.fallbackPath() }
        process.environment = variables
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw Failure.unavailable }
        try? output.fileHandleForWriting.close()
        guard exited.wait(timeout: .now() + 12) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw Failure.unavailable
        }
        let descriptor = output.fileHandleForReading.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 8192 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            guard count > 0 else { throw Failure.unavailable }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count < 8192 else { throw Failure.unavailable }
        if process.terminationStatus == 2 { throw Failure.updateRouter }
        var route = try decode(data, status: process.terminationStatus, providers: providers, excluding: excluding)
        route.routingVariables = variables.filter { ClaudeReadLaunch.Router.routingKeys.contains($0.key) }
        route.path = variables["PATH"]
        return route
    }

    static func decode(_ data: Data, status: Int32, providers: [Provider], excluding: Set<String>) throws -> Self {
        guard let parsed = try? JSONParser.parse(data), parsed.safety.isSafe,
              let response = parsed.value.objectValue, response["version"] == .int(1) else { throw Failure.unavailable }
        if status != 0 {
            switch response["error"]?.stringValue {
            case "login-unavailable": throw Failure.needsLogin
            case "pool-exhausted", "at-worker-cap": throw Failure.noQuota
            case "no-accounts": throw Failure.noAccounts
            case "no-provider", "no-binary": throw Failure.noProvider
            default: throw Failure.unavailable
            }
        }
        guard response["error"] == nil,
              let raw = response["provider"]?.stringValue, let provider = Provider(rawValue: raw), providers.contains(provider),
              let account = response["account"]?.stringValue, account.hasPrefix(raw + "/"), !excluding.contains(account),
              validAccount(String(account.dropFirst(raw.count + 1))),
              let model = response["model"]?.stringValue, valid(model) else { throw Failure.unavailable }
        let effort = response["effort"]?.stringValue, scope = response["scope"]?.stringValue
        guard response["effort"] == nil || effort.map(valid) == true,
              response["scope"] == nil || scope.map(valid) == true else { throw Failure.unavailable }
        let launch = ["run", raw, "--mode", "interactive", "--account", account, "--model-scope", scope ?? "none", "--"]
        return Self(provider: provider, account: account, model: model, effort: effort, launchArguments: launch)
    }

    private static func valid(_ word: String) -> Bool {
        !word.isEmpty && !word.hasPrefix("-") && word.utf8.count <= 256 && word.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    private static func validAccount(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.hasPrefix("-") && name.utf8.count <= 1024
            && !name.contains("/") && !name.contains(" ")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
