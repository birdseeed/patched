import Foundation
import AppKit
import Combine
import UpdateSources
import UpdateInstaller

// MARK: Seams

/// The installer operations the Updates screen uses. `UpdateInstaller` is the production conformance;
/// tests inject a fake. `update` always goes through the installable-enforcing `update(_:options:)`.
public protocol AppUpdateInstalling: Sendable {
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool) async throws -> AppUpdateReport
    func rollBack(appAt path: String, quitIfRunning: Bool) async throws -> AppUpdateReport
    func recoverUnfinished(quitIfRunning: Bool) async -> AppRecoveryResult
    /// Closes unfinished updates that turn out to be installed and verified, without asking (see
    /// `UpdateInstaller.resolveSettledJournals`). Returns only the ones it closed.
    func resolveSettledUnfinished() async -> AppRecoveryResult
    func allBackups() -> [BackupRecord]
    func unfinishedTransactionCount() -> Int
    /// Journal files that could not be read. The installer refuses every update while one exists.
    func unreadableJournalPaths() -> [String]
    /// The experimental admin path. `admin` is passed only for an explicit click on a row that needs it;
    /// it is ignored unless admin updates are switched on in the installer.
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport
    func rollBack(appAt path: String, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport
    /// As `update(_:quitIfRunning:admin:)`, reporting download, verification and the commit point to `progress`.
    /// Cancelling the calling task stops the update before the commit point and leaves nothing behind.
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?,
                progress: UpdateProgressHandler?) async throws -> AppUpdateReport
    /// How many apps have a backup and how much space the backups folder uses. Walks the folder: call it off the main actor.
    func backupUsage() -> (apps: Int, bytes: Int64)
    /// Deletes backups made before `cutoff` (all of them for nil), under the installer's safety rules.
    func deleteBackups(olderThan cutoff: Date?) -> BackupCleanupResult
    /// The folder the backups live in, for Show in Finder. nil when the state folders are unavailable.
    var backupsFolder: String? { get }
    /// Replaces an App Store copy with its developer's own version, for a person's choice of that one app.
    func moveFromAppStore(_ swap: AppStoreSwap, appAt path: String, quitIfRunning: Bool,
                          progress: UpdateProgressHandler?) async throws -> AppUpdateReport
    /// Moves one app to the Bin, for a person's choice of that one app.
    func uninstall(appAt path: String, quitIfRunning: Bool) async throws -> AppUninstallReport
}

extension AppUpdateInstalling {
    public func resolveSettledUnfinished() async -> AppRecoveryResult { AppRecoveryResult(entries: []) }
    /// Installers that cannot move an App Store app refuse to.
    public func moveFromAppStore(_ swap: AppStoreSwap, appAt path: String, quitIfRunning: Bool,
                                 progress: UpdateProgressHandler?) async throws -> AppUpdateReport {
        throw InstallRefusal.adminReplaceUnavailable("this installer cannot move App Store apps")
    }
    public func uninstall(appAt path: String, quitIfRunning: Bool) async throws -> AppUninstallReport {
        throw InstallRefusal.notInstallable("this installer cannot uninstall apps")
    }
    /// Installers without backups report none and delete nothing.
    public func backupUsage() -> (apps: Int, bytes: Int64) { (0, 0) }
    public func deleteBackups(olderThan cutoff: Date?) -> BackupCleanupResult { BackupCleanupResult() }
    public var backupsFolder: String? { nil }
    /// Installers that report no progress just install.
    public func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?,
                       progress: UpdateProgressHandler?) async throws -> AppUpdateReport {
        try await update(outcome, quitIfRunning: quitIfRunning, admin: admin)
    }
    /// Installers without an admin path simply never use one.
    public func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        try await update(outcome, quitIfRunning: quitIfRunning)
    }
    public func rollBack(appAt path: String, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        try await rollBack(appAt: path, quitIfRunning: quitIfRunning)
    }
}

/// Plain values mirroring `InstallReport`, so fakes can be built without the installer's internal initialisers.
public struct AppUpdateReport: Sendable, Equatable {
    /// `installed`, `dry_run_passed` or `rolled_back`, as `OutcomeText` expects.
    public let status: String
    public let fromVersion: String
    public let toVersion: String
    public let backupFolder: String?
    public let leftovers: [String]
    /// Set by the experimental admin path, for example "installed with admin rights".
    public let note: String?
    public init(status: String, fromVersion: String, toVersion: String, backupFolder: String? = nil, leftovers: [String] = [],
                note: String? = nil) {
        self.status = status; self.fromVersion = fromVersion; self.toVersion = toVersion
        self.backupFolder = backupFolder; self.leftovers = leftovers; self.note = note
    }
    init(_ report: InstallReport) {
        self.init(status: report.status.rawValue, fromVersion: report.fromVersion, toVersion: report.toVersion,
                  backupFolder: report.backupFolder, leftovers: report.leftovers, note: report.note)
    }
}

/// What the backups folder holds.
public struct BackupUsage: Sendable, Equatable {
    public let apps: Int
    public let bytes: Int64
    public init(apps: Int, bytes: Int64) { self.apps = apps; self.bytes = bytes }
    /// The size in the same units Finder uses, shared by the Space used row and the delete confirmation.
    public var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    /// The value for the "Space used" row: "2.1 GB (3 apps)", "120 MB" when only Patched's own backup exists
    /// (no app count to show), or "None". The label lives in the view, so the value reads as a form row.
    public var valueText: String {
        if apps == 0 && bytes == 0 { return String(localized: "None") }
        if apps == 0 { return sizeText }
        let size = sizeText
        return apps == 1 ? String(localized: "\(size) (1 app)") : String(localized: "\(size) (\(apps) apps)")
    }
    public var isEmpty: Bool { apps == 0 && bytes == 0 }
}

public struct AppRecoveryResult: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let targetPath: String
        public let result: Result<RecoveryOutcome, InstallRefusal>
        public let leftovers: [String]
        /// The app the journal was for, so its history line can be marked resolved.
        public let bundleID: String?
        public init(targetPath: String, result: Result<RecoveryOutcome, InstallRefusal>, leftovers: [String] = [],
                    bundleID: String? = nil) {
            self.targetPath = targetPath; self.result = result; self.leftovers = leftovers; self.bundleID = bundleID
        }
    }
    public let entries: [Entry]
    public let unreadable: [String]
    public init(entries: [Entry], unreadable: [String] = []) { self.entries = entries; self.unreadable = unreadable }
}

extension UpdateInstaller: AppUpdateInstalling {
    public func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool) async throws -> AppUpdateReport {
        try await update(outcome, quitIfRunning: quitIfRunning, admin: nil)
    }
    public func rollBack(appAt path: String, quitIfRunning: Bool) async throws -> AppUpdateReport {
        try await rollBack(appAt: path, quitIfRunning: quitIfRunning, admin: nil)
    }
    public func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        // The installable-enforcing API; the installer refuses anything not installable.
        AppUpdateReport(try await update(outcome, options: UpdateOptions(quitIfRunning: quitIfRunning, dryRun: false), admin: admin))
    }
    public func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?,
                       progress: UpdateProgressHandler?) async throws -> AppUpdateReport {
        AppUpdateReport(try await update(outcome, options: UpdateOptions(quitIfRunning: quitIfRunning, dryRun: false), admin: admin,
                                         progress: progress))
    }
    public func rollBack(appAt path: String, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        AppUpdateReport(try await rollback(appAt: path, quitIfRunning: quitIfRunning, admin: admin))
    }
    public func recoverUnfinished(quitIfRunning: Bool) async -> AppRecoveryResult {
        let result = await recover(quitIfRunning: quitIfRunning)
        return AppRecoveryResult(entries: result.reports.map {
            .init(targetPath: $0.targetPath, result: $0.result, leftovers: $0.leftovers, bundleID: $0.bundleID)
        }, unreadable: result.unreadable)
    }
    public func resolveSettledUnfinished() async -> AppRecoveryResult {
        AppRecoveryResult(entries: await resolveSettledJournals().map {
            .init(targetPath: $0.targetPath, result: $0.result, leftovers: $0.leftovers, bundleID: $0.bundleID)
        })
    }
    public func allBackups() -> [BackupRecord] { backups(bundleID: nil) }
    public var backupsFolder: String? { locations.backups }
    public func unfinishedTransactionCount() -> Int { JournalStore(directory: locations.transactions).unfinished().count }
}

/// One installed app as scanned: what the checker needs, plus the display icon.
public struct AppUpdateScannedApp: Sendable {
    public let app: InstalledApp
    public let icon: LocalInstalledIcon?
    public init(app: InstalledApp, icon: LocalInstalledIcon?) { self.app = app; self.icon = icon }
}

public typealias AppUpdateScan = @Sendable () async -> [AppUpdateScannedApp]
/// Throws when the check cannot be made at all (for example the catalogue file is unreadable).
public typealias AppUpdateCheck = @Sendable ([InstalledApp]) async throws -> [AppCheckOutcome]
/// Rescans one app on disk and checks it afresh; nil when it is no longer there. Used immediately
/// before an install, and after anything that changes an app.
public typealias AppUpdateRecheck = @Sendable (String) async throws -> AppCheckOutcome?
/// Reads the catalogue; returns why it cannot be used, or nil when it is fine.
public typealias AppUpdateCatalogueProbe = @Sendable () -> String?
/// Adds (`ignored` true) or removes the catalogue's ignore entry for a bundle ID. Throws a `CatalogueError` with a
/// message for the user when the catalogue cannot be changed safely.
public typealias AppUpdateCatalogueEdit = @Sendable (_ bundleID: String, _ ignored: Bool) throws -> Void
/// The update sources the user's own catalogue names, by bundle ID. Empty when it cannot be read.
public typealias AppUpdateSourcesRead = @Sendable () -> [String: UpdateSource]
/// Rescans one app on disk and checks it against one source, without saving anything; nil when the app is gone.
public typealias AppUpdateSourceTrial = @Sendable (_ path: String, _ source: UpdateSource) async throws -> AppCheckOutcome?
/// Sets the user's own update source for a bundle ID, or removes it (nil). Throws as `AppUpdateCatalogueEdit` does.
public typealias AppUpdateSourceEdit = @Sendable (_ bundleID: String, _ source: UpdateSource?) throws -> Void
/// Rescans one app on disk and returns the checker's reasoning for it (`patched check --explain`); nil when the app
/// is no longer there. Used only by a click on Report Missing App.
public typealias AppUpdateExplain = @Sendable (String) async throws -> [String]?

extension InstalledApp {
    /// The one mapping from an inventory observation, shared by the app and the command line.
    public init(observation app: LocalApplicationObservation) {
        self.init(name: app.displayName, path: app.path, bundleID: app.claimedBundleIdentifier,
                  shortVersion: app.claimedShortVersion, build: app.claimedBuild,
                  sparkleFeed: app.vendorMetadata.sparkleFeedURL,
                  sparkleFeedRejected: app.vendorMetadata.sparkleFeedURL == nil && app.vendorMetadata.sparkleDisposition == .malformed,
                  electronConfig: app.vendorMetadata.electronConfigBytes,
                  isAppStore: FileManager.default.fileExists(atPath: app.path + "/Contents/_MASReceipt"),
                  isWrappedIOSApp: app.isWrappedIOSApp,
                  sparklePublicEDKey: app.vendorMetadata.sparklePublicEDKey,
                  isBackgroundOnly: app.vendorMetadata.backgroundOnly,
                  applicationINI: app.vendorMetadata.applicationINIBytes, hasTestMarker: app.vendorMetadata.testMarker)
    }
}

// MARK: Row model

public struct AppUpdateRow: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case pending
        case upToDate
        case updateAvailable
        /// An update exists but the source is not confirmed (for example a filename-only Homebrew match).
        case notInstallable
        case packageUnsupported
        case noSource
        /// An update exists but the Mac App Store owns installing it. Patched only points the user there.
        case appStoreUpdate
        /// The user skipped the version on offer (see `SkippedVersions`), so nothing installs, counts or announces it.
        case skipped
        case refused(String)
        /// A rollback changed the installed version; a fresh check is needed.
        case needsRecheck
        /// An update exists, but the organisation holds this app or pins it below that version (`hold`). Its own status,
        /// so every place that offers, counts, announces or installs updates leaves it alone.
        case held
    }
    public enum Activity: Equatable, Sendable { case idle, checking, updating, rollingBack, moving, uninstalling }
    /// How an update would be installed. Anything but `standard` exists only with admin updates switched on.
    public enum Privilege: Equatable, Sendable {
        case standard
        /// The app needs admin rights to replace; macOS asks once for this update.
        case admin
        /// A `.pkg` handed to Apple's Installer.
        case installer
        /// The app is owned by the system, so Patched cannot replace it, but its developer publishes a signed
        /// installer package (`VendorPackages`): Apple's Installer installs that instead and asks for the password.
        case vendorPackage
    }
    public enum ResultKind: Equatable, Sendable { case success, info, failure }
    public struct Result: Equatable, Sendable {
        public let kind: ResultKind
        public let text: String
        /// What the row says instead while another update or a run is still going, when `text` names a button that is
        /// disabled until then. History keeps `text`.
        public var whileBusy: String? = nil
    }

    public var id: String { path }
    public let name: String
    public let path: String
    public let bundleID: String?
    /// The app is a `LSBackgroundOnly` helper with no icon of its own. The lists hide it unless there is an update to show.
    public internal(set) var isBackgroundOnly = false
    public let icon: LocalInstalledIcon?
    public internal(set) var installedVersion: String
    public internal(set) var latestVersion: String?
    /// The installed display version alone (no build), for compact places such as the menu. nil after an
    /// install until the next check, when `installedVersion` is shown instead.
    public internal(set) var installedDisplayVersion: String?
    /// Source kind, with "?" appended for a low-confidence match.
    public let source: String
    public internal(set) var status: Status
    public internal(set) var activity: Activity
    public internal(set) var result: Result?
    /// Version a rollback would restore, when a backup exists.
    public internal(set) var rollbackVersion: String?
    /// The last update came from an installer package, so there is no Roll back; the row says so instead.
    public internal(set) var rollbackUnsupported = false
    /// Set when the last check could not reach the network for this app, so the status and offer above are the
    /// previous check's, kept rather than replaced by an error. Cleared by the next check that gets an answer.
    public internal(set) var recheckNote: String?
    /// While an update runs: the download, then verification, then the commit point. nil before the download starts.
    public internal(set) var progress: UpdateProgress?
    /// Cancel was pressed; the update is stopping.
    public internal(set) var cancelRequested = false
    /// Set while an update that will quit this open app is still downloading or verifying: the app stays open until
    /// the new version is ready to install, so the row says so rather than look as if the quit was ignored.
    public internal(set) var quitsWhenReady = false
    /// The note shown under the progress while `quitsWhenReady` holds.
    public var quitNote: String? {
        guard quitsWhenReady, !cancelRequested, let progress else { return nil }
        switch progress {
        case .downloading, .verifying: return String(localized: "\(name) stays open until the update is ready, then quits and reopens.")
        case .installing: return nil
        }
    }
    public static let offlineRecheckNote = String(localized: "Couldn't re-check (offline)")
    public static let rollbackUnsupportedCaption = String(localized: "Roll back isn't supported for installer packages.")
    public internal(set) var privilege: Privilege = .standard
    /// The app needs admin rights to replace and the experimental admin path is off, so Patched cannot update
    /// it. The row offers "Open <app>" instead of Update, for the app's own updater.
    public internal(set) var needsManualAdmin = false
    internal var outcome: AppCheckOutcome?
    /// Set only on Patched's own row when a newer Patched release has been announced. Notify-only: the row
    /// stays a no-source row, so it is never installable and never part of Update All.
    public internal(set) var selfUpdateVersion: String?
    /// The update on offer is new, and Update All and automatic updates leave it alone until then (see
    /// `AppUpdateWait`). The row's own Update Now still installs it. nil: it does not wait.
    public internal(set) var waitingUntil: Date?
    /// The organisation's policy that stops the update on offer. Set exactly when `status` is `.held`.
    public internal(set) var hold: AppPolicy?
    public var isHeld: Bool { status == .held }
    /// The update skips the wait: the developer marks it critical, or it is a known security fix.
    public internal(set) var fastLane: AppUpdateFastLane?
    /// A skipped version that is marked critical or fixes a security problem.
    public internal(set) var skippedSecurityFix = false
    /// An update Update All and automatic updates are still waiting to install.
    public var isWaiting: Bool { waitingUntil != nil && status == .updateAvailable }
    /// "New version. Update All and automatic updates wait until 12 Dec, 14:36. …" for a waiting row.
    public func waitText(locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard isWaiting, let waitingUntil else { return nil }
        let when = Self.waitDateText(waitingUntil, locale: locale, timeZone: timeZone)
        return String(localized: "New version. Update All and automatic updates wait until \(when). Update Now installs it straight away.")
    }
    /// "12 Dec, 14:36", in the user's locale.
    static func waitDateText(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).day().month(.abbreviated).hour().minute())
    }

    /// "Downloading 12.3 of 48.0 MB", String(localized: "Verifying…") or String(localized: "Installing…") while an update runs; nil before it reports anything.
    public var progressText: String? {
        if cancelRequested { return String(localized: "Cancelling…") }
        guard let progress else { return nil }
        switch progress {
        case .downloading(let received, let expected): return Self.downloadText(received: received, expected: expected)
        case .verifying: return String(localized: "Verifying…")
        case .installing: return String(localized: "Installing…")
        }
    }
    /// Fraction downloaded (0...1), when the total is known; nil otherwise.
    public var downloadFraction: Double? {
        guard case .downloading(let received, let expected?)? = progress, expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }
    /// "Downloading 12.3 of 48.0 MB" with a known total, "Downloading 12.3 MB" without. Both numbers share the total's unit.
    public static func downloadText(received: Int64, expected: Int64?, locale: Locale = .current) -> String {
        func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1)).locale(locale)) }
        let units: [(String, Double)] = [("GB", 1e9), ("MB", 1e6), ("KB", 1e3)]
        let basis = Double(expected ?? received)
        let (name, size) = units.first { basis >= $0.1 } ?? ("KB", 1e3)
        if let expected, expected > 0 {
            let got = number(Double(min(received, expected)) / size), total = number(Double(expected) / size)
            return String(localized: "Downloading \(got) of \(total) \(name)")
        }
        let got = number(Double(received) / size)
        return String(localized: "Downloading \(got) \(name)")
    }

    public var hasUpdate: Bool { status == .updateAvailable }
    /// The update on offer is a major upgrade (it may need a new or paid licence). It is shown and can be installed
    /// with a click on this row after a confirmation, but never by Update All or an automatic run.
    public var majorUpgrade: MajorUpgrade? { status == .updateAvailable ? outcome?.majorUpgrade : nil }
    public var isMajorUpgrade: Bool { majorUpgrade != nil }
    /// An App Store update: shown with Open in App Store, never installed by Patched.
    public var isAppStoreUpdate: Bool { status == .appStoreUpdate }
    /// An App Store app whose status Patched could not confirm (the public lookup lacks it or lists another version).
    public var isAppStoreUnconfirmed: Bool { status == .noSource && outcome?.noSourceReason == .appStoreNotListed }
    /// Rows that offer Open in App Store: Patched only opens the App Store, it never installs these apps.
    public var canOpenInAppStore: Bool { isAppStoreUpdate || isAppStoreUnconfirmed }
    /// What the automatic run may install: a plain update to an ordinary app. Never Patched itself, an installer
    /// package, an app that needs admin rights, a hidden app or a Mac App Store app. (Patched's own opt-in automatic
    /// update is not a row: it goes through the self-update path, see `installSelfUpdateAutomatically`.)
    var isAutomaticallyInstallable: Bool {
        status == .updateAvailable && privilege == .standard && !needsManualAdmin && !isPatchedItself && !isIgnored
            && !isAppStoreUpdate && !isHiddenBackgroundHelper && outcome?.installable == true && !isMajorUpgrade
            && waitingUntil == nil
    }
    /// Patched's own row: it is never hidden from the lists.
    var isPatchedItself: Bool { bundleID == NoSourceReason.patchedBundleID || outcome?.noSourceReason == .thisApp }
    /// The user's catalogue says to ignore (hide) this app: nothing is looked up for it and it is not listed under Updates.
    public var isIgnored: Bool { status == .noSource && outcome?.noSourceReason == .ignored }
    /// The row shows an Update (or Open <App>) button, so Roll back moves into its … menu.
    public var offersUpdateAction: Bool {
        status == .updateAvailable || status == .notInstallable || status == .packageUnsupported
    }
    /// The row's Update button.
    public var updateActionTitle: String {
        switch privilege {
        // The ellipsis: a confirmation follows.
        case .standard where isMajorUpgrade: return String(localized: "Upgrade…")
        // Update All and automatic updates are waiting; this click doesn't.
        case .standard where isWaiting: return String(localized: "Update Now")
        case .standard: return String(localized: "Update")
        case .admin: return String(localized: "Update (admin)")
        case .installer: return String(localized: "Update (installer)")
        // The ellipsis: Apple's Installer window and a password prompt follow.
        case .vendorPackage: return String(localized: "Update…")
        }
    }
    public var canRollBack: Bool { rollbackVersion != nil }
    /// "1.0 → 2.0" when a different version is on offer, else the installed version.
    public var versionChange: String {
        if let latest = latestVersion, latest != installedVersion { return installedVersion + " → " + latest }
        return installedVersion
    }
    /// Short note for lists where the row is not a plain installable update.
    public var kindNote: String? {
        if isHeld { return String(localized: "Held") }
        if isAppStoreUpdate { return String(localized: "App Store") }
        if status == .packageUnsupported { return String(localized: "Installer package") }
        if status == .notInstallable {
            switch outcome?.edSignatureBlock {
            case .keyMalformed?: return String(localized: "Bad key")
            case .signatureMissing?, .signatureMalformed?: return String(localized: "No valid signature")
            case nil: return String(localized: "Unconfirmed")
            }
        }
        if needsManualAdmin || privilege == .admin || privilege == .vendorPackage { return String(localized: "Needs admin") }
        if isMajorUpgrade { return String(localized: "Upgrade") }
        if isWaiting { return String(localized: "Waiting") }
        return nil
    }
    public var openAppActionTitle: String { String(localized: "Open \(name)") }
    public static let needsAdminCaption = String(localized: "Needs admin rights. Open the app and use its own updater.")
    /// The status line of a major upgrade. Update All and automatic updates leave these alone.
    public static func upgradeText(_ upgrade: MajorUpgrade) -> String {
        switch upgrade {
        case .developerMarked, .newMajorVersion:
            return String(localized: "Upgrade available: a new major version, which may need a new licence. Update All leaves it for you.")
        case .leavesTrack(.longTerm):
            return String(localized: "Upgrade available: the regular version, in place of your long-term version. Update All leaves it for you.")
        case .leavesTrack(.test):
            return String(localized: "Upgrade available: the regular version, in place of your test version. Update All leaves it for you.")
        case .informational:
            return String(localized: "Upgrade available. The developer asks you to read about this release before installing it. Update All leaves it for you.")
        }
    }
    /// The secondary line on a row that updates through the developer's installer package.
    public static let vendorPackageCaption = String(localized: "Opens Apple's Installer, which asks for your password.")
    /// The one-time fix for a needs-admin row with no developer package route.
    public static let needsAdminHelp = String(localized: "Patched can't replace apps owned by the system. Replacing it once with a copy downloaded from the developer lets Patched update it without a password.")
    /// The row's extra secondary line about admin rights: how a routed row installs, or the one-time fix for one
    /// Patched cannot update. nil for every other row.
    public var adminHelpText: String? {
        guard status == .updateAvailable else { return nil }
        if privilege == .vendorPackage { return Self.vendorPackageCaption }
        if needsManualAdmin { return Self.needsAdminHelp }
        return nil
    }

    public var statusText: String {
        switch status {
        case .pending: return String(localized: "Checking…")
        case .upToDate: return String(localized: "Up to date")
        case .updateAvailable:
            if let upgrade = majorUpgrade, privilege == .standard, !needsManualAdmin { return Self.upgradeText(upgrade) }
            switch privilege {
            case .standard: return String(localized: "Update available")
            case .admin: return String(localized: "Update available. Needs admin rights: macOS asks for your password for this update.")
            case .installer: return String(localized: "Update available as an installer package. Apple's Installer will open and ask for your password.")
            case .vendorPackage: return String(localized: "Update available. Needs admin rights.")
            }
        case .notInstallable:
            if let block = outcome?.edSignatureBlock { return PlainCheckText.text(block) }
            return String(localized: "Update found, but Patched can't confirm where it comes from, so it won't install it. Update it from the app itself.")
        case .packageUnsupported: return String(localized: "Installer package updates are turned off")
        case .appStoreUpdate: return String(localized: "Update in the App Store")
        case .skipped: return String(localized: "Skipping \(latestVersion ?? "?"). Patched will offer the next version.")
        case .noSource:
            if let selfUpdateVersion, outcome?.noSourceReason == .thisApp { return String(localized: "Update to \(selfUpdateVersion)") }
            return outcome?.noSourceReason?.rowLabel ?? String(localized: "No update source")
        case .refused(let message): return String(localized: "Can't check: \(message)")
        case .needsRecheck: return String(localized: "Check again to refresh.")
        case .held:
            guard let version = hold?.maxVersionText else { return String(localized: "Held by your organisation") }
            return String(localized: "Your organisation allows updates up to version \(version)")
        }
    }
}

extension NoSourceReason {
    /// The row's status line for an app with no update source.
    var rowLabel: String {
        switch self {
        case .noPublicFeed: return String(localized: "No public update feed")
        case .appStoreNotListed: return String(localized: "Updates through the App Store")
        case .ignored: return String(localized: "Hidden")
        case .updatedElsewhere: return String(localized: "Updated with another app or its developer's tool")
        case .thisApp: return String(localized: "This app")
        case .unknownTrack: return String(localized: "Can't tell if this is the regular or ESR version")
        }
    }
}

/// A newer Patched release, validated by `PatchedReleaseChecker`. Shown in the menu, the Updates view and
/// Patched's own row; "Download" opens `url` (the release page) on a click and does nothing else. When the
/// release carries its signed zip (`assets`), "Update" asks for confirmation and then installs it.
public struct SelfUpdate: Equatable, Sendable {
    public let version: String
    public let url: URL
    /// The signed zip and its signature; nil for a release that can only be downloaded by hand.
    public let assets: PatchedReleaseAssets?
    public init(version: String, url: URL, assets: PatchedReleaseAssets? = nil) {
        self.version = version; self.url = url; self.assets = assets
    }
    /// This version's notes on the website. GitHub's release body is untrusted and never read, so the link is
    /// built from a fixed base and the version alone; a version that is not dotted digits gives no link.
    public var releaseNotesURL: URL? { PatchedReleaseNotes.url(for: version) }
    public var text: String { String(localized: "Patched \(version) is available") }
    /// Identity for "have I told the user about this" (one notification per new version).
    @_spi(Testing) public var key: String { "im.patched.self-update\u{1F}" + version }
}

/// One lookup of Patched's own latest release. At most one request per call.
public typealias SelfUpdateCheck = @Sendable () async -> PatchedReleaseResult

/// What Patched's own release lookup answered, and which check (`AppUpdatesController.checkGeneration`) it belonged
/// to. The automatic self-update acts only on a `.newer` answer of the very check its run came from.
public struct SelfLookupAnswer: Equatable, Sendable {
    public let generation: Int
    public let result: PatchedReleaseResult
}

/// Installs a signed Patched release over the running app, then reopens it. `SelfUpdater` in production;
/// tests use a fake. Only two entries reach it, both through the same `startSelfInstall`: `confirmSelfUpdate()`
/// (a confirmed click) and `installSelfUpdateAutomatically(version:fingerprint:checkGeneration:)` (the scheduled run, only with "Also update
/// Patched itself" on and the release known here for at least 24 hours).
public protocol SelfInstalling: Sendable {
    func install(_ release: PatchedRelease, progress: @escaping @Sendable (SelfUpdateStep) -> Void) async throws -> SelfUpdateReport
    /// Starts the new Patched (it waits for this process to quit). Throws if it could not be started.
    func relaunch(_ report: SelfUpdateReport) throws
}

/// Where updating Patched itself has got to. Shown beside "Patched X is available".
public enum SelfInstallState: Equatable, Sendable {
    case idle
    /// Waiting for the user to confirm; nothing has been downloaded.
    case confirming(version: String)
    case working(version: String, step: SelfUpdateStep)
    case reopening(version: String)
    case failed(String)

    public var text: String? {
        switch self {
        case .idle: return nil
        case .confirming(let version): return String(localized: "Update Patched to \(version)? Patched will quit and reopen.")
        case .working(let version, .downloading): return String(localized: "Downloading Patched \(version)…")
        case .working(_, .verifying): return String(localized: "Checking the release signature…")
        case .working(let version, .installing): return String(localized: "Installing Patched \(version)…")
        case .reopening(let version): return String(localized: "Reopening Patched \(version)…")
        case .failed(let message): return message
        }
    }
    public var isConfirming: Bool { if case .confirming = self { return true }; return false }
    public var isFailed: Bool { if case .failed = self { return true }; return false }
    public var isBusy: Bool {
        switch self { case .working, .reopening: return true; default: return false }
    }
}

public struct AppUpdateQuitConfirmation: Equatable, Sendable {
    public enum Action: Equatable, Sendable { case update, rollback, recover, updateOpen }
    public let path: String
    public let action: Action
    /// For `.updateOpen`: the apps an Update All run skipped because they were open, in run order.
    public let paths: [String]
    public let message: String
    /// The controller state this confirmation was raised in; any later check, action or row change voids it.
    let epoch: Int
    let installedVersion: String?
    /// The update being confirmed is a major upgrade the user already said yes to.
    let allowUpgrade: Bool

    init(path: String, action: Action, paths: [String] = [], message: String, epoch: Int, installedVersion: String?,
         allowUpgrade: Bool = false) {
        self.path = path; self.action = action; self.paths = paths; self.message = message
        self.epoch = epoch; self.installedVersion = installedVersion; self.allowUpgrade = allowUpgrade
    }
}

/// "Upgrade <app>?": asked before a major upgrade is installed from its row.
public struct AppUpgradeConfirmation: Equatable, Sendable {
    public let path: String
    public let name: String
    public let upgrade: MajorUpgrade
    public let from: String
    public let to: String
    /// The controller state this confirmation was raised in; any later check, action or row change voids it.
    let epoch: Int

    public var title: String { String(localized: "Upgrade \(name) to \(to)?") }
    public var message: String {
        switch upgrade {
        case .informational:
            return String(localized: "The developer marks \(to) as a release to read about before installing. Patched won't install it as part of Update All or automatic updates.")
        case .leavesTrack(.longTerm):
            return String(localized: "You have a long-term version (\(from)). This replaces it with the regular version (\(to)). Patched won't install it as part of Update All or automatic updates.")
        case .leavesTrack(.test):
            return String(localized: "You have a test version (\(from)). This replaces it with the regular version (\(to)). Patched won't install it as part of Update All or automatic updates.")
        case .developerMarked, .newMajorVersion:
            return String(localized: "This is a new major version (\(from) to \(to)). It may need a new or paid licence, so check with the developer first. Patched won't install it as part of Update All or automatic updates.")
        }
    }
}

/// Progress of an Update All run: apps finished, apps in the run, and whether Stop was chosen.
public struct UpdateAllProgress: Equatable, Sendable {
    public var done: Int
    public let total: Int
    public var stopping: Bool
    public var text: String {
        stopping ? String(localized: "Stopping after this app…") : String(localized: "Updating \(min(done + 1, total)) of \(total)…")
    }
}

/// What an Update All run did. The summary notification is built from this.
public struct UpdateAllSummary: Equatable, Sendable {
    public let updated: Int, failed: Int, skippedOpen: Int, needsAdmin: Int, stopped: Int
    /// App Store updates Patched pointed the user to by opening the App Store (it never installs them).
    public let appStore: Int
    /// App Store updates on offer when the App Store could not be opened at all.
    public let appStoreFailed: Int
    /// Scoped runs only: apps whose offer, on recheck, was no longer the one the notification advertised.
    public let changed: Int
    /// The paths skipped because the app was open, in run order. Not part of `text`. Empty when Stop was chosen.
    public let openPaths: [String]
    /// Enforced updates for open apps (all 0 when they are off). Of `skippedOpen`, the apps Patched will ask to quit.
    public let waitingToQuit: Int
    /// Not Now answers, each using one deferral.
    public let deferred: Int
    /// Of `updated`, the apps quit and updated with no deferrals left.
    public let quitAfterFinalDeferral: Int
    /// Apps asked to quit that stayed open; they were left running. Not counted in `failed`.
    public let couldNotQuit: Int
    public init(updated: Int, failed: Int, skippedOpen: Int, needsAdmin: Int, stopped: Int = 0, changed: Int = 0,
                appStore: Int = 0, appStoreFailed: Int = 0, openPaths: [String] = [], waitingToQuit: Int = 0,
                deferred: Int = 0, quitAfterFinalDeferral: Int = 0, couldNotQuit: Int = 0) {
        self.openPaths = openPaths
        self.updated = updated; self.failed = failed; self.skippedOpen = skippedOpen
        self.needsAdmin = needsAdmin; self.stopped = stopped; self.changed = changed; self.appStore = appStore
        self.appStoreFailed = appStoreFailed
        self.waitingToQuit = waitingToQuit; self.deferred = deferred
        self.quitAfterFinalDeferral = quitAfterFinalDeferral; self.couldNotQuit = couldNotQuit
    }
    private static func apps(_ n: Int) -> String { n == 1 ? String(localized: "1 app") : String(localized: "\(n) apps") }
    /// "Updated 3 apps; 1 skipped because it is open; 1 needs admin"
    public var text: String {
        let onlyAppStore = appStore + appStoreFailed > 0 && updated == 0 && failed == 0 && skippedOpen == 0 && needsAdmin == 0
            && stopped == 0 && changed == 0 && couldNotQuit == 0
        var parts = onlyAppStore ? [] : [String(localized: "Updated \(Self.apps(updated))")]
        if failed > 0 { parts.append(String(localized: "\(failed) failed")) }
        if quitAfterFinalDeferral > 0 { parts.append(String(localized: "\(quitAfterFinalDeferral) quit after the final deferral")) }
        // Apps Patched will ask to quit are named as such; the rest of the open apps as before.
        let plainOpen = skippedOpen - waitingToQuit
        if plainOpen > 0 { parts.append(plainOpen == 1 ? String(localized: "\(plainOpen) skipped because it is open")
                                       : String(localized: "\(plainOpen) skipped because they are open")) }
        if waitingToQuit > 0 { parts.append(waitingToQuit == 1 ? String(localized: "1 open, Patched will ask you to quit it")
                                            : String(localized: "\(waitingToQuit) open, Patched will ask you to quit them")) }
        if deferred > 0 { parts.append(String(localized: "\(deferred) deferred")) }
        if couldNotQuit > 0 { parts.append(couldNotQuit == 1 ? String(localized: "1 couldn't quit and is waiting for you")
                                           : String(localized: "\(couldNotQuit) couldn't quit and are waiting for you")) }
        if needsAdmin > 0 { parts.append(needsAdmin == 1 ? String(localized: "\(needsAdmin) needs admin") : String(localized: "\(needsAdmin) need admin")) }
        if changed > 0 { parts.append(String(localized: "\(changed) changed since the notification, not installed")) }
        if stopped > 0 { parts.append(String(localized: "\(stopped) not attempted after Stop")) }
        if appStore > 0 { parts.append(String(localized: "\(appStore) to update in the App Store")) }
        if appStoreFailed > 0 { parts.append(String(localized: "couldn't open the App Store for \(appStoreFailed)")) }
        return parts.joined(separator: "; ")
    }
}

/// An Update All request that arrived while no check result was ready to act on.
struct QueuedUpdateAll {
    let keys: Set<String>?
    let onFinished: (@MainActor (UpdateAllSummary) -> Void)?
    /// Called when the request is abandoned without running (check failed or cancelled, or nothing in scope).
    let onDropped: (@MainActor () -> Void)?
}

public enum AppUpdatesPhase: Equatable, Sendable { case idle, checking }

/// Shown while Apple's Installer is open for a `.pkg` update (experimental admin path).
public struct AppUpdateInstallerWait: Equatable, Sendable {
    public let path: String
    public let name: String
    public let message: String
}

/// How a check ended, reported to the background scheduler (which only ever notifies).
enum AppCheckRunOutcome: Equatable { case succeeded, failed, cancelled }

// MARK: Controller

/// The three ways the controller reaches the user's own update sources. Absent in fixtures that don't need them.
public struct UpdateSourceEditing: Sendable {
    let read: AppUpdateSourcesRead
    let trial: AppUpdateSourceTrial
    let edit: AppUpdateSourceEdit
    public init(read: @escaping AppUpdateSourcesRead, trial: @escaping AppUpdateSourceTrial, edit: @escaping AppUpdateSourceEdit) {
        self.read = read; self.trial = trial; self.edit = edit
    }
}

/// The open "Add Update Source" sheet.
public struct UpdateSourceSheet: Identifiable, Equatable, Sendable {
    public let id = UUID()
    /// The app's row.
    let path: String
    let bundleID: String
    public let name: String
    /// The source the user gave this app earlier.
    public let current: UpdateSource?
    /// Looking the pasted source up, or saving.
    public internal(set) var isBusy = false
    public internal(set) var problem: String?
}

/// Runs the same pipeline as the command line (scan, check, install) behind the Updates screen.
/// Construction does no work. Checks run off the main actor, one at a time; installs, rollbacks and
/// recovery run one at a time too. Updates always go through the installer's installable-enforcing API
/// using a fresh rescan of the one app, and a running app is only ever asked to quit after an explicit
/// confirmation.
@MainActor public final class AppUpdatesController: ObservableObject {
    @Published public private(set) var phase: AppUpdatesPhase = .idle
    @Published public internal(set) var rows: [AppUpdateRow] = []
    @Published public private(set) var isWorking = false
    @Published public private(set) var hasChecked = false
    /// When the last check finished successfully (this session). For the menu's String(localized: "Up to date") line.
    @Published public private(set) var lastCheckedAt: Date?
    /// Where rows and the menu get app icons. Tests replace it with a fake.
    public var iconProvider: AppIconProviding = WorkspaceAppIconProvider.shared
    /// A row the menu asked the Updates window to bring into view. Cleared by the view once shown.
    @Published public var focusedRowID: String?
    /// Bumped on every menu selection, so picking the same app again still scrolls back to it.
    @Published public private(set) var focusRequest = 0
    public func focus(rowID: String) { focusedRowID = rowID; focusRequest &+= 1 }
    @Published public private(set) var summary: String = String(localized: "Choose Check for Updates to look for newer versions.")
    @Published public private(set) var notice: String?
    @Published public private(set) var catalogueError: String?
    /// The last Hide or Unhide failure, shown on both Updates and Applications (the row it belongs to
    /// may be hidden once ignored). Cleared by the next successful edit or by dismissing it.
    @Published public private(set) var ignoreEditFailure: String?
    public func dismissIgnoreEditFailure() { ignoreEditFailure = nil }
    /// The user's own update sources (`catalogue.json`), as last read.
    @Published public private(set) var userSources: [String: UpdateSource] = [:]
    @Published public private(set) var sourceSheet: UpdateSourceSheet?
    /// nil: update sources can't be edited (fixtures).
    @_spi(Testing) public var sourceEditing: UpdateSourceEditing?
    /// Reports why the state folders are unusable, once they have been resolved (nil before, and when fine).
    var setupProbe: @Sendable () -> String? = { nil }
    @Published public private(set) var unfinishedCount = 0
    @Published public private(set) var unreadableJournals: [String] = []
    @Published public private(set) var recoveryMessage: String?
    /// Set only while an Update All run is in progress (from any entry point).
    @Published public private(set) var updateAllProgress: UpdateAllProgress?
    /// How many times `updateAll()` was called, accepted or not. For tests of the entry points.
    @_spi(Testing) public private(set) var updateAllInvocations = 0
    /// An Update All request is waiting for a running (or first) check to succeed. Cleared by Cancel in the
    /// menu, by `cancelCheck()`, and by any check that does not succeed.
    @Published public private(set) var updateAllQueued = false
    private var queuedUpdateAll: QueuedUpdateAll?
    @Published public private(set) var pendingQuit: AppUpdateQuitConfirmation?
    /// A click on a major upgrade's Upgrade… waits here for the user to confirm it.
    @Published public private(set) var pendingUpgrade: AppUpgradeConfirmation?
    /// The question, or the result, of moving an app from the App Store or back (AppStoreMove.swift).
    @Published public private(set) var appStorePrompt: AppStoreMovePrompt?
    /// The app whose move the sheet is showing. nil when nothing is moving, or once Hide was pressed; the move goes on.
    @Published public private(set) var appStoreMoveShown: String?
    /// The question, or the result, of uninstalling an app (UninstallApp.swift).
    @Published public internal(set) var uninstallPrompt: UninstallPrompt?
    /// Told the path of an app that has just been uninstalled.
    var didUninstall: (@MainActor (String) -> Void)?
    /// nil (fixtures, `inert()`): moving is never offered.
    public var appStoreMoves: AppStoreMoveSupport?
    /// Apple's Installer is open; the view shows "Finish the installation in Apple's Installer, then press Done".
    @Published public private(set) var installerWait: AppUpdateInstallerWait?
    /// Experimental privileged replacement of root-owned apps (PATCHED_ENABLE_ADMIN_UPDATES=1). Off: as before.
    /// Known not to work for ad-hoc-signed builds (macOS refuses the replacement with EIO).
    public let adminUpdatesEnabled: Bool
    /// `.pkg` updates handed to Apple's Installer, which asks for the password. On unless PATCHED_ENABLE_PKG_UPDATES=0.
    public let packageUpdatesEnabled: Bool
    /// The privileged helper is approved and on: apps that need admin rights, and installer packages, are then
    /// ordinary updates (Update All and automatic runs include them). Read when rows are made. Fixtures: off.
    public var helperActive: @MainActor () -> Bool = { false }

    /// A newer Patched release, when one was found by the last check that could tell. Notify-only.
    @Published public private(set) var selfUpdate: SelfUpdate?
    /// Looks up Patched's own latest release, once per check, alongside the app checks. nil: no lookup.
    /// Only `live()` sets a real one; fixtures and tests keep nil or a fake.
    @_spi(Testing) public var selfUpdateCheck: SelfUpdateCheck?
    /// How long the lookup may take before it counts as unavailable.
    @_spi(Testing) public var selfLookupTimeout: TimeInterval = 15
    /// True from the start of a check until its lookup has answered (or the check ended without using it).
    @Published public private(set) var selfLookupPending = false
    /// The answer of the latest check's own release lookup, exactly as it came (`.unavailable` included). nil from the
    /// start of each check until its lookup answers, and when it never does (cancelled, superseded, no lookup). Unlike
    /// `selfUpdate`, which keeps an earlier offer when a lookup fails, this never carries an answer over to a later check.
    @_spi(Testing) public private(set) var selfLookupAnswer: SelfLookupAnswer?
    /// Identifies the current (or latest) check; see `SelfLookupAnswer`.
    @_spi(Testing) public var checkGeneration: Int { generation }
    /// Updating Patched itself: confirmation, progress or failure. Explicit clicks change it from idle, and so does
    /// the opt-in automatic self-update (progress only; it never asks and leaves no failure banner).
    @Published public private(set) var selfInstall: SelfInstallState = .idle
    /// Installs a signed Patched release. Only `live()` sets a real one, and only for an installed Patched.app.
    @_spi(Testing) public var selfInstaller: (any SelfInstalling)?
    /// Quits this Patched once the new one has been started. `live()` sets the real terminate.
    @_spi(Testing) public var selfTerminate: @MainActor () -> Void = {}
    /// How many times an install was actually started. For tests of the entry points.
    @_spi(Testing) public private(set) var selfInstallStarts = 0
    /// The running Patched's version, for the history line of an automatic self-update that failed. `live()` sets it.
    @_spi(Testing) public var selfRunningVersion: String?
    /// Called once a confirmed (clicked) self-update has installed, just before Patched reopens. The session uses it
    /// to offer "Also update Patched itself" once in the new copy. Never called by the automatic path.
    var onConfirmedSelfUpdateInstalled: (() -> Void)?
    /// Called once the scheduled run's self-update has installed, with the version, just before Patched reopens. The
    /// session uses it so the new copy posts one "Patched was updated" notification. Never called for a click.
    @_spi(Testing) public var onAutomaticSelfUpdateInstalled: ((String) -> Void)?
    private var selfInstallTask: Task<Void, Never>?
    private var selfApplyTask: Task<Void, Never>?
    /// Called when a lookup of the current check has been applied. Used by the background scheduler.
    var onSelfLookupFinished: (() -> Void)?

    /// What Apple's sources last said about macOS (see `MacOSUpdateChecker`). Never part of `rows`: the macOS row is
    /// not an app, so Update All, automatic updates and the command line's `update` cannot act on it.
    @Published public private(set) var macOSStatus: MacOSUpdateStatus?
    /// Looks up macOS once per check, beside the app checks. nil: no lookup. Only `live()` sets a real one.
    @_spi(Testing) public var macOSUpdateCheck: MacOSUpdateCheck?
    @_spi(Testing) public var macOSLookupTimeout: TimeInterval = 20
    /// True from the start of a check until its macOS lookup has answered (or the check ended without using it).
    @Published public private(set) var macOSLookupPending = false
    /// Called when the macOS lookup of the current check has been applied. Used by the background scheduler.
    var onMacOSLookupFinished: (() -> Void)?
    /// The "Keep backups" choice. nil (fixtures, `inert()`): the default, which never deletes a backup on its own.
    public var backupRetention: BackupRetentionSettings?
    /// "Wait before installing new versions". nil (fixtures, `inert()`): nothing waits, as before the setting existed.
    public var updateWait: AppUpdateWaitSettings?
    /// The versions the user skipped. nil (fixtures, `inert()`): Skip isn't offered and nothing is skipped.
    public var skippedVersions: SkippedVersions?
    /// The clock the wait is measured on. Tests replace it.
    @_spi(Testing) public var updateWaitNow: () -> Date = { Date() }
    /// Patched's signed list of security fixes, read once per check. nil: none (fixtures, and under the test tripwire).
    @_spi(Testing) public var securityFixes: (any SecurityFixProviding)?
    /// The list the last check read. Empty until then.
    @_spi(Testing) public private(set) var securityFixList: SecurityFixList = .empty
    /// Reads the organisation's per-app policies. Fixtures have none; `live()` reads the managed preference.
    @_spi(Testing) public var readAppPolicies: () -> AppPolicies = { .none }
    /// The policies the rows were last built with. Read again at every check and just before every install.
    @Published public private(set) var appPolicies: AppPolicies = .none
    /// Writes the report an organisation's MDM can collect. nil (fixtures, `inert()`): nothing is written.
    public var statusReporter: StatusReporter?
    /// What the backups folder holds, as last read by `refreshBackupUsage()`. nil until first read.
    @Published public private(set) var backupUsage: BackupUsage?
    /// Why the last Delete Backups left something behind. nil after a clean delete.
    @Published public private(set) var backupCleanupNote: String?
    /// The clock the retention cutoff is measured from. Tests replace it.
    @_spi(Testing) public var retentionNow: () -> Date = { Date() }
    /// Where update runs are recorded. nil (fixtures, `inert()`): nothing is recorded.
    public var history: (any HistoryStoring)?
    /// The newest recorded run, kept in memory so the menu never reads a file. Set by `recordRun` and `reloadHistory`.
    @Published public private(set) var lastRun: HistoryRun?
    /// The clock history timestamps come from. Tests replace it.
    @_spi(Testing) public var historyNow: () -> Date = { Date() }
    /// What `performUpdate` learnt about its last step for each path, beyond `StepResult`.
    private var stepInfo: [String: StepInfo] = [:]
    /// Where "Not now" is remembered. `live()` uses the user's defaults; everything else keeps it in memory.
    public var macOSHiding: any MacOSUpdateHiding = MemoryMacOSUpdateHiding() { didSet { macOSHiddenKeys = macOSHiding.hiddenKeys } }
    @Published private var macOSHiddenKeys: [String] = []
    private var macOSApplyTask: Task<Void, Never>?
    /// The pinned macOS row, unless "Not now" hid this version. With the minor update hidden, a newer major is still
    /// shown, in its quieter style.
    public var macOSNotice: MacOSUpdateNotice? {
        macOSStatus.flatMap { MacOSUpdateNotice.shown($0, hiddenKeys: macOSHiddenKeys) }
    }
    private let scanApps: AppUpdateScan
    private let checkApps: AppUpdateCheck
    private let recheckApp: AppUpdateRecheck
    private let probeCatalogue: AppUpdateCatalogueProbe
    private let editCatalogue: AppUpdateCatalogueEdit?
    let installer: any AppUpdateInstalling
    private var checkTask: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var generation = 0
    var epoch = 0
    private var deferredQuit: AppUpdateQuitConfirmation?
    private var rowsBeforeCheck: [AppUpdateRow] = []
    /// From the last finished check: apps whose lookup failed on the network, and apps that needed the network at all
    /// (everything except those with no source). The scheduler uses them to retry sooner after an offline check.
    private(set) var lastCheckNetworkRefused = 0
    private(set) var lastCheckNetworked = 0
    /// Most of the apps that need the network could not reach it in the last check.
    var lastCheckMostlyOffline: Bool { lastCheckNetworkRefused > 0 && lastCheckNetworkRefused * 2 >= lastCheckNetworked }
    private var stopRequested = false
    /// The live app's installer state folders, shared with the Self Service controller. Nil in fixtures.
    var installerState: LazyState?
    /// The one row whose single update may be cancelled right now (see `canCancelUpdate`).
    private var cancellablePath: String?
    /// Apps that refused with needs_admin; their rows offer String(localized: "Update (admin)") from then on.
    private var needsAdminPaths: Set<String> = []
    /// The subset of `needsAdminPaths` put there only by the early ownership test, never by a refused install.
    /// Only these are dropped again when the early test later passes (the user fixed the ownership); an entry
    /// learned from a real refusal stays, as before.
    private var earlyAdminPaths: Set<String> = []
    /// Cheap read-only "would Patched be unable to replace this itself?" test, injectable so fixtures never stat real folders.
    let likelyNeedsAdmin: @Sendable (String) -> Bool
    private func markNeedsAdmin(_ path: String) { needsAdminPaths.insert(path); earlyAdminPaths.remove(path) }
    /// The one admin action in progress, so Done can reach it.
    private var currentAdmin: AdminInteraction?
    private var adminToken: UUID?
    /// Opens the App Store (Open in App Store, Update All). Only an explicit click reaches it; the scheduler never
    /// does. Nothing opens unless a production opener is set (`live()` sets one; fixtures keep the inert default).
    @_spi(Testing) public var urlOpener: any ExternalURLOpening = InertURLOpener()
    /// The release notes a click on What's New opened.
    public let releaseNotes = ReleaseNotesPresenter()
    /// Whether this app (bundle ID, path) is running right now. Read only when a confirmed quit-and-update starts, to
    /// explain why the app is still open while the update downloads. `live()` asks the workspace.
    @_spi(Testing) public var appIsRunning: @MainActor (String, String) -> Bool = { _, _ in false }
    /// Called once after every check ends, however it was started. Used by the background scheduler.
    var onCheckFinished: ((AppCheckRunOutcome) -> Void)?
    /// Called once a successful check is completely over: installer state refreshed and any queued Update All
    /// released. The scheduler decides there whether an automatic run is due.
    var onSuccessfulCheckSettled: (() -> Void)?

    public init(scan: @escaping AppUpdateScan, check: @escaping AppUpdateCheck, recheck: @escaping AppUpdateRecheck,
                catalogue: @escaping AppUpdateCatalogueProbe = { nil }, editCatalogue: AppUpdateCatalogueEdit? = nil,
                installer: any AppUpdateInstalling, adminUpdates: Bool = false, packageUpdates: Bool = false,
                likelyNeedsAdmin: @escaping @Sendable (String) -> Bool = { UpdateInstaller.likelyNeedsAdmin(appPath: $0) }) {
        self.likelyNeedsAdmin = likelyNeedsAdmin
        scanApps = scan; checkApps = check; recheckApp = recheck; probeCatalogue = catalogue; self.installer = installer
        self.editCatalogue = editCatalogue
        adminUpdatesEnabled = adminUpdates
        packageUpdatesEnabled = packageUpdates
    }

    /// Injects the network edges and a scan root; builds the real `UpdateChecker` for each check.
    public convenience init(applicationsRoot: String? = nil, fetcher: any HTTPFetching, caskIndex: any CaskIndexProviding,
                            catalogue: UserCatalogue = .empty, installer: any AppUpdateInstalling) {
        let checker = UpdateChecker(fetcher: fetcher, caskIndex: caskIndex, catalogue: catalogue)
        self.init(scan: AppUpdatesController.inventoryScan(applicationsRoot: applicationsRoot),
                  check: { apps in await checker.check(apps, includeIgnored: true) },
                  recheck: { path in await AppUpdatesController.rescan(path).asyncMap { await checker.checkOne($0.app) } },
                  installer: installer)
    }

    /// The real app: /Applications and ~/Applications, the user catalogue (read afresh each time, and
    /// never replaced by an empty one when it is broken), the Homebrew cask index and the standard
    /// installer state folders. The parameters exist so tests can point everything at temporary folders.
    public static func live(catalogueURL explicitCatalogue: URL? = nil, applicationsRoot: String? = nil,
                            fetcher: any HTTPFetching = URLSessionFetcher(), caskIndex: (any CaskIndexProviding)? = nil,
                            installerLocations: InstallerLocations? = nil,
                            runningVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                            adminUpdates: Bool = AdminUpdateFlag.isEnabled(),
                            packageUpdates: Bool = AdminUpdateFlag.isPackageEnabled(),
                            curated: (any CuratedCatalogueProviding)? = nil) -> AppUpdatesController {
        // Nothing real is resolved here: the state folders are chosen on first use (a check, update,
        // rollback, recovery or state refresh), so constructing or rendering the app touches no updater state.
        let state = LazyState(explicit: installerLocations)
        let index: any CaskIndexProviding = caskIndex ?? LazyCaskIndex(fetcher: fetcher)
        // Patched's signed per-app catalogue. Under the real-state tripwire only the compiled-in baseline is used, so
        // no check makes a request or touches a cache it was not given.
        let curatedCatalogue: any CuratedCatalogueProviding = curated
            ?? (RealStateTripwire.isActive ? BaselineCatalogueProvider() : CuratedCatalogueProvider(fetcher: fetcher))
        // Apps released on GitHub: the signed list, under the same rule.
        let githubApps: any GitHubAppsProviding = RealStateTripwire.isActive ? StaticGitHubAppsProvider() : GitHubAppsProvider(fetcher: fetcher)
        let githubReleases = GitHubReleaseStore(fetcher: fetcher, cacheDirectory: RealStateTripwire.isActive ? nil : CaskIndexProvider.defaultCacheDirectory)
        // The privileged helper is part of the admin path whenever this build can have one; it is used only while
        // it is registered, approved and wanted (read at each use).
        let helper = XPCPrivilegedHelper()
        // For an app whose package names only itself. With the catalogue switched off, or replaced by
        // an organisation's own list, nothing is downloaded, and only a copy kept from before can be used.
        let installCatalogue = InstallCatalogueProvider(fetcher: fetcher)
        let installer = LazyInstaller(state, admin: AdminUpdatePath.system(replacement: adminUpdates, packages: packageUpdates, helper: helper,
                                                                           packageList: { bundleID in
            let isOn = await MainActor.run { InstallCatalogueSettings.system().isOn }
            var shown = isOn
            if case .notManaged = SelfServiceCatalogue.load() {} else { shown = false }
            return await installCatalogue.signedList(identifyingPackageOf: bundleID, fetching: shown)
        }), fetcher: fetcher)
        // Read the catalogue from the state folder actually in use (as the CLI does), so the app and
        // the CLI never apply different ignore rules while a migration is held back.
        @Sendable func catalogueURL() -> URL {
            explicitCatalogue
                ?? state.locations.map { URL(fileURLWithPath: $0.supportRoot).appendingPathComponent("catalogue.json") }
                ?? UserCatalogue.defaultURL
        }
        @Sendable func checker() throws -> UpdateChecker {
            do {
                return UpdateChecker(fetcher: fetcher, caskIndex: index, catalogue: try UserCatalogue.load(from: catalogueURL()),
                                     curated: curatedCatalogue, githubApps: githubApps, githubReleases: githubReleases, homebrew: { HomebrewService.system.inventory() })
            } catch { throw AppUpdateCatalogueFailure(reason: "\(error)") }
        }
        let scan = inventoryScan(applicationsRoot: applicationsRoot)
        let controller = AppUpdatesController(scan: scan,
            check: { apps in try await checker().check(apps, includeIgnored: true) },
            recheck: { path in
                let live = try checker()
                return await rescan(path).asyncMap { await live.checkOne($0.app) }
            },
            catalogue: { do { _ = try UserCatalogue.load(from: catalogueURL()); return nil } catch { return "\(error)" } },
            editCatalogue: { bundleID, ignored in
                // The default location is the owner's real state: tests lift it with the tripwire's refusal.
                if explicitCatalogue == nil, state.locations == nil { try RealStateTripwire.check("default catalogue.json") }
                try UserCatalogue.setIgnored(ignored, bundleID: bundleID, at: catalogueURL())
            },
            installer: installer, adminUpdates: adminUpdates, packageUpdates: packageUpdates)
        controller.sourceEditing = UpdateSourceEditing(
            read: {
                ((try? UserCatalogue.load(from: catalogueURL()))?.entries ?? [:]).compactMapValues {
                    if case .source(let source) = $0 { return source }
                    return nil
                }
            },
            trial: { path, source in
                guard let scanned = await rescan(path), let bundleID = scanned.app.bundleID else { return nil }
                let only = UserCatalogue(entries: [bundleID: .source(source)])
                return await UpdateChecker(fetcher: fetcher, caskIndex: index, catalogue: only, githubReleases: githubReleases).checkOne(scanned.app)
            },
            edit: { bundleID, source in
                if explicitCatalogue == nil, state.locations == nil { try RealStateTripwire.check("default catalogue.json") }
                try UserCatalogue.setSource(source, bundleID: bundleID, at: catalogueURL())
            })
        controller.helperActive = { helper.isActive }
        controller.appStoreMoves = .live()
        controller.readAppPolicies = { AppPolicies.load() }
        controller.setupProbe = { state.problem }
        controller.installerState = state
        controller.urlOpener = WorkspaceURLOpener()
        controller.explainApp = { path in
            let live = try checker()
            guard let scanned = await rescan(path) else { return nil }
            return await live.explain(scanned.app).1
        }
        controller.copyToClipboard = { text in
            if RealStateTripwire.isActive { return false }
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        }
        controller.reportPatchedVersion = runningVersion
        controller.appIsRunning = { bundleID, path in
            !RealStateTripwire.isActive && !WorkspaceRunningApps().runningInstances(bundleID: bundleID, path: path).isEmpty
        }
        controller.macOSHiding = DefaultsMacOSUpdateHiding()
        // The signed security fix list: never under the test tripwire, which keeps checks off the network and real caches.
        if !RealStateTripwire.isActive { controller.securityFixes = SecurityFixProvider(fetcher: fetcher) }
        // Patched's own release lookup: never under the test tripwire, and only for an installed build that
        // knows its version.
        if let runningVersion, !RealStateTripwire.isActive {
            // Nor when whoever manages this Mac installs new versions of Patched: then it neither looks for nor offers one.
            if !OrganisationInstall.current {
                controller.selfUpdateCheck = { await PatchedReleaseChecker.check(currentVersion: runningVersion, fetcher: fetcher) }
            }
            // macOS: Apple's feed and the Software Update plist. It reports only; nothing installs macOS.
            controller.macOSUpdateCheck = { await MacOSUpdateChecker.check(host: .current(), fetcher: fetcher, patchedVersion: runningVersion) }
            controller.selfRunningVersion = runningVersion
            // Self-update only for a real Patched.app; a `swift run` build keeps Download only.
            let bundle = Bundle.main
            if bundle.bundlePath.hasSuffix(".app"), bundle.bundleIdentifier == PatchedReleaseKey.bundleID, !OrganisationInstall.current {
                controller.selfInstaller = LiveSelfInstaller(state: state, appPath: bundle.bundlePath, runningVersion: runningVersion)
                controller.selfTerminate = { NSApplication.shared.terminate(nil) }
            }
        }
        return controller
    }

    /// A controller that scans nothing and installs nothing, for fixtures that must not touch real state.
    @_spi(Testing) public static func inert() -> AppUpdatesController {
        AppUpdatesController(scan: { [] }, check: { _ in [] }, recheck: { _ in nil }, installer: UnavailableInstaller())
    }

    private static func inventoryScan(applicationsRoot: String?) -> AppUpdateScan {
        { @Sendable in
            let inventory = applicationsRoot.map { LocalApplicationInventory(scanningDirectories: [$0]) } ?? LocalApplicationInventory()
            return await inventory.scan().applications.map {
                AppUpdateScannedApp(app: InstalledApp(observation: $0), icon: $0.installedIcon)
            }
        }
    }

    /// Rescans the folder holding one app, as the command line does for a path, and returns that app.
    nonisolated static func rescan(_ path: String) async -> AppUpdateScannedApp? {
        let inventory = LocalApplicationInventory(scanningDirectories: [(path as NSString).deletingLastPathComponent])
        return await inventory.scan().applications.first { $0.path == path }.map {
            AppUpdateScannedApp(app: InstalledApp(observation: $0), icon: $0.installedIcon)
        }
    }

    // MARK: Derived state

    /// Installing and rolling back are paused while the catalogue is broken or a journal cannot be read.
    public var installBlocked: Bool { catalogueError != nil || !unreadableJournals.isEmpty }
    /// What Update All installs: never anything that needs admin rights or Apple's Installer.
    public var updatableRows: [AppUpdateRow] {
        let ignored = ignoredBundleIDs
        return rows.filter { canUpdate($0) && $0.privilege == .standard && !$0.needsManualAdmin && !$0.isMajorUpgrade
            && !$0.isWaiting && !($0.bundleID.map(ignored.contains) ?? false) }
    }
    /// Bundle IDs the catalogue ignores: another copy of the same app is never updated or opened in the App Store either.
    private var ignoredBundleIDs: Set<String> { Set(rows.filter(\.isIgnored).compactMap(\.bundleID)) }
    public var canCheck: Bool { phase == .idle && !isWorking && catalogueError == nil }
    /// App Store updates on offer (never installed by Patched). Update All opens the App Store for these.
    public var appStoreRows: [AppUpdateRow] {
        let ignored = ignoredBundleIDs
        return rows.filter { $0.isAppStoreUpdate && !($0.bundleID.map(ignored.contains) ?? false) }
    }
    /// Same conditions as the menu item: App Store rows are subject to the idle, working and blocked guards too.
    public var canUpdateAll: Bool {
        !updatableRows.isEmpty || (!appStoreRows.isEmpty && phase == .idle && !isWorking && !installBlocked)
    }
    /// The installable updates waiting, as used for notifications. The offered build is part of each one's identity.
    var availableUpdates: [AvailableUpdate] {
        rows.filter { $0.status == .updateAvailable || $0.status == .appStoreUpdate }.map(availableUpdate(for:))
    }
    private func availableUpdate(for row: AppUpdateRow) -> AvailableUpdate {
        var build = ""
        if case .updateAvailable(let offer)? = row.outcome?.result { build = offer.buildVersion ?? "" }
        return AvailableUpdate(path: row.path, name: row.name, version: row.latestVersion ?? "?", build: build,
                               appStore: row.status == .appStoreUpdate)
    }
    /// The identities (`AvailableUpdate.key`) of the updates an automatic run would attempt right now. Only these
    /// are left out of the "updates available" notification; everything else is announced as usual.
    var automaticallyInstallableKeys: Set<String> {
        Set(updatableRows.filter { $0.isAutomaticallyInstallable }.map { availableUpdate(for: $0).key })
    }
    /// Why an automatic run must wait: work in progress, installing blocked (a broken catalogue or an unreadable
    /// journal), or a confirmation the user has not answered (a "quit and update" question or Patched's own update).
    @_spi(Testing) public var automaticRunMustWait: Bool { automaticRunWaitReason != nil }
    /// The reason behind `automaticRunMustWait`, in plain English, for the history. nil: the run may start.
    var automaticRunWaitReason: String? {
        if case .confirming = selfInstall { return String(localized: "a question about updating Patched was waiting for an answer") }
        if isWorking { return String(localized: "another update, roll back or recovery was running") }
        if catalogueError != nil { return String(localized: "catalogue.json can't be read, so installing was paused") }
        if !unreadableJournals.isEmpty { return String(localized: "an unfinished update record can't be read, so installing was paused") }
        if pendingQuit != nil || deferredQuit != nil { return String(localized: "a question about an open app was waiting for an answer") }
        if pendingUpgrade != nil { return String(localized: "a question about a major upgrade was waiting for an answer") }
        // Nobody can tell which apps the organisation meant to hold, so nothing installs unattended.
        if readAppPolicies().unreadable { return String(localized: "your organisation's app policies can't be read") }
        return nil
    }
    /// The same identity as `AvailableUpdate.key`, for an outcome freshly rechecked.
    nonisolated static func updateKey(_ outcome: AppCheckOutcome) -> String? {
        guard case .updateAvailable(let offer) = outcome.result else { return nil }
        return AvailableUpdate(path: outcome.app.path, name: outcome.app.name, version: offer.displayVersion,
                               build: offer.buildVersion ?? "").key
    }
    /// How many rows Update All would install right now: installable, standard-privilege updates. Unlike the
    /// badge it leaves out admin, installer-package, low-confidence and major-upgrade rows. Keeps the previous result's
    /// count while a check runs.
    public var updateAllCount: Int {
        (phase == .checking && hasChecked ? rowsBeforeCheck : rows).filter {
            $0.status == .updateAvailable && $0.privilege == .standard && !$0.needsManualAdmin && $0.outcome?.installable == true
                && !$0.isMajorUpgrade && !$0.isWaiting
        }.count
    }
    /// Apps with an update waiting, App Store ones included: the menu-bar badge. While a check runs this keeps showing
    /// the previous result instead of dropping to zero.
    /// The rows the menu and badge describe: the previous result while a check runs, else the current rows.
    var displayedRows: [AppUpdateRow] { phase == .checking && hasChecked ? rowsBeforeCheck : rows }
    public var availableUpdateCount: Int {
        (phase == .checking && hasChecked ? rowsBeforeCheck : rows).filter {
            $0.status == .updateAvailable || $0.status == .appStoreUpdate
        }.count
    }
    /// How many App Store updates Update All would open the App Store for. Keeps the previous result's count while a check runs.
    public var appStoreUpdateCount: Int {
        (phase == .checking && hasChecked ? rowsBeforeCheck : rows).filter(\.isAppStoreUpdate).count
    }
    public func row(id: String) -> AppUpdateRow? { rows.first { $0.id == id } }

    /// The row's result line as shown now: its `whileBusy` wording while a check, run or other update keeps its
    /// Update button disabled, else its text.
    public func resultText(_ row: AppUpdateRow) -> String? {
        guard let result = row.result else { return nil }
        if let busy = result.whileBusy, phase != .idle || isWorking { return busy }
        return result.text
    }
    /// Update is offered only for an installable available update, when nothing else is running.
    public func canUpdate(_ row: AppUpdateRow) -> Bool {
        phase == .idle && !isWorking && !installBlocked && row.activity == .idle && row.status == .updateAvailable
            && row.outcome?.installable == true && !row.needsManualAdmin
    }
    /// Open <app> is offered for an update that needs admin rights, when nothing else is running on that row.
    public func canOpenApp(_ row: AppUpdateRow) -> Bool {
        row.needsManualAdmin && row.status == .updateAvailable && row.activity == .idle
    }
    public func canRollBack(_ row: AppUpdateRow) -> Bool {
        phase == .idle && !isWorking && !installBlocked && row.activity == .idle && row.canRollBack
            && row.status != .needsRecheck
    }

    // MARK: Check

    public func check() {
        guard canCheck else { return }
        phase = .checking
        generation += 1; epoch += 1; pendingQuit = nil; pendingUpgrade = nil; appStorePrompt = nil; uninstallPrompt = nil
        let mine = generation
        rowsBeforeCheck = rows
        let scanApps = scanApps, checkApps = checkApps
        startSelfLookup(generation: mine)
        startMacOSLookup(generation: mine)
        // Read beside the app checks; the rows need it, so it is awaited before they are built.
        let fixesTask = securityFixes.map { provider in Task.detached { await provider.securityFixes() } }
        checkTask = Task { [weak self] in
            defer { fixesTask?.cancel() }
            let scanned = await Self.background { await scanApps() }
            guard let self, self.isCurrentCheck(mine) else { return }
            // A hidden (ignored) app is never looked up, so it keeps its Hidden row while the check runs instead
            // of reappearing as "Checking…" in the Applications list until its outcome arrives.
            let hidden = Dictionary(self.rowsBeforeCheck.filter(\.isIgnored).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            let seeded = scanned.sorted { Self.ordered($0.app.name, $1.app.name) }.map { hidden[$0.app.path] ?? Self.pendingRow($0) }
            self.rows = seeded
            let outcomes: [AppCheckOutcome]
            do { outcomes = try await Self.background { try await checkApps(scanned.map(\.app)) } }
            catch {
                guard self.isCurrentCheck(mine) else { return }
                self.rows = self.rowsBeforeCheck
                self.phase = .idle; self.checkTask = nil
                self.stopSelfLookup()
                self.stopMacOSLookup()
                self.catalogueError = Self.catalogueMessage(error)
                self.summary = String(localized: "Check stopped: \(self.catalogueError ?? "\(error)")")
                self.onCheckFinished?(.failed)
                self.dropQueuedUpdateAll()
                return
            }
            if let fixesTask { self.securityFixList = await fixesTask.value }
            guard self.isCurrentCheck(mine) else { return }
            let icons = Dictionary(scanned.map { ($0.app.path, $0.icon) }, uniquingKeysWith: { first, _ in first })
            let previous = Dictionary(self.rowsBeforeCheck.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            var refusedOnNetwork = 0, networked = 0
            self.refreshAppPolicies()
            self.rows = outcomes.sorted { Self.ordered($0.app.name, $1.app.name) }.map { outcome in
                if case .noSource = outcome.result {} else { networked += 1 }
                // Only "couldn't reach the server" counts: an HTTP error (a moved or broken feed) is shown as it is.
                if case .refused(.offline) = outcome.result {
                    refusedOnNetwork += 1
                    // One offline check must not erase what an earlier check found out.
                    if let old = previous[outcome.app.path], Self.keepsPreviousStatus(old, over: outcome) {
                        // Its offer stands, but a policy may have come or gone since.
                        var kept = old
                        if let offered = old.outcome, self.appPolicies.hold(for: offered) != old.hold {
                            kept = self.makeRow(offered, icon: old.icon)
                            kept.rollbackVersion = old.rollbackVersion; kept.rollbackUnsupported = old.rollbackUnsupported
                        }
                        kept.activity = .idle; kept.recheckNote = AppUpdateRow.offlineRecheckNote
                        return kept
                    }
                }
                return self.makeRow(outcome, icon: icons[outcome.app.path] ?? nil)
            }
            self.lastCheckNetworkRefused = refusedOnNetwork; self.lastCheckNetworked = networked
            // Rows kept from an earlier check (offline) keep their offers, so their sightings stay too.
            self.updateWait?.keepSightings(only: Set(self.rows.compactMap { $0.outcome.flatMap(Self.updateKey) }))
            self.refreshUpdateWaits()
            self.hasChecked = true
            self.lastCheckedAt = Date()
            self.phase = .idle
            self.checkTask = nil
            self.summary = Self.checkSummary(self.rows)
            self.onCheckFinished?(.succeeded)
            await self.resolveSettledUpdates()
            await self.refreshInstallerState()
            await self.applyBackupRetention()
            // Only a successful check may release a queued Update All, and only after the install-blocking
            // state (catalogue, journals) has been refreshed.
            self.releaseQueuedUpdateAll()
            // A check that mostly couldn't reach the network says little, so the last good report stays.
            if self.lastCheckMostlyOffline { self.statusReporter?.removeUnlessOn() } else { self.writeStatusReport(checkedAt: self.lastCheckedAt) }
            self.onSuccessfulCheckSettled?()
        }
    }

    /// Queues an Update All to run once, after the next check that succeeds. `keys` scopes it to the updates
    /// a notification advertised. Replaces an earlier queued request. Not available while installing.
    func queueUpdateAll(only keys: Set<String>?, onFinished: (@MainActor (UpdateAllSummary) -> Void)?,
                        onDropped: (@MainActor () -> Void)?) {
        queuedUpdateAll = QueuedUpdateAll(keys: keys, onFinished: onFinished, onDropped: onDropped)
        updateAllQueued = true
    }

    /// Cancels the queued request without running it or calling its drop handler (the user chose Cancel).
    public func cancelQueuedUpdateAll() { queuedUpdateAll = nil; updateAllQueued = false }

    private func takeQueuedUpdateAll() -> QueuedUpdateAll? {
        defer { queuedUpdateAll = nil; updateAllQueued = false }
        return queuedUpdateAll
    }

    private func dropQueuedUpdateAll() { takeQueuedUpdateAll()?.onDropped?() }

    private func releaseQueuedUpdateAll() {
        guard let queued = takeQueuedUpdateAll() else { return }
        if !updateAll(only: queued.keys, askInWindow: false, onFinished: queued.onFinished) { queued.onDropped?() }
    }

    /// Cancels an in-flight check and puts back the rows shown before it began.
    public func cancelCheck() {
        guard phase == .checking else { return }
        checkTask?.cancel(); checkTask = nil
        stopSelfLookup()
        stopMacOSLookup()
        generation += 1; epoch += 1; pendingQuit = nil; pendingUpgrade = nil; appStorePrompt = nil; uninstallPrompt = nil
        rows = rowsBeforeCheck
        phase = .idle
        summary = hasChecked ? Self.checkSummary(rows) : String(localized: "Check cancelled.")
        onCheckFinished?(.cancelled)
        dropQueuedUpdateAll()
    }

    private func stopSelfLookup() { selfApplyTask?.cancel(); selfApplyTask = nil; selfLookupPending = false; selfLookupAnswer = nil }

    /// Looks up Patched's own release beside the app checks. The app rows never wait for it: its answer is applied
    /// when it arrives, and only if no newer check (or cancel) has happened since.
    private func startSelfLookup(generation mine: Int) {
        selfApplyTask?.cancel(); selfApplyTask = nil
        selfLookupAnswer = nil
        guard let lookup = selfUpdateCheck else { selfLookupPending = false; return }
        selfLookupPending = true
        let timeout = selfLookupTimeout
        selfApplyTask = Task { [weak self] in
            let result = await Self.raced(lookup, timeout: timeout)
            guard let self, !Task.isCancelled, self.generation == mine else { return }
            switch result {
            case .newer(let release): self.selfUpdate = SelfUpdate(version: release.version, url: release.pageURL, assets: release.assets)
            case .noNews: self.selfUpdate = nil
            case .unavailable: break      // a failed lookup says nothing: keep what was known
            }
            self.selfLookupAnswer = SelfLookupAnswer(generation: mine, result: result)
            // A confirmation names one version; if the offer changed under it, close it rather than let
            // Update quietly do nothing (or install something the user did not read).
            if case .confirming(let asked) = self.selfInstall, asked != self.selfUpdate?.version { self.selfInstall = .idle }
            let version = self.selfUpdate?.version
            for index in self.rows.indices where self.rows[index].outcome?.noSourceReason == .thisApp {
                self.rows[index].selfUpdateVersion = version
            }
            self.selfLookupPending = false
            self.onSelfLookupFinished?()
        }
    }

    private func stopMacOSLookup() { macOSApplyTask?.cancel(); macOSApplyTask = nil; macOSLookupPending = false }

    /// Looks up macOS beside the app checks, as the self lookup does: applied when it arrives, only if no newer check
    /// (or cancel) has happened since. A lookup that could not tell keeps what was known.
    private func startMacOSLookup(generation mine: Int) {
        macOSApplyTask?.cancel(); macOSApplyTask = nil
        guard let lookup = macOSUpdateCheck else { macOSLookupPending = false; return }
        macOSLookupPending = true
        let timeout = macOSLookupTimeout
        macOSApplyTask = Task { [weak self] in
            let result = await Self.racedMacOS(lookup, timeout: timeout)
            guard let self, !Task.isCancelled, self.generation == mine else { return }
            if case .found(let status) = result { self.macOSStatus = status }
            self.macOSLookupPending = false
            self.onMacOSLookupFinished?()
        }
    }

    /// The macOS lookup, or `.unavailable` once `timeout` passes, whichever is first.
    nonisolated static func racedMacOS(_ lookup: @escaping MacOSUpdateCheck, timeout: TimeInterval) async -> MacOSUpdateResult {
        await withTaskGroup(of: MacOSUpdateResult.self) { group in
            group.addTask { await lookup() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                return .unavailable
            }
            let first = await group.next() ?? .unavailable
            group.cancelAll()
            return first
        }
    }

    /// The lookup, or `.unavailable` once `timeout` passes, whichever is first. A lookup that never returns is
    /// abandoned rather than awaited.
    @_spi(Testing) nonisolated public static func raced(_ lookup: @escaping SelfUpdateCheck, timeout: TimeInterval) async -> PatchedReleaseResult {
        let box = ResumeOnce()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PatchedReleaseResult, Never>) in
                box.install(continuation)
                box.add(Task.detached { box.resume(await lookup()) })
                box.add(Task.detached {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                    box.resume(.unavailable)
                })
            }
        } onCancel: { box.resume(.unavailable) }
    }

    private func isCurrentCheck(_ mine: Int) -> Bool { !Task.isCancelled && generation == mine && phase == .checking }

    // MARK: Actions

    /// A click on Open Software Update on the macOS row: opens System Settings › Software Update, or System Settings
    /// itself if that pane does not open. Apple's updater does the rest; Patched installs nothing. Only that click
    /// reaches here: Update All, automatic updates, the scheduler and the command line never do.
    @discardableResult public func openSoftwareUpdate() async -> Bool {
        if urlOpener.open(SoftwareUpdateLinks.settingsURL) { return true }
        return await urlOpener.openApplication(bundleID: SoftwareUpdateLinks.systemSettingsBundleID)
    }

    /// A click on What's new or Security notes on the macOS row: opens Apple's page in the browser, nothing else.
    /// Only the addresses built into `AppleReleaseNotes` are opened; any other URL is refused. Patched requests
    /// nothing from the page and installs nothing. Only that click reaches here: Update All, automatic updates, the
    /// scheduler and the command line never do.
    @discardableResult public func openMacOSNotes(_ url: URL) -> Bool {
        guard AppleReleaseNotes.isKnown(url) else { return false }
        return urlOpener.open(url)
    }

    /// "Not now" on the macOS row: hides it until a different version is found. Remembered per user.
    public func hideMacOSUpdate() {
        guard let notice = macOSNotice else { return }
        macOSHiding.hide(notice.key)
        macOSHiddenKeys = macOSHiding.hiddenKeys
    }

    /// A click on Download beside "Patched X is available": opens the validated release page, nothing else.
    /// It downloads, installs and launches nothing; the scheduler never calls it.
    public func downloadSelfUpdate() {
        guard let selfUpdate else { return }
        _ = urlOpener.open(selfUpdate.url)
    }

    /// A click on What's new beside "Patched X is available": opens that version's notes on patched.im, nothing
    /// else. The scheduler never calls it.
    public func openSelfUpdateReleaseNotes() {
        guard let url = selfUpdate?.releaseNotesURL else { return }
        _ = urlOpener.open(url)
    }

    /// Update is offered beside "Patched X is available" only for a release with a signed zip, in an installed
    /// Patched.app, when nothing else is running.
    public var canInstallSelfUpdate: Bool {
        selfUpdate?.assets != nil && selfInstaller != nil && !selfInstall.isBusy
    }

    /// A click on Update beside "Patched X is available" (menu, Updates, or the button on its notification).
    /// It only asks: nothing is downloaded until `confirmSelfUpdate()`. The scheduler, Update All and the
    /// command line never call it (the scheduler's opt-in path is `installSelfUpdateAutomatically`, which never asks).
    public func requestSelfUpdate() {
        guard let own = selfUpdate, canInstallSelfUpdate else { return }
        selfInstall = .confirming(version: own.version)
    }

    /// Cancel on the confirmation, or dismissing a failure.
    public func cancelSelfUpdate() {
        if selfInstall.isConfirming || selfInstall.isFailed { selfInstall = .idle }
    }

    /// The confirmation's Update: download, verify against the release key, replace the running app, reopen
    /// the new one and quit. Any failure leaves the installed Patched as it was and says why. A release that
    /// would need admin rights opens the release page instead.
    public func confirmSelfUpdate() {
        guard case .confirming(let version) = selfInstall else { return }
        guard let own = selfUpdate, own.version == version, let assets = own.assets, let installer = selfInstaller else {
            selfInstall = .idle; return
        }
        guard phase == .idle, !isWorking else {
            selfInstall = .failed(String(localized: "Patched can't update itself while a check or another update is running. Try again when it has finished."))
            return
        }
        startSelfInstall(version: version, own: own, assets: assets, installer: installer, automatic: false)
    }

    /// Nothing at all is going on: no check, install, roll back, recovery or Self Service install (they all hold
    /// `isWorking`), installing is not blocked, no question is open (an open app, Patched's own confirmation or
    /// Apple's Installer), no Update All is queued and no self-update is under way.
    @_spi(Testing) public var idleForAutomaticSelfUpdate: Bool {
        phase == .idle && !isWorking && automaticRunWaitReason == nil && !updateAllQueued && installerWait == nil
            && (selfInstall == .idle || selfInstall.isFailed)
    }

    /// The scheduled run's self-update, once its app updates are over. The scheduler calls it only with "Also update
    /// Patched itself" in effect and `version` with `fingerprint` known here for at least 24 hours (`SelfUpdateSoak`).
    /// It installs only when the lookup of check `checkGeneration`, which must still be the latest check, answered
    /// `.newer` with exactly that version and fingerprint: never from an offer kept over from an earlier lookup. It
    /// installs exactly as `confirmSelfUpdate()` does, through the same installer and checks, without asking. It opens
    /// nothing; a failure leaves Patched as it was, the usual Update offer in place, and a line in the history.
    /// Returns whether the install started.
    @_spi(Testing) @discardableResult
    public func installSelfUpdateAutomatically(version: String, fingerprint: String, checkGeneration mine: Int) -> Bool {
        guard mine == generation, let answer = selfLookupAnswer, answer.generation == mine,
              case .newer(let fresh) = answer.result, fresh.version == version, let assets = fresh.assets,
              assets.fingerprint == fingerprint,
              let own = selfUpdate, own.version == version, own.assets == assets, let installer = selfInstaller,
              idleForAutomaticSelfUpdate else { return false }
        startSelfInstall(version: version, own: own, assets: assets, installer: installer, automatic: true)
        return true
    }

    /// The one self-update path. The result is recorded in the history either way (before reopening, so it survives
    /// the relaunch). `automatic`: never open the release page, and go back to the plain offer on failure.
    private func startSelfInstall(version: String, own: SelfUpdate, assets: PatchedReleaseAssets, installer: any SelfInstalling,
                                  automatic: Bool) {
        let started = historyNow()
        // A clicked update is recorded like any single-app run; the scheduled run's is the scheduled one.
        let trigger: HistoryRun.Trigger = automatic ? .scheduled : .singleApp
        isWorking = true
        epoch += 1; pendingQuit = nil; pendingUpgrade = nil; appStorePrompt = nil; uninstallPrompt = nil
        selfInstallStarts += 1
        selfInstall = .working(version: version, step: .downloading)
        let release = PatchedRelease(version: version, pageURL: own.url, assets: assets)
        let progress: @Sendable (SelfUpdateStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, case .working(let v, let current) = self.selfInstall, v == version, step > current else { return }
                self.selfInstall = .working(version: version, step: step)
            }
        }
        selfInstallTask = Task { [weak self] in
            let outcome: Result<SelfUpdateReport, Error>
            do { outcome = .success(try await Self.background { try await installer.install(release, progress: progress) }) }
            catch { outcome = .failure(error) }
            guard let self else { return }
            self.selfInstallTask = nil
            switch outcome {
            case .success(let report):
                self.recordSelfUpdate(started, version: version, from: report.fromVersion, result: .updated, reason: nil, detail: nil,
                                      trigger: trigger)
                if automatic { self.onAutomaticSelfUpdateInstalled?(version) } else { self.onConfirmedSelfUpdateInstalled?() }
                self.selfInstall = .reopening(version: version)
                do { try installer.relaunch(report) } catch {
                    self.isWorking = false
                    self.selfInstall = .failed(String(localized: "Patched \(version) is installed. Quit Patched and open it again to use it."))
                    return
                }
                self.selfTerminate()
            case .failure(let error):
                self.isWorking = false
                let refusal = error as? InstallRefusal
                let reason = refusal?.code == "needs_admin"
                    ? String(localized: "Patched can't replace itself here without admin rights. Install Patched \(version) from the release page.")
                    : Self.selfInstallFailure(refusal, error: error)
                self.recordSelfUpdate(started, version: version, from: self.selfRunningVersion, result: .failed,
                                      reason: reason, detail: refusal?.code, trigger: trigger)
                if automatic {
                    self.selfInstall = .idle
                } else if refusal?.code == "needs_admin" {
                    _ = self.urlOpener.open(own.url)
                    self.selfInstall = .failed(String(localized: "Patched can't replace itself here without admin rights, so the release page is open. Install Patched \(version) from there."))
                } else {
                    self.selfInstall = .failed(Self.selfInstallFailure(refusal, error: error))
                }
            }
        }
    }

    nonisolated static func selfInstallFailure(_ refusal: InstallRefusal?, error: Error) -> String {
        let reason: String
        switch refusal {
        case .releaseSignatureInvalid?: reason = String(localized: "the download isn't signed with Patched's release key")
        case .releaseTeamMismatch?: reason = String(localized: "the download isn't signed with Patched's Developer ID")
        case .releaseCertificateRevoked?: reason = String(localized: "Apple has revoked the download's signing certificate or notarisation, so it can't be trusted")
        case .releaseCertificateUnchecked?:
            reason = String(localized: "Patched couldn't check the download's certificate with Apple. Check your connection and try again")
        case .cannotPinIdentity?: reason = String(localized: "this copy of Patched has a damaged release Team ID, so it can't check the download. Install the new version from the release page")
        case .download(let detail)?: reason = String(localized: "the download failed (\(detail))")
        case .insecureDownload?: reason = String(localized: "the download went somewhere other than GitHub")
        case .tooLarge?: reason = String(localized: "the download is larger than a Patched release can be")
        case .versionMismatch?, .notNewer?, .bundleNotFound?, .ambiguousBundle?: reason = String(localized: "the download isn't the Patched release it should be")
        case .signatureInvalid?: reason = String(localized: "the new app's code signature didn't verify")
        case .unresolved(let detail)?: return String(localized: "Patched couldn't finish updating and left everything in place: \(detail)")
        case let refusal?: reason = refusal.message
        case nil: reason = "\(error)"
        }
        return String(localized: "Couldn't update Patched: \(reason). Patched is unchanged.")
    }

    /// A click on one row's Update. Only here (and in its quit confirmation) can the admin path be used,
    /// and only for a row that shows String(localized: "Update (admin)") or String(localized: "Update (installer)").
    public func update(id: String) {
        guard let row = row(id: id), canUpdate(row) else { return }
        // A major upgrade is installed only once the user has said yes to it.
        if let upgrade = row.majorUpgrade {
            pendingUpgrade = AppUpgradeConfirmation(path: id, name: row.name, upgrade: upgrade, from: row.installedVersion,
                                                    to: row.latestVersion ?? "?", epoch: epoch)
            return
        }
        startSingleUpdate(row, allowUpgrade: false)
    }

    /// The user confirmed a major upgrade: install it, as long as nothing changed since the question was asked.
    public func confirmUpgrade() {
        guard let pending = pendingUpgrade else { return }
        pendingUpgrade = nil
        guard pending.epoch == epoch, let row = row(id: pending.path), canUpdate(row), row.majorUpgrade == pending.upgrade,
              row.installedVersion == pending.from else { return }
        startSingleUpdate(row, allowUpgrade: true)
    }
    public func cancelUpgrade() { pendingUpgrade = nil }

    private func startSingleUpdate(_ row: AppUpdateRow, allowUpgrade: Bool) {
        let id = row.id
        let admin = mayUseAdmin(row)
        let start = beginRun()
        launch {
            let step = await self.performUpdate(path: id, quit: false, interactive: true, admin: admin, cancellable: true,
                                                allowUpgrade: allowUpgrade)
            self.countAgain()
            // The app was open and the user is being asked whether to quit it: nothing has happened yet, so nothing is
            // recorded. The confirmed run records itself; Cancel leaves no entry, as the user chose not to update.
            if step == .skippedRunning, self.deferredQuit?.action == .update, self.deferredQuit?.path == id {
                _ = self.stepInfo.removeValue(forKey: id)
                return
            }
            self.recordRun(start, trigger: .singleApp, items: [self.historyItem(path: id, before: row, step)])
        }
    }

    /// Cancel is offered on a single update while it is downloading or verifying, never once the swap has begun,
    /// and never during Update All (which has Stop) or on the admin and installer-package paths.
    public func canCancelUpdate(_ row: AppUpdateRow) -> Bool {
        guard cancellablePath == row.id, row.activity == .updating, !row.cancelRequested, let progress = row.progress else { return false }
        switch progress {
        case .downloading, .verifying: return true
        case .installing: return false
        }
    }

    /// A click on a row's Cancel. The update stops before anything is swapped: the download and staging folders are
    /// removed and the app is untouched. Does nothing once the commit point has been reached.
    public func cancelUpdate(id: String) {
        guard let row = row(id: id), canCancelUpdate(row) else { return }
        mutate(id) { $0.cancelRequested = true }
        operation?.cancel()
    }

    private func applyProgress(_ progress: UpdateProgress, to path: String) {
        func rank(_ p: UpdateProgress) -> Int {
            switch p { case .downloading: return 0; case .verifying: return 1; case .installing: return 2 }
        }
        mutate(path) { row in
            guard row.activity == .updating || row.activity == .moving, row.progress.map({ rank($0) <= rank(progress) }) ?? true else { return }
            row.progress = progress
        }
    }

    /// Sequential; a failure on one app never stops the rest. Open apps are skipped, not quit.
    /// Each app is rescanned and rechecked just before it is installed. Never passes admin consent.
    /// Only an explicit click (the Updates window, the menu item or the notification's Update All button)
    /// may call this, or the scheduler's automatic run (`automatic: true`, gated on the Automatic updates setting). `onFinished` receives what happened, once, when the run ends.
    /// It never installs Patched itself, in either form. `afterRun` is called once the run is over and nothing is working,
    /// unless Stop was pressed during the run: Stop also cancels what was to follow it (the scheduler's self-update).
    /// With `keys` (from a notification) only rows whose current offer is one of those advertised updates are
    /// installed, and each is rechecked to still be that same offer; everything else is left alone.
    /// Returns false when nothing was started.
    @discardableResult
    public func updateAll(onFinished: (@MainActor (UpdateAllSummary) -> Void)? = nil) -> Bool {
        // The Updates window's button: it has an alert, so it asks about the open apps itself.
        updateAll(only: nil, askInWindow: true, onFinished: onFinished)
    }

    @discardableResult
    func updateAll(only keys: Set<String>?, askInWindow: Bool = false, automatic: Bool = false, enforceOpen: Bool = false,
                   onFinished: (@MainActor (UpdateAllSummary) -> Void)? = nil,
                   afterRun: (@MainActor () -> Void)? = nil) -> Bool {
        // Enforced updates for open apps only ever change the automatic run, and only how an open app is recorded:
        // it is still skipped here, never quit. The question comes afterwards (`EnforcedUpdates`).
        let enforceOpen = enforceOpen && automatic
        updateAllInvocations += 1
        // A wait may have ended since the last check: count it now, so the run installs what is due.
        refreshUpdateWaits()
        var candidates = updatableRows
        // The automatic run is narrower than Update All: plain installs only. It never opens the App Store, and
        // it names its exclusions again here so they hold even if `updatableRows` ever changes.
        if automatic { candidates = candidates.filter { $0.isAutomaticallyInstallable } }
        if let keys { candidates = candidates.filter { keys.contains(updateKey(of: $0)) } }
        let paths = candidates.map(\.id)
        // App Store updates are never installed here; Update All only opens the App Store for them, once, after
        // the installable updates have run. With nothing installable, that is all it does.
        let storeAtStart = automatic ? 0 : scopedAppStoreCount(keys)
        let trigger: HistoryRun.Trigger = automatic ? .scheduled : .updateAll
        // New versions this run leaves for later, named in its history line (not for a notification's narrower run).
        let left = keys == nil ? [Self.waitingNote(rows.filter(\.isWaiting).count), Self.heldNote(rows.filter(\.isHeld).count)].compactMap { $0 } : []
        let waitingNote = left.isEmpty ? nil : left.joined(separator: SummaryPunctuation.comma)
        // A scheduled run with nothing it may install is still a run: "Checked 12 apps, all up to date".
        if automatic, paths.isEmpty, !isWorking, phase == .idle, !installBlocked {
            recordRun(beginRun(), trigger: .scheduled, items: [], note: waitingNote)
        }
        guard !paths.isEmpty || storeAtStart > 0, !isWorking, phase == .idle, !installBlocked else { return false }
        stopRequested = false
        let start = beginRun()
        var unlessStopped: (@MainActor () -> Void)?
        if let afterRun {
            unlessStopped = { [weak self] in
                guard let self, !self.stopRequested else { return }
                afterRun()
            }
        }
        if paths.isEmpty {
            launch({
                let opened = await self.urlOpener.openAppStoreUpdates()
                self.recordRun(start, trigger: trigger, items: [],
                               note: opened ? String(localized: "opened the App Store for \(storeAtStart)")
                                            : String(localized: "couldn't open the App Store"))
                self.summary = opened ? String(localized: "\(storeAtStart) to update in the App Store.") : Self.appStoreOpenFailure
                onFinished?(UpdateAllSummary(updated: 0, failed: 0, skippedOpen: 0, needsAdmin: self.knownNeedsAdmin(keys).count,
                                             appStore: opened ? storeAtStart : 0, appStoreFailed: opened ? 0 : storeAtStart))
            }, then: unlessStopped)
            return true
        }
        updateAllProgress = UpdateAllProgress(done: 0, total: paths.count, stopping: false)
        // `afterRun` (the scheduler's self-update) runs only once the run is over and nothing is working.
        launch({
            var updated = 0, failed = 0, skipped = 0, open = 0, stopped = 0, changed = 0
            var adminPaths = Set<String>()
            var openPaths: [String] = []
            var items: [HistoryItem] = []
            for (index, path) in paths.enumerated() {
                if self.stopRequested { stopped = paths.count - index; skipped += stopped; break }
                let before = self.row(id: path)
                // Never with admin rights: rows that need them are not in `updatableRows`, and one that turns
                // out to need them is skipped (and marked String(localized: "Update (admin)") when admin updates are on).
                let step = await self.performUpdate(path: path, quit: false, interactive: false, admin: false, onlyKeys: keys, respectWait: true)
                var item = self.historyItem(path: path, before: before, step)
                if enforceOpen, step == .skippedRunning {
                    item = HistoryItem(name: item.name, bundleID: item.bundleID, oldVersion: item.oldVersion, newVersion: nil,
                                       result: .skippedOpen, reason: Self.waitingToQuitText(item.name), detail: item.detail,
                                       enforcement: .waiting)
                }
                items.append(item)
                switch step {
                case .updated: updated += 1
                case .failed: failed += 1
                case .changed: changed += 1
                case .skippedRunning: skipped += 1; open += 1; openPaths.append(path)
                case .needsAdmin: skipped += 1; adminPaths.insert(path)
                }
                self.updateAllProgress?.done = index + 1
            }
            self.updateAllProgress = nil
            // The App Store, once, after the installs; not when the user chose Stop.
            var store = 0, storeFailed = 0
            let storeNow = (self.stopRequested || automatic) ? 0 : self.scopedAppStoreCount(keys)
            if storeNow > 0 {
                if await self.urlOpener.openAppStoreUpdates() { store = storeNow } else { storeFailed = storeNow }
            }
            self.summary = String(localized: "\(updated) updated") + (failed > 0 ? String(localized: ", \(failed) failed") : "")
                + (skipped > 0 ? String(localized: ", \(skipped) skipped") : "")
                + (store > 0 ? String(localized: ", \(store) to update in the App Store") : "")
                + (storeFailed > 0 ? SummaryPunctuation.nextSentence + Self.appStoreOpenFailure : SummaryPunctuation.stop)
            // Admin and installer rows are never installed here, whether known up front or found out, and
            // whether or not experimental admin updates are switched on. Installer-only updates count too.
            // Rows outside a notification's scope are not part of this run's report.
            let known = self.knownNeedsAdmin(keys)
            if self.stopRequested { openPaths = [] }
            var note: String?
            if stopped > 0 { note = String(localized: "\(stopped) not attempted after Stop") }
            if let waitingNote { note = [note, waitingNote].compactMap { $0 }.joined(separator: SummaryPunctuation.comma) }
            if store > 0 { note = [note, String(localized: "opened the App Store for \(store)")].compactMap { $0 }.joined(separator: SummaryPunctuation.comma) }
            if storeFailed > 0 { note = [note, String(localized: "couldn't open the App Store")].compactMap { $0 }.joined(separator: SummaryPunctuation.comma) }
            // Recorded before `onFinished`, so a summary notification can point at this run.
            self.recordRun(start, trigger: trigger, items: items, note: note)
            // The Updates window asks once, after the run, about the apps that were open; `launch` offers it
            // as soon as the run is over. The epoch is the one `launch` set for this run.
            if askInWindow, !openPaths.isEmpty {
                self.deferredQuit = .init(path: "", action: .updateOpen, paths: openPaths,
                                          message: self.openAppsQuestion(openPaths), epoch: self.epoch, installedVersion: nil)
            }
            onFinished?(UpdateAllSummary(updated: updated, failed: failed, skippedOpen: open,
                                         needsAdmin: adminPaths.union(known).count, stopped: stopped, changed: changed,
                                         appStore: store, appStoreFailed: storeFailed, openPaths: openPaths,
                                         waitingToQuit: enforceOpen && !openPaths.isEmpty ? open : 0))
        }, then: unlessStopped)
        return true
    }

    /// The history line for an open app the automatic run will ask about (enforced updates on).
    nonisolated static func waitingToQuitText(_ name: String) -> String {
        String(localized: "\(name) is open. Patched will ask you to quit it so it can update.")
    }
    /// The history line for an app quit and updated with no deferrals left.
    nonisolated static let quitAfterFinalDeferralText = String(localized: "Quit after the final deferral")
    /// The history line for an app that was asked to quit and stayed open.
    nonisolated static let couldNotQuitText = String(localized: "Couldn't quit, app is waiting for you")

    /// "Claude is open. Quit it, update and reopen it?" / "Claude and Slack are open. Quit them, ..."
    @_spi(Testing) public static func openAppsQuestion(names: [String]) -> String {
        let list: String
        switch names.count {
        case 0, 1: list = names.first ?? String(localized: "The app")
        case 2: list = String(localized: "\(names[0]) and \(names[1])")
        default: list = String(localized: "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])")
        }
        return names.count <= 1 ? String(localized: "\(list) is open. Quit it, update and reopen it?")
                                : String(localized: "\(list) are open. Quit them, update and reopen them?")
    }
    /// The question for these rows, named as listed.
    public func openAppsQuestion(_ paths: [String]) -> String {
        Self.openAppsQuestion(names: paths.map { row(id: $0)?.name ?? ($0 as NSString).lastPathComponent })
    }

    /// Quits, updates and reopens these apps one at a time, as confirmed by the user. The scheduler reaches it only
    /// through enforced updates for open apps (`EnforcedUpdates`), with `enforced` set: after the user's Update Now,
    /// or at the end of the final countdown the user saw. Only apps whose row can still be updated are kept. Honours
    /// Stop. Returns false when nothing was started. Quitting is always the polite quit of `RunningAppControlling.quit`:
    /// an app that stays open (often to ask about unsaved work) is left running.
    @discardableResult
    public func quitAndUpdate(paths requested: [String], onFinished: (@MainActor (UpdateAllSummary) -> Void)? = nil) -> Bool {
        quitAndUpdate(paths: requested, enforced: nil, onFinished: onFinished)
    }

    /// The offers an enforced quit may install: exactly the updates (`AvailableUpdate.key`) the user was asked about,
    /// and which of their apps had no deferrals left.
    struct EnforcedQuit: Equatable {
        let keys: Set<String>
        let finalPaths: Set<String>
    }

    @discardableResult
    func quitAndUpdate(paths requested: [String], enforced: EnforcedQuit?,
                       onFinished: (@MainActor (UpdateAllSummary) -> Void)? = nil) -> Bool {
        guard !isWorking, phase == .idle, !installBlocked else { return false }
        let paths = requested.filter { path in
            guard let row = row(id: path), canUpdate(row) else { return false }
            // Enforced: the automatic run's scope only, and only the very offer the user was asked about.
            guard let enforced else { return true }
            return row.isAutomaticallyInstallable && enforced.keys.contains(updateKey(of: row))
        }
        guard !paths.isEmpty else { return false }
        stopRequested = false
        updateAllProgress = UpdateAllProgress(done: 0, total: paths.count, stopping: false)
        let start = beginRun()
        launch {
            var updated = 0, failed = 0, stopped = 0, needsAdmin = 0, finalQuit = 0, couldNotQuit = 0
            var items: [HistoryItem] = []
            var recorded = false
            let record = {
                recorded = true
                self.recordRun(start, trigger: enforced != nil ? .scheduled : (paths.count == 1 ? .singleApp : .updateAll), items: items,
                               note: stopped > 0 ? String(localized: "\(stopped) not attempted after Stop") : nil)
            }
            defer { if !recorded { record() } }
            for (index, path) in paths.enumerated() {
                if self.stopRequested { stopped = paths.count - index; break }
                let before = self.row(id: path)
                let step = await self.performUpdate(path: path, quit: true, interactive: false, admin: false,
                                                    onlyKeys: enforced?.keys, cancellable: true)
                var item = self.historyItem(path: path, before: before, step)
                var stayedOpen = false
                if let enforced {
                    if step == .updated, enforced.finalPaths.contains(path) {
                        finalQuit += 1
                        item = HistoryItem(name: item.name, bundleID: item.bundleID, oldVersion: item.oldVersion, newVersion: item.newVersion,
                                           result: .updated, reason: Self.quitAfterFinalDeferralText, detail: item.detail,
                                           enforcement: .quitAfterFinalDeferral)
                    } else if step == .failed, item.detail == InstallRefusal.appWouldNotQuit("").code {
                        // Asked politely and still open: left running, never forced. It is tried again at the next run.
                        stayedOpen = true; couldNotQuit += 1
                        item = HistoryItem(name: item.name, bundleID: item.bundleID, oldVersion: item.oldVersion, newVersion: nil,
                                           result: .skippedOpen, reason: Self.couldNotQuitText, detail: item.detail,
                                           enforcement: .couldNotQuit)
                    } else if step == .failed, item.detail == InstallRefusal.heldByOtherApp("").code {
                        // Another app holds a helper of this one open, so nothing was quit. Skipped, not failed; it is
                        // asked about again at a later run once the holder is gone. The reason is the plain refusal text.
                        stayedOpen = true; couldNotQuit += 1
                        item = HistoryItem(name: item.name, bundleID: item.bundleID, oldVersion: item.oldVersion, newVersion: nil,
                                           result: .skippedOpen, reason: item.reason ?? Self.couldNotQuitText, detail: item.detail,
                                           enforcement: .couldNotQuit)
                    }
                }
                items.append(item)
                switch step {
                case .updated: updated += 1
                case .needsAdmin: needsAdmin += 1
                case .failed, .changed, .skippedRunning: if !stayedOpen { failed += 1 }
                }
                self.updateAllProgress?.done = index + 1
            }
            self.updateAllProgress = nil
            self.summary = String(localized: "\(updated) updated") + (failed > 0 ? String(localized: ", \(failed) failed") : "")
                + (stopped > 0 ? String(localized: ", \(stopped) skipped") : "") + SummaryPunctuation.stop
            // An enforced run is recorded before its summary, so the summary notification can point at it.
            if enforced != nil { record() }
            onFinished?(UpdateAllSummary(updated: updated, failed: failed, skippedOpen: 0, needsAdmin: needsAdmin, stopped: stopped,
                                         quitAfterFinalDeferral: finalQuit, couldNotQuit: couldNotQuit))
        }
        return true
    }

    static let appStoreOpenFailure = String(localized: "Couldn't open the App Store. Open it and choose Updates.")

    /// Paths of in-scope rows Update All never installs: admin and installer rows, and unsupported packages.
    private func knownNeedsAdmin(_ keys: Set<String>?) -> [String] {
        rows.filter {
            (keys == nil || keys!.contains(updateKey(of: $0)))
            && (($0.status == .updateAvailable && ($0.privilege != .standard || $0.needsManualAdmin)) || $0.status == .packageUnsupported)
        }.map(\.id)
    }

    /// App Store updates inside an Update All run's scope: every one, or those a notification advertised.
    private func scopedAppStoreCount(_ keys: Set<String>?) -> Int {
        appStoreRows.filter { keys == nil || keys!.contains(updateKey(of: $0)) }.count
    }

    /// Where Spotlight says the App Store's ID for an app is; replaced in tests. Read only on a click.
    @_spi(Testing) public var appStoreAdamID: @Sendable (String) -> Int? = { SpotlightAppStoreID.adamID(forPath: $0) }

    /// A click on a row's Open in App Store: that app's page when the lookup gave a listing, else the page for the
    /// App Store ID Spotlight holds for the app, else the Updates page, else the App Store app.
    /// Patched never installs an App Store app.
    public func openInAppStore(id: String) {
        guard let row = row(id: id), row.canOpenInAppStore, row.activity == .idle else { return }
        let page = row.outcome?.appStoreURL ?? appStoreAdamID(row.path).flatMap { $0 > 0 ? AppStoreLinks.appURL(trackID: $0) : nil }
        let direct = page.map { urlOpener.open($0) } ?? false
        if direct { return }
        let opener = urlOpener
        openTask = Task { [weak self] in
            if await opener.openAppStoreUpdates() { return }
            self?.mutate(id) { $0.result = .init(kind: .info, text: Self.appStoreOpenFailure) }
        }
    }

    // MARK: Moving from the App Store

    /// A click on Move to Developer's Version…: asks first, saying what happens to the app's data.
    public func askToMoveFromAppStore(id: String) {
        guard let row = row(id: id), canMoveFromAppStore(row), let swap = appStoreMove(row) else { return }
        guard helperActive() else {
            appStorePrompt = .notice(path: id, title: String(localized: "Patched needs its admin helper"),
                message: String(localized: "Apps from the App Store belong to the system. Turn on “Update apps that need admin rights” in Patched's Settings, then try again."))
            return
        }
        appStorePrompt = .move(swap, row: row, isOpen: row.bundleID.map { appIsRunning($0, row.path) } ?? false, epoch: epoch)
    }

    /// A click on Go Back to the App Store…: explains the steps, which are the user's to take.
    public func askToReturnToAppStore(id: String) {
        guard let row = row(id: id), !isWorking, let swap = appStoreReturn(row) else { return }
        appStorePrompt = .goBack(swap, row: row, epoch: epoch)
    }

    public func dismissAppStorePrompt() { appStorePrompt = nil }

    /// Puts the sheet away while the move carries on; the row still says how it is going, and the result is shown at the end.
    public func hideAppStoreMove() { appStoreMoveShown = nil }

    /// Acts only if the question is still about the current state of the same row.
    public func confirmAppStorePrompt(_ prompt: AppStoreMovePrompt) {
        appStorePrompt = nil
        guard prompt.epoch == epoch, !isWorking, phase == .idle, let row = row(id: prompt.path),
              row.installedVersion == prompt.installedVersion else { return }
        switch prompt.kind {
        case .notice: return
        case .goBack(let swap):
            guard appStoreReturn(row) == swap else { return }
            appStoreMoves?.reveal(row.path)
            if !urlOpener.open(AppStoreLinks.appURL(trackID: swap.appStoreID)) {
                appStorePrompt = .notice(path: row.path, title: String(localized: "Couldn't open the App Store"),
                    message: String(localized: "Open the App Store yourself and search for \(row.name)."))
            }
        case .move(let swap):
            guard canMoveFromAppStore(row), appStoreMove(row) == swap else { return }
            // Set together with the question's end, so that the sheet stays up and turns into the progress.
            appStoreMoveShown = row.path
            let start = beginRun()
            var finished: AppStoreMovePrompt?
            launch {
                finished = await self.performAppStoreMove(swap, row: row, quit: prompt.quits, start: start)
            } then: { self.appStorePrompt = finished; self.appStoreMoveShown = nil }
        }
    }

    private func performAppStoreMove(_ swap: AppStoreSwap, row: AppUpdateRow, quit: Bool, start: RunStart) async -> AppStoreMovePrompt {
        let path = row.path
        mutate(path) { $0.activity = .moving; $0.result = nil; $0.progress = nil; $0.quitsWhenReady = quit }
        let progress: UpdateProgressHandler = { [weak self] step in
            Task { @MainActor in self?.applyProgress(step, to: path) }
        }
        let step: StepResult
        let prompt: AppStoreMovePrompt
        do {
            let report = try await installer.moveFromAppStore(swap, appAt: path, quitIfRunning: quit, progress: progress)
            if let bundleID = row.bundleID { appStoreMoves?.store.moved.insert(bundleID) }
            let text = Self.reportText(name: row.name, report)
            mutate(path) {
                $0.installedVersion = report.toVersion; $0.installedDisplayVersion = nil; $0.status = .needsRecheck
                $0.outcome = nil; $0.latestVersion = nil; $0.result = .init(kind: .success, text: text)
            }
            stepInfo[path] = StepInfo(newVersion: report.toVersion)
            await refreshRow(path)
            step = .updated
            prompt = .notice(path: path, title: String(localized: "\(row.name) has moved"),
                             message: swap.data != .signInAgain
                                ? String(localized: "Patched now keeps \(row.name) up to date.")
                                : String(localized: "Patched now keeps \(row.name) up to date. Open it and sign in to carry on."),
                             tone: .success)
        } catch {
            let text = Self.moveFailure(name: row.name, error)
            mutate(path) { $0.result = .init(kind: .failure, text: text) }
            stepInfo[path] = StepInfo(detail: (error as? InstallRefusal).map { "\($0.code): \($0.message)" } ?? "\(error)")
            step = .failed
            prompt = .notice(path: path, title: String(localized: "\(row.name) wasn't moved"), message: text, tone: .problem)
        }
        recordRun(start, trigger: .singleApp, items: [historyItem(path: path, before: row, step)])
        mutate(path) { $0.activity = .idle; $0.progress = nil; $0.quitsWhenReady = false }
        return prompt
    }

    // MARK: Ignoring

    /// Whether the row's menu has a Hide item at all; `canIgnore` says whether it is enabled right now.
    public func offersHide(_ row: AppUpdateRow) -> Bool {
        editCatalogue != nil && row.bundleID != nil && !row.isIgnored && !row.isPatchedItself
    }
    public func canIgnore(_ row: AppUpdateRow) -> Bool {
        editCatalogue != nil && row.bundleID != nil && !row.isIgnored && !row.isPatchedItself && canEditIgnore(row)
    }
    public func canStopIgnoring(_ row: AppUpdateRow) -> Bool { editCatalogue != nil && row.isIgnored && canEditIgnore(row) }
    private func canEditIgnore(_ row: AppUpdateRow) -> Bool {
        phase == .idle && !isWorking && catalogueError == nil && row.activity == .idle
    }
    /// Rows the Updates screen lists: everything except apps the user ignores.
    public var updatesRows: [AppUpdateRow] { rows.filter { !$0.isIgnored && !$0.isHiddenBackgroundHelper } }
    /// Rows the Applications screen lists, hidden ones included (its Hidden segment shows them, helpers too, so
    /// each can be unhidden): everything except background-only helpers with no update to show.
    public var applicationsRows: [AppUpdateRow] { rows.filter { !$0.isHiddenBackgroundHelper || $0.isIgnored } }

    /// A click on Hide: writes an ignore entry for the app's bundle ID to the user catalogue, then checks that app again.
    public func ignore(id: String) {
        guard let row = row(id: id), canIgnore(row), let bundleID = row.bundleID else { return }
        editIgnore(row, bundleID: bundleID, ignored: true)
    }
    /// A click on Unhide: removes only that app's ignore entry, then checks the app again.
    public func stopIgnoring(id: String) {
        guard let row = row(id: id), canStopIgnoring(row), let bundleID = row.bundleID else { return }
        editIgnore(row, bundleID: bundleID, ignored: false)
    }
    private func editIgnore(_ row: AppUpdateRow, bundleID: String, ignored: Bool) {
        guard let edit = editCatalogue else { return }
        let path = row.id
        launch {
            var failure: String?
            do { try await Self.background { try edit(bundleID, ignored) } }
            catch { failure = (error as? CatalogueError)?.message ?? "\(error)" }
            // Every installed copy of the app shares the entry, so every copy is checked again, even after an
            // error: an edit can be committed and then fail its final sync, and the rows must match what is on
            // disk. Rechecking reads the catalogue as it really is.
            let copies = self.rows.filter { $0.bundleID == bundleID }.map(\.id)
            for copy in (copies.contains(path) ? copies : copies + [path]) { await self.refreshRow(copy) }
            if let failure {
                let text = (ignored ? String(localized: "Couldn't hide \(row.name). ") : String(localized: "Couldn't unhide \(row.name). ")) + failure
                self.mutate(path) { $0.result = .init(kind: .failure, text: text) }
                self.ignoreEditFailure = text
            } else {
                self.ignoreEditFailure = nil
            }
        }
    }
    /// Hides several apps as one operation, then calls `finished` with the names of any that couldn't be. False when it
    /// can't start now.
    @discardableResult
    func ignore(ids: [String], finished: @escaping @MainActor (_ failed: [String]) -> Void) -> Bool {
        let wanted = ids.compactMap { row(id: $0) }.filter(canIgnore)
        guard let edit = editCatalogue, !wanted.isEmpty, wanted.count == ids.count else { return false }
        var failed: [String] = []
        launch({
            for target in wanted {
                guard let bundleID = target.bundleID else { continue }
                let copies = self.rows.filter { $0.bundleID == bundleID }
                do {
                    try await Self.background { try edit(bundleID, true) }
                    // Nothing is looked up for a hidden app, so its row needs no new check.
                    for copy in copies {
                        guard let app = copy.outcome?.app else { await self.refreshRow(copy.id); continue }
                        self.replace(self.makeRow(AppCheckOutcome(app: app, teamID: nil, source: nil, lowConfidence: false, installable: false,
                                                                  result: .noSource, noSourceReason: .ignored,
                                                                  homebrewToken: copy.homebrewToken), icon: copy.icon))
                    }
                } catch {
                    failed.append(target.name)
                    // An edit can be committed and still fail its last step.
                    for copy in copies { await self.refreshRow(copy.id) }
                }
            }
            self.summary = Self.checkSummary(self.rows)
        }, then: { finished(failed) })
        return true
    }

    // MARK: Update sources

    /// Rows whose menu has Add (or Change) Update Source: the user gave the app a source earlier, or Patched found none,
    /// only one it can't install from, or one that doesn't work. Never Patched itself, a hidden app or an App Store app.
    public func offersSourceEdit(_ row: AppUpdateRow) -> Bool {
        guard sourceEditing != nil, let bundleID = row.bundleID, !row.isPatchedItself, !row.isIgnored,
              row.outcome?.app.isAppStore != true else { return false }
        if userSources[bundleID] != nil { return true }
        switch row.status {
        case .noSource: return row.outcome?.noSourceReason == .noPublicFeed
        case .notInstallable, .refused: return true
        default: return false
        }
    }
    public func hasUserSource(_ row: AppUpdateRow) -> Bool { row.bundleID.map { userSources[$0] != nil } ?? false }
    public func canEditSource(_ row: AppUpdateRow) -> Bool {
        offersSourceEdit(row) && canEditIgnore(row) && sourceSheet == nil
    }

    public func editSource(id: String) {
        guard let row = row(id: id), canEditSource(row), let bundleID = row.bundleID else { return }
        sourceSheet = UpdateSourceSheet(path: row.path, bundleID: bundleID, name: row.name, current: userSources[bundleID])
    }
    /// Closes the sheet. A lookup still running saves nothing.
    public func cancelSourceEdit() { sourceSheet = nil }

    /// Looks the pasted source up for this app, and saves it only if it answers with a release Patched can compare.
    public func saveSource(_ pasted: String) {
        guard let editing = sourceEditing, let sheet = sourceSheet, !sheet.isBusy, canStartSourceEdit(sheet) else { return }
        let source: UpdateSource
        switch UpdateSourceInput.parse(pasted) {
        case .success(let parsed): source = parsed
        case .failure(let problem): sourceSheet?.problem = Self.text(problem); return
        }
        sourceSheet?.isBusy = true; sourceSheet?.problem = nil
        launch {
            var problem: String?
            do {
                let outcome = try await Self.background { try await editing.trial(sheet.path, source) }
                if let outcome, outcome.app.bundleID == sheet.bundleID {
                    if case .refused(let reason) = outcome.result { problem = Self.text(refused: reason) }
                } else {
                    problem = String(localized: "\(sheet.name) has changed since the last check. Check again.")
                }
            } catch { problem = Self.catalogueMessage(error) }
            guard self.sourceSheet?.id == sheet.id else { return }      // closed while it was looked up
            if let problem {
                self.sourceSheet?.isBusy = false; self.sourceSheet?.problem = problem
                return
            }
            await self.commitSource(source, sheet: sheet, editing: editing)
        }
    }

    /// Goes back to whatever Patched finds for the app by itself.
    public func removeSource() {
        guard let editing = sourceEditing, let sheet = sourceSheet, !sheet.isBusy, sheet.current != nil, canStartSourceEdit(sheet) else { return }
        sourceSheet?.isBusy = true; sourceSheet?.problem = nil
        launch { await self.commitSource(nil, sheet: sheet, editing: editing) }
    }

    /// Something may have started (a scheduled check, say) since the sheet opened.
    private func canStartSourceEdit(_ sheet: UpdateSourceSheet) -> Bool {
        guard phase == .idle, !isWorking, catalogueError == nil else {
            sourceSheet?.problem = String(localized: "Patched is busy. Try again in a moment.")
            return false
        }
        return true
    }

    private func commitSource(_ source: UpdateSource?, sheet: UpdateSourceSheet, editing: UpdateSourceEditing) async {
        var failure: String?
        do { try await Self.background { try editing.edit(sheet.bundleID, source) } }
        catch { failure = (error as? CatalogueError)?.message ?? "\(error)" }
        // As for Hide: every copy shares the entry, and an edit can be committed and still fail its last step.
        for copy in rows.filter({ $0.bundleID == sheet.bundleID }).map(\.id) { await refreshRow(copy) }
        guard sourceSheet?.id == sheet.id else { return }
        if let failure {
            sourceSheet?.isBusy = false
            sourceSheet?.problem = String(localized: "Couldn't save the update source: \(failure)")
        } else { sourceSheet = nil }
    }

    nonisolated static func text(refused reason: RefusalReason) -> String {
        if case .network("HTTP 404") = reason { return String(localized: "Nothing was found at that address.") }
        return String(localized: "That didn't work: \(PlainCheckText.text(reason))")
    }
    nonisolated static func text(_ problem: UpdateSourceInput.Problem) -> String {
        switch problem {
        case .empty: return String(localized: "Paste an address first.")
        case .insecure: return String(localized: "That address starts with http. Patched only uses https addresses.")
        case .notARepository: return String(localized: "That isn't a GitHub repository. Paste its address, such as https://github.com/owner/name.")
        case .unreadable: return String(localized: "Patched can't read that address. Paste a Sparkle feed address or a GitHub repository.")
        }
    }

    private var openTask: Task<Void, Never>?

    /// A click on an admin-required row's Open <app>: opens that app at its installed path so the user can
    /// use its own updater. Only this click opens an app; checks, notifications and Update All never do.
    public func openApp(id: String) {
        guard let row = row(id: id), canOpenApp(row) else { return }
        let opener = urlOpener, path = row.path, name = row.name, team = row.outcome?.teamID
        // The bundle ID seen when the row was built is what must still be at the path.
        guard let bundleID = row.bundleID else {
            staleForOpen(id, String(localized: "\(name) can't be verified before opening. Check again."))
            return
        }
        mutate(id) { $0.result = nil }
        openTask = Task { [weak self] in
            switch await opener.openApplication(atPath: path, expectedBundleID: bundleID, expectedTeamID: team) {
            case .opened: return
            case .changed: self?.staleForOpen(id, String(localized: "\(name) has changed since the last check, so it was not opened. Check again."))
            case .failed: self?.mutate(id) { $0.result = .init(kind: .failure, text: String(localized: "Couldn't open \(name). Open it from your Applications folder.")) }
            }
        }
    }

    /// Identity of a row's current offer, as a notification advertises it.
    func updateKey(of row: AppUpdateRow) -> String {
        var build = ""
        if case .updateAvailable(let offer)? = row.outcome?.result { build = offer.buildVersion ?? "" }
        return AvailableUpdate(path: row.path, name: row.name, version: row.latestVersion ?? "?", build: build).key
    }

    /// Stops Update All after the app currently being installed; an install already begun is never interrupted.
    public func stopUpdateAll() {
        cancelQueuedUpdateAll()
        guard updateAllProgress != nil else { return }
        stopRequested = true; updateAllProgress?.stopping = true
    }

    /// A click on Roll back. With admin updates on, an app that needs admin rights is rolled back through
    /// macOS's prompt; a user-replaceable one never prompts.
    public func rollBack(id: String) {
        guard let row = row(id: id), canRollBack(row) else { return }
        launch { await self.performRollback(path: id, quit: false); self.countAgain() }
    }

    /// Whether a click on this row's Update may pass admin consent: only for the part that is switched on.
    private func mayUseAdmin(_ row: AppUpdateRow) -> Bool {
        switch row.privilege {
        case .standard: return false
        case .admin: return adminUpdatesEnabled
        case .installer, .vendorPackage: return packageUpdatesEnabled
        }
    }

    /// The Done button while Apple's Installer is open: Patched then checks what was installed.
    public func finishInstaller() { currentAdmin?.userFinishedInstaller() }

    public func recover() {
        guard !isWorking, phase == .idle else { return }
        launch { await self.performRecover(quit: false) }
    }

    /// Acts only if the confirmation is still the one raised for the current state of the same row.
    public func confirmQuit() {
        guard let pending = pendingQuit, !isWorking, phase == .idle, pending.epoch == epoch else { pendingQuit = nil; return }
        pendingQuit = nil
        switch pending.action {
        case .update:
            guard let row = row(id: pending.path), canUpdate(row), row.installedVersion == pending.installedVersion else { return }
            let admin = mayUseAdmin(row)
            let start = beginRun()
            launch {
                let step = await self.performUpdate(path: pending.path, quit: true, interactive: false, admin: admin, cancellable: true,
                                                    allowUpgrade: pending.allowUpgrade)
                self.countAgain()
                self.recordRun(start, trigger: .singleApp, items: [self.historyItem(path: pending.path, before: row, step)])
            }
        case .rollback:
            guard let row = row(id: pending.path), canRollBack(row), row.installedVersion == pending.installedVersion else { return }
            launch { await self.performRollback(path: pending.path, quit: true); self.countAgain() }
        case .recover:
            launch { await self.performRecover(quit: true) }
        case .updateOpen:
            quitAndUpdate(paths: pending.paths)
        }
    }
    public func cancelQuit() { pendingQuit = nil }

    // MARK: Report Missing App

    /// Explains one app for a missing-app report. nil (fixtures): the report says the reasoning is not available.
    @_spi(Testing) public var explainApp: AppUpdateExplain?
    /// Copies a report to the clipboard; false when nothing was copied. `live()` sets the real pasteboard.
    @_spi(Testing) public var copyToClipboard: @MainActor (String) -> Bool = { _ in false }
    /// Where reports are filed. nil: the report is only copied.
    @_spi(Testing) public var reportRepository: URL? = PublicLinks.repository
    /// The Patched and macOS versions a report names. `live()` sets Patched's.
    @_spi(Testing) public var reportPatchedVersion: String?
    @_spi(Testing) public var reportMacOSVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()
    /// What the last Report Missing App click did, for the Applications screen. Cleared by dismissing it.
    @Published public private(set) var reportNotice: String?
    public func dismissReportNotice() { reportNotice = nil }

    /// Rows whose menu has Report Missing App: no update source was found, or only an unconfirmed one. Never
    /// Patched itself, a hidden app, an App Store app, or an app the catalogue already knows is updated elsewhere.
    public func offersMissingAppReport(_ row: AppUpdateRow) -> Bool {
        guard !row.isPatchedItself, !row.isIgnored, row.outcome?.app.isAppStore != true else { return false }
        switch row.status {
        case .noSource: return row.outcome?.noSourceReason == .noPublicFeed
        case .notInstallable: return row.outcome?.lowConfidence == true && row.outcome?.edSignatureBlock == nil
        default: return false
        }
    }
    public func canReportMissingApp(_ row: AppUpdateRow) -> Bool {
        offersMissingAppReport(row) && row.activity == .idle && reportTask == nil
    }
    private var reportTask: Task<Void, Never>?

    /// A click on Report Missing App: explains the app afresh, copies the report, and opens a pre-filled issue on
    /// the public repository for the person to read and submit. Patched sends nothing itself.
    public func reportMissingApp(id: String) {
        guard let row = row(id: id), canReportMissingApp(row) else { return }
        let explain = explainApp, opener = urlOpener, repository = reportRepository
        let name = row.name, path = row.path, bundleID = row.bundleID, version = row.installedVersion
        let status = row.status == .noSource ? "no update source found" : "unconfirmed match (\(row.source))"
        let patched = reportPatchedVersion, macOS = reportMacOSVersion
        reportNotice = nil
        reportTask = Task { [weak self] in
            var trace: [String]?
            if let explain { trace = (try? await explain(path)) ?? nil }
            guard let self else { return }
            defer { self.reportTask = nil }
            let report = MissingAppReport.make(name: name, path: path, bundleID: bundleID, version: version, status: status,
                                               trace: trace, patchedVersion: patched, macOSVersion: macOS)
            let copied = self.copyToClipboard(report.clipboardText)
            let opened = repository.flatMap { report.issueURL(repository: $0) }.map { opener.open($0) } ?? false
            switch (opened, copied) {
            case (true, true):
                self.reportNotice = String(localized: "A report for \(name) is open in your browser. It's also copied, so you can email it to hello@patched.im instead.")
            case (true, false):
                self.reportNotice = String(localized: "A report for \(name) is open in your browser.")
            case (false, true):
                self.reportNotice = String(localized: "A report for \(name) is copied. Paste it into an email to hello@patched.im.")
            case (false, false):
                self.reportNotice = String(localized: "Couldn't open or copy a report for \(name). Email hello@patched.im with the app's name.")
            }
        }
    }

    /// Re-reads backups, unfinished and unreadable journals, and whether the catalogue can be loaded.
    public func refreshInstallerState() async {
        let installer = installer, probe = probeCatalogue
        if let read = sourceEditing?.read {
            let sources = await Self.background { read() }
            if sources != userSources { userSources = sources }
        }
        let state = await Self.background { (installer.unfinishedTransactionCount(), installer.allBackups(),
                                              installer.unreadableJournalPaths(), probe()) }
        unfinishedCount = state.0
        notice = setupProbe()
        unreadableJournals = state.2
        catalogueError = state.3.map { Self.catalogueBanner($0) }
        applyBackups(state.1)
    }

    // MARK: Backups

    /// Deletes backups older than the "Keep backups" choice allows. The default (and no setting) does nothing. Skipped
    /// while anything is running; update runs and single updates call `runBackupRetention()` themselves, before they
    /// release the busy state. Deletion is off the main actor and the installer refuses anything an unfinished
    /// transaction still needs.
    @_spi(Testing) public func applyBackupRetention() async {
        guard !isWorking, phase == .idle else { return }
        // Roll Back is offered from the backups on disk, so it is withdrawn for whatever was just deleted.
        if await runBackupRetention() {
            await refreshInstallerState()
            if backupUsage != nil { await refreshBackupUsage() }
        }
    }

    /// Returns whether anything was deleted.
    @discardableResult
    private func runBackupRetention() async -> Bool {
        guard let cutoff = backupRetention?.retention.cutoff(now: retentionNow()) else { return false }
        let installer = installer
        let result = await Self.background { installer.deleteBackups(olderThan: cutoff) }
        return result.deletedCount > 0
    }

    /// Reads the backups folder's size off the main actor. Callers that arrive while a read is running wait for that
    /// read instead of starting another walk of the folder, and an unchanged result is not published again, so a view
    /// that refreshes when it updates cannot feed itself.
    public func refreshBackupUsage() async {
        if let running = backupUsageTask { await running.value; return }
        let installer = installer
        let task = Task { await Self.background { installer.backupUsage() } }
        backupUsageTask = task
        let usage = await task.value
        backupUsageTask = nil
        backupUsageReads &+= 1
        let fresh = BackupUsage(apps: usage.apps, bytes: usage.bytes)
        if backupUsage != fresh { backupUsage = fresh }
    }
    private var backupUsageTask: Task<(apps: Int, bytes: Int64), Never>?
    /// How many times the backups folder has been measured. For checks.
    @_spi(Testing) public private(set) var backupUsageReads = 0

    /// Delete Backups…: every backup, under the installer's safety rules. Runs as an operation, so it cannot overlap an
    /// update, and Roll Back is withdrawn for what was deleted when it ends.
    public func deleteAllBackups() {
        guard !isWorking, phase == .idle else { return }
        backupCleanupNote = nil
        let installer = installer
        launch({ [weak self] in
            let result = await Self.background { installer.deleteBackups(olderThan: nil) }
            self?.backupCleanupNote = Self.cleanupNote(result)
        }, then: { [weak self] in
            guard let self else { return }
            Task { await self.refreshBackupUsage() }
        })
    }

    nonisolated static func cleanupNote(_ result: BackupCleanupResult) -> String? {
        if result.skippedBecauseBusy {
            return String(localized: "Some backups were kept because an update is unfinished or in progress. Try again when it is done.")
        }
        if !result.failedPaths.isEmpty { return String(localized: "Some backups could not be deleted.") }
        return nil
    }

    /// Show in Finder: opens the backups folder.
    @discardableResult public func showBackupsInFinder() -> Bool {
        guard let folder = installer.backupsFolder else { return false }
        return urlOpener.open(URL(fileURLWithPath: folder, isDirectory: true))
    }

    @_spi(Testing) public func waitUntilIdle() async {
        await checkTask?.value
        await operation?.value
        await openTask?.value
        await reportTask?.value
        await selfApplyTask?.value
        await macOSApplyTask?.value
        await selfInstallTask?.value
    }

    // MARK: Operations

    private enum StepResult { case updated, failed, skippedRunning, needsAdmin, changed }

    /// Runs one operation with `isWorking` set, so nothing else (a check, Update All, an automatic run, a rollback,
    /// recovery or a Self Service install) can start until it ends. `then` runs once `isWorking` is false again.
    /// Internal so the Self Service controller shares the same busy state.
    func launch(_ work: @escaping @MainActor () async -> Void, then: (@MainActor () -> Void)? = nil) {
        isWorking = true
        epoch += 1; pendingQuit = nil; pendingUpgrade = nil; appStorePrompt = nil; uninstallPrompt = nil; deferredQuit = nil
        operation = Task { [weak self] in
            await work()
            guard let self else { return }
            // Still busy here, so nothing else can start while old backups are deleted.
            await self.runBackupRetention()
            await self.refreshInstallerState()
            self.isWorking = false
            self.operation = nil
            // Offered only now that confirming can actually run.
            self.pendingQuit = self.deferredQuit
            self.deferredQuit = nil
            self.writeStatusReport(checkedAt: nil)
            then?()
        }
    }

    /// Rescans one app and replaces its row with what is now on disk. When that cannot be done the row is
    /// marked as needing a new check, and its actions stay disabled until it has one.
    private func refreshRow(_ path: String) async {
        let recheck = recheckApp
        do {
            let fresh = try await Self.background { try await recheck(path) }
            guard let old = row(id: path) else { return }
            guard let fresh else { markStale(path, String(localized: "The app is no longer at this location.")); return }
            var row = makeRow(fresh, icon: old.icon)
            row.result = old.result
            row.rollbackVersion = old.rollbackVersion
            row.rollbackUnsupported = old.rollbackUnsupported
            replace(row)
        } catch {
            catalogueError = Self.catalogueMessage(error)
            markStale(path, nil)
        }
    }

    /// An Open that was refused because the app is no longer the one that was checked: show it as an error on
    /// the row, drop the Open button and require a fresh check.
    private func staleForOpen(_ path: String, _ message: String) {
        mutate(path) {
            $0.status = .needsRecheck; $0.outcome = nil; $0.latestVersion = nil; $0.activity = .idle
            $0.needsManualAdmin = false
            $0.result = .init(kind: .failure, text: message)
        }
    }

    private func markStale(_ path: String, _ detail: String?) {
        mutate(path) {
            $0.status = .needsRecheck; $0.outcome = nil; $0.latestVersion = nil; $0.activity = .idle
            if let detail { $0.result = .init(kind: .info, text: detail) }
        }
    }

    private func replace(_ row: AppUpdateRow) {
        guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
        rows[index] = row
    }

    /// An `AdminInteraction` for one explicit action; it routes Apple's Installer's notice to the sheet.
    private func makeAdminInteraction(path: String, name: String) -> AdminInteraction {
        let token = UUID()
        let interaction = AdminInteraction(onInstallerOpened: { [weak self] message in
            Task { @MainActor in
                // A notice that arrives after its action ended must not reopen the sheet.
                guard let self, self.adminToken == token else { return }
                self.installerWait = AppUpdateInstallerWait(path: path, name: name, message: message)
            }
        })
        adminToken = token
        currentAdmin = interaction
        return interaction
    }

    private func endAdminInteraction() { currentAdmin = nil; adminToken = nil; installerWait = nil }

    /// `allowUpgrade`: only a confirmed click on one row may install a major upgrade. Everything else (Update All, an
    /// automatic run, a notification) leaves an offer that has become a major upgrade since the last check.
    private func performUpdate(path: String, quit: Bool, interactive: Bool, admin: Bool, onlyKeys: Set<String>? = nil,
                               cancellable: Bool = false, allowUpgrade: Bool = false, respectWait: Bool = false) async -> StepResult {
        stepInfo[path] = nil
        guard let shown = row(id: path), shown.outcome != nil else { return .failed }
        let quitsWhenReady = quit && shown.bundleID.map { appIsRunning($0, path) } == true
        mutate(path) { $0.activity = .updating; $0.result = nil; $0.progress = nil; $0.cancelRequested = false; $0.quitsWhenReady = quitsWhenReady }
        // Whatever way this ends, the row stops showing progress and Cancel.
        defer {
            if cancellablePath == path { cancellablePath = nil }
            mutate(path) { $0.progress = nil; $0.cancelRequested = false; $0.quitsWhenReady = false }
        }
        // Rescan this one app and check it afresh; install only what is still an installable update now.
        let recheck = recheckApp
        let outcome: AppCheckOutcome
        do {
            guard let fresh = try await Self.background({ try await recheck(path) }) else {
                markStale(path, String(localized: "\(shown.name) is no longer at this location. Check again."))
                return .failed
            }
            // A policy that arrived since the last check counts too.
            refreshAppPolicies()
            if appPolicies.hold(for: fresh) != nil {
                var row = makeRow(fresh, icon: shown.icon)
                row.rollbackVersion = shown.rollbackVersion
                row.rollbackUnsupported = shown.rollbackUnsupported
                row.result = .init(kind: .info, text: PlainRefusalText.text(name: shown.name, .heldByOrganisation("")))
                replace(row)
                return .changed
            }
            // A notification-scoped run installs only the very offer that was advertised.
            let inScope = onlyKeys.map { keys in Self.updateKey(fresh).map(keys.contains) ?? false } ?? true
            guard case .updateAvailable = fresh.result, fresh.installable, inScope, allowUpgrade || fresh.majorUpgrade == nil,
                  skippedVersions?.isSkipped(fresh) != true else {
                var row = makeRow(fresh, icon: shown.icon)
                row.rollbackVersion = shown.rollbackVersion
                row.rollbackUnsupported = shown.rollbackUnsupported
                row.result = .init(kind: .info, text: String(localized: "\(shown.name) changed since the last check, so nothing was installed."))
                replace(row)
                return onlyKeys == nil ? .failed : .changed
            }
            // Update All and automatic updates: a newer version that turned up since the check starts its own wait.
            if respectWait {
                var row = makeRow(fresh, icon: shown.icon)
                if let until = row.waitingUntil {
                    row.rollbackVersion = shown.rollbackVersion
                    row.rollbackUnsupported = shown.rollbackUnsupported
                    let when = AppUpdateRow.waitDateText(until)
                    row.result = .init(kind: .info, text: String(localized: "\(shown.name) has a newer version since the last check, so it waits until \(when)."))
                    replace(row)
                    return .changed
                }
            }
            outcome = fresh
            mutate(path) { $0.outcome = fresh }
        } catch {
            catalogueError = Self.catalogueMessage(error)
            markStale(path, String(localized: "\(shown.name): the catalogue could not be read, so nothing was installed."))
            return .failed
        }
        let interaction = admin ? makeAdminInteraction(path: path, name: outcome.app.name) : nil
        defer { if interaction != nil { endAdminInteraction() } }
        // Only the ordinary path reports progress and can be cancelled, and only for a single update.
        let reporting = interaction == nil
        if cancellable && reporting { cancellablePath = path }
        let report: UpdateProgressHandler = { [weak self] step in
            Task { @MainActor in self?.applyProgress(step, to: path) }
        }
        let progress: UpdateProgressHandler? = reporting ? report : nil
        do {
            // The installer enforces `installable` itself as well.
            let report = try await installer.update(outcome, quitIfRunning: quit, admin: interaction, progress: progress)
            stepInfo[path] = StepInfo(newVersion: report.toVersion)
            mutate(path) {
                $0.result = .init(kind: .success, text: Self.reportText(name: outcome.app.name, report))
                $0.installedVersion = report.toVersion; $0.installedDisplayVersion = nil; $0.status = .needsRecheck; $0.outcome = nil
                $0.progress = nil; $0.cancelRequested = false
            }
            // A Cancel that arrived too late to matter must not spoil the recheck of what is now installed.
            if Task.isCancelled { await Task { @MainActor in await self.refreshRow(path) }.value } else { await refreshRow(path) }
            return .updated
        } catch is CancellationError {
            stepInfo[path] = StepInfo(cancelled: true)
            mutate(path) {
                $0.activity = .idle
                $0.result = .init(kind: .info, text: String(localized: "Cancelled. \(outcome.app.name) was not changed."))
            }
            return .failed
        } catch let refusal as InstallRefusal {
            let name = outcome.app.name
            if case .updatedItself = refusal {
                // The app installed its own update while Patched worked; the installer verified it and changed nothing.
                // That is the outcome the user wanted, so it is an update, not a failure.
                let installed = (try? BundleFacts.read(bundleAt: path)).map { InstallTarget.versionText($0.shortVersion, $0.build) }
                stepInfo[path] = StepInfo(newVersion: installed, detail: refusal.code)
                mutate(path) {
                    $0.result = .init(kind: .success, text: PlainRefusalText.text(name: name, refusal))
                    if let installed { $0.installedVersion = installed }
                    $0.installedDisplayVersion = nil; $0.status = .needsRecheck; $0.outcome = nil
                    $0.progress = nil; $0.cancelRequested = false
                }
                if Task.isCancelled { await Task { @MainActor in await self.refreshRow(path) }.value } else { await refreshRow(path) }
                return .updated
            }
            stepInfo[path] = StepInfo(detail: refusal.code)
            if case .needsAdmin = refusal, interaction == nil {
                // Needs admin rights whether or not the experimental admin path is on; only with it on does
                // the row offer String(localized: "Update (admin)").
                let format: ArtifactFormat? = { if case .updateAvailable(let offer) = outcome.result { return offer.format }; return nil }()
                if Self.hasVendorPackage(outcome, format: format, packageUpdates: packageUpdatesEnabled) {
                    // The developer's own package can do it through Apple's Installer: the row offers Update….
                    markNeedsAdmin(path)
                    mutate(path) {
                        $0.activity = .idle; $0.privilege = .vendorPackage; $0.needsManualAdmin = false
                        $0.result = .init(kind: .info, text: String(localized: "\(name) needs admin rights. Choose Update…; Apple's Installer opens and asks for your password."))
                    }
                } else if adminUpdatesEnabled {
                    markNeedsAdmin(path)
                    mutate(path) {
                        $0.activity = .idle; $0.privilege = .admin
                        $0.result = .init(kind: .info, text: String(localized: "\(name) needs admin rights. Choose Update (admin); macOS asks for your password for this one update."))
                    }
                } else {
                    // Patched cannot do this one. Remember it, so the row offers Open <app> from now on.
                    markNeedsAdmin(path)
                    let result = Self.refusalResult(name: name, refusal, format: format)
                    mutate(path) { $0.activity = .idle; $0.needsManualAdmin = true; $0.result = result }
                }
                return .needsAdmin
            }
            if case .appRunning = refusal, !quit {
                if interactive {
                    deferredQuit = .init(path: path, action: .update, message: String(localized: "\(name) is open. Quit it, update, and reopen it?"),
                                         epoch: epoch, installedVersion: shown.installedVersion, allowUpgrade: allowUpgrade)
                }
                mutate(path) {
                    $0.activity = .idle
                    // During Update All every Update button stays disabled until the run ends, so until then the row
                    // says when Update can be chosen rather than point at a greyed-out button.
                    $0.result = .init(kind: .info, text: String(localized: "\(name) is open. Choose Update to quit it, update and reopen it."),
                                      whileBusy: String(localized: "\(name) is open. When the current updates finish, choose Update to quit it, update and reopen it."))
                }
                return .skippedRunning
            }
            let format: ArtifactFormat? = { if case .updateAvailable(let offer) = outcome.result { return offer.format }; return nil }()
            let result = Self.refusalResult(name: name, refusal, format: format)
            mutate(path) { $0.activity = .idle; $0.result = result }
            return .failed
        } catch {
            stepInfo[path] = StepInfo(detail: "internal_error: \(error)")
            mutate(path) {
                $0.activity = .idle
                $0.result = .init(kind: .failure, text: OutcomeText.line(name: outcome.app.name, status: "refused", from: nil,
                    to: nil, backupFolder: nil, reason: "internal_error", detail: "\(error)"))
            }
            return .failed
        }
    }

    // MARK: History

    /// What one step learnt that `StepResult` does not say: the version installed, a Cancel, a refusal code.
    private struct StepInfo {
        var newVersion: String? = nil
        var cancelled = false
        var detail: String? = nil
    }

    /// The start of a run: when it began, and what the last check had found.
    struct RunStart {
        let at: Date
        let appsChecked: Int
        let updatesFound: Int
        /// Apps whose last check failed, so "all up to date" is never claimed for them.
        var notChecked = 0
        /// Versions the user skipped, so "all up to date" is never claimed for those apps either.
        var skipped = 0
    }

    func beginRun() -> RunStart {
        // Every update on offer counts as found, as in the menu, including ones Patched cannot install itself.
        let found = rows.filter {
            $0.status == .updateAvailable || $0.status == .appStoreUpdate || $0.status == .packageUnsupported || $0.status == .notInstallable
                || $0.status == .held
        }.count
        let failed = rows.filter { if case .refused = $0.status { return true }; return false }.count
        let checked = rows.filter { $0.status != .pending && $0.status != .needsRecheck }.count - failed
        return RunStart(at: historyNow(), appsChecked: checked, updatesFound: found, notChecked: failed,
                        skipped: rows.filter(\.isSkipped).count)
    }

    /// Records a finished run and makes it the menu's last run. Does nothing without a store.
    func recordRun(_ start: RunStart, trigger: HistoryRun.Trigger, items: [HistoryItem], outcome: HistoryRun.Outcome? = nil,
                   note: String? = nil) {
        guard let history else { return }
        var note = note
        if start.notChecked > 0, outcome != .deferred {
            let missed = start.notChecked == 1 ? String(localized: "couldn't check 1 app")
                                               : String(localized: "couldn't check \(start.notChecked) apps")
            note = [note, missed].compactMap { $0 }.joined(separator: SummaryPunctuation.comma)
        }
        // Only where the line would otherwise say everything is up to date.
        if items.isEmpty, start.updatesFound == 0, outcome == nil, let skipped = Self.skippedNote(start.skipped) {
            note = [note, skipped].compactMap { $0 }.joined(separator: SummaryPunctuation.comma)
        }
        let run = HistoryRun(startedAt: start.at, finishedAt: max(start.at, historyNow()), trigger: trigger,
                             appsChecked: start.appsChecked, updatesFound: start.updatesFound, outcome: outcome, note: note, items: items)
        history.record(run)
        lastRun = run
    }

    /// A self-update (automatic: a scheduled run; clicked: a single-app run) with one line for Patched. Written
    /// straight away, before Patched quits and reopens to finish.
    private func recordSelfUpdate(_ at: Date, version: String, from: String?, result: HistoryItem.Result, reason: String?, detail: String?,
                                  trigger: HistoryRun.Trigger) {
        let item = HistoryItem(name: "Patched", bundleID: PatchedReleaseKey.bundleID, oldVersion: from,
                               newVersion: result == .updated ? version : nil, result: result, reason: reason, detail: detail)
        recordRun(RunStart(at: at, appsChecked: 1, updatesFound: 1), trigger: trigger, items: [item])
    }

    /// A scheduled run that could not start yet, and why.
    func recordDeferredAutomaticRun() {
        guard let reason = automaticRunWaitReason else { return }
        recordRun(beginRun(), trigger: .scheduled, items: [], outcome: .deferred, note: reason)
    }

    /// Not Now answers to the enforced-updates question: a scheduled run with one line per app deferred.
    func recordEnforcedDeferrals(_ items: [HistoryItem]) {
        guard !items.isEmpty else { return }
        recordRun(RunStart(at: historyNow(), appsChecked: items.count, updatesFound: items.count), trigger: .scheduled, items: items)
    }

    /// Reads the newest run from the store again (at launch, and when History is shown, to see command-line runs).
    public func reloadHistory() { lastRun = history?.runs().first }

    /// One app's line in the history, from its row before the step, the step's result and the row's message after it.
    private func historyItem(path: String, before: AppUpdateRow?, _ step: StepResult) -> HistoryItem {
        let after = row(id: path)
        let info = stepInfo.removeValue(forKey: path)
        let result: HistoryItem.Result
        switch step {
        case .updated: result = .updated
        case .failed: result = info?.cancelled == true ? .cancelled : .failed
        case .skippedRunning: result = .skippedOpen
        case .needsAdmin: result = .needsAdmin
        case .changed: result = .changed
        }
        let old = before.map { $0.installedDisplayVersion ?? $0.installedVersion }
        // Only an update that happened has a new version; a failed or skipped one stays at the old version.
        let new = step == .updated ? (info?.newVersion ?? before?.latestVersion) : nil
        return HistoryItem(name: before?.name ?? after?.name ?? (path as NSString).lastPathComponent,
                           bundleID: before?.bundleID ?? after?.bundleID, oldVersion: old, newVersion: new, result: result,
                           reason: after?.result?.text, detail: info?.detail)
    }

    private func performRollback(path: String, quit: Bool) async {
        guard let row = row(id: path) else { return }
        mutate(path) { $0.activity = .rollingBack; $0.result = nil }
        // An explicit click: with admin updates on, an admin-owned app may be rolled back through macOS's prompt.
        let interaction = adminUpdatesEnabled ? makeAdminInteraction(path: path, name: row.name) : nil
        defer { if interaction != nil { endAdminInteraction() } }
        do {
            let report = try await installer.rollBack(appAt: path, quitIfRunning: quit, admin: interaction)
            mutate(path) {
                $0.installedVersion = report.toVersion; $0.installedDisplayVersion = nil; $0.status = .needsRecheck; $0.outcome = nil; $0.latestVersion = nil
                $0.result = .init(kind: .success, text: Self.reportText(name: row.name, report))
            }
            await refreshRow(path)
            skipRolledBack(path, from: report.fromVersion)
            mutate(path) { $0.activity = .idle }
        } catch let refusal as InstallRefusal {
            if case .appRunning = refusal, !quit {
                deferredQuit = .init(path: path, action: .rollback, message: String(localized: "\(row.name) is open. Quit it, roll it back, and reopen it?"),
                                     epoch: epoch, installedVersion: row.installedVersion)
                mutate(path) { $0.activity = .idle }
                return
            }
            let result = Self.refusalResult(name: row.name, refusal, format: nil)
            mutate(path) { $0.activity = .idle; $0.result = result }
        } catch {
            mutate(path) {
                $0.activity = .idle
                $0.result = .init(kind: .failure, text: OutcomeText.line(name: row.name, status: "refused", from: nil,
                    to: nil, backupFolder: nil, reason: "internal_error", detail: "\(error)"))
            }
        }
    }

    /// After a check: closes unfinished updates whose new version turns out to be installed and verified (Apple's
    /// Installer finished after Patched stopped waiting, say), so the Recover banner does not outlive the problem.
    /// Anything that still needs a decision is left for Recover.
    func resolveSettledUpdates() async {
        let installer = installer
        let settled = await Self.background { await installer.resolveSettledUnfinished() }
        var lines: [String] = []
        for entry in settled.entries {
            guard case .success(.completed) = entry.result else { continue }
            let name = ((entry.targetPath as NSString).lastPathComponent as NSString).deletingPathExtension
            lines.append(String(localized: "\(name): the earlier update had finished; nothing to recover."))
            markHistoryResolved(entry)
        }
        if !lines.isEmpty { recoveryMessage = lines.joined(separator: "\n") }
    }

    private func markHistoryResolved(_ entry: AppRecoveryResult.Entry) {
        // Only a completed update means the failed run's update is in fact installed.
        guard let bundleID = entry.bundleID, case .success(.completed) = entry.result else { return }
        history?.markUnfinishedUpdateResolved(bundleID: bundleID, at: historyNow())
        reloadHistory()
    }

    private func performRecover(quit: Bool) async {
        let result = await installer.recoverUnfinished(quitIfRunning: quit)
        for entry in result.entries { markHistoryResolved(entry) }
        var lines: [String] = result.unreadable.map { String(localized: "journal \($0): unreadable, left in place for inspection") }
        var running = false
        var touched: [String] = []
        for report in result.entries {
            touched.append(report.targetPath)
            switch report.result {
            case .success(let outcome):
                let text: String
                switch outcome {
                case .discarded: text = String(localized: "interrupted before any change; leftovers removed")
                case .completed: text = String(localized: "finished; new version installed, old version backed up")
                case .reverted: text = String(localized: "undone; old version is back in place")
                case .cleanedUp: text = String(localized: "leftover temporary files removed")
                case .removedUnfinishedInstall: text = String(localized: "interrupted Self Service install undone; the unfinished copy was removed")
                case .finishedFreshInstall: text = String(localized: "interrupted Self Service install finished; the app passed every check and was kept")
                }
                lines.append("\((report.targetPath as NSString).lastPathComponent): \(text)")
                if !report.leftovers.isEmpty { lines.append(String(localized: "  could not remove: \(report.leftovers.joined(separator: ", "))")) }
            case .failure(let refusal):
                if case .appRunning = refusal { running = true }
                let appName = ((report.targetPath as NSString).lastPathComponent as NSString).deletingPathExtension
                lines.append("\(appName): " + PlainRefusalText.text(name: appName, refusal))
            }
        }
        if lines.isEmpty { lines = [String(localized: "Nothing to recover.")] }
        recoveryMessage = lines.joined(separator: "\n")
        // Recovery can change which version is installed, so what was checked no longer holds.
        for path in Set(touched) where row(id: path) != nil {
            mutate(path) { $0.status = .needsRecheck; $0.outcome = nil; $0.latestVersion = nil }
            await refreshRow(path)
        }
        if running && !quit {
            deferredQuit = .init(path: "", action: .recover,
                                 message: String(localized: "An app affected by an interrupted update is open. Quit it and finish recovery?"),
                                 epoch: epoch, installedVersion: nil)
        }
    }

    // MARK: Pure helpers

    func mutate(_ path: String, _ change: (inout AppUpdateRow) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == path }) else { return }
        change(&rows[index])
    }

    private func applyBackups(_ records: [BackupRecord]) {
        for index in rows.indices {
            let row = rows[index]
            let match = records.first { record in
                record.bundleID == row.bundleID && (record.originalPath.isEmpty || record.originalPath == row.path)
            }
            let usable = row.bundleID == nil ? nil : match
            rows[index].rollbackUnsupported = usable?.installedByPackage == true
            rows[index].rollbackVersion = usable.flatMap {
                // An App Store copy goes back through the App Store, never from its backup.
                $0.installedByPackage == true || $0.isAppStoreCopy || !canPutBack($0, at: row.path) ? nil : Self.versionText(short: $0.shortVersion, build: $0.build)
            }
        }
    }

    /// An app owned by the system goes back only through the admin helper, which only knows the versions it replaced
    /// itself, or through macOS's prompt when that is switched on.
    private func canPutBack(_ record: BackupRecord, at path: String) -> Bool {
        guard !adminUpdatesEnabled, likelyNeedsAdmin(path) else { return true }
        return record.replacedByHelper == true && helperActive()
    }

    nonisolated static func catalogueMessage(_ error: Error) -> String {
        let reason = (error as? AppUpdateCatalogueFailure)?.reason ?? "\(error)"
        return catalogueBanner(reason)
    }
    nonisolated static func catalogueBanner(_ reason: String) -> String {
        String(localized: "catalogue.json can't be read: \(reason) — fix or remove it")
    }

    nonisolated static func ordered(_ a: String, _ b: String) -> Bool {
        a.localizedCaseInsensitiveCompare(b) == .orderedAscending
    }

    nonisolated static func versionText(short: String?, build: String?) -> String { InstallTarget.versionText(short, build) }

    nonisolated static func reportText(name: String, _ report: AppUpdateReport) -> String {
        PlainOutcomeText.update(name: name, report)
    }

    @_spi(Testing) nonisolated public static func refusalResult(name: String, _ refusal: InstallRefusal, format: ArtifactFormat?) -> AppUpdateRow.Result {
        switch refusal {
        case .needsAdmin:
            return .init(kind: .info, text: String(localized: "\(name): \(AppUpdateRow.needsAdminCaption)"))
        case .adminReplaceUnavailable:
            return .init(kind: .info, text: String(localized: "\(name): macOS refused the privileged replacement for this build. Update this app manually."))
        case .unsupportedFormat:
            return .init(kind: .info, text: format == .pkg ? String(localized: "\(name): Installer package updates are turned off")
                                                        : String(localized: "\(name): This download format is not supported yet"))
        default:
            return .init(kind: .failure, text: PlainRefusalText.text(name: name, refusal))
        }
    }

    nonisolated static func pendingRow(_ scanned: AppUpdateScannedApp) -> AppUpdateRow {
        let app = scanned.app
        var row = AppUpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, icon: scanned.icon,
            installedVersion: versionText(short: app.shortVersion, build: app.build), latestVersion: nil,
            source: "—", status: .pending, activity: .checking, result: nil, rollbackVersion: nil, outcome: nil)
        row.isBackgroundOnly = app.isBackgroundOnly
        return row
    }

    /// `makeRow` with this controller's admin setting and the apps already known to need admin rights.
    private func makeRow(_ outcome: AppCheckOutcome, icon: LocalInstalledIcon?) -> AppUpdateRow {
        learnAdminEarly(outcome)
        var row = Self.makeRow(outcome, icon: icon, adminUpdates: adminUpdatesEnabled, packageUpdates: packageUpdatesEnabled,
                               needsAdmin: needsAdminPaths.contains(outcome.app.path), helper: helperActive())
        if outcome.noSourceReason == .thisApp { row.selfUpdateVersion = selfUpdate?.version }
        // Before the wait: a held update has none.
        if let policy = appPolicies.hold(for: outcome) {
            row.status = .held; row.hold = policy
            // Nothing is offered, so nothing is said about how it would install.
            row.privilege = .standard; row.needsManualAdmin = false
        }
        applyUpdateWait(&row, now: updateWaitNow())
        applySkip(&row)
        return row
    }

    /// Marks a row whose version on offer the user skipped. An organisation's hold comes first.
    private func applySkip(_ row: inout AppUpdateRow) {
        guard row.hasUpdateToShow, !row.isHeld, let outcome = row.outcome, case .updateAvailable(let offer) = outcome.result,
              skippedVersions?.isSkipped(outcome) == true else { return }
        row.status = .skipped; row.privilege = .standard; row.needsManualAdmin = false
        row.waitingUntil = nil; row.fastLane = nil
        row.skippedSecurityFix = offer.critical || securityFixList.isSecurityFix(
            bundleID: outcome.app.bundleID, installed: outcome.app.shortVersion, offered: offer.displayVersion)
    }

    /// A click on Skip Version: leaves the version on offer alone until the source offers another.
    public func skipVersion(id: String) {
        guard let row = row(id: id), offersSkip(row), canChangeSkip(row), let outcome = row.outcome else { return }
        skippedVersions?.skip(outcome)
        skipsChanged(for: row)
    }
    /// A click on Stop Skipping: offers the version again straight away.
    public func stopSkipping(id: String) {
        guard let row = row(id: id), row.isSkipped, canChangeSkip(row), let outcome = row.outcome else { return }
        skippedVersions?.stopSkipping(outcome)
        skipsChanged(for: row)
    }

    /// Works out the rows of every copy of an app again from what the last check found. Nothing is looked up.
    private func skipsChanged(for changed: AppUpdateRow) {
        for old in rows where old.id == changed.id || (old.bundleID != nil && old.bundleID == changed.bundleID) {
            guard let outcome = old.outcome else { continue }
            var row = makeRow(outcome, icon: old.icon)
            row.rollbackVersion = old.rollbackVersion; row.rollbackUnsupported = old.rollbackUnsupported
            row.recheckNote = old.recheckNote
            replace(row)
        }
        summary = Self.checkSummary(rows)
        writeStatusReport(checkedAt: nil)
    }

    /// After a roll back: skips the version that was removed, if that is what the app is offered again.
    private func skipRolledBack(_ path: String, from removed: String) {
        guard let row = row(id: path), offersSkip(row), let outcome = row.outcome, let skippedVersions else { return }
        let result = row.result
        guard case .skipped = skippedVersions.skipRolledBack(outcome, from: removed, isHeld: row.isHeld) else { return }
        skipsChanged(for: row)
        mutate(path) { $0.result = result }
    }

    /// The policies in force now, for Settings.
    var organisationPolicies: AppPolicies { readAppPolicies() }

    private func refreshAppPolicies() {
        let now = readAppPolicies()
        if now != appPolicies { appPolicies = now }
    }

    /// Writes the MDM status report from the current rows, or removes it when the organisation doesn't ask for one.
    /// `checkedAt`: a check just finished; nil: an install or roll back did, and the last check time stays.
    private func writeStatusReport(checkedAt: Date?) {
        guard let statusReporter, hasChecked else { return }
        statusReporter.write(rows: rows, checkedAt: checkedAt, lastRun: lastRun, policies: appPolicies, fixes: securityFixList)
    }

    /// Sets the row's wait and fast lane. Only an update Update All could install waits; the sighting is recorded
    /// for it whatever the setting, so turning the wait on later counts from when the version was first seen.
    private func applyUpdateWait(_ row: inout AppUpdateRow, now: Date) {
        row.waitingUntil = nil; row.fastLane = nil
        guard row.status == .updateAvailable, row.privilege == .standard, !row.needsManualAdmin, !row.isMajorUpgrade,
              let outcome = row.outcome, outcome.installable, case .updateAvailable(let offer) = outcome.result,
              let key = Self.updateKey(outcome) else { return }
        if offer.critical { row.fastLane = .critical }
        else if securityFixList.isSecurityFix(bundleID: outcome.app.bundleID, installed: outcome.app.shortVersion,
                                              offered: offer.displayVersion) { row.fastLane = .securityFix }
        guard let wait = updateWait else { return }
        let firstSeen = wait.firstSeen(key, now: now)
        guard row.fastLane == nil, wait.days > 0 else { return }
        let ends = AppUpdateWaitRule.waitEnds(firstSeen: firstSeen, days: wait.days)
        if ends > now { row.waitingUntil = ends }
    }

    /// "1 new version waiting" for a run's history line; nil for none.
    nonisolated static func waitingNote(_ count: Int) -> String? {
        switch count {
        case 0: return nil
        case 1: return String(localized: "1 new version waiting")
        default: return String(localized: "\(count) new versions waiting")
        }
    }

    /// "1 held by your organisation" for a run's history line; nil for none.
    nonisolated static func heldNote(_ count: Int) -> String? {
        switch count {
        case 0: return nil
        case 1: return String(localized: "1 held by your organisation")
        default: return String(localized: "\(count) held by your organisation")
        }
    }

    /// Works out every row's wait again: time has passed, or the setting changed.
    public func refreshUpdateWaits() {
        updateWait?.refresh()
        let now = updateWaitNow()
        var updated = rows
        for index in updated.indices { applyUpdateWait(&updated[index], now: now) }
        if updated != rows { rows = updated }
    }

    /// For an installable zip/dmg update offer, treats a bundle Patched could not replace itself exactly as if an
    /// install had been refused needs_admin, so the row is right before any attempt. A passing test removes only
    /// what this test added, so a refusal-learned entry is kept.
    private func learnAdminEarly(_ outcome: AppCheckOutcome) {
        guard case .updateAvailable(let offer) = outcome.result, !outcome.isAppStoreUpdate, outcome.installable,
              !offer.installsPackage else { return }
        let path = outcome.app.path
        if likelyNeedsAdmin(path) {
            if !needsAdminPaths.contains(path) { needsAdminPaths.insert(path); earlyAdminPaths.insert(path) }
        } else if earlyAdminPaths.remove(path) != nil {
            needsAdminPaths.remove(path)
        }
    }

    /// A developer installer package route applies: installer packages are on, the download is not a package
    /// already, and the app is listed in `VendorPackages` at the package's install path with the developer's Team ID.
    /// Only ever used for an app known to need admin rights.
    nonisolated static func hasVendorPackage(_ outcome: AppCheckOutcome, format: ArtifactFormat?, packageUpdates: Bool) -> Bool {
        packageUpdates && format != .pkg
            && VendorPackages.route(forBundleID: outcome.app.bundleID, appPath: outcome.app.path, teamID: outcome.teamID) != nil
    }

    @_spi(Testing) public nonisolated static func makeRow(_ outcome: AppCheckOutcome, icon: LocalInstalledIcon?, adminUpdates: Bool = false,
                                    packageUpdates: Bool = false, needsAdmin: Bool = false, helper: Bool = false) -> AppUpdateRow {
        let app = outcome.app
        let installed = versionText(short: app.shortVersion, build: app.build)
        var latest: String?
        var status: AppUpdateRow.Status
        var privilege = AppUpdateRow.Privilege.standard
        switch outcome.result {
        case .upToDate: status = .upToDate; latest = installed
        case .noSource: status = .noSource
        case .refused(let reason): status = .refused(PlainCheckText.text(reason))
        case .updateAvailable(let offer):
            latest = offer.displayVersion
            if outcome.isAppStoreUpdate { status = .appStoreUpdate }
            else if !outcome.installable { status = .notInstallable }
            // With the helper on, Patched installs these like any other update: no prompt, no Installer window.
            else if helper && (!offer.installsPackage || packageUpdates) { status = .updateAvailable }
            else if offer.installsPackage && packageUpdates { status = .updateAvailable; privilege = .installer }
            else if offer.installsPackage { status = .packageUnsupported }
            else if needsAdmin && hasVendorPackage(outcome, format: offer.format, packageUpdates: packageUpdates) {
                // Known to need admin rights, with a developer package: that comes before the experimental replacement.
                status = .updateAvailable; privilege = .vendorPackage
            }
            else { status = .updateAvailable; privilege = adminUpdates && needsAdmin ? .admin : .standard }
        }
        let manualAdmin = needsAdmin && !adminUpdates && !helper && status == .updateAvailable && privilege == .standard
        let source = outcome.isAppStoreUpdate || outcome.source?.isAppStore == true ? "App Store"
            : (outcome.source.map { $0.kind + (outcome.lowConfidence ? "?" : "") } ?? "—")
        var row = AppUpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, icon: icon,
            installedVersion: installed, latestVersion: latest, source: source, status: status,
            activity: .idle, result: nil, rollbackVersion: nil, privilege: privilege, needsManualAdmin: manualAdmin,
            outcome: outcome)
        row.installedDisplayVersion = app.shortVersion ?? app.build
        row.isBackgroundOnly = app.isBackgroundOnly
        return row
    }

    /// A network failure keeps the previous row when that row had settled (an answer from the source or the App Store)
    /// and the app on disk is still the version it was checked at.
    nonisolated static func keepsPreviousStatus(_ old: AppUpdateRow, over outcome: AppCheckOutcome) -> Bool {
        switch old.status {
        case .upToDate, .updateAvailable, .notInstallable, .packageUnsupported, .appStoreUpdate, .held, .skipped: break
        case .pending, .noSource, .refused, .needsRecheck: return false
        }
        return old.installedVersion == versionText(short: outcome.app.shortVersion, build: outcome.app.build)
    }

    /// After one app was updated, rolled back or uninstalled: the line above the list counts what is on offer now.
    func countAgain() {
        if hasChecked { summary = Self.checkSummary(rows) }
    }

    nonisolated static func checkSummary(_ rows: [AppUpdateRow]) -> String {
        let rows = rows.filter { !$0.isIgnored && !$0.isHiddenBackgroundHelper }
        if rows.isEmpty { return String(localized: "No applications found.") }
        let updates = rows.filter { $0.status == .updateAvailable || $0.status == .packageUnsupported || $0.status == .notInstallable
            || $0.status == .appStoreUpdate }.count
        if let skipped = skippedNote(rows.filter(\.isSkipped).count) {
            return String(localized: "\(rows.count) apps checked, \(updates) with updates available, \(skipped).")
        }
        return String(localized: "\(rows.count) apps checked, \(updates) with updates available.")
    }

    /// Throwing variant of `background`.
    nonisolated private static func background<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached { try await work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Runs `work` off the main actor and forwards cancellation to it.
    nonisolated private static func background<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        let task = Task.detached { await work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// Thrown by the live checker when the catalogue file is unusable; never replaced by an empty catalogue.
/// Resumes a continuation exactly once and cancels the tasks racing for it.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PatchedReleaseResult, Never>?
    private var tasks: [Task<Void, Never>] = []
    private var done = false
    /// The answer given before the continuation existed (a task cancelled before it first ran resumes
    /// through onCancel first); `install` hands it over at once, so the continuation can never leak.
    private var early: PatchedReleaseResult?
    func install(_ c: CheckedContinuation<PatchedReleaseResult, Never>) {
        let now = lock.withLock { () -> PatchedReleaseResult? in
            if done { return early ?? .unavailable }
            continuation = c; return nil
        }
        if let now { c.resume(returning: now) }
    }
    func add(_ task: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in tasks.append(task); return done }
        if cancelNow { task.cancel() }
    }
    func resume(_ value: PatchedReleaseResult) {
        let (c, all) = lock.withLock { () -> (CheckedContinuation<PatchedReleaseResult, Never>?, [Task<Void, Never>]) in
            guard !done else { return (nil, []) }
            done = true; let c = continuation; continuation = nil
            if c == nil { early = value }
            return (c, tasks)
        }
        all.forEach { $0.cancel() }
        c?.resume(returning: value)
    }
}

struct AppUpdateCatalogueFailure: Error { let reason: String }

extension Optional where Wrapped: Sendable {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}

/// Chooses the installer state folders on first use only, and remembers the result.
final class LazyState: @unchecked Sendable {
    private let lock = NSLock()
    private let explicit: InstallerLocations?
    private var resolved: Result<InstallerLocations, Error>?
    init(explicit: InstallerLocations?) { self.explicit = explicit }

    var result: Result<InstallerLocations, Error> {
        lock.lock(); defer { lock.unlock() }
        if let resolved { return resolved }
        let value: Result<InstallerLocations, Error> = explicit.map { .success($0) } ?? Result { try InstallerLocations.standard() }
        resolved = value
        return value
    }
    var locations: InstallerLocations? { if case .success(let l) = result { return l }; return nil }
    var problem: String? {
        lock.lock(); let known = resolved; lock.unlock()
        guard case .failure? = known else { return nil }
        return String(localized: "Update state folders are unavailable, so updates are disabled.")
    }
}

/// The real self-update: the running Patched.app, the installer's backups folder (resolved on first use).
struct LiveSelfInstaller: SelfInstalling {
    let state: LazyState
    let appPath: String
    let runningVersion: String
    func install(_ release: PatchedRelease, progress: @escaping @Sendable (SelfUpdateStep) -> Void) async throws -> SelfUpdateReport {
        let locations = try state.result.get()
        return try await SelfUpdater(appPath: appPath, runningVersion: runningVersion, backupsRoot: locations.backups)
            .install(release, progress: progress)
    }
    func relaunch(_ report: SelfUpdateReport) throws { try SelfRelaunch.open(appPath: report.appPath) }
}

/// An installer that only resolves its folders when first asked to do something.
struct LazyInstaller: AppUpdateInstalling {
    let state: LazyState
    /// The experimental admin path, present only when admin updates are switched on.
    let admin: AdminUpdatePath?
    /// For looking up the developer's version of an App Store app. nil: that is refused.
    let fetcher: (any HTTPFetching)?
    init(_ state: LazyState, admin: AdminUpdatePath? = nil, fetcher: (any HTTPFetching)? = nil) {
        self.state = state; self.admin = admin; self.fetcher = fetcher
    }
    private func real() throws -> UpdateInstaller { UpdateInstaller(locations: try state.result.get(), adminPath: admin, homebrew: .system) }
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool) async throws -> AppUpdateReport {
        try await real().update(outcome, quitIfRunning: quitIfRunning, admin: nil)
    }
    func rollBack(appAt path: String, quitIfRunning: Bool) async throws -> AppUpdateReport {
        try await real().rollBack(appAt: path, quitIfRunning: quitIfRunning, admin: nil)
    }
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        try await real().update(outcome, quitIfRunning: quitIfRunning, admin: admin)
    }
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool, admin: AdminInteraction?,
                progress: UpdateProgressHandler?) async throws -> AppUpdateReport {
        try await real().update(outcome, quitIfRunning: quitIfRunning, admin: admin, progress: progress)
    }
    func rollBack(appAt path: String, quitIfRunning: Bool, admin: AdminInteraction?) async throws -> AppUpdateReport {
        try await real().rollBack(appAt: path, quitIfRunning: quitIfRunning, admin: admin)
    }
    func moveFromAppStore(_ swap: AppStoreSwap, appAt path: String, quitIfRunning: Bool,
                          progress: UpdateProgressHandler?) async throws -> AppUpdateReport {
        guard let fetcher else { throw InstallRefusal.adminReplaceUnavailable("no way to look up the developer's version") }
        return AppUpdateReport(try await real().moveFromAppStore(swap, appAt: path, quitIfRunning: quitIfRunning, fetcher: fetcher,
                                                                  progress: progress))
    }
    func uninstall(appAt path: String, quitIfRunning: Bool) async throws -> AppUninstallReport {
        try await real().uninstall(appAt: path, quitIfRunning: quitIfRunning)
    }
    func recoverUnfinished(quitIfRunning: Bool) async -> AppRecoveryResult {
        guard let installer = try? real() else { return AppRecoveryResult(entries: []) }
        return await installer.recoverUnfinished(quitIfRunning: quitIfRunning)
    }
    func resolveSettledUnfinished() async -> AppRecoveryResult {
        guard let installer = try? real() else { return AppRecoveryResult(entries: []) }
        return await installer.resolveSettledUnfinished()
    }
    func allBackups() -> [BackupRecord] { (try? real())?.allBackups() ?? [] }
    func backupUsage() -> (apps: Int, bytes: Int64) { (try? real())?.backupUsage() ?? (0, 0) }
    func deleteBackups(olderThan cutoff: Date?) -> BackupCleanupResult { (try? real())?.deleteBackups(olderThan: cutoff) ?? BackupCleanupResult() }
    var backupsFolder: String? { state.locations?.backups }
    func unfinishedTransactionCount() -> Int { (try? real())?.unfinishedTransactionCount() ?? 0 }
    func unreadableJournalPaths() -> [String] { (try? real())?.unreadableJournalPaths() ?? [] }
}

/// The Homebrew index, created (and its cache folder chosen) only when a check first needs it.
final class LazyCaskIndex: CaskIndexProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let fetcher: any HTTPFetching
    private var provider: CaskIndexProvider?
    init(fetcher: any HTTPFetching) { self.fetcher = fetcher }
    func index() async -> Result<CaskIndex, RefusalReason> {
        await made().index()
    }
    private func made() -> CaskIndexProvider {
        lock.lock(); defer { lock.unlock() }
        if let provider { return provider }
        let made = CaskIndexProvider(fetcher: fetcher)
        provider = made
        return made
    }
}

/// Used only when the standard state folders cannot be found; every operation refuses.
private struct UnavailableInstaller: AppUpdateInstalling {
    func update(_ outcome: AppCheckOutcome, quitIfRunning: Bool) async throws -> AppUpdateReport {
        throw InstallRefusal.io("update state folders are unavailable")
    }
    func rollBack(appAt path: String, quitIfRunning: Bool) async throws -> AppUpdateReport {
        throw InstallRefusal.io("update state folders are unavailable")
    }
    func recoverUnfinished(quitIfRunning: Bool) async -> AppRecoveryResult { AppRecoveryResult(entries: []) }
    func allBackups() -> [BackupRecord] { [] }
    func unfinishedTransactionCount() -> Int { 0 }
    func unreadableJournalPaths() -> [String] { [] }
}
