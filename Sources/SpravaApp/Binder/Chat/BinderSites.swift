import Foundation
import Services
import SpravaKit
import SwiftUI

/// A reply waiting on the person: may Claude, or a command it ran, reach a site this binder has not allowed
/// (conversation.md 18.3.1). The host is shown whole, never cut short.
struct SiteQuestionView: View {
    let question: ChatSiteQuestion
    let entry: BinderChat.Entry
    @ObservedObject var chat: BinderChat

    static func words(_ question: ChatSiteQuestion) -> (title: String, detail: String) {
        question.byCommand
            ? ("A command Claude ran wants to reach \(question.host).", "It could send this binder's files there.")
            : ("Claude wants to read \(question.host).", "Allowing it here lets Claude read it; a command it runs will ask again.")
    }

    var body: some View {
        let words = Self.words(question)
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: words.title).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: words.detail).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Allow once") { answer(.once) }
                Button("Always for this binder") { answer(.always) }
                Button("Deny") { answer(.deny) }
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func answer(_ answer: ChatSiteAnswer) { Task { await chat.answer(question, answer, in: entry) } }
}

/// A site a finished turn was refused with no answer from the person, under its reply: one tap allows it for the binder,
/// so the next message can use it (conversation.md 18.3.1, "Allowing afterwards"). The host is shown whole.
struct RefusedSiteView: View {
    let site: ChatRefusedSite
    @ObservedObject var chat: BinderChat

    static func words(_ site: ChatRefusedSite) -> (title: String, detail: String) {
        site.byCommand
            ? ("A command Claude ran was refused \(site.host).", "Allowing it lets Claude and its commands use it; a command could send this binder's files there.")
            : ("Claude was refused \(site.host).", "Allowing it lets Claude read it in this binder; a command it runs will still ask.")
    }

    var body: some View {
        let words = Self.words(site)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: words.title).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: words.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Allow for this binder") { Task { await chat.allow(site) } }.controlSize(.small)
        }
    }
}

/// The sites a connected binder's Claude may reach without asking, in its settings, each with Remove. Read through the
/// runtime, which keeps them.
@MainActor
final class BinderSites: ObservableObject {
    struct Site: Equatable, Identifiable {
        let host: String
        let commands: Bool
        var id: String { host }
    }
    @Published private(set) var sites: [Site] = []
    /// Whether this binder asks before a new site. Off is how a binder starts: every site is reached (decisions.md D52).
    @Published private(set) var asks = false
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    private let client: RuntimeClient

    init(client: RuntimeClient) { self.client = client }

    nonisolated static func sites(_ value: JSONObject) -> [Site] {
        (value["sites"]?.arrayValue ?? []).prefix(200).compactMap { row in
            guard let host = row["host"]?.stringValue, (1...253).contains(host.utf8.count) else { return nil }
            return Site(host: host, commands: row["commands"] == .bool(true))
        }
    }

    /// Whether the binder asks before a new site. Anything but a plain yes is no: a binder is open (decisions.md D52).
    nonisolated static func asks(_ value: JSONObject) -> Bool { value["asks"] == .bool(true) }

    func load(_ folder: URL) async { await run(folder, "chat_sites", []) }
    func setAsks(_ asks: Bool, in folder: URL) async { await run(folder, "chat_sites_ask", [("asks", .bool(asks))]) }
    func remove(_ site: Site, in folder: URL) async { await run(folder, "chat_site_remove", [("host", .str(site.host))]) }

    /// Adds the site the person typed or pasted, ahead of any question. True when it is on the list now.
    @discardableResult
    func add(_ typed: String, commands: Bool, in folder: URL) async -> Bool {
        guard typed.utf8.count <= 4_096 else { message = Self.notASite; return false }
        await run(folder, "chat_site_add", [("host", .str(typed)), ("commands", .bool(commands))])
        return added
    }
    private var added = false
    nonisolated static let notASite = "That names no site Sprava can list. Give one site's name or its https address, such as docs.example.com. An IP address, a local name or a pattern is not taken."
    nonisolated static let listFull = "This binder's list is full. Remove a site first."
    nonisolated static func addProblem(_ value: JSONObject) -> String? {
        guard value["added"] == .bool(false) else { return nil }
        return value["refused"] == .str("full") ? listFull : notASite
    }

    private func run(_ folder: URL, _ command: String, _ fields: [(String, JSONValue)]) async {
        busy = true; defer { busy = false }
        added = false
        do {
            let value = try await client.command(command, binder: folder, fields, timeout: 30)
            sites = Self.sites(value)
            asks = Self.asks(value)
            message = Self.addProblem(value)
            added = value["added"] == .bool(true)
        } catch {
            message = "Sprava could not read this binder's sites. Try again, or open Health."
        }
    }
}

struct BinderSitesList: View {
    @StateObject private var model: BinderSites
    @State private var typed = ""
    @State private var commandsToo = false
    let folder: URL

    init(client: RuntimeClient, folder: URL) {
        _model = StateObject(wrappedValue: BinderSites(client: client))
        self.folder = folder
    }

    private func add() {
        let name = typed, commands = commandsToo
        Task {
            let added = await model.add(name, commands: commands, in: folder)
            (typed, commandsToo) = Self.afterAdd(typed: typed, commandsToo: commandsToo, sent: (name, commands), added: added)
        }
    }

    /// What the field and the box hold once an add has answered. They empty only after a site was added and only if
    /// they still hold what was sent: what the person typed or ticked meanwhile, for the next site, stays.
    nonisolated static func afterAdd(typed: String, commandsToo: Bool, sent: (name: String, commands: Bool), added: Bool) -> (String, Bool) {
        guard added, typed == sent.name else { return (typed, commandsToo) }
        return ("", commandsToo == sent.commands ? false : commandsToo)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sites Claude may reach").font(.callout.weight(.medium))
            Toggle("Ask before a new site", isOn: Binding(get: { model.asks }, set: { asks in Task { await model.setAsks(asks, in: folder) } }))
                .toggleStyle(.checkbox).disabled(model.busy)
            if !model.asks {
                Text(Self.openWords).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                list
            }
            if let message = model.message {
                Text(verbatim: message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: folder) { await model.load(folder) }
    }

    nonisolated static let openWords = "Claude and the commands it runs reach any site in this binder without asking. Each reply says which sites it reached."

    /// The binder's list, used only while it asks: what is on it is reached without a question.
    @ViewBuilder private var list: some View {
        Group {
            if model.sites.isEmpty {
                Text("None yet. Claude asks the first time it needs a site, or add one here ahead of time.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.sites) { site in
                HStack(spacing: 8) {
                    Text(verbatim: site.host).textSelection(.enabled)
                    Text(site.commands ? "Claude and its commands" : "Claude reads").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove") { Task { await model.remove(site, in: folder) } }.controlSize(.small).disabled(model.busy)
                }
            }
            HStack(spacing: 8) {
                TextField("Add a site, such as docs.example.com", text: $typed)
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled().onSubmit(add)
                Toggle("Its commands too", isOn: $commandsToo).toggleStyle(.checkbox)
                    .help("A command Claude runs could send this binder's files to the site.")
                Button("Add", action: add).controlSize(.small)
                    .disabled(model.busy || typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
