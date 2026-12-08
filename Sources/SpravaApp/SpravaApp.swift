import AppKit
import Combine
import SpravaKit
import SwiftUI

// The app (architecture 2.1): it reads binders from disk to show them, through the read-only facades, and sends
// every change to the runtime (RuntimeClient). Screens arrive one folder at a time (docs/code-structure.md rule 5).

@main
struct SpravaApp: App {
    @NSApplicationDelegateAdaptor(ApplicationLifecycle.self) private var lifecycle
    @StateObject private var updates: AppUpdates
    @StateObject private var model: ShelfModel
    @StateObject private var appearance: AppearanceSettings
    @StateObject private var backup = BackupModel()
    @StateObject private var brains = BrainsModel()
    @StateObject private var phone = PhoneSettings()
    @StateObject private var remote = RemoteSettings()
    @StateObject private var binderLocation: BinderLocationSettings

    init() {
        // Hidden: `SpravaApp --snapshot out.png` renders the window offscreen and exits, for layout checks
        // against invented binders (point SPRAVA_SUPPORT_DIR and CMIRROR_CONFIG at a test folder).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshot.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        let updates = AppUpdates()
        _updates = StateObject(wrappedValue: updates)
        let model = ShelfModel(refreshRegistration: args.contains(RuntimeStart.refreshArgument) || updates.requiresRuntimeRefresh)
        let binderLocation = BinderLocationSettings()
        model.binderParent = { binderLocation.folder }
        model.generalParentUsed = { binderLocation.useIfUnset($0) }
        _binderLocation = StateObject(wrappedValue: binderLocation)
        _model = StateObject(wrappedValue: model)
        // Before the first window, so none opens in the wrong look.
        let appearance = AppearanceSettings()
        appearance.apply()
        _appearance = StateObject(wrappedValue: appearance)
        // Before the first page: pages wait behind the starting screen and requests wait for the start, so the
        // seconds launchd takes to bring the runtime up show as starting, not as failures.
        let keeper = model.health.keeper
        keeper.beginLaunch()
        RuntimeClient.whenNotRunning = { Task { _ = await keeper.ensureRunning() } }
        RuntimeClient.untilStarted = { await keeper.untilStarted() }
        NotificationPermission.ask()
        // With the app, not a window: Settings shows binder lists with no main window open (#580).
        model.startRefreshing()
    }

    var body: some Scene {
        WindowGroup("Sprava") {
            ShelfView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                // Background work is not optional (decisions.md A19): at launch the app has the runtime running,
                // without a prompt, and a request that finds it not running starts it the same way.
                .task { if await model.health.keeper.ensureRunning() == .running { updates.runtimeReady() } }
                // Resumes key delivery to a phone approved before a quit (PhoneSettings.resumeDelivery).
                .task { await phone.load() }
        }
        .commands {
            // The standard panel shows only CFBundleVersion after the version; this one adds the commit, so About says
            // what Health says (BuildIdentity).
            CommandGroup(replacing: .appInfo) {
                Button("About Sprava") {
                    var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
                    if let version = BuildIdentity.aboutVersion(Bundle.main.infoDictionary) { options[.applicationVersion] = version }
                    NSApp.orderFrontStandardAboutPanel(options: options)
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
            CommandGroup(after: .newItem) {
                // ⌘N stays with the WindowGroup's New Window; the table in MenuCommands.swift keeps them apart.
                Button(MenuCommand.newBinder.title) { model.newBinder() }
                    .menuShortcut(.newBinder)
                    .disabled(model.creatingBinder)
                Button(MenuCommand.addFolder.title) { model.addFolderWithPanel() }
                    .menuShortcut(.addFolder)
                Button(MenuCommand.refresh.title) { model.refresh() }
                    .menuShortcut(.refresh)
            }
        }
        // The app menu's Settings… item, ⌘,.
        Settings {
            SettingsView(appearance: appearance, binderLocation: binderLocation, shelf: model, health: model.health,
                         backup: backup, brains: brains, phone: phone, remote: remote)
        }
    }
}

@MainActor
enum Snapshot {
    static func render(to url: URL) {
        _ = NSApplication.shared
        let model = ShelfModel()
        model.refresh()
        if let pick = ProcessInfo.processInfo.environment["SPRAVA_SELECT"] {
            model.selection = pick == "health" ? healthSelection : pick == "todos" ? todosSelection : pick == "briefs" ? briefsSelection : pick == "inbox" ? inboxSelection : model.rows.first { $0.name == pick }?.folder ?? model.selection
        }
        if let today = ProcessInfo.processInfo.environment["SPRAVA_TODAY"].flatMap(CalendarDate.strict) {
            model.today = today
        }
        let view = ShelfView(model: model).frame(width: 1000, height: 640)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
