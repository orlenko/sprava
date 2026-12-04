import Foundation
import SpravaKit
import Testing
@testable import SpravaApp

/// Settings › Remote against a stand-in runtime. Invented names only.
@MainActor @Suite struct RemoteSettingsTests {
    private func status(enabled: Bool, listening: Bool, authority: String = "", login: String = "", port: Int = 4780,
                        devices: [JSONValue] = [], problem: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [("ok", .bool(true)), ("enabled", .bool(enabled)), ("listening", .bool(listening)),
                                             ("authority", .str(authority)), ("login", .str(login)), ("port", .int(port)),
                                             ("devices", .array(devices))]
        if let problem { fields.append(("problem", .str(problem))) }
        return JSONWriter.compact(.obj(fields))
    }
    private func model(_ runtime: StandInRuntime, tailscale: Data? = nil) -> RemoteSettings {
        RemoteSettings(client: runtime.client, tailscale: { tailscale }, command: { "/Applications/Invented.app/Contents/MacOS/Tailscale" })
    }

    @Test func turningItOnSendsTheNamesAsTypedAndShowsWhatTheRuntimeSaved() async {
        let runtime = StandInRuntime()
        runtime.answers["remote_status"] = { [self] _ in status(enabled: false, listening: false) }
        runtime.answers["remote_configure"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "person@invented.example", port: 4781)
        }
        let remote = model(runtime)
        #expect(remote.stateLine == "Checking…")
        await remote.load()
        #expect(remote.enabled == false && !remote.complete && remote.port == "4780")
        remote.authority = " Mac.Invented.Example "; remote.login = "person@invented.example"; remote.port = "4781"
        #expect(remote.complete && remote.edited)
        await remote.turnOn()
        let sent = runtime.sent[1]
        #expect(sent["command"] == .str("remote_configure") && sent["enabled"] == .bool(true))
        #expect(sent["authority"] == .str("Mac.Invented.Example") && sent["login"] == .str("person@invented.example") && sent["port"] == .int(4781))
        #expect(remote.enabled == true && remote.listening && !remote.edited && remote.message == nil)
        #expect(remote.authority == "mac.invented.example" && remote.address == "https://mac.invented.example")
        // The command's full path: the Tailscale app puts none on the shell's path.
        #expect(remote.serveCommand == "/Applications/Invented.app/Contents/MacOS/Tailscale serve --bg 4781")
        #expect(remote.stateLine == "On. Sprava listens on this Mac only, on port 4781.")
    }

    @Test func aRefusalIsShownAndTheFieldsKeptAndAReloadLeavesAnEditAlone() async {
        let runtime = StandInRuntime()
        runtime.answers["remote_status"] = { [self] _ in status(enabled: false, listening: false, authority: "mac.invented.example") }
        runtime.answers["remote_configure"] = { _ in #"{"ok":false,"error":"Enter this Mac's Tailscale name and your Tailscale login first."}"# }
        let remote = model(runtime)
        await remote.load()
        remote.authority = "mac.invented.example"; remote.login = "not a login"
        await remote.turnOn()
        #expect(remote.message == "Enter this Mac's Tailscale name and your Tailscale login first.")
        #expect(remote.enabled == false && remote.login == "not a login")
        await remote.load()
        #expect(remote.login == "not a login" && remote.message == nil)

        // On, with a port another program holds: the runtime's line is shown, and no device can be signed in.
        runtime.answers["remote_status"] = { [self] _ in
            status(enabled: true, listening: false, authority: "mac.invented.example", login: "person@invented.example", problem: "The port is taken.")
        }
        let taken = model(runtime)
        await taken.load()
        #expect(taken.stateLine == "On, but not listening." && taken.problem == "The port is taken.")
    }

    /// An answer that arrives after the person typed on leaves what they typed: it was neither sent nor saved.
    @Test func whatIsTypedWhileTheRuntimeAnswersIsKept() async {
        let runtime = StandInRuntime()
        var remote: RemoteSettings!
        runtime.answers["remote_status"] = { [self] _ in
            remote.login = "typed-early@invented.example"
            return status(enabled: false, listening: false, authority: "mac.invented.example", login: "saved@invented.example")
        }
        runtime.answers["remote_configure"] = { [self] _ in
            remote.login = "typed-later@invented.example"
            return status(enabled: true, listening: true, authority: "mac.invented.example", login: "typed-early@invented.example")
        }
        runtime.answers["remote_remove_device"] = { [self] _ in
            remote.authority = "other.invented.example"
            return status(enabled: true, listening: true, authority: "mac.invented.example", login: "typed-early@invented.example")
        }
        remote = model(runtime)
        // Before the first answer.
        await remote.load()
        #expect(remote.login == "typed-early@invented.example" && remote.authority == "mac.invented.example" && remote.enabled == false && remote.edited)
        // While Save or Turn On is answered: what was sent is saved, what was typed since stays and shows as an edit.
        await remote.turnOn()
        #expect(runtime.sent.last?["login"] == .str("typed-early@invented.example"))
        #expect(remote.login == "typed-later@invented.example" && remote.enabled == true && remote.edited)
        // While a device is removed.
        remote.login = "typed-early@invented.example"
        #expect(!remote.edited)
        await remote.remove(.init(id: "d1", name: "Invented phone", lastUsed: nil))
        #expect(remote.authority == "other.invented.example" && remote.edited)
    }

    /// Each field is filled on its own: one typed in keeps its words, the others take what the runtime saved.
    @Test func aFieldTypedInBeforeTheRuntimeAnsweredIsTheOnlyOneKept() async {
        let runtime = StandInRuntime()
        runtime.running = false
        let remote = model(runtime)
        await remote.load()
        #expect(remote.enabled == nil && remote.message != nil)
        remote.login = "typed@invented.example"
        runtime.running = true
        runtime.answers["remote_status"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "saved@invented.example", port: 4781)
        }
        await remote.load()
        #expect(remote.authority == "mac.invented.example" && remote.port == "4781" && remote.login == "typed@invented.example")
        // Turning it off sends no field and leaves the typed one.
        runtime.answers["remote_configure"] = { [self] _ in
            status(enabled: false, listening: false, authority: "mac.invented.example", login: "saved@invented.example", port: 4781)
        }
        await remote.turnOff()
        #expect(runtime.sent.last?["login"] == nil && remote.login == "typed@invented.example" && remote.enabled == false)
        // Saved, it is what the runtime holds, and a later answer follows the runtime again.
        runtime.answers["remote_configure"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "typed@invented.example", port: 4781)
        }
        await remote.turnOn()
        #expect(!remote.edited)
        runtime.answers["remote_status"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "changed-elsewhere@invented.example", port: 4781)
        }
        await remote.load()
        #expect(remote.login == "changed-elsewhere@invented.example")
    }

    @Test func theNamesComeFromTailscaleWhenItAnswers() async {
        let runtime = StandInRuntime()
        // An id longer than a number that survives arithmetic: it is read as written.
        let json = #"{"Self":{"DNSName":"Mac.Invented-Tailnet.ts.net.","UserID":98765432109876543210},"User":{"17":{"LoginName":"other@invented.example"},"98765432109876543210":{"LoginName":"Person@Invented.Example"}}}"#
        let remote = model(runtime, tailscale: Data(json.utf8))
        await remote.fillFromTailscale()
        #expect(remote.authority == "mac.invented-tailnet.ts.net" && remote.login == "person@invented.example" && remote.message == nil)
        #expect(runtime.sent.isEmpty)

        let silent = model(runtime)
        silent.authority = "typed.invented.example"
        await silent.fillFromTailscale()
        #expect(silent.authority == "typed.invented.example" && silent.message?.hasPrefix("Tailscale did not answer") == true)
        #expect(RemoteSettings.names(inStatus: Data(#"{"Self":{"DNSName":"","UserID":1},"User":{}}"#.utf8)) == nil)
        #expect(RemoteSettings.names(inStatus: Data("not json".utf8)) == nil)
    }

    @Test func aDeviceIsSignedInWithALinkShownOnceAndRemovedAfterAsking() async {
        let runtime = StandInRuntime()
        let device = JSONValue.obj([("id", .str("d1")), ("name", .str("Invented phone")), ("added", .str("2026-10-07T12:00:00Z")),
                                    ("last_used", .str("2026-10-07T12:05:00Z"))])
        var listed: [JSONValue] = []
        runtime.answers["remote_status"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "person@invented.example", devices: listed)
        }
        runtime.answers["remote_new_key"] = { _ in #"{"ok":true,"link":"https://mac.invented.example/#key=invented","code":"INVEN-TED23","expires":"2026-10-07T12:10:00Z"}"# }
        runtime.answers["remote_remove_device"] = { [self] _ in
            status(enabled: true, listening: true, authority: "mac.invented.example", login: "person@invented.example")
        }
        let remote = model(runtime)
        await remote.load()
        #expect(remote.devices.isEmpty && remote.link == nil)
        remote.deviceName = " Invented phone "
        await remote.newLink()
        #expect(runtime.sent.last?["name"] == .str("Invented phone"))
        #expect(remote.link == "https://mac.invented.example/#key=invented" && remote.code == "INVEN-TED23")

        listed = [device]
        await remote.closeLink()
        #expect(remote.link == nil && remote.code == nil && remote.deviceName.isEmpty)
        #expect(remote.devices.map(\.name) == ["Invented phone"] && remote.devices[0].lastUsed != nil)

        await remote.remove(remote.devices[0])
        #expect(runtime.sent.last?["command"] == .str("remote_remove_device") && runtime.sent.last?["id"] == .str("d1"))
        #expect(remote.devices.isEmpty)

        // Turned off, the link's panel goes with it.
        runtime.answers["remote_configure"] = { [self] _ in status(enabled: false, listening: false, authority: "mac.invented.example", login: "person@invented.example") }
        await remote.newLink()
        await remote.turnOff()
        #expect(remote.link == nil && remote.enabled == false)
    }
}
