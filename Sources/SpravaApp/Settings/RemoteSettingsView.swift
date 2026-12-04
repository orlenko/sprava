import SwiftUI

/// Settings › Remote. On and off, the names, the command for Tailscale, and devices; the model does the work
/// (RemoteSettings).
struct RemoteSettingsView: View {
    @ObservedObject var model: RemoteSettings

    private static let used: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                access
                if model.enabled == true {
                    Divider()
                    publishing
                    Divider()
                    if let link = model.link { linkPanel(link) } else { devices }
                }
                if let message = model.message {
                    Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.load() }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote access").font(.headline)
            Text("A web page for your own devices, over Tailscale: your binders, their to-dos and cards, and the conversation with each binder's Claude. It works while this Mac is on.")
                .fixedSize(horizontal: false, vertical: true)
            Text(model.stateLine).foregroundStyle(.secondary)
            if let problem = model.problem {
                Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                TextField("This Mac's Tailscale name", text: $model.authority, prompt: Text("mac.example-tailnet.ts.net"))
                TextField("Your Tailscale login", text: $model.login, prompt: Text("you@example.org"))
                TextField("Port on this Mac", text: $model.port)
            }
            // Closed while a change is on its way to the runtime, so nothing is typed that it would not carry.
            .disabled(model.busy)
            HStack {
                Button("Fill In from Tailscale") { Task { await model.fillFromTailscale() } }.disabled(model.busy)
                if model.enabled == true {
                    Button("Save") { Task { await model.turnOn() } }.disabled(model.busy || !model.edited || !model.complete)
                    Button("Turn Off") { Task { await model.turnOff() } }.disabled(model.busy)
                } else {
                    Button("Turn On") { Task { await model.turnOn() } }
                        .keyboardShortcut(.defaultAction).disabled(model.busy || model.enabled == nil || !model.complete)
                }
            }
            Text("Only a device signed in to Tailscale with this login, and signed in below, is let in. Tailscale's certificates make this Mac's name public; nothing behind the name is.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var publishing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Publish it in your tailnet").font(.headline)
            Text("Run this once in Terminal. Tailscale then serves the page at \(model.address), to your tailnet only.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(model.serveCommand).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.serveCommand, forType: .string)
                }
            }
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Devices").font(.headline)
            if model.devices.isEmpty {
                Text("No device is signed in yet.").foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                HStack {
                    Text(device.name)
                    Spacer()
                    Text(device.lastUsed.map { "Last used \(Self.used.string(from: $0))" } ?? "Not used yet")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Remove…") { model.confirmingRemoval = device }.disabled(model.busy)
                }
            }
            HStack {
                TextField("Name for a new device", text: $model.deviceName, prompt: Text("My phone"))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 240)
                Button("Sign In a Device…") { Task { await model.newLink() } }.disabled(model.busy || !model.listening)
            }
        }
        .alert("Remove “\(model.confirmingRemoval?.name ?? "")”?", isPresented: Binding(
            get: { model.confirmingRemoval != nil }, set: { if !$0 { model.confirmingRemoval = nil } })) {
            Button("Remove", role: .destructive) {
                if let device = model.confirmingRemoval { Task { await model.remove(device) } }
                model.confirmingRemoval = nil
            }
            Button("Cancel", role: .cancel) { model.confirmingRemoval = nil }
        } message: {
            Text("Its sign-in stops at once. To use it again, sign it in again here.")
        }
    }

    private func linkPanel(_ link: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in a device").font(.headline)
            Text("Scan this code with the device's camera and open the link, with Tailscale on there. It works once, within ten minutes.")
                .fixedSize(horizontal: false, vertical: true)
            if let image = PhoneSettings.qrCode(link) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                    .accessibilityLabel("Sign-in code")
            }
            if let code = model.code {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No camera on that device? Open \(model.address) there and type this code:")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(code).font(.system(.title2, design: .monospaced).weight(.semibold)).textSelection(.enabled)
                }
            }
            HStack {
                Button("Copy Link") { _ = ProtectedClipboard.copy(link) }
                    .help("For another computer of yours. The copy clears itself after a minute.")
                Button("Done") { Task { await model.closeLink() } }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
