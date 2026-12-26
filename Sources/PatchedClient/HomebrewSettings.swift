import SwiftUI
import Combine
import UpdateInstaller
import UpdateSources

/// The two Homebrew switches in Settings › Updates, with any organisation override. The installer and the command line
/// read the same preferences (`HomebrewPreference`).
@MainActor public final class HomebrewSettings: ObservableObject {
    public static let recordsLabel = String(localized: "Keep Homebrew's records up to date")
    public static let recordsDetail = String(localized: "When Patched updates an app you installed with Homebrew, it tells Homebrew, so Homebrew doesn't offer the same update again. Sometimes Homebrew has to put its own copy of the same version in place, and Patched checks that copy again.")
    public static let packagesLabel = String(localized: "Show updates for command-line packages")
    public static let packagesDetail = String(localized: "Adds a Homebrew list to the sidebar. Homebrew supplies these updates, and Patched can't check them for a developer's signature as it does for apps. They're never updated automatically.")

    @Published public private(set) var records = HomebrewPreference.records.value(managed: ManagedPreferences(reader: NoManagedPreferences()), stored: nil)
    @Published public private(set) var packages = HomebrewPreference.packages.value(managed: ManagedPreferences(reader: NoManagedPreferences()), stored: nil)

    private let managed: ManagedPreferences
    private let load: (HomebrewPreference) -> Bool?
    private let save: (HomebrewPreference, Bool) -> Void

    public init(managed: ManagedPreferences, load: @escaping (HomebrewPreference) -> Bool?, save: @escaping (HomebrewPreference, Bool) -> Void) {
        self.managed = managed; self.load = load; self.save = save
        refresh()
    }

    public static func system() -> HomebrewSettings {
        HomebrewSettings(managed: ManagedPreferences(), load: { $0.stored }, save: { $0.store($1) })
    }

    /// Keeps the choices in memory: fixtures and test sessions.
    public static func inMemory(managed: ManagedPreferences = ManagedPreferences(reader: NoManagedPreferences()),
                                _ values: [HomebrewPreference: Bool] = [:]) -> HomebrewSettings {
        var kept = values
        return HomebrewSettings(managed: managed, load: { kept[$0] }, save: { kept[$0] = $1 })
    }

    public func refresh() {
        let newRecords = HomebrewPreference.records.value(managed: managed, stored: load(.records))
        let newPackages = HomebrewPreference.packages.value(managed: managed, stored: load(.packages))
        if records != newRecords { records = newRecords }
        if packages != newPackages { packages = newPackages }
    }

    public func set(_ preference: HomebrewPreference, _ on: Bool) {
        guard !(preference == .records ? records : packages).locked else { return }
        save(preference, on)
        refresh()
    }
}

struct HomebrewSettingsSection: View {
    @ObservedObject var settings: HomebrewSettings

    var body: some View {
        Section(header: Text("Homebrew")) {
            row(.records, settings.records, HomebrewSettings.recordsLabel, HomebrewSettings.recordsDetail)
            row(.packages, settings.packages, HomebrewSettings.packagesLabel, HomebrewSettings.packagesDetail)
        }
    }

    @ViewBuilder private func row(_ preference: HomebrewPreference, _ value: HomebrewPreference.Value, _ label: String, _ detail: String) -> some View {
        Toggle(isOn: Binding(get: { value.isOn }, set: { settings.set(preference, $0) })) { Text(verbatim: label) }
            .disabled(value.locked)
        if value.locked { Text(verbatim: AutomaticUpdateSettings.lockedNote).font(.callout).foregroundStyle(.secondary) }
        Text(verbatim: detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
