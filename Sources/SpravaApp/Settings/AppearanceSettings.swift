import AppKit
import Combine
import SwiftUI

/// How the app looks: always light, always dark, or as the system is set (the default).
enum Appearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "Follow System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Nil follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// The appearance chosen in Settings. It is kept in the app's own defaults, like the Shelf's recent order: state of
/// the app's windows that no binder and no runtime reads (docs/code-structure.md rule 5). Set on the application, so
/// every window, sheet and alert follows it.
@MainActor
final class AppearanceSettings: ObservableObject {
    static let key = "appearance"
    @Published var choice: Appearance {
        didSet {
            defaults.set(choice.rawValue, forKey: Self.key)
            apply()
        }
    }
    private let defaults: UserDefaults
    private let applyTo: @MainActor (NSAppearance?) -> Void

    init(defaults: UserDefaults = .standard,
         applyTo: @escaping @MainActor (NSAppearance?) -> Void = { NSApplication.shared.appearance = $0 }) {
        self.defaults = defaults
        self.applyTo = applyTo
        choice = defaults.string(forKey: Self.key).flatMap(Appearance.init(rawValue:)) ?? .system
    }

    func apply() { applyTo(choice.nsAppearance) }
}

/// The Settings window (⌘,).
enum SettingsTab: Hashable { case general, backup, assistant, phone, remote }

/// The Settings window. Backup and Assistant live here (decisions.md D37): things set up once and rarely looked at again.
/// Health's status line and notice say when one of them needs a person.
struct SettingsView: View {
    @ObservedObject var appearance: AppearanceSettings
    @ObservedObject var binderLocation: BinderLocationSettings
    @ObservedObject var shelf: ShelfModel
    @ObservedObject var health: HealthModel
    @ObservedObject var backup: BackupModel
    @ObservedObject var brains: BrainsModel
    @ObservedObject var phone: PhoneSettings
    @ObservedObject var remote: RemoteSettings

    /// Backup and Assistant scroll on their own, so a small screen does not hide their buttons.
    static let pageSize = CGSize(width: 640, height: 560)

    var body: some View {
        TabView(selection: $shelf.settingsTab) {
            general
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            BackupView(model: backup, rows: shelf.rows, retryStatus: health.backupRetryStatus)
                .frame(width: Self.pageSize.width, height: Self.pageSize.height)
                .tabItem { Label("Backup", systemImage: "externaldrive") }
                .tag(SettingsTab.backup)
                .task(id: shelf.settingsTab) {
                    guard shelf.settingsTab == .backup else { return }
                    while !Task.isCancelled {
                        health.refresh()
                        try? await Task.sleep(for: .seconds(10))
                    }
                }
            BrainsView(model: brains, rows: shelf.rows)
                .frame(width: Self.pageSize.width, height: Self.pageSize.height)
                .tabItem { Label("Assistant", systemImage: "bubble.left.and.bubble.right") }
                .tag(SettingsTab.assistant)
            PhoneSettingsView(model: phone)
                .frame(width: Self.pageSize.width, height: Self.pageSize.height)
                .tabItem { Label("Phone", systemImage: "iphone") }
                .tag(SettingsTab.phone)
            RemoteSettingsView(model: remote)
                .frame(width: Self.pageSize.width, height: Self.pageSize.height)
                .tabItem { Label("Remote", systemImage: "network") }
                .tag(SettingsTab.remote)
        }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Binders").font(.headline)
                if let folder = binderLocation.folder {
                    Text(folder.path).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle).help(folder.path)
                } else {
                    Text("Choose a folder for your binders.")
                }
                Button(binderLocation.folder == nil ? "Choose Folder…" : "Change Folder…") {
                    binderLocation.choose()
                }
                Text("New binders are created here. Changing this folder leaves existing binders where they are.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Project templates").font(.headline)
                Button("Open Templates Folder") { Task { await binderLocation.openTemplates() } }
                Text("Each template has a template.json file, a PROJECT.md guide and, if you like, an instructions.md for the new binder's instructions. Copy or edit one for any project. Changes appear next time you open New Binder.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let message = binderLocation.templateMessage { Text(message).font(.caption).foregroundStyle(.orange) }
            }
            Divider()
            Picker("Appearance", selection: $appearance.choice) {
                ForEach(Appearance.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
        }
        .padding(20)
        .frame(width: 480, alignment: .leading)
    }
}
