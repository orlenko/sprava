import AppKit
import BinderFormat
import BinderStore
import Combine
import Services
import Shelf
import SpravaKit
import SwiftUI

// ObservableObject rather than @Observable/@State: the Command Line Tools ship no SwiftUI macro plugin.
@MainActor
final class ShelfModel: ObservableObject, DraftOwner {
    /// One editor and removal admission point shared by every window that shows this Shelf.
    let itemEditor = ItemEditor()
    let documents: FiledDocumentModels
    @Published var rows: [ShelfRow] = []
    @Published var today = CalendarDate.today()
    @Published private(set) var counts: [URL: ShelfCounts] = [:]
    @Published private(set) var todos = TodoBoard(today: CalendarDate.today())
    /// The cards waiting for a decision, for Today and the sidebar's rows.
    @Published private(set) var waiting = WaitingCards()
    /// The row that is General, once it exists.
    @Published private(set) var general: URL?
    /// The row that is Improvements, once a suggestion was sent there.
    @Published private(set) var improvements: URL?
    /// The Shelf as the sidebar lists it: the built-in binders last, Improvements then General, whatever their place
    /// among recent binders.
    var shelfRows: [ShelfRow] { Self.generalLast(rows, general: general, improvements: improvements) }
    nonisolated static func generalLast(_ rows: [ShelfRow], general: URL?, improvements: URL? = nil) -> [ShelfRow] {
        rows.filter { $0.folder != general && $0.folder != improvements } + rows.filter { $0.folder == improvements && $0.folder != general }
            + rows.filter { $0.folder == general }
    }
    var sharedLabels: Set<String> {
        Set(Dictionary(grouping: rows, by: { InboxView.fold($0.displayName) }).filter { $0.value.count > 1 }.keys)
    }
    /// The binder opened is recorded at once (the Shelf's own UI state, `recent.json`); the Shelf reorders on its
    /// next refresh, so the row never jumps away under the pointer.
    @Published var selection: URL? {
        didSet {
            // Coming back to Today after deciding a card, the line is read again rather than left until the next poll.
            if selection == todosSelection, oldValue != todosSelection { refreshWaiting() }
            if let s = selection, s.isFileURL, s != oldValue {
                let support = support
                workQueue.async { try? RecentBinders(supportDirectory: support).touch(s) }
            }
        }
    }
    @Published private var snapshotNote: String?
    @Published var operationNote: String?
    var note: String? {
        let parts = [operationNote, snapshotNote].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
    @Published var lastRefresh: Date?
    @Published private(set) var creatingBinder = false
    var draftState: DraftState { DraftState(saving: creatingBinder || openingGeneral).merging(documents.draftState) }

    private let support: URL
    private let workQueue = DispatchQueue(label: "sprava.shelf.reads", qos: .utility)
    private lazy var disk = ShelfDiskWorker(queue: workQueue, deadline: deadline)
    private let readTimeout: TimeInterval
    private let deadline: DiskDeadline
    var snapshotGeneration: UInt64 = 0
    private let readSnapshot: @Sendable (URL) -> ShelfSnapshot.Snapshot
    private let summarize: @Sendable (ShelfRow, CalendarDate) -> ShelfCounts
    private var refreshTask: Task<Void, Never>?
    /// The app-wide refresh started by `startRefreshing`.
    private var refreshing: Task<Void, Never>?
    let client: RuntimeClient
    /// The template, name and year, with the destination shown before the explicit Create Binder action.
    var askForBinder: @MainActor (_ empty: URL?, _ year: Int, _ parent: URL, _ templates: [BinderTemplate]) -> NewBinderAnswer? = ShelfModel.binderAlert
    var binderParent: @MainActor () -> URL? = { nil }
    var generalParentUsed: @MainActor (URL) -> Void = { _ in }
    var generalRequest: Task<URL, Error>?
    @Published var openingGeneral = false
    var openSettings: @MainActor () -> Void = {}
    /// The tab the Settings window shows, also when it is already open.
    @Published var settingsTab = SettingsTab.general
    func openSettings(_ tab: SettingsTab) {
        settingsTab = tab
        openSettings()
    }
    var chooseFolders: @MainActor () -> [URL] = ShelfModel.addPanel
    /// The runtime's health, shared by the sidebar, the Health page and the binder pages; its keeper starts the runtime.
    let health: HealthModel
    private let waitingDisk = ShelfDiskWorker(queue: DispatchQueue(label: "sprava.shelf.waiting", qos: .utility))
    private var waitingTask: Task<Void, Never>?
    private var waitingAgain = false
    var readWaiting: @Sendable ([ShelfRow], URL) -> WaitingCards = { WaitingCards.read(rows: $0, support: $1) }
    /// Starts the runtime without asking when an action finds it not running (decisions.md A19).
    var startRuntime: @MainActor () async -> RuntimeKeeper.Outcome
    /// How long a runtime just started has to answer before the action gives up; it usually answers at once.
    var startWait: Duration = .seconds(20)

    init(support: URL = SpravaPaths.supportDirectory(), client: RuntimeClient = RuntimeClient(),
         readSnapshot: @escaping @Sendable (URL) -> ShelfSnapshot.Snapshot = ShelfSnapshot.read, readTimeout: TimeInterval = 5,
         summarize: @escaping @Sendable (ShelfRow, CalendarDate) -> ShelfCounts = ShelfCounts.read,
         deadline: @escaping DiskDeadline = ShelfDiskWorker.wallClock, refreshRegistration: Bool = false) {
        self.support = support
        self.readSnapshot = readSnapshot
        self.readTimeout = readTimeout
        self.deadline = deadline
        self.summarize = summarize
        self.client = client
        documents = FiledDocumentModels(client: client)
        let health = HealthModel(support: support, client: client, refreshRegistration: refreshRegistration)
        self.health = health
        startRuntime = { await health.keeper.ensureRunning() }
    }

    /// One background read at a time, including slow or unavailable picked volumes. Existing rows stay visible.
    func refresh() {
        guard refreshTask == nil else { return }
        let support = support
        let worker = disk
        let timeout = readTimeout
        let generation = snapshotGeneration
        let read = readSnapshot
        let summarize = summarize
        refreshTask = Task { [weak self] in
            let prepared = await worker.run(timeout: timeout) {
                let snapshot = read(support)
                let today = CalendarDate.today()
                var counts: [URL: ShelfCounts] = [:]
                for row in snapshot.rows { counts[row.folder] = summarize(row, today) }
                // A binding that cannot be read only leaves General where it was; opening it reports the problem.
                let binding = GeneralBinder(support: support)
                let general = snapshot.rows.first { (try? binding.protects($0.folder)) == true }?.folder
                let second = BuiltInBinder(.improvements, support: support)
                let improvements = snapshot.rows.first { (try? second.protects($0.folder)) == true }?.folder
                return ShelfPresentation(snapshot: snapshot, today: today, counts: counts, general: general, improvements: improvements)
            }
            guard let self else { return }
            defer { refreshTask = nil }
            guard let prepared else {
                snapshotNote = "Some binder files are taking too long to read. The Shelf could not refresh; saved changes will appear when the files can be read."
                return
            }
            guard generation == snapshotGeneration else { return }
            today = prepared.today
            rows = prepared.snapshot.rows
            counts = prepared.counts
            todos = prepared.todos
            general = prepared.general
            improvements = prepared.improvements
            snapshotNote = prepared.snapshot.note
            if selection == nil || (!pages.contains(selection!) && !rows.contains(where: { $0.folder == selection })) { selection = landing }
            waiting = waiting.keeping(rows)
            refreshWaiting()
            lastRefresh = Date()
        }
    }

    /// Commands await publication before attaching their result or error to the refreshed Shelf.
    func refreshAndWait(afterChanges: Bool = false) async {
        // A command must not reuse a snapshot that started before its write.
        if afterChanges, let pending = refreshTask { await pending.value }
        refresh()
        await refreshTask?.value
    }

    /// Whether the folder is a binder, an empty folder that could become one, or neither; nil when it cannot be read in time.
    private func kind(of url: URL) async -> FolderKind? {
        await disk.run(timeout: readTimeout) {
            Teka.read(url).state != .notATeka ? .binder : BinderCreator.isEmptyFolder(url) ? .empty : .other
        }
    }

    private enum FolderKind: Sendable { case binder, empty, other }

    /// Re-reads every `period`, so a new day or an edit made elsewhere shows without a click. Started once by the app,
    /// not by a window: with every main window closed, Settings still shows binder lists that keep up (#580). Calling it
    /// again changes nothing.
    func startRefreshing(every period: Duration = .seconds(60)) {
        guard refreshing == nil else { return }
        refreshing = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAndWait()
                try? await Task.sleep(for: period)
            }
        }
    }

    func addFolderWithPanel() { Task { await addFolder() } }

    /// The folder panel opens only once the runtime, which adds them, is there.
    func addFolder() async {
        operationNote = nil
        guard await runtimeReady() else { return }
        let urls = chooseFolders()
        if !urls.isEmpty { await add(urls) }
    }

    /// Asks the runtime to add the chosen folders; an empty one is offered as a new binder. What went wrong is said
    /// after the refresh, which would otherwise clear it.
    func add(_ urls: [URL]) async {
        operationNote = nil
        var skipped: [String] = []
        var failed: [String] = []
        var empty: [URL] = []
        var binders: [URL] = []
        for url in urls {
            guard let kind = await kind(of: url) else {
                failed.append("Could not check \(url.lastPathComponent): its files are still waiting to be read.")
                continue
            }
            switch kind {
            case .binder: binders.append(url)
            case .empty: empty.append(url)
            case .other: skipped.append(url.lastPathComponent)
            }
        }
        if !(binders.isEmpty && empty.isEmpty), await !runtimeReady() {
            failed.insert("Nothing was added: " + (operationNote ?? "Sprava's background part is not running."), at: 0)
            (binders, empty) = ([], [])
        }
        for url in binders {
            do {
                _ = try await client.command("shelf_add", binder: url)
                snapshotGeneration &+= 1
            } catch {
                failed.append("Could not add \(url.lastPathComponent): \(error)")
            }
        }
        await refreshAndWait(afterChanges: true)
        // The folder just added is what the person wants to see.
        let added = Set(binders.map(\.standardizedFileURL))
        if let first = rows.first(where: { added.contains($0.folder.standardizedFileURL) }) { selection = first.folder }
        let current = Self.currentYear()
        let templates: [BinderTemplate]
        do { templates = empty.isEmpty ? [] : try await availableTemplates() }
        catch { operationNote = "Project templates could not be loaded: \(error)"; return }
        if !empty.isEmpty, templates.isEmpty {
            operationNote = "Add a project template in Settings before creating a binder."
            openSettings(.general)
            return
        }
        for url in empty {
            guard let answer = askForBinder(url, current, url.deletingLastPathComponent(), templates) else { continue }
            guard let template = templates.first(where: { $0.key == answer.template }),
                  let year = Self.year(answer, current: current, template: template) else {
                failed.append("\(url.lastPathComponent) did not become a binder: \(Self.yearRefusal())")
                continue
            }
            if let failure = await create(parent: url.deletingLastPathComponent(), name: Self.binderName(answer, year: year, template: template, existing: url),
                                          template: answer.template, fingerprint: template.fingerprint,
                                          year: year, existing: url, displayName: answer.name) {
                failed.append("\(url.lastPathComponent) did not become a binder: \(failure)")
            }
        }
        if !skipped.isEmpty {
            failed.append("Not added (no catalog.json; New Binder makes a binder): \(skipped.joined(separator: ", "))")
        }
        if !failed.isEmpty { operationNote = failed.joined(separator: "\n") }
    }

    func rename(_ row: ShelfRow, to name: String) async throws {
        _ = try await client.command("shelf_rename", binder: row.folder, [("display_name", .string(name))])
        snapshotGeneration &+= 1
        await refreshAndWait(afterChanges: true)
    }

    func removeFromShelf(_ row: ShelfRow) async {
        guard itemEditor.beginRemoval(in: row.folder) else {
            operationNote = "Save or cancel this binder's open edit before removing it from the Shelf."
            return
        }
        defer { itemEditor.endRemoval(in: row.folder) }
        guard documents.beginRemoval(row.folder) else {
            operationNote = "Save or cancel this binder's document move before removing it from the Shelf."
            return
        }
        defer { documents.endRemoval(row.folder) }
        operationNote = nil
        var failure: String?
        do {
            _ = try await client.command("shelf_remove", binder: row.folder)
            snapshotGeneration &+= 1
            rows.removeAll { $0.folder == row.folder }
            waiting = waiting.keeping(rows)
            if selection == row.folder { selection = landing }
        } catch {
            failure = "Could not remove \(row.displayName): \(error)"
        }
        await refreshAndWait(afterChanges: true)
        if let failure { operationNote = failure }
    }

    func newBinder() { Task { await startNewBinder() } }

    /// A new binder from a template (mvp.md feature 6), created by the runtime. Nothing is asked until the runtime is
    /// there, so the person never fills in dialogs that cannot succeed.
    func startNewBinder() async {
        guard !creatingBinder else { return }
        creatingBinder = true
        defer { creatingBinder = false }
        operationNote = nil
        guard await runtimeReady() else { return }
        guard let parent = binderParent() else {
            operationNote = "Choose your binders folder in Settings, then create a binder."
            openSettings(.general)
            return
        }
        let current = Self.currentYear()
        let templates: [BinderTemplate]
        do { templates = try await availableTemplates() }
        catch { operationNote = "Project templates could not be loaded: \(error)"; return }
        guard !templates.isEmpty else { operationNote = "Add a project template in Settings before creating a binder."; openSettings(.general); return }
        guard let answer = askForBinder(nil, current, parent, templates) else { return }
        guard !answer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            operationNote = "The binder was not created: enter a name."
            return
        }
        guard let template = templates.first(where: { $0.key == answer.template }),
              let year = Self.year(answer, current: current, template: template) else {
            operationNote = "The binder was not created: \(Self.yearRefusal())"
            return
        }
        operationNote = await create(parent: parent, name: Self.binderName(answer, year: year, template: template),
                                     template: template.key, fingerprint: template.fingerprint, year: year, displayName: answer.name)
    }

    private func availableTemplates() async throws -> [BinderTemplate] {
        let result = try await client.global("binder_templates")
        guard let values = result["templates"]?.arrayValue else { throw BinderTemplate.Invalid() }
        return try values.map(BinderTemplate.init(json:))
    }

    /// Use the template's optional year field, or the current year when it has none.
    static func year(_ answer: NewBinderAnswer, current: Int, template: BinderTemplate) -> Int? {
        template.yearLabel != nil ? projectYear(answer.year) : current
    }

    static func yearRefusal() -> String {
        "enter a four-digit year from 1000 to 9999."
    }

    /// The name typed in the alert, made a valid binder name: "Maple Street" becomes `maple-street`, never a refusal after the
    /// dialogs. The runtime does the same and adds `-2` when the name is taken.
    static func binderName(_ answer: NewBinderAnswer, year: Int, template: BinderTemplate, existing: URL? = nil) -> String {
        return BinderCreator.name(for: answer.name, template: template, year: year, existing: existing)
    }

    /// Whether the runtime answers an action's readiness check. Silence is not readiness: launchd may still be starting it.
    /// Sprava starts it without asking (decisions.md A19), and the action goes ahead once the
    /// runtime answers within `startWait`; otherwise it stops before any dialog or request, and the note says why.
    func runtimeReady() async -> Bool {
        guard await client.presence() != .answers else { return true }
        operationNote = "Starting Sprava's background part…"
        switch await startRuntime() {
        case .failed(let why):
            operationNote = why + " Health, at the bottom of the sidebar, can restart it."
        case .needsApproval:
            operationNote = "Sprava's background part is waiting for your approval in System Settings › General › Login Items. Approve Sprava there, then try again."
        case .running:
            let deadline = ContinuousClock.now + startWait
            repeat {
                if await client.presence() == .answers { operationNote = nil; return true }
                try? await Task.sleep(for: .milliseconds(500))
            } while ContinuousClock.now < deadline
            operationNote = "Sprava's background part has not started yet. Try again in a minute; Health, at the bottom of the sidebar, shows when it is running."
        }
        return false
    }

    func createBinder(parent: URL, name: String, template: String, year: Int) async {
        operationNote = nil
        if let failure = await create(parent: parent, name: name, template: template, year: year) {
            operationNote = "The binder was not created: \(failure)"
        }
    }

    /// Asks the runtime for the binder and selects it; returns what went wrong, if anything.
    private func create(parent: URL, name: String, template: String, fingerprint: String? = nil, year: Int,
                        existing: URL? = nil, displayName: String? = nil) async -> String? {
        var fields: [(String, JSONValue)] = [("parent", .string(parent.path)), ("name", .string(name)),
                                            ("template", .string(template)), ("year", .int(year))]
        if let existing { fields.append(("folder", .string(existing.path))) }
        if let displayName { fields.append(("display_name", .string(displayName))) }
        if let fingerprint { fields.append(("template_fingerprint", .str(fingerprint))) }
        do {
            let r = try await client.global("create_binder", fields)
            snapshotGeneration &+= 1
            await refreshAndWait(afterChanges: true)
            if let path = r["binder"]?.stringValue { selection = URL(fileURLWithPath: path).standardizedFileURL }
            return nil
        } catch {
            return "\(error)"
        }
    }

    var selectedRow: ShelfRow? { rows.first { $0.folder == selection } }

    /// Where the app opens and where it goes when the binder open has left the Shelf (decisions.md D37). With no binders
    /// there is nothing selected, which shows the screen offering to make the first.
    var landing: URL? { rows.isEmpty ? nil : todosSelection }

    /// Reads the waiting cards apart from the Shelf's own read, so a binder with many cards cannot make that one late. One
    /// read at a time; a request during one reads again after it, since that one may be older than the change asked about.
    func refreshWaiting() {
        guard waitingTask == nil else { waitingAgain = true; return }
        let rows = rows, support = support, read = readWaiting
        waitingTask = Task { [weak self, waitingDisk] in
            let found = await waitingDisk.run(timeout: 60) { read(rows, support) }
            guard let self else { return }
            waitingTask = nil
            if let found { waiting = found.keeping(self.rows) }
            if waitingAgain { waitingAgain = false; refreshWaiting() }
        }
    }

    /// The sidebar's pages above the Shelf.
    let pages: Set<URL> = [healthSelection, todosSelection, briefsSelection, inboxSelection]
}

let healthSelection = URL(string: "sprava:health")!
let todosSelection = URL(string: "sprava:todos")!
let briefsSelection = URL(string: "sprava:briefs")!
let inboxSelection = URL(string: "sprava:inbox")!

struct ShelfView: View {
    @ObservedObject var model: ShelfModel
    @State private var renaming: BinderRename?
    @Environment(\.openSettings) private var openSettings
    @StateObject private var inbox = InboxModel()
    @StateObject private var binderTodos = BinderTodoModels()
    @StateObject private var todo = TodoModel()
    @StateObject private var briefs = BriefsModel()
    @StateObject private var binderNote = BinderNote()
    @StateObject private var binderConversation = ClaudeBinderConversation()
    @StateObject private var binderWorkspace = BinderWorkspaceSelection()
    @StateObject private var binderActions = BinderActions()
    @StateObject private var binderInstructions = BinderInstructionsModels()
    @StateObject private var drafts = DraftRegistry()
    /// Every window uses the Shelf's editor, so none can remove another window's open draft.
    var itemEditor: ItemEditor { model.itemEditor }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    HStack {
                        Label("Today", systemImage: "checklist")
                        Spacer()
                        if model.todos.count(.overdue) > 0 { Text("\(model.todos.count(.overdue))").foregroundStyle(.red) }
                    }
                    .tag(todosSelection)
                    Label("Briefs", systemImage: "doc.text").tag(briefsSelection)
                    HStack {
                        Label("Inbox", systemImage: "tray")
                        Spacer()
                        if inbox.cardCount > 0 { Text("\(inbox.cardCount)").foregroundStyle(.secondary) }
                    }
                    .tag(inboxSelection)
                }
                Section("Shelf") {
                    let shared = model.sharedLabels
                    ForEach(model.shelfRows, id: \.folder) { row in
                        ShelfRowView(row: row, counts: model.counts[row.folder] ?? ShelfCounts(), cards: model.waiting.count(in: row.folder), isGeneral: row.folder == model.general,
                                     sharesLabel: shared.contains(InboxView.fold(row.displayName)))
                            .tag(row.folder)
                            .contextMenu {
                                Button("Rename Binder…") { renaming = BinderRename(row) }
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.folder]) }
                                if row.folder == model.improvements {
                                    Button("Export Suggestions\u{2026}") { Task { await model.exportSuggestions() } }
                                }
                                if row.source == .picked {
                                    Button("Remove from Shelf") { Task { await model.removeFromShelf(row) } }
                                }
                            }
                    }
                    // General is created when first opened, so its row is there before its folder is.
                    if model.general == nil {
                        Button { model.openGeneral() } label: {
                            Text("General").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(model.openingGeneral)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 240, ideal: 280)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Button { model.newBinder() } label: { Label("New Binder…", systemImage: "plus") }
                        .buttonStyle(.borderless)
                        .disabled(model.creatingBinder)
                    HealthStatusLine(health: model.health, selected: model.selection == healthSelection,
                                     updated: model.lastRefresh.map { $0.formatted(date: .omitted, time: .shortened) } ?? "–",
                                     open: { model.selection = healthSelection })
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
        } detail: {
            VStack(spacing: 0) {
            // Above the page, in its column, so it pushes the page down and cannot cover its title. Health says all this itself.
            if let note = model.note {
                Notice(level: .needsYou, title: note).padding([.horizontal, .top], 16)
            }
            if model.selection != healthSelection {
                RuntimeBanner(health: model.health, openHealth: { model.selection = healthSelection })
            }
            StartingScreen(keeper: model.health.keeper, covers: model.selection != healthSelection) {
                if model.selection == healthSelection {
                    HealthView(model: model.health, openBackup: { model.openSettings(.backup) })
                } else if model.selection == todosSelection {
                    TodosView(model: todo, editor: itemEditor, board: model.todos, rows: model.rows, waiting: model.waiting, open: { model.selection = $0 },
                              openCards: { binderWorkspace.showCards(in: $0); model.selection = $0 },
                              reload: { await model.refreshAndWait(afterChanges: true) })
                } else if model.selection == briefsSelection {
                    BriefsView(model: briefs, rows: model.rows, today: model.today, refreshed: model.lastRefresh, open: { model.selection = $0 })
                } else if model.selection == inboxSelection {
                    InboxView(model: inbox, rows: model.rows, general: { try await model.ensureGeneral() })
                } else if let row = model.selectedRow {
                    NowView(row: row, today: model.today,
                            page: model.counts[row.folder]?.page ?? NowPage(items: [], log: [], today: model.today, timeZone: .current),
                            reload: { model.refresh() }, health: model.health, note: binderNote, rows: model.rows, editor: itemEditor, conversation: binderConversation,
                            openBrains: { model.openSettings(.assistant) }, rename: { renaming = BinderRename(row) }, actions: binderActions,
                            documents: model.documents.model(for: row.folder), todoAdd: binderTodos.model(for: row.folder), workspace: binderWorkspace,
                            instructions: binderInstructions.model(for: row.folder))
                } else {
                    ContentUnavailableView {
                        Label("No binders yet", systemImage: "books.vertical")
                    } description: {
                        Text("Start a new binder, or add a folder that already holds one.")
                    } actions: {
                        Button("New Binder…") { model.newBinder() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.creatingBinder)
                        Button("Add Folder…") { model.addFolderWithPanel() }
                    }
                }
            }
            }
        }
        .environment(\.discussTodo, { folder, item in
            binderWorkspace.showConversation(in: folder)
            binderConversation.discuss(item, in: folder, alreadyOpen: model.selection == folder)
            model.selection = folder
        })
        .sheet(item: $renaming) { target in
            BinderRenameSheet(row: target.row) { try await model.rename(target.row, to: $0) }
        }
        .background(WindowCloseGuard(registry: drafts).allowsHitTesting(false))
        .onAppear {
            todo.generalTarget = {
                let folder = try await model.ensureGeneral()
                return TodoModel.Target(folder: folder, label: model.rows.first { $0.folder == folder }?.displayName ?? "General")
            }
            model.openSettings = { [openSettings] in openSettings() }
            drafts.track(model); drafts.track(inbox); drafts.track(todo); drafts.track(binderNote); drafts.track(itemEditor)
            drafts.track(binderTodos); drafts.track(binderActions); drafts.track(binderConversation); drafts.track(binderInstructions)
            // Improvements is made where General is: the chosen binders folder, or the default one.
            binderActions.builtInParent = { [model] in model.builtInParent() }
            binderActions.builtInUsed = { [model] folder in model.builtInMade(folder) }
        }
        .task { await model.closeBuiltSuggestions() }
        .task {
            while !Task.isCancelled {
                await inbox.load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        // Health is read here, not on its page, so the sidebar's dot stays current whichever page is open.
        .task {
            while !Task.isCancelled {
                model.health.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .toolbar {
            Button { model.newBinder() } label: { Label("New Binder", systemImage: "plus.rectangle.on.folder") }
                .disabled(model.creatingBinder)
            Button { model.addFolderWithPanel() } label: { Label("Add Folder", systemImage: "folder.badge.plus") }
            Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
    }
}

/// A binder's name and the one thing to know about it. Fine is silent: an ordinary binder shows no state and no time.
struct ShelfRowView: View {
    let row: ShelfRow
    let counts: ShelfCounts
    var cards = 0
    var isGeneral = false
    var sharesLabel = false

    struct Signal: Equatable {
        enum Tone: Equatable { case trouble, needsYou, quiet }
        let tone: Tone
        let words: String
    }

    /// The line under the name: anything wrong with the binder first, since its counts may not be whole then.
    static func signal(_ row: ShelfRow, chase: Int, cards: Int = 0) -> Signal? {
        switch row.teka.state {
        case .notATeka, .corrupt: return Signal(tone: .trouble, words: row.stateLabel)
        case .needsAttention, .unknownLevel: return Signal(tone: .needsYou, words: row.stateLabel)
        default: break
        }
        if !row.teka.isAdopted { return Signal(tone: .quiet, words: row.stateLabel) }
        if row.teka.state != .ready { return Signal(tone: .needsYou, words: row.stateLabel) }
        if cards > 0 { return Signal(tone: .needsYou, words: "\(cards) to review") }
        return chase > 0 ? Signal(tone: .needsYou, words: "\(chase) to chase") : nil
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.displayName).font(.headline).lineLimit(1).foregroundStyle(isGeneral ? .secondary : .primary)
                    .help(row.folder.path)
                if sharesLabel {
                    Text(verbatim: (row.folder.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if let signal = Self.signal(row, chase: counts.count(.nudge), cards: cards) { line(signal) }
            }
            Spacer(minLength: 0)
            if counts.count(.overdue) > 0 {
                Text("\(counts.count(.overdue))")
                    .fontWeight(.semibold).monospacedDigit().foregroundStyle(NoticeLevel.broken.color)
                    .help("\(counts.count(.overdue)) overdue")
                    .accessibilityLabel("\(counts.count(.overdue)) overdue")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func line(_ signal: Signal) -> some View {
        switch signal.tone {
        case .trouble:
            // Not a Label: a sidebar list gives a Label's icon its own colour, and red must stay red.
            HStack(spacing: 4) {
                Image(systemName: NoticeLevel.broken.symbol).accessibilityHidden(true)
                Text(verbatim: signal.words)
            }
            .font(.caption).foregroundStyle(NoticeLevel.broken.color)
        case .needsYou: Text(verbatim: signal.words).font(.caption).foregroundStyle(NoticeLevel.needsYou.color)
        case .quiet: Text(verbatim: signal.words).font(.caption).foregroundStyle(.secondary)
        }
    }
}
