import Foundation
import Combine
import UpdateSources
import UpdateInstaller

// Installing new apps. Either Self Service, the apps an organisation approved, delivered by MDM and installed into
// ~/Applications; or, when no such list is set, Patched's own install catalogue. The organisation's list always replaces
// Patched's: the two are never mixed. This is the state a view binds to. It shares the Updates controller's busy
// state, so a new install, an update, Update All, an automatic run, a rollback and recovery never run at the same time.

// MARK: Seam

/// Installs one catalogue entry. The real one resolves the newest version (the first network use for the entry) and
/// runs `UpdateInstaller.installFromCatalogue`; checks inject a fake.
public protocol SelfServiceInstalling: Sendable {
    func install(_ entry: SelfServiceEntry, progress: UpdateProgressHandler?) async throws -> FreshInstallReport
}

/// An `UpdateInstaller` with a fixed destination folder and fetcher.
public struct UpdateInstallerSelfService: SelfServiceInstalling {
    public let installer: UpdateInstaller
    public let destinationRoot: String
    public let fetcher: any HTTPFetching
    public let environment: HostEnvironment
    public init(installer: UpdateInstaller, destinationRoot: String, fetcher: any HTTPFetching, environment: HostEnvironment = .current) {
        self.installer = installer; self.destinationRoot = destinationRoot; self.fetcher = fetcher; self.environment = environment
    }
    public func install(_ entry: SelfServiceEntry, progress: UpdateProgressHandler?) async throws -> FreshInstallReport {
        try await installer.installFromCatalogue(entry, into: destinationRoot, fetcher: fetcher, environment: environment, progress: progress)
    }
}

/// The live app's: state folders and the destination are resolved on first use, never when the screen is built.
struct LiveSelfServiceInstaller: SelfServiceInstalling {
    let state: LazyState
    let fetcher: any HTTPFetching
    let destination: @Sendable () throws -> String
    func install(_ entry: SelfServiceEntry, progress: UpdateProgressHandler?) async throws -> FreshInstallReport {
        let root = try destination()
        let installer = UpdateInstaller(locations: try state.result.get(), selfServiceRoot: root)
        return try await installer.installFromCatalogue(entry, into: root, fetcher: fetcher, progress: progress)
    }
}

/// Installs an app from Patched's own list that comes as an installer package, through the admin helper.
public protocol CataloguePackageInstalling: Sendable {
    /// The admin helper is on and approved. Read when the list is shown and at each install.
    var isAvailable: Bool { get }
    func install(_ entry: SelfServiceEntry, list: SignedInstallCatalogue, progress: UpdateProgressHandler?) async throws -> FreshInstallReport
}

struct LivePackageInstaller: CataloguePackageInstalling {
    let state: LazyState
    let fetcher: any HTTPFetching
    let admin: AdminUpdatePath
    var isAvailable: Bool { admin.helperActive && admin.allowsPackages }
    func install(_ entry: SelfServiceEntry, list: SignedInstallCatalogue, progress: UpdateProgressHandler?) async throws -> FreshInstallReport {
        try await UpdateInstaller(locations: try state.result.get(), adminPath: admin)
            .installPackageFromCatalogue(entry, list: list, fetcher: fetcher, prompt: String(localized: "Patched wants to install \(entry.name)."),
                                         progress: progress)
    }
}

// MARK: Rows

public struct SelfServiceRow: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Valid, not installed, can be installed.
        case available
        /// Already in /Applications or ~/Applications; it is in Updates, not offered here.
        case installed
        /// Shown greyed, never installed.
        case needsAdmin
        /// It comes as an installer package, and the admin helper that would install it is off.
        case needsHelper
        /// The organisation's entry cannot be used; `reason` says why.
        case invalid(reason: String)
        /// Installing; nil until the download starts (the newest version is being looked up).
        case installing(UpdateProgress?)
        /// The last install failed; `reason` is the result text. Install can be tried again.
        case failed(reason: String)
        /// Installed just now.
        case done
    }

    public var id: String
    public let name: String
    public let description: String?
    public let category: String?
    /// Nil for an invalid entry.
    public let entry: SelfServiceEntry?
    /// Set for an app from Patched's own install catalogue, which has icons.
    public var catalogueApp: InstallCatalogue.App? = nil
    public internal(set) var state: State
    /// Where the app is installed, when it is.
    public internal(set) var installedPath: String?
    /// The last install's result, in the same style as Updates.
    public internal(set) var result: AppUpdateRow.Result?
    public internal(set) var cancelRequested = false

    public static let needsHelperText = String(localized: "This app needs an administrator to install it. Turn on “Update apps that need admin rights” in Patched's Settings first.")
    /// Under an app that comes as an installer package.
    public static let packageText = String(localized: "Comes as an installer package. macOS asks for an administrator's password.")
    public static let needsAdminReason = String(localized: "needs admin rights")

    public var statusText: String {
        switch state {
        case .available: return String(localized: "Available")
        case .installed, .done: return String(localized: "Installed")
        case .needsHelper: return Self.needsHelperText
        case .needsAdmin: return String(localized: "Not available: \(Self.needsAdminReason)")
        case .invalid(let reason): return String(localized: "This catalogue entry is invalid. \(reason)")
        case .installing(let progress):
            if cancelRequested { return String(localized: "Cancelling…") }
            switch progress {
            case nil: return String(localized: "Looking up the latest version…")
            case .downloading(let received, let expected)?: return AppUpdateRow.downloadText(received: received, expected: expected)
            case .verifying?: return String(localized: "Verifying…")
            case .installing?: return String(localized: "Installing…")
            }
        case .failed(let reason): return reason
        }
    }

    /// Download progress from 0 to 1 when the size is known.
    public var downloadFraction: Double? {
        guard case .installing(.downloading(let received, let expected?)?) = state, expected > 0 else { return nil }
        return min(1, Double(received) / Double(expected))
    }
}

// MARK: Controller

@MainActor public final class SelfServiceController: ObservableObject {
    @Published public private(set) var rows: [SelfServiceRow] = []
    /// A catalogue is set on this Mac (valid or not).
    @Published public private(set) var isManaged = false
    /// Why the catalogue as a whole cannot be used, when it cannot.
    @Published public private(set) var catalogueProblem: String?
    @Published public private(set) var hasLoaded = false
    /// The rows are from Patched's own install catalogue: no organisation list is set, and the setting is on.
    @Published public private(set) var isPublic = false
    /// The install catalogue is being downloaded and there is nothing to show yet.
    @Published public private(set) var isFetching = false

    public static let notManagedText = String(localized: "Your organisation hasn't set up Self Service on this Mac.")

    let updates: AppUpdatesController
    private let readCatalogue: @Sendable () -> SelfServiceCatalogue
    private let scanApps: AppUpdateScan
    private let teamID: TeamIDReader
    private let installer: any SelfServiceInstalling
    private let publicCatalogue: PublicInstallCatalogue?
    private var installTask: Task<FreshInstallReport, Error>?
    private var reloadTask: Task<Void, Never>?
    private var installingID: String?
    private var lastInstallSucceeded = false
    private var forward: AnyCancellable?

    /// `catalogue` reads the managed catalogue; `scan` lists installed apps (as for Updates); `teamID` reads an
    /// installed app's signing team. None of them may use the network. `publicCatalogue` is Patched's own list.
    public init(updates: AppUpdatesController, catalogue: @escaping @Sendable () -> SelfServiceCatalogue,
                scan: @escaping AppUpdateScan, teamID: @escaping TeamIDReader, installer: any SelfServiceInstalling,
                publicCatalogue: PublicInstallCatalogue? = nil) {
        self.publicCatalogue = publicCatalogue
        self.updates = updates; readCatalogue = catalogue; scanApps = scan; self.teamID = teamID; self.installer = installer
        // The busy state lives in the Updates controller; a view bound to this one should hear about it too.
        forward = updates.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        updates.didUninstall = { [weak self] in self?.uninstalled($0) }
    }

    /// The real app: the managed catalogue, /Applications and ~/Applications, and the Updates controller's state folders.
    /// The parameters exist so checks can point everything at temporary folders.
    public static func live(updates: AppUpdatesController, fetcher: any HTTPFetching = URLSessionFetcher(),
                            catalogue: @escaping @Sendable () -> SelfServiceCatalogue = { SelfServiceCatalogue.load() },
                            scanRoots: [String]? = nil, destinationRoot: String? = nil,
                            installerLocations: InstallerLocations? = nil,
                            publicSettings: InstallCatalogueSettings? = nil) -> SelfServiceController {
        let state = installerLocations.map { LazyState(explicit: $0) } ?? updates.installerState ?? LazyState(explicit: nil)
        let installer = LiveSelfServiceInstaller(state: state, fetcher: fetcher,
                                                 destination: { try destinationRoot ?? SelfServiceDestination.standard() })
        let scan: AppUpdateScan = { @Sendable in
            let inventory = scanRoots.map { LocalApplicationInventory(scanningDirectories: $0) } ?? LocalApplicationInventory()
            return await inventory.scan().applications.map { AppUpdateScannedApp(app: InstalledApp(observation: $0), icon: $0.installedIcon) }
        }
        return SelfServiceController(updates: updates, catalogue: catalogue, scan: scan,
                                     teamID: { CodeSigningIdentity.teamID(ofBundleAt: URL(fileURLWithPath: $0)) }, installer: installer,
                                     publicCatalogue: publicSettings.map { settings in
            PublicInstallCatalogue(settings: settings, provider: InstallCatalogueProvider(fetcher: fetcher),
                                   installer: LiveSelfServiceInstaller(state: state, fetcher: fetcher,
                                                                       destination: { try destinationRoot ?? SelfServiceDestination.publicCatalogue() }),
                                   packages: LivePackageInstaller(state: state, fetcher: fetcher, admin: AdminUpdatePath.system(
                                       replacement: false, packages: AdminUpdateFlag.isPackageEnabled(), helper: XPCPrivilegedHelper())))
        })
    }

    public func row(id: String) -> SelfServiceRow? { rows.first { $0.id == id } }

    /// The icon for an app in Patched's own list, downloaded the first time its row is shown.
    func icon(for row: SelfServiceRow) async -> Data? {
        guard let app = row.catalogueApp, let publicCatalogue else { return nil }
        return await publicCatalogue.provider.icon(for: app)
    }
    /// Offered when Patched's own list couldn't be loaded.
    public var canRetryLoading: Bool { isPublic && hasLoaded && rows.isEmpty && !isFetching }

    /// Categories in the catalogue, sorted, for a filter.
    public var categories: [String] {
        Array(Set(rows.compactMap(\.category))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Something else is running or installing is paused: the same conditions that stop Update All.
    public var isBusy: Bool {
        updates.phase != .idle || updates.isWorking || updates.installBlocked || updates.selfInstall.isBusy
    }

    public func canInstall(_ row: SelfServiceRow) -> Bool {
        guard !isBusy, row.entry != nil else { return false }
        switch row.state {
        case .available, .failed: return true
        default: return false
        }
    }

    /// Cancel is offered while the newest version is looked up, downloaded or verified, never once installing has begun.
    public func canCancel(_ row: SelfServiceRow) -> Bool {
        guard row.id == installingID, !row.cancelRequested, case .installing(let progress) = row.state else { return false }
        switch progress {
        case nil, .downloading?, .verifying?: return true
        case .installing?: return false
        }
    }

    // MARK: Listing

    /// What to list: the organisation's catalogue when one is set (valid or not), otherwise Patched's own when it is on.
    private struct Listing: Sendable {
        var catalogue: SelfServiceCatalogue
        var isPublic = false
        /// Patched's own apps, by row ID.
        var publicApps: [String: InstallCatalogue.App] = [:]
        /// Apps that come as installer packages can be installed.
        var packages = false
    }

    private nonisolated static func listing(_ read: @Sendable () -> SelfServiceCatalogue, _ provider: (any InstallCatalogueProviding)?,
                                            packages: (any CataloguePackageInstalling)?, language: String, fetching: Bool) async -> Listing {
        let organisation = read()
        guard organisation == .notManaged, let provider else { return Listing(catalogue: organisation) }
        let apps = await provider.catalogue(fetching: fetching)?.apps ?? []
        var listing = Listing(catalogue: .items([]), isPublic: true, packages: packages?.isAvailable ?? false)
        var items: [SelfServiceCatalogueItem] = []
        for app in apps.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            guard let entry = SelfServiceEntry(app, language: language, category: PublicInstallCatalogue.categoryTitle(app.category)) else { continue }
            let item = SelfServiceCatalogueItem(publicEntry: entry, index: items.count)
            items.append(item)
            listing.publicApps[item.id] = app
        }
        listing.catalogue = .items(items)
        return listing
    }

    /// Patched's own list, while its setting is on.
    private var publicProvider: (any InstallCatalogueProviding)? {
        publicCatalogue.flatMap { $0.settings.isOn ? $0.provider : nil }
    }

    /// Reads the catalogue and the installed apps again. It uses the network only when `fetching` is true, which the
    /// screen asks for when it is shown, and then only for Patched's own list. An organisation's list never needs it.
    public func reload(fetching: Bool = false) async {
        let read = readCatalogue, scan = scanApps, team = teamID, provider = publicProvider, language = publicCatalogue?.language ?? "en"
        let packages = publicCatalogue?.packages
        if fetching, provider != nil, !isManaged, rows.isEmpty { isFetching = true }
        defer { if fetching { isFetching = false } }
        let found = await Task.detached { () -> (Listing, [String: String]) in
            let listing = await Self.listing(read, provider, packages: packages, language: language, fetching: fetching)
            let catalogue = listing.catalogue
            guard !catalogue.items.isEmpty else { return (listing, [:]) }
            let apps = await scan().map(\.app)
            var installed: [String: String] = [:]
            for item in catalogue.items {
                if let entry = item.entry, let path = Self.installedPath(for: entry, in: apps, teamID: team) { installed[item.id] = path }
            }
            return (listing, installed)
        }.value
        apply(found.0, installed: found.1)
    }

    private func apply(_ listing: Listing, installed: [String: String]) {
        let catalogue = listing.catalogue
        hasLoaded = true
        // A read that found no copy of Patched's own list, finishing after one that did, has nothing to add.
        if listing.isPublic, isPublic, catalogue.items.isEmpty { return }
        isPublic = listing.isPublic
        let previous = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        switch catalogue {
        case .notManaged:
            isManaged = false; catalogueProblem = nil
        case .invalid(let reason):
            isManaged = true; catalogueProblem = reason
        case .items:
            isManaged = !listing.isPublic; catalogueProblem = nil
        }
        rows = catalogue.items.map { item in
            let entry = item.entry
            var row = SelfServiceRow(id: item.id, name: item.name, description: entry?.description, category: entry?.category,
                                     entry: entry, catalogueApp: listing.publicApps[item.id], state: .available)
            let old = previous[item.id]
            row.result = old?.result
            if item.id == installingID, let old {
                row.state = old.state; row.cancelRequested = old.cancelRequested
                return row
            }
            switch item.validity {
            case .invalid(let reason): row.state = .invalid(reason: reason)
            case .valid(let entry):
                if let path = installed[item.id] {
                    row.installedPath = path
                    row.state = old?.state == .done ? .done : .installed
                } else if entry.needsAdmin {
                    row.state = .needsAdmin
                } else if entry.packageApp != nil, !listing.packages {
                    row.state = .needsHelper
                } else if old?.state == .done {
                    // Installed just now, even if the scan cannot match it to the entry (a different name and no bundle ID).
                    row.state = .done; row.installedPath = old?.installedPath
                } else if case .failed(let reason)? = old?.state {
                    row.state = .failed(reason: reason)
                }
            }
            return row
        }
    }

    /// Installed means: an app signed by the entry's Team ID that has the entry's bundle ID or the entry's name. An app
    /// with the same bundle ID or name from another team does not count.
    nonisolated static func installedPath(for entry: SelfServiceEntry, in apps: [InstalledApp], teamID: TeamIDReader) -> String? {
        if let wanted = entry.bundleID,
           let match = apps.first(where: { $0.bundleID == wanted && teamID($0.path) == entry.teamID }) { return match.path }
        func named(_ app: InstalledApp) -> Bool {
            let file = (app.bundleFileName as NSString).deletingPathExtension
            return app.name.caseInsensitiveCompare(entry.name) == .orderedSame || file.caseInsensitiveCompare(entry.name) == .orderedSame
        }
        return apps.first { named($0) && teamID($0.path) == entry.teamID }?.path
    }

    // MARK: Uninstalling

    /// The app behind a row that was installed just now, once Updates has found it: its Uninstall… button.
    public func uninstallableApp(for row: SelfServiceRow) -> AppUpdateRow? {
        guard row.state == .done, let path = row.installedPath, let app = updates.row(id: path), updates.offersUninstall(app) else { return nil }
        return app
    }

    /// The app at `path` is in the Bin: it can be installed again.
    private func uninstalled(_ path: String) {
        for id in rows.filter({ $0.installedPath == path }).map(\.id) {
            mutate(id) { $0.state = .available; $0.installedPath = nil; $0.result = nil }
        }
        reloadTask = Task { [weak self] in await self?.reload() }
    }

    // MARK: Install and cancel

    /// A click on Install. Refused (does nothing) while anything else installs, updates, rolls back or recovers.
    public func install(id: String) {
        guard let row = row(id: id), canInstall(row), let entry = row.entry else { return }
        installingID = id
        lastInstallSucceeded = false
        mutate(id) { $0.state = .installing(nil); $0.result = nil; $0.cancelRequested = false }
        updates.launch({ [weak self] in
            guard let self else { return }
            self.lastInstallSucceeded = await self.performInstall(id: id, entry: entry)
        }, then: { [weak self] in
            guard let self else { return }
            self.installingID = nil
            // The new app belongs in Updates now: check again so it appears there, then refresh this list.
            if self.lastInstallSucceeded { self.updates.check() }
            self.reloadTask = Task { [weak self] in await self?.reload() }
        })
    }

    /// Stops the install in progress before anything is moved into place. Nothing is left behind.
    public func cancel() {
        guard let id = installingID, let row = row(id: id), canCancel(row) else { return }
        mutate(id) { $0.cancelRequested = true }
        installTask?.cancel()
    }

    private func performInstall(id: String, entry: SelfServiceEntry) async -> Bool {
        // The catalogue and the disk again, just before installing: only an entry that is still listed and still not
        // installed is installed.
        let read = readCatalogue, scan = scanApps, team = teamID, provider = publicProvider, language = publicCatalogue?.language ?? "en"
        let fromPublic = row(id: id)?.catalogueApp != nil
        let packages = publicCatalogue?.packages
        let (current, installedNow) = await Task.detached { () -> (SelfServiceCatalogue, String?) in
            let catalogue = await Self.listing(read, provider, packages: packages, language: language, fetching: false).catalogue
            guard catalogue.items.contains(where: { $0.id == id && $0.entry == entry }) else { return (catalogue, nil) }
            return (catalogue, Self.installedPath(for: entry, in: await scan().map(\.app), teamID: team))
        }.value
        guard current.items.contains(where: { $0.id == id && $0.entry == entry }) else {
            fail(id, fromPublic ? String(localized: "\(entry.name): the catalogue changed, so nothing was installed.")
                                : String(localized: "\(entry.name): your organisation's catalogue changed, so nothing was installed."))
            return false
        }
        if let installedNow {
            mutate(id) {
                $0.state = .installed; $0.installedPath = installedNow
                $0.result = .init(kind: .info, text: String(localized: "\(entry.name) is already installed. It is in Updates."))
            }
            return false
        }
        if row(id: id)?.cancelRequested == true { cancelled(id, entry); return false }
        let installer = fromPublic ? publicCatalogue?.installer ?? installer : installer
        let progress: UpdateProgressHandler = { [weak self] step in
            Task { @MainActor in self?.applyProgress(step, to: id) }
        }
        let task = Task.detached { () -> FreshInstallReport in
            guard entry.packageApp != nil else { return try await installer.install(entry, progress: progress) }
            guard fromPublic, let packages, let list = await provider?.signedList() else {
                throw InstallRefusal.adminReplaceUnavailable("no signed list or admin helper to install a package with")
            }
            return try await packages.install(entry, list: list, progress: progress)
        }
        installTask = task
        defer { installTask = nil }
        do {
            let report = try await task.value
            mutate(id) {
                $0.state = .done; $0.installedPath = report.path; $0.cancelRequested = false
                $0.result = .init(kind: .success, text: Self.reportText(name: entry.name, report))
            }
            return true
        } catch is CancellationError {
            cancelled(id, entry)
        } catch let refusal as InstallRefusal {
            fail(id, Self.refusalText(name: entry.name, refusal, publicCatalogue: fromPublic))
        } catch {
            fail(id, OutcomeText.line(name: entry.name, status: "refused", from: nil, to: nil, backupFolder: nil,
                                      reason: "internal_error", detail: "\(error)"))
        }
        return false
    }

    private func cancelled(_ id: String, _ entry: SelfServiceEntry) {
        mutate(id) {
            $0.state = .available; $0.cancelRequested = false
            $0.result = .init(kind: .info, text: String(localized: "Cancelled. \(entry.name) was not installed."))
        }
    }

    private func fail(_ id: String, _ text: String) {
        mutate(id) { $0.state = .failed(reason: text); $0.cancelRequested = false; $0.result = .init(kind: .failure, text: text) }
    }

    private func applyProgress(_ progress: UpdateProgress, to id: String) {
        func rank(_ p: UpdateProgress?) -> Int {
            switch p { case nil: return -1; case .downloading?: return 0; case .verifying?: return 1; case .installing?: return 2 }
        }
        mutate(id) { row in
            guard case .installing(let current) = row.state, rank(current) <= rank(progress) else { return }
            row.state = .installing(progress)
        }
    }

    private func mutate(_ id: String, _ change: (inout SelfServiceRow) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        change(&rows[index])
    }

    // MARK: Text

    /// "Example: installed 2.0 (200) in /Users/me/Applications", in the Updates result style.
    @_spi(Testing) nonisolated public static func reportText(name: String, _ report: FreshInstallReport) -> String {
        PlainOutcomeText.installed(name: name, version: report.version, folder: report.folder, leftovers: report.leftovers)
    }

    @_spi(Testing) nonisolated public static func refusalText(name: String, _ refusal: InstallRefusal, publicCatalogue: Bool = false) -> String {
        switch refusal {
        case .adminReplaceUnavailable: return SelfServiceRow.needsHelperText
        case .unresolved where publicCatalogue:
            return String(localized: "\(name) was installed but didn't pass Patched's checks. Don't open it. Move it to the Bin and get it from its developer's website.")
        case .needsAdmin where publicCatalogue: return String(localized: "Patched can't install \(name) without admin rights.")
        case .unsupportedFormat where publicCatalogue: return String(localized: "Patched can't install \(name), because its download is neither a zip nor a disk image.")
        case .needsAdmin: return String(localized: "\(name) needs admin rights, so Self Service can't install it.")
        case .destinationExists: return String(localized: "\(name) is already in your Applications folder, so nothing was changed. Use Updates to keep it up to date.")
        case .unsupportedFormat: return String(localized: "\(name): this download format is not supported by Self Service.")
        default:
            return PlainRefusalText.text(name: name, refusal, installing: true)
        }
    }

    @_spi(Testing) public func waitUntilIdle() async {
        await updates.waitUntilIdle()
        await reloadTask?.value
        await updates.waitUntilIdle()
    }
}

// MARK: What the Available screen lists and offers

/// The one action a row shows: Install, Cancel (while it installs) or nothing.
public enum SelfServiceRowAction: Equatable, Sendable { case install, cancel, none }

extension SelfServiceController {
    /// The rows the Available screen lists: everything in the catalogue that is not already installed, narrowed by the
    /// search text (name, description or category) and, when one is chosen, the category. An app installed just now
    /// stays listed, so its result is not lost, until the next reload.
    public func visibleRows(search: String = "", category: String? = nil) -> [SelfServiceRow] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        return rows.filter { row in
            if row.state == .installed { return false }
            if let category, row.category != category { return false }
            let text = [row.name, row.description, row.category].compactMap { $0 }.joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    /// Which button a row shows. An installing row shows only Cancel (and only while cancelling is possible); a row
    /// that cannot be installed (needs admin, invalid, installed) shows none. Whether Install is enabled is `canInstall`.
    public func action(for row: SelfServiceRow) -> SelfServiceRowAction {
        switch row.state {
        case .available, .failed: return row.entry == nil ? .none : .install
        case .installing: return canCancel(row) ? .cancel : .none
        case .installed, .done, .needsAdmin, .needsHelper, .invalid: return .none
        }
    }

    /// How many apps can be installed now, for the summary line.
    public var installableCount: Int {
        rows.filter { row in
            switch row.state {
            case .available, .failed: return row.entry != nil
            default: return false
            }
        }.count
    }

    public var summaryText: String {
        let count = installableCount
        if catalogueProblem != nil && rows.isEmpty { return String(localized: "Self Service is unavailable.") }
        if isFetching { return String(localized: "Loading the catalogue…") }
        if rows.isEmpty { return String(localized: "No apps available.") }
        if count == 0 { return String(localized: "Nothing left to install.") }
        return count == 1 ? String(localized: "1 app available to install.") : String(localized: "\(count) apps available to install.")
    }

    /// What the list says when it has no rows to show, or nil when it has rows or the problem banner says enough.
    public func emptyStateText(search: String = "", category: String? = nil) -> String? {
        guard hasLoaded, visibleRows(search: search, category: category).isEmpty else { return nil }
        if isPublic {
            if rows.isEmpty { return isFetching ? nil : Self.notLoadedText }
            return visibleRows().isEmpty ? Self.nothingLeftInCatalogueText : Self.noMatchText
        }
        if rows.isEmpty {
            if catalogueProblem != nil { return nil }
            return isManaged ? Self.emptyCatalogueText : Self.notManagedText
        }
        return visibleRows().isEmpty ? Self.nothingLeftText : Self.noMatchText
    }

    @_spi(Testing) public static let installedHereText = String(localized: "Installed. Find it in Updates.")
    @_spi(Testing) public static let emptyCatalogueText = String(localized: "Your organisation hasn't added any apps yet.")
    @_spi(Testing) public static let nothingLeftText = String(localized: "Everything your organisation offers is already installed. Find your apps in Updates.")
    /// Above Patched's own list.
    @_spi(Testing) public static let publicIntroText = String(localized: "Well-known apps you can install. Before it installs one, Patched checks that it is signed by its developer and notarised by Apple.")
    @_spi(Testing) public static let notLoadedText = String(localized: "The catalogue couldn't be loaded. Check your connection and try again.")
    @_spi(Testing) public static let nothingLeftInCatalogueText = String(localized: "You already have every app in the catalogue. Find your apps in Updates.")
    @_spi(Testing) public static let noMatchText = String(localized: "No apps match your search.")
}
