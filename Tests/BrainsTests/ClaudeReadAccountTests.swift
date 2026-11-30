import Foundation
import SpravaKit
import Testing
@testable import Brains

@Suite struct ClaudeReadAccountTests {
    typealias Fixture = ClaudeBinderToolsTests.Fixture
    @Test func onlyTheExplicitSubscriptionInTheExpectedPrivateHomePasses() throws {
        let expected = "/invented/sprava/private/config"
        func bytes(_ method: String = "oauth_token", provider: String = "firstParty", directory: String = "/invented/sprava/private/config", loggedIn: Bool = true) -> Data {
            Data(JSONWriter.compact(.obj([("loggedIn", .bool(loggedIn)), ("authMethod", .str(method)), ("apiProvider", .str(provider)),
                                         ("configDirectory", .str(directory)), ("email", .str("invented@example.com"))])).utf8)
        }
        try ClaudeReadAccount.validate(bytes(), expectedConfig: expected)
        for data in [bytes("third_party"), bytes("api_key"), bytes("claude.ai"), bytes(provider: "thirdParty"),
                     bytes(directory: "/invented/personal/config"), bytes(loggedIn: false), Data("not JSON".utf8)] {
            #expect(throws: ClaudeReadAccount.Refused.self) { try ClaudeReadAccount.validate(data, expectedConfig: expected) }
        }
    }

    /// The check is the installed program's own `auth status`, started as the session is: through the sandbox
    /// wrapper with the session's profile where the session has one, and as the program itself for an open session
    /// (decisions.md D58). Build 1522 took an open session's own first arguments for a wrapper's, so the check
    /// failed and every turn in a binder was refused.
    @Test func theCheckIsStartedAsItsSessionIs() throws {
        let f = try Fixture(open: true); defer { f.clean() }
        let program = URL(fileURLWithPath: "/opt/invented/2.1.332"), session = UUID()
        let command = ["--safe-mode", "--restricted", "--setting-sources", "", "--settings", "{\"disableAllHooks\":true}", "auth", "status"]
        func checked(_ name: String, reach: ClaudeReadLaunch.Reach?) throws -> (launch: ClaudeReadOnlyTurn.Launch, status: ClaudeReadOnlyTurn.Launch) {
            let launch = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent(name), sessionID: session, credential: "invented", policy: "p", reach: reach)
            return (launch, try #require(ClaudeReadAccount.status(launch)))
        }
        let open = try checked("open", reach: .init(folder: f.binder, proxyPort: 4242))
        #expect(open.status.executable == program && open.status.arguments == command)
        let setup = ClaudeReadLaunch.Setup(servers: JSONObject([(key: "notes", value: .obj([("command", .str("invented"))]))]))
        let person = try checked("person", reach: .init(folder: f.binder, proxyPort: 4242, setup: setup))
        #expect(person.status.executable == program && person.status.arguments == command)
        let walled: ClaudeReadLaunch.Reach? = .init(folder: f.binder, proxyPort: 4242, open: false)
        for (name, reach) in [("walled", walled), ("free", nil)] {
            let wrapped = try checked(name, reach: reach)
            let profile = wrapped.launch.arguments[1]
            let expected: [String] = ["-f", profile, program.path] + command
            #expect(wrapped.status.executable.path == "/usr/bin/sandbox-exec")
            #expect(wrapped.status.arguments == expected)
            #expect(profile.hasSuffix("/app-sandbox.sb"))
        }
        // The same environment, folder and token as the session.
        #expect(open.status.environment == open.launch.environment)
        #expect(open.status.directory == open.launch.directory && open.status.secret == open.launch.secret)
        // A wrapped launch of another shape is refused rather than guessed at.
        let odd = ClaudeReadOnlyTurn.Launch(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"), arguments: ["-p", "(version 1)"], environment: [:],
                                            directory: f.binder, sessionID: session, secret: nil)
        #expect(ClaudeReadAccount.status(odd) == nil)
        #expect(throws: ClaudeReadAccount.Refused.self) { try ClaudeReadAccount.check(odd) }
    }
}
