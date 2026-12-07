import Combine
import Foundation
import Sparkle

/// Sparkle owns scheduling, signature verification, installation and the standard update dialog.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    private var availability: AnyCancellable?
    @Published private(set) var canCheck = false
    static let installedBuildKey = "SpravaUpdateAwaitingRuntime"
    private let defaults: UserDefaults
    private let build: String?

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        super.init()
        guard bundle == .main, bundle.bundleIdentifier == "ca.orlenko.sprava",
              bundle.bundleURL.pathExtension == "app" else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        availability = controller.updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] value in self?.canCheck = value }
    }

    func check() { controller?.checkForUpdates(nil) }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        defaults.set(item.versionString, forKey: Self.installedBuildKey)
    }

    var requiresRuntimeRefresh: Bool {
        guard let build else { return false }
        return defaults.string(forKey: Self.installedBuildKey) == build
    }

    func runtimeReady() {
        if requiresRuntimeRefresh { defaults.removeObject(forKey: Self.installedBuildKey) }
    }
}
