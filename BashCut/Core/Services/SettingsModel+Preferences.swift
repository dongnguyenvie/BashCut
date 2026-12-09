import Foundation

/// The few preferences read outside the settings object: keys the app does not own (a system setting, a `defaults
/// write` override) or visit marks that belong to one window. `UserDefaults.standard` is only used in this file and
/// `SettingsModel.swift` (the `custom_rules` in `.swiftlint.yml` enforce it).
public extension SettingsModel {
    /// A registry URL set with `defaults write app.bashcut pluginRegistryURL <url>`, for testing a private registry.
    static var pluginRegistryOverride: URL? {
        UserDefaults.standard.string(forKey: "pluginRegistryURL").flatMap(URL.init(string:))
    }

    /// macOS's "double-click a window's title bar to…" choice (`Minimize`, `None`, or zoom when unset).
    static var titleBarDoubleClickAction: String? { UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") }

    /// The Inspector's "length follows speed" toggle, which the speed controls bind with `@AppStorage`.
    static var speedChangesLength: Bool { UserDefaults.standard.object(forKey: "speedChangesLength") as? Bool ?? true }

    /// Forgets the saved connection of the removed model-API panel (API keys stay in the user's Keychain).
    static func forgetModelConfiguration() { UserDefaults.standard.removeObject(forKey: "modelConfiguration") }

    /// When the user last closed a window identified by `key`, for marking what changed since.
    static func lastVisit(_ key: String) -> Date? { UserDefaults.standard.object(forKey: key) as? Date }

    static func setLastVisit(_ date: Date, for key: String) { UserDefaults.standard.set(date, forKey: key) }
}
