import Foundation
import SpravaKit
import SwiftUI

/// Settings › Remote (docs/remote.md sections 2 and 3): turn the remote page on and off, name this Mac and the
/// person's login in their tailnet, show the command that publishes the page there, and sign devices in and out.
/// Every change goes to the runtime, which owns the listener and its files. A device's link (a secret, good once
/// and for ten minutes) lives only in this open page and is never logged.
@MainActor
final class RemoteSettings: ObservableObject, RuntimePage {
    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let lastUsed: Date?
    }

    @Published var authority = ""
    @Published var login = ""
    @Published var port = String(RemoteSettings.defaultPort)
    @Published var deviceName = ""
    /// Nil until the runtime answered once.
    @Published private(set) var enabled: Bool?
    @Published private(set) var listening = false
    /// The runtime's line for why it is on and does not listen.
    @Published private(set) var problem: String?
    @Published private(set) var devices: [Device] = []
    /// The link for a new device, while the person shows it to that device.
    @Published private(set) var link: String?
    @Published private(set) var busy = false
    @Published var message: String? { didSet { readFoundNoRuntime = false } }
    /// The device the person asked to remove, awaiting their confirmation.
    @Published var confirmingRemoval: Device?
    var readFoundNoRuntime = false
    /// What the runtime has saved, to tell whether the fields were edited since.
    private(set) var saved: (authority: String, login: String, port: String) = ("", "", String(RemoteSettings.defaultPort))
    let client: RuntimeClient
    private let tailscale: @Sendable () async -> Data?
    /// The Tailscale command as Terminal can run it here: its full path, since the app from the App Store or the
    /// site puts no `tailscale` on the shell's path.
    private let command: String

    static let defaultPort = 4780

    init(client: RuntimeClient = RuntimeClient(), tailscale: @escaping @Sendable () async -> Data? = RemoteSettings.tailscaleStatus,
         command: String = RemoteSettings.tailscalePath() ?? "tailscale") {
        self.client = client; self.tailscale = tailscale; self.command = command
        client.clearsNotRunning(self)
    }

    var stateLine: String {
        switch enabled {
        case nil: "Checking…"
        case false?: "Off. Nothing listens."
        case true?: listening ? "On. Sprava listens on this Mac only, on port \(saved.port)." : "On, but not listening."
        }
    }

    var edited: Bool { Self.trimmed(authority) != saved.authority || Self.trimmed(login) != saved.login || Self.trimmed(port) != saved.port }
    var complete: Bool { !Self.trimmed(authority).isEmpty && !Self.trimmed(login).isEmpty && Int(Self.trimmed(port)) != nil }
    /// The command the person runs once, which publishes the port inside their tailnet with HTTPS.
    var serveCommand: String { "\(command) serve --bg \(saved.port)" }
    var address: String { "https://\(saved.authority)" }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func read(_ reply: JSONObject, fields: Bool) {
        enabled = reply["enabled"] == .bool(true)
        listening = reply["listening"] == .bool(true)
        problem = reply["problem"]?.stringValue
        let port = reply["port"]?.numberValue?.safeInteger.map { String($0) } ?? String(Self.defaultPort)
        saved = (reply["authority"]?.stringValue ?? "", reply["login"]?.stringValue ?? "", port)
        if fields { (authority, login, self.port) = saved }
        devices = (reply["devices"]?.arrayValue ?? []).compactMap { d in
            guard let id = d["id"]?.stringValue, let name = d["name"]?.stringValue else { return nil }
            return Device(id: id, name: name.isEmpty ? "A device" : name, lastUsed: ISOTime.date(d["last_used"]?.stringValue))
        }
    }

    func load() async {
        do {
            // Fields the person is editing are left alone by a reload.
            read(try await client.global("remote_status", timeout: 5), fields: enabled == nil || !edited)
            message = nil
        } catch { readFailed(PhoneSettings.plain(error, "Remote access could not be read. Try again in a moment."), error) }
    }

    /// Turns remote access on with the names in the fields, or saves the fields while it is on.
    func turnOn() async { await configure([("enabled", .bool(true))] + fieldValues()) }
    func turnOff() async { link = nil; await configure([("enabled", .bool(false))]) }

    private func fieldValues() -> [(String, JSONValue)] {
        var fields: [(String, JSONValue)] = [("authority", .str(Self.trimmed(authority))), ("login", .str(Self.trimmed(login)))]
        if let number = Int(Self.trimmed(port)) { fields.append(("port", .int(number))) }
        return fields
    }

    private func configure(_ fields: [(String, JSONValue)]) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            read(try await client.global("remote_configure", fields, timeout: 15), fields: true)
            message = nil
        } catch { message = PhoneSettings.plain(error, "Remote access could not be changed. Try again in a moment.") }
    }

    /// Fills the two names in from this Mac's Tailscale, when it is installed and signed in. Nothing is saved.
    func fillFromTailscale() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        guard let names = await tailscale().flatMap(Self.names(inStatus:)) else {
            message = "Tailscale did not answer on this Mac. Enter the names by hand: the Mac's name is in Tailscale's menu, under This Device."
            return
        }
        (authority, login) = names
        message = nil
    }

    /// This Mac's name and the person's login, from the output of `tailscale status --json`.
    nonisolated static func names(inStatus data: Data) -> (authority: String, login: String)? {
        guard let parsed = try? JSONParser.parse(data), case .object(let status) = parsed.value,
              var name = status["Self"]?["DNSName"]?.stringValue, !name.isEmpty,
              let user = status["Self"]?["UserID"]?.numberValue?.safeInteger,
              let login = status["User"]?[String(user)]?["LoginName"]?.stringValue, !login.isEmpty else { return nil }
        while name.hasSuffix(".") { name.removeLast() }
        return (name.lowercased(), login.lowercased())
    }

    /// The Tailscale command's places on a Mac: the app from the App Store or the site, then Homebrew's.
    nonisolated static let tailscalePaths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]

    nonisolated static func tailscalePath() -> String? {
        tailscalePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// What `tailscale status --json` prints, or nil when the command is not there, fails, or takes over ten seconds.
    nonisolated static func tailscaleStatus() async -> Data? {
        guard let path = tailscalePath() else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["status", "--json"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continuation.resume(returning: nil); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if process.isRunning { process.terminate() } }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus == 0 ? data : nil)
            }
        }
    }

    /// Makes the one-time link for a new device and shows it.
    func newLink() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        let name = Self.trimmed(deviceName)
        do {
            let reply = try await client.global("remote_new_key", [("name", .str(name.isEmpty ? "A device" : name))], timeout: 15)
            link = reply["link"]?.stringValue
            message = link == nil ? "The link could not be made. Try again in a moment." : nil
        } catch { message = PhoneSettings.plain(error, "The link could not be made. Try again in a moment.") }
    }

    /// Closes the link's panel; the device that used it is listed by the reload.
    func closeLink() async {
        link = nil
        deviceName = ""
        await load()
    }

    /// Removes a device after the person confirmed: its sign-in stops at once.
    func remove(_ device: Device) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            read(try await client.global("remote_remove_device", [("id", .str(device.id))], timeout: 15), fields: !edited)
            message = nil
        } catch { message = PhoneSettings.plain(error, "The device could not be removed. Try again in a moment.") }
    }
}
