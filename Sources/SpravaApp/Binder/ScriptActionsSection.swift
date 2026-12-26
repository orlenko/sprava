import AppKit
import Services
import SpravaKit
import SwiftUI

struct ScriptActionsSection: View {
    let folder: URL
    let client: RuntimeClient
    @State private var showing = false

    var body: some View {
        Section("Scripts and Imports") {
            Button("Manage Actions…") { showing = true }
                .sheet(isPresented: $showing) { ScriptList(folder: folder, client: client) }
        }
    }
}

private struct ScriptList: View {
    let folder: URL
    let client: RuntimeClient
    @Environment(\.dismiss) private var dismiss
    @State private var actions: [ScriptAction] = []
    @State private var busy = false
    @State private var errorText: String?
    @State private var editor: ScriptDraft?
    @State private var removing: ScriptAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Binder Actions").font(.title2.bold())
            Text("Run scripts, or import a calendar or Monday.com updates, on this Mac. Daily runs catch up the same day when the Mac wakes. Each run can take up to one hour.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(actions) { action in
                row(action).padding(.vertical, 6)
            }
            .overlay {
                if actions.isEmpty && !busy && errorText == nil {
                    ContentUnavailableView("No actions yet", systemImage: "terminal",
                                           description: Text("Add an action to run it by name or on a schedule."))
                }
            }
            if let errorText { Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Add Script…") { editor = ScriptDraft() }.disabled(busy)
                Button("Add Calendar…") { editor = ScriptDraft(kind: .calendar) }.disabled(busy)
                Button("Add Monday.com…") { editor = ScriptDraft(kind: .monday) }.disabled(busy)
                Spacer()
                Button("Refresh") { Task { await send("script_actions") } }.disabled(busy)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 600, height: 460)
        .sheet(item: $editor) { draft in
            ScriptEditor(folder: folder, draft: draft) { settings, token in
                await send("script_action_save", id: draft.actionID, settings: settings, token: token)
                return errorText
            }
        }
        .alert("Remove this action and its run history?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { action in
            Button("Remove", role: .destructive) { Task { await send("script_action_remove", id: action.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.settings.imports ? "The saved token or address will be removed. Imported files stay in the binder." : "The script file stays in the binder.")
        }
        .task {
            await send("script_actions")
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(actions.contains(where: \.running) ? 1 : 10)) }
                catch { return }
                if !busy && editor == nil && removing == nil && errorText == nil { await send("script_actions") }
            }
        }
    }

    private func row(_ action: ScriptAction) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(action.settings.name).font(.headline)
                Spacer()
                Button("Run Now") { Task { await send("script_action_run", id: action.id) } }
                    .disabled(actions.contains(where: \.running))
                Button("Edit…") { editor = ScriptDraft(action) }
                Button("Remove…") { removing = action }
            }
            .buttonStyle(.borderless).disabled(busy || action.running)
            if let board = action.settings.mondayBoard {
                Text("Monday.com · Board \(board)").foregroundStyle(.secondary)
            } else if action.settings.calendar == true {
                Text("Calendar").foregroundStyle(.secondary)
            } else {
                Text(action.settings.script).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if let minute = action.settings.dailyMinute {
                Text("Daily at \(ScriptDraft.clock(minute).formatted(date: .omitted, time: .shortened))")
            } else {
                Text("Manual only").foregroundStyle(.secondary)
            }
            if let latest = action.history.first {
                DisclosureGroup {
                    ForEach(action.history) { run in
                        VStack(alignment: .leading) {
                            Text("\(run.started.formatted()) · \(run.scheduled ? "Daily" : "Manual")")
                                .foregroundStyle(.secondary)
                            Text(run.result ?? "Running…")
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
                    }
                } label: {
                    Text("\(latest.result ?? "Running…") · \(latest.started.formatted())")
                }.font(.callout)
            }
        }
    }

    private func send(_ command: String, id: UUID? = nil, settings: ScriptAction.Settings? = nil, token: String = "") async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            var fields: [(String, JSONValue)] = []
            if let id { fields.append(("id", .str(id.uuidString))) }
            if !token.isEmpty { fields.append(("token", .str(token))) }
            if let settings {
                fields.append(("settings", .str(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self))))
            }
            let reply = try await client.command(command, binder: folder, fields)
            actions = try JSONDecoder().decode([ScriptAction].self, from: Data((reply["actions"]?.stringValue ?? "").utf8))
            errorText = nil
        } catch {
            errorText = (error as? RuntimeClient.Failure)?.message ?? "Could not read the actions. Refresh to check before trying again."
        }
    }
}

struct ScriptDraft: Identifiable {
    enum Kind { case script, calendar, monday }

    let id = UUID()
    let actionID: UUID?
    var name: String
    var script: String
    var arguments: String
    let kind: Kind
    var board: String
    var daily: Bool
    var time: Date

    init(_ action: ScriptAction? = nil, kind: Kind = .script) {
        actionID = action?.id
        let settings = action?.settings ?? ScriptAction.Settings()
        self.kind = action == nil ? kind : settings.calendar == true ? .calendar : settings.mondayBoard != nil ? .monday : .script
        board = settings.mondayBoard ?? ""
        name = action != nil || kind == .script ? settings.name : kind == .calendar ? "Calendar" : "Monday.com updates"
        script = settings.script
        arguments = settings.arguments.joined(separator: "\n")
        // A calendar is worth importing for what is added to it later, so a new one starts daily.
        daily = settings.dailyMinute != nil || (action == nil && kind == .calendar)
        time = Self.clock(settings.dailyMinute ?? 540)
    }

    // Use a fixed date so today's daylight saving gap does not change the selected wall time.
    static func clock(_ minute: Int) -> Date {
        Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: .init(timeIntervalSinceReferenceDate: 0)) ?? Date()
    }

    var settings: ScriptAction.Settings {
        var value = ScriptAction.Settings()
        value.name = name
        if kind == .monday { value.mondayBoard = board.trimmingCharacters(in: .whitespacesAndNewlines) }
        if kind == .calendar { value.calendar = true }
        value.script = script
        value.arguments = arguments.split(whereSeparator: \.isNewline).map(String.init)
        if daily { value.dailyMinute = Calendar.current.component(.hour, from: time) * 60 + Calendar.current.component(.minute, from: time) }
        return value
    }
}

private struct ScriptEditor: View {
    let folder: URL
    @State var draft: ScriptDraft
    let save: (ScriptAction.Settings, String) async -> String?
    @State private var token = ""
    @Environment(\.dismiss) private var dismiss
    @State private var errorText: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title2.bold())
            Form {
                TextField("Name", text: $draft.name)
                switch draft.kind {
                case .calendar:
                    SecureField("iCal address", text: $token, prompt: Text(draft.actionID == nil ? "https:// or webcal://" : "Leave blank to keep the current address"))
                    Text("In Google Calendar: the calendar’s settings, Integrate calendar, Secret address in iCal format. In Apple’s Calendar: share the calendar as a public calendar and copy its link. Whoever has this address can read the calendar, so Sprava stores it in this Mac’s Keychain.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                case .monday:
                    TextField("Board ID", text: $draft.board, prompt: Text("Number after /boards/ in the URL"))
                        .disabled(draft.actionID != nil)
                    SecureField("API token", text: $token, prompt: Text(draft.actionID == nil ? "Personal API token" : "Leave blank to keep current token"))
                    Text("Sprava stores this token in this Mac’s Keychain and uses it only to read Monday.com.")
                        .font(.callout).foregroundStyle(.secondary)
                case .script:
                    HStack {
                        TextField("Script", text: $draft.script, prompt: Text("scripts/report.py"))
                        Button("Choose…", action: choose)
                    }
                    LabeledContent("Arguments") {
                        TextEditor(text: $draft.arguments).font(.body.monospaced()).frame(height: 70)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                    }
                    Text("One literal argument per line. Use . for the binder folder. Leave out passwords and keys.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Run daily", isOn: $draft.daily)
                if draft.daily { DatePicker("Local time", selection: $draft.time, displayedComponents: .hourAndMinute) }
            }
            Text(explanation)
                .fixedSize(horizontal: false, vertical: true)
            if let errorText { Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    Task {
                        errorText = await save(draft.settings, token)
                        saving = false
                        if errorText == nil { dismiss() }
                    }
                }.keyboardShortcut(.defaultAction).disabled(incomplete)
            }
        }
        .padding(20).frame(width: 500).disabled(saving).interactiveDismissDisabled(saving)
    }

    private var title: String {
        switch draft.kind {
        case .calendar: "Calendar Import"
        case .monday: "Monday.com Updates"
        case .script: draft.actionID == nil ? "Add Script Action" : "Edit Script Action"
        }
    }

    private var explanation: String {
        switch draft.kind {
        case .calendar: "After saving, choose Run Now for the first import. It puts one file in intake: every repeating event with its next date, and other events of the next 12 months. Later runs add a file only when something changed. Nothing in the calendar is changed."
        case .monday: "The first run imports the latest 25 updates as Markdown in intake. Later runs import new updates. Replies and attachments stay on Monday.com."
        case .script: "Save only scripts you trust. They run with your permissions. If the script changes, review it and save again before it can run."
        }
    }

    private var incomplete: Bool {
        if draft.name.isEmpty { return true }
        let needsSecret = draft.actionID == nil && token.isEmpty
        return switch draft.kind {
        case .calendar: needsSecret
        case .monday: draft.board.isEmpty || needsSecret
        case .script: draft.script.isEmpty
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = folder
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        let base = folder.resolvingSymlinksInPath().pathComponents
        let parts = file.resolvingSymlinksInPath().pathComponents
        guard parts.starts(with: base) else {
            errorText = "Choose a script inside this binder."
            return
        }
        draft.script = parts.dropFirst(base.count).joined(separator: "/")
        if draft.name.isEmpty { draft.name = file.deletingPathExtension().lastPathComponent }
        errorText = nil
    }
}
