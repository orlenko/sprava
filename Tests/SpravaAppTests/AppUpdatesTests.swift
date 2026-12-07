import Foundation
@testable import SpravaApp
import Testing

@MainActor @Suite struct AppUpdatesTests {
    @Test func theInstalledBuildRefreshesItsRuntimeUntilTheRuntimeIsReady() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info = ["CFBundleIdentifier": "org.example.updater-test", "CFBundleVersion": "42", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let updates = AppUpdates(bundle: try #require(Bundle(url: root)), defaults: defaults)
        #expect(!updates.canCheck && !updates.requiresRuntimeRefresh)
        defaults.set("43", forKey: AppUpdates.installedBuildKey)
        updates.runtimeReady()
        #expect(defaults.string(forKey: AppUpdates.installedBuildKey) == "43")
        defaults.set("42", forKey: AppUpdates.installedBuildKey)
        #expect(updates.requiresRuntimeRefresh)
        updates.runtimeReady()
        #expect(!updates.requiresRuntimeRefresh)
    }
}
