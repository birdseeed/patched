import SwiftUI
import Combine
import UpdateInstaller
import UpdateSources

/// "Show the app catalogue" in Settings › General, with any organisation override. On unless switched off. On a Mac where
/// whoever manages it installs Patched, it starts off instead: offering people new apps is that organisation's decision.
@MainActor public final class InstallCatalogueSettings: ObservableObject {
    public nonisolated static let key = "InstallCatalogueEnabled"
    public static let label = String(localized: "Show the app catalogue")
    public static let detail = String(localized: "Adds a Catalogue list to the sidebar, with well-known apps you can install. Patched checks who signed each one before installing it.")
    /// In place of `detail` while the organisation's own list is shown.
    public static let organisationListText = String(localized: "Your organisation chooses the apps you can install on this Mac, so Patched's own catalogue isn't shown.")

    @Published public private(set) var isOn = false
    @Published public private(set) var isLocked = false

    private let managed: ManagedPreferences
    private let defaultValue: Bool
    private let load: () -> Bool?
    private let save: (Bool) -> Void

    public init(managed: ManagedPreferences, organisationInstall: Bool, load: @escaping () -> Bool?, save: @escaping (Bool) -> Void) {
        self.managed = managed; defaultValue = !organisationInstall; self.load = load; self.save = save
        refresh()
    }

    public static func system() -> InstallCatalogueSettings {
        InstallCatalogueSettings(managed: ManagedPreferences(), organisationInstall: OrganisationInstall.current,
                                 load: { RealStateTripwire.isActive ? nil : UserDefaults.standard.object(forKey: key) as? Bool },
                                 save: { if !RealStateTripwire.isActive { UserDefaults.standard.set($0, forKey: key) } })
    }

    /// Keeps the choice in memory: fixtures and test sessions.
    public static func inMemory(managed: ManagedPreferences = ManagedPreferences(reader: NoManagedPreferences()),
                                organisationInstall: Bool = false, _ value: Bool? = nil) -> InstallCatalogueSettings {
        var kept = value
        return InstallCatalogueSettings(managed: managed, organisationInstall: organisationInstall, load: { kept }, save: { kept = $0 })
    }

    public func refresh() {
        let new: (isOn: Bool, isLocked: Bool)
        switch managed.bool(Self.key) {
        case .value(let forced): new = (forced, true)
        // The organisation meant to control it, and off offers nothing.
        case .invalid: new = (false, true)
        case .notManaged: new = (load() ?? defaultValue, false)
        }
        if isOn != new.isOn { isOn = new.isOn }
        if isLocked != new.isLocked { isLocked = new.isLocked }
    }

    public func set(_ on: Bool) {
        guard !isLocked else { return }
        save(on)
        refresh()
    }
}

struct InstallCatalogueSettingsSection: View {
    @ObservedObject var settings: InstallCatalogueSettings
    /// The organisation's own list replaces the catalogue, so the switch would do nothing.
    let organisationList: Bool

    var body: some View {
        Section(header: Text("App catalogue")) {
            Toggle(isOn: Binding(get: { settings.isOn && !organisationList }, set: { settings.set($0) })) {
                Text(verbatim: InstallCatalogueSettings.label)
            }
            .disabled(settings.isLocked || organisationList)
            if settings.isLocked && !organisationList {
                Text(verbatim: AutomaticUpdateSettings.lockedNote).font(.callout).foregroundStyle(.secondary)
            }
            Text(verbatim: organisationList ? InstallCatalogueSettings.organisationListText : InstallCatalogueSettings.detail)
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Patched's own install catalogue, as `SelfServiceController` uses it when no organisation list is set.
public struct PublicInstallCatalogue {
    let settings: InstallCatalogueSettings
    let provider: any InstallCatalogueProviding
    let installer: any SelfServiceInstalling
    /// nil: apps that come as installer packages can't be installed.
    let packages: (any CataloguePackageInstalling)?
    let language: String

    public init(settings: InstallCatalogueSettings, provider: any InstallCatalogueProviding, installer: any SelfServiceInstalling,
                packages: (any CataloguePackageInstalling)? = nil,
                language: String = Bundle.main.preferredLocalizations.first ?? "en") {
        self.settings = settings; self.provider = provider; self.installer = installer; self.packages = packages; self.language = language
    }

    /// The list's category names, in the language Patched is shown in. One this copy doesn't know is shown as it is written.
    nonisolated static func categoryTitle(_ name: String) -> String {
        switch name {
        case "Browsers": return String(localized: "Browsers")
        case "Communication": return String(localized: "Communication")
        case "Productivity": return String(localized: "Productivity")
        case "Developer tools": return String(localized: "Developer tools")
        case "Media": return String(localized: "Media")
        case "Design": return String(localized: "Design")
        case "Security": return String(localized: "Security")
        case "Utilities": return String(localized: "Utilities")
        case "AI": return String(localized: "AI")
        default: return name
        }
    }
}
