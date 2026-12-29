import Foundation
import PatchedClient
import UpdateSources
import UpdateInstaller

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let usage = """
usage: patched check [--json] [--app <path>] [--explain <app path | bundle ID>]
         Reads installed apps and reports which have updates and where they come from.
         Read-only: nothing is downloaded or installed. Mac App Store apps are looked up with Apple's
         public App Store lookup (their bundle IDs go to Apple only) and reported; update them in the
         App Store. --explain prints why a source was or was not chosen for one app. A plain
         `patched check` also prints one line about macOS, from Apple's public version list and
         Software Update's own record; --json, --explain, --app and --applications-root leave it out.
         Install macOS in System Settings > General > Software Update (Patched never installs it).
       patched update <app path | bundle ID> [--quit] [--dry-run] [--json]
       patched update --all [--quit] [--dry-run] [--json]
         Downloads, verifies and installs updates for apps you can replace without admin rights.
         Installer packages, and the developer's own package for a few apps owned by the system
         (Google Chrome), open Apple's Installer, which asks for your password; only for one named app.
         --quit asks a running app to quit first (it is never force-killed). --dry-run verifies
         everything into a staging folder, then stops and cleans up. --all leaves major upgrades
         (a new major version, which may need a new licence) and versions you skipped in the app;
         name the app to install one.
       patched rollback <app path | bundle ID> [--quit] [--json]
         Puts back the newest backup and keeps the replaced version as the new backup. It then checks
         the app and, if the replaced version is offered again, skips it as Skip Version does, so an
         automatic update leaves it alone. `patched update <app>` still installs it.
       patched recover [--quit]
         Finishes or undoes any update interrupted by a crash. --quit asks an app that is running
         from an affected bundle to quit first.
       patched backups
         Lists backups.
       patched uninstall [--dry-run] [--delete-backups] [--keep-logs] [--keep-app] [--yes] [--json]
         Removes Patched's settings, caches, logs, optional check schedule and (last) the app itself.
         Backups of updated apps are kept unless you add --delete-backups. --dry-run lists every path
         with its size and what would happen, and removes nothing. It refuses, removing nothing, while
         an update is unfinished (run `patched recover`) or Patched is running. On a terminal it asks you
         to type uninstall; elsewhere it needs --yes. If the app came from Homebrew it is left for
         `brew uninstall --cask patched`. It cannot remove the login item: if Patched is listed in
         System Settings > General > Login Items, remove it there. Exits 0 when done or for a dry run,
         1 when blocked or refused, 2 for a usage error.
       patched catalogue list
         Shows the Self Service catalogue your organisation set on this Mac (the managed preference
         SelfServiceCatalogue for im.patched.app) and whether each entry is valid. Read-only: nothing
         is fetched or installed. Exits 1 when there is no catalogue or anything in it is invalid.
       patched status [--json]
         Shows the app policies your organisation set on this Mac (the managed preference AppPolicies
         for im.patched.app) and the last status report Patched wrote for you (StatusReport). --json
         prints that report. Read-only: nothing is checked, sent or installed. Exits 1 when a policy is
         invalid, or for --json when there is no report.
"""

// MARK: Arguments

var arguments = Array(CommandLine.arguments.dropFirst())
// `admin-probe` is hidden and experimental: see scripts/admin-probe-runbook.md.
guard let command = arguments.first, ["check", "update", "rollback", "recover", "backups", "catalogue", "status", "uninstall", "admin-probe"].contains(command) else { fail(usage, code: 2) }
arguments.removeFirst()
var asJSON = false, quitIfRunning = false, dryRun = false, all = false
var deleteBackups = false, keepLogs = false, keepApp = false, assumeYes = false
// Hidden, for testing `uninstall`: stand in for ~/Library and Patched.app, and touch no launchd, defaults or Bin.
/// The isolated uninstall flags (--library-root, --app-bundle, --applications-root) point uninstall at other
/// folders. They exist only for the checks, so a shipped `patched` accepts them only under the test gate.
let isolatedUninstallAllowed = ProcessInfo.processInfo.environment["PATCHED_FORBID_REAL_STATE"] == "1"
var libraryRoot: String?, appBundleOverride: String?
var appPath: String?
var explainTarget: String?
var positional: [String] = []
// Hidden, for testing: target a temporary folder instead of /Applications and keep state beside it.
var applicationsRoot: String?
var stateRoot: String?
// Hidden flags: experimental root-owned replacement, and .pkg through Apple's Installer (on by default anyway).
var enableAdminUpdates = false, enablePackageUpdates = false
var probePackage: String?, probeTeam: String?
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--json": asJSON = true
    case "--quit" where command == "update" || command == "rollback" || command == "recover": quitIfRunning = true
    case "--dry-run" where command == "update" || command == "uninstall": dryRun = true
    case "--delete-backups" where command == "uninstall": deleteBackups = true
    case "--keep-logs" where command == "uninstall": keepLogs = true
    case "--keep-app" where command == "uninstall": keepApp = true
    case "--yes" where command == "uninstall": assumeYes = true
    case "--library-root" where command == "uninstall":
        guard isolatedUninstallAllowed else { fail("unknown argument --library-root", code: 2) }
        guard !arguments.isEmpty else { fail("--library-root needs a folder", code: 2) }
        libraryRoot = absolute(arguments.removeFirst())
    case "--app-bundle" where command == "uninstall":
        guard isolatedUninstallAllowed else { fail("unknown argument --app-bundle", code: 2) }
        guard !arguments.isEmpty else { fail("--app-bundle needs a path", code: 2) }
        appBundleOverride = absolute(arguments.removeFirst())
    case "--all" where command == "update": all = true
    case "--app" where command == "check":
        guard !arguments.isEmpty else { fail("--app needs a path\n" + usage, code: 2) }
        appPath = arguments.removeFirst()
    case "--explain" where command == "check":
        guard !arguments.isEmpty else { fail("--explain needs an app path or bundle ID\n" + usage, code: 2) }
        explainTarget = arguments.removeFirst()
    case "--applications-root":
        // Only uninstall gates it: check, update, rollback and backups have always taken it.
        guard command != "uninstall" || isolatedUninstallAllowed else { fail("unknown argument --applications-root", code: 2) }
        guard !arguments.isEmpty else { fail("--applications-root needs a folder", code: 2) }
        applicationsRoot = absolute(arguments.removeFirst())
    case "--state-root":
        guard !arguments.isEmpty else { fail("--state-root needs a folder", code: 2) }
        stateRoot = absolute(arguments.removeFirst())
    case AdminUpdateFlag.commandLineFlag where command == "update" || command == "rollback" || command == "admin-probe":
        enableAdminUpdates = true
    case AdminUpdateFlag.packageCommandLineFlag where command == "update" || command == "admin-probe":
        enablePackageUpdates = true
    case "--package" where command == "admin-probe":
        guard !arguments.isEmpty else { fail("--package needs a path", code: 2) }
        probePackage = absolute(arguments.removeFirst())
    case "--team" where command == "admin-probe":
        guard !arguments.isEmpty else { fail("--team needs a Team ID", code: 2) }
        probeTeam = arguments.removeFirst()
    default:
        if argument.hasPrefix("-") { fail("unknown argument \(argument)\n" + usage, code: 2) }
        positional.append(argument)
    }
}

func absolute(_ path: String) -> String {
    let joined = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
    return FileSafety.lexicallyNormalised(joined)
}

// MARK: Inventory and checking

func installedApp(_ app: LocalApplicationObservation) -> InstalledApp { InstalledApp(observation: app) }

func scan(_ roots: [String]?) async -> [InstalledApp] {
    let inventory = roots.map { LocalApplicationInventory(scanningDirectories: $0) } ?? LocalApplicationInventory()
    return await inventory.scan().applications.map(installedApp)
}

// Chosen on first use, never at startup: `--help` and argument errors must not create, migrate or
// even inspect the user's state folders.
var cachedRuntimeLocations: InstallerLocations?
var runtimeLocations: InstallerLocations {
    if let cachedRuntimeLocations { return cachedRuntimeLocations }
    let chosen = selectedLocations()
    cachedRuntimeLocations = chosen
    return chosen
}

@MainActor func readCatalogue() throws -> UserCatalogue {
    try UserCatalogue.load(from: URL(fileURLWithPath: runtimeLocations.supportRoot).appendingPathComponent("catalogue.json"))
}
@MainActor func loadCatalogue() -> UserCatalogue {
    do { return try readCatalogue() } catch { fail("catalogue error: \(error)", code: 2) }
}

let fetcher = URLSessionFetcher()
@MainActor func makeChecker(catalogue: UserCatalogue? = nil) -> UpdateChecker {
    let cache = URL(fileURLWithPath: runtimeLocations.downloads).deletingLastPathComponent()
    return UpdateChecker(fetcher: fetcher, caskIndex: CaskIndexProvider(fetcher: fetcher, cacheDirectory: cache), catalogue: catalogue ?? loadCatalogue(),
                         curated: CuratedCatalogueProvider(fetcher: fetcher, cacheDirectory: cache),
                         githubApps: GitHubAppsProvider(fetcher: fetcher, cacheDirectory: cache),
                         githubReleases: GitHubReleaseStore(fetcher: fetcher, cacheDirectory: cache),
                         homebrew: { HomebrewService.system.inventory() })
}

/// An app path, or a bundle ID looked up in the applications root (or /Applications and ~/Applications).
@MainActor func resolveTarget(_ selector: String) async -> InstalledApp {
    if selector.contains("/") || selector.lowercased().hasSuffix(".app") {
        let path = absolute(selector)
        guard path.lowercased().hasSuffix(".app") else { fail("\(selector): expected a path ending in .app", code: 2) }
        let apps = await scan([(path as NSString).deletingLastPathComponent])
        guard let app = apps.first(where: { $0.path == path }) else { fail("\(selector): no app found at \(path)", code: 1) }
        return app
    }
    let apps = await scan(applicationsRoot.map { [$0] }).filter { $0.bundleID == selector }
    guard !apps.isEmpty else { fail("\(selector): no installed app has this bundle ID", code: 1) }
    guard apps.count == 1 else {
        fail("\(selector): several apps have this bundle ID, pass a path: " + apps.map(\.path).joined(separator: ", "), code: 1)
    }
    return apps[0]
}

// MARK: Installer

@MainActor func selectedLocations() -> InstallerLocations {
    let locations: InstallerLocations
    if let stateRoot { locations = .under(stateRoot) }
    else if let applicationsRoot { locations = .under(applicationsRoot + "/.Patched-state") }
    else {
        do { locations = try InstallerLocations.standard() } catch { fail("\(error)", code: 1) }
    }
    return locations
}

/// The version of the Patched.app this command runs from, for the User-Agent; "dev" for a `swift run` build.
func commandLineVersion() -> String {
    guard let executable = Bundle.main.executableURL.flatMap({ FileSafety.realPath($0.path) }),
          let range = executable.range(of: ".app/Contents/"),
          let version = (try? BundleFacts.read(bundleAt: String(executable[..<range.lowerBound]) + ".app"))?.shortVersion,
          version.range(of: "^[0-9]+(\\.[0-9]+)*\\z", options: .regularExpression) != nil else { return "dev" }
    return version
}

/// The Patched.app this command runs from (or that is installed in /Applications or ~/Applications), if any.
func ownAppBundle() -> String? {
    func isPatched(_ path: String) -> Bool { (try? BundleFacts.read(bundleAt: path))?.bundleID == Uninstall.bundleID }
    if let executable = Bundle.main.executableURL.flatMap({ FileSafety.realPath($0.path) }),
       let range = executable.range(of: ".app/Contents/") {
        let bundle = String(executable[..<range.lowerBound]) + ".app"
        if isPatched(bundle) { return bundle }
    }
    var candidates = ["/Applications/Patched.app"]
    if let home = NSHomeDirectoryForUser(NSUserName()) { candidates.append(home + "/Applications/Patched.app") }
    return candidates.first(where: isPatched)
}

/// Privileged replacement is off unless its hidden flag or PATCHED_ENABLE_ADMIN_UPDATES=1 turns it on. .pkg
/// through Apple's Installer is on unless PATCHED_ENABLE_PKG_UPDATES=0 (the hidden flag still turns it on).
let adminUpdates = enableAdminUpdates || AdminUpdateFlag.isEnabled()
let packageUpdates = enablePackageUpdates || AdminUpdateFlag.isPackageEnabled()

@MainActor func makeInstaller() -> UpdateInstaller {
    UpdateInstaller(locations: runtimeLocations,
                    adminPath: AdminUpdatePath.ifEnabled(adminFlag: enableAdminUpdates, packageFlag: enablePackageUpdates,
                                                         // Only the signed copy that the app keeps, never one named on the command line.
                                                         packageList: { await InstallCatalogueProvider(fetcher: fetcher).signedList(identifyingPackageOf: $0, fetching: false) }),
                    homebrew: .system)
}

/// Where "Apple's Installer has opened" goes. Admin consent itself is decided by `CommandLineUpdates`:
/// only for one named app, never for `update --all`.
@MainActor func installerNotice() -> @Sendable (String) -> Void {
    let toStderr = asJSON
    return { message in
        let text = message + " Waiting (up to 30 minutes)..."
        if toStderr { FileHandle.standardError.write(Data((text + "\n").utf8)) } else { print(text); fflush(stdout) }
    }
}

struct UpdateRow: Encodable {
    let name, path: String
    let bundleID: String?
    let status: String   // installed | dry_run_passed | rolled_back | up_to_date | no_source | refused
    let fromVersion, toVersion, backupFolder, reason, reasonDetail: String?
    /// Extra information, such as "installed with admin rights" or what a roll back skipped; absent otherwise.
    var note: String? = nil
    /// `rollback` only: the version now skipped; absent when none was.
    var skippedVersion: String? = nil
}

func versionText(_ app: InstalledApp) -> String { InstallTarget.versionText(app.shortVersion, app.build) }

func row(_ app: InstalledApp, _ report: InstallReport) -> UpdateRow {
    UpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, status: report.status.rawValue,
              fromVersion: report.fromVersion, toVersion: report.toVersion, backupFolder: report.backupFolder,
              reason: report.leftovers.isEmpty ? nil : "cleanup_incomplete",
              reasonDetail: report.leftovers.isEmpty ? nil : "could not remove (run `patched recover`): " + report.leftovers.joined(separator: ", "),
              note: report.note)
}
func refusedRow(_ app: InstalledApp, code: String, message: String) -> UpdateRow {
    UpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, status: "refused", fromVersion: versionText(app),
              toVersion: nil, backupFolder: nil, reason: code, reasonDetail: message)
}

func describe(_ row: UpdateRow) -> String {
    OutcomeText.line(name: row.name, status: row.status, from: row.fromVersion, to: row.toVersion,
                     backupFolder: row.backupFolder, reason: row.reason, detail: row.reasonDetail, note: row.note)
}

@MainActor func updateOne(_ app: InstalledApp, installer: UpdateInstaller, checker: UpdateChecker) async -> UpdateRow {
    await install(await checker.checkOne(app), installer: installer, scope: .oneApp)
}

@MainActor func install(_ outcome: AppCheckOutcome, installer: UpdateInstaller, scope: CommandLineUpdates.Scope) async -> UpdateRow {
    let app = outcome.app
    switch outcome.result {
    case .upToDate:
        return UpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, status: "up_to_date",
                         fromVersion: versionText(app), toVersion: nil, backupFolder: nil, reason: nil, reasonDetail: nil)
    case .noSource:
        return UpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, status: "no_source",
                         fromVersion: versionText(app), toVersion: nil, backupFolder: nil, reason: nil, reasonDetail: nil)
    case .refused(let reason):
        return refusedRow(app, code: reason.code, message: reason.message)
    case .updateAvailable:
        // The App Store owns these; Patched only reports them.
        if let reason = outcome.managedByAppStore { return refusedRow(app, code: reason.code, message: reason.message) }
        // The app pins a Sparkle key that this offer can't satisfy; the installer would refuse it.
        if let block = outcome.edSignatureBlock { return refusedRow(app, code: block.code, message: block.message) }
        // A Homebrew match found by app filename alone is not proof of identity; the user
        // must confirm it with a catalogue entry before anything is installed.
        guard outcome.installable else {
            return refusedRow(app, code: "not_installable",
                              message: "matched to a Homebrew cask by filename only; add a catalogue entry for \(app.bundleID ?? app.name) to enable updates")
        }
        // The organisation holds this app, or pins it below this version. The installer refuses it as well.
        if let policy = AppPolicies.load().hold(for: outcome) {
            let refusal = InstallRefusal.heldByOrganisation(policy.refusalDetail)
            return refusedRow(app, code: refusal.code, message: refusal.message)
        }
        // A major upgrade may need a new licence: only a command that names this one app installs it.
        if scope == .all, let upgrade = outcome.majorUpgrade {
            return refusedRow(app, code: upgrade.code,
                              message: "\(upgrade.summary); run `patched update \(app.bundleID ?? app.path)` to install it on its own")
        }
        // Only from here on is an install attempted; the refusals above are reported but never reach history.
        attemptedPaths.insert(app.path)
        do {
            // The installer enforces `installable` itself as well.
            let report = try await CommandLineUpdates.update(outcome, installer: installer,
                                                             options: UpdateOptions(quitIfRunning: quitIfRunning, dryRun: dryRun),
                                                             scope: scope, notice: installerNotice())
            return row(app, report)
        } catch InstallRefusal.updatedItself {
            // The app installed its own update while Patched worked; Patched verified it and changed nothing. It is an
            // update (status installed, exit 0), and `reason` carries the code so the history item's detail is
            // `updated_itself`, as the app records it. The printed line reads only the status, versions and note.
            let now = (try? BundleFacts.read(bundleAt: app.path)).map { InstallTarget.versionText($0.shortVersion, $0.build) }
            return UpdateRow(name: app.name, path: app.path, bundleID: app.bundleID, status: "installed", fromVersion: versionText(app),
                             toVersion: now, backupFolder: nil, reason: InstallRefusal.updatedItself("").code, reasonDetail: nil,
                             note: "the app updated itself while Patched was working")
        } catch let refusal as InstallRefusal {
            return refusedRow(app, code: refusal.code, message: refusal.message)
        } catch {
            return refusedRow(app, code: "internal_error", message: "\(error)")
        }
    }
}

// MARK: History

/// Where `patched update` records its runs: beside the temporary state for `--state-root` and
/// `--applications-root`, otherwise the same `history.json` the app keeps. A dry run records nothing.
@MainActor func historyStore() -> (any HistoryStoring)? {
    if dryRun { return nil }
    if let stateRoot { return FileHistoryStore(folder: { stateRoot }) }
    if let applicationsRoot { return FileHistoryStore(folder: { applicationsRoot + "/.Patched-state" }) }
    return FileHistoryStore.standard()
}

/// Apps this command actually tried to install. A refusal before that (no installable match, an App Store app,
/// a failed check) is not a failed update, so it is left out of the history.
var attemptedPaths = Set<String>()

@MainActor func historyItem(_ row: UpdateRow) -> HistoryItem? {
    guard attemptedPaths.contains(row.path) else { return nil }
    let result: HistoryItem.Result
    switch (row.status, row.reason) {
    case ("installed", _): result = .updated
    case ("refused", "app_running"?): result = .skippedOpen
    case ("refused", "needs_admin"?): result = .needsAdmin
    case ("refused", _): result = .failed
    default: return nil       // up to date, no source, dry run: nothing was attempted
    }
    return HistoryItem(name: row.name, bundleID: row.bundleID, oldVersion: row.fromVersion,
                       newVersion: result == .updated ? row.toVersion : nil, result: result, reason: describe(row), detail: row.reason)
}

/// Records one `patched update` run. Never changes what the command prints or its exit code.
@MainActor func recordHistory(started: Date, appsChecked: Int, updatesFound: Int, rows: [UpdateRow]) {
    guard let store = historyStore() else { return }
    store.record(HistoryRun(startedAt: started, finishedAt: Date(), trigger: .commandLine, appsChecked: appsChecked,
                            updatesFound: updatesFound, items: rows.compactMap(historyItem)))
    // The app prunes at launch too; this keeps a command-line-only Mac within 90 days as well.
    store.prune(now: Date())
}

/// A completed `patched recover` means the run that left the update unfinished did install it in the end.
@MainActor func markResolvedInHistory(bundleID: String) {
    historyStore()?.markUnfinishedUpdateResolved(bundleID: bundleID, at: Date())
}

@MainActor func emit(_ rows: [UpdateRow]) -> Never {
    if asJSON {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { FileHandle.standardOutput.write(try encoder.encode(rows)); print() }
        catch { fail("could not encode JSON: \(error)", code: 1) }
    } else {
        for row in rows { print(describe(row)) }
    }
    exit(rows.contains { $0.status == "refused" } ? 1 : 0)
}

/// The app as it is on disk now, checked; nil when it cannot be. Never exits: the roll back has already succeeded.
@MainActor func checkRolledBack(_ path: String) async -> AppCheckOutcome? {
    let apps = await scan([(path as NSString).deletingLastPathComponent])
    guard let app = apps.first(where: { $0.path == path }), let catalogue = try? readCatalogue() else { return nil }
    return await makeChecker(catalogue: catalogue).checkOne(app)
}

/// The user chose Skip Version for this update in the app, and the organisation does not hold it anyway. Never read when testing against another folder.
@MainActor func skippedInApp(_ outcome: AppCheckOutcome) -> Bool {
    applicationsRoot == nil && stateRoot == nil && AppPolicies.load().hold(for: outcome) == nil && SkippedVersions.system().isSkipped(outcome)
}

// MARK: Commands

switch command {
case "update":
    let installer = makeInstaller(), checker = makeChecker()
    let started = Date()
    if all {
        guard positional.isEmpty else { fail("update --all takes no app\n" + usage, code: 2) }
        let apps = await scan(applicationsRoot.map { [$0] })
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let outcomes = await checker.check(apps)
        var rows: [UpdateRow] = []
        for outcome in outcomes {
            guard case .updateAvailable(let offer) = outcome.result, !outcome.isAppStoreUpdate else { continue }
            if skippedInApp(outcome) {
                if !asJSON { print("\(outcome.app.name): skipping \(offer.displayVersion), as chosen in Patched; run `patched update \(outcome.app.bundleID ?? outcome.app.path)` to install it") }
                continue
            }
            // Never with admin consent: such apps are reported with the single-app command to run.
            let result = await install(outcome, installer: installer, scope: .all)
            if !asJSON { print(describe(result)) }
            rows.append(result)
        }
        recordHistory(started: started, appsChecked: outcomes.count, updatesFound: rows.count, rows: rows)
        if !asJSON {
            let refused = rows.filter { $0.status == "refused" }.count
            print("\n\(outcomes.count) apps checked, \(rows.count) with updates, \(rows.count - refused) \(dryRun ? "verified" : "updated"), \(refused) refused.")
            exit(refused == 0 ? 0 : 1)
        }
        emit(rows)
    }
    guard positional.count == 1 else { fail("update needs one app path or bundle ID, or --all\n" + usage, code: 2) }
    let app = await resolveTarget(positional[0])
    let result = await updateOne(app, installer: installer, checker: checker)
    // One app: recorded when it was up to date or an install was attempted, not when it could not be checked or installed.
    let attempted = historyItem(result) != nil
    if attempted || result.status == "up_to_date" {
        recordHistory(started: started, appsChecked: 1, updatesFound: attempted ? 1 : 0, rows: [result])
    }
    emit([result])

case "rollback":
    guard positional.count == 1 else { fail("rollback needs one app path or bundle ID\n" + usage, code: 2) }
    let app = await resolveTarget(positional[0])
    do {
        // As for `skippedInApp`: against a test root nothing is checked and no preference is touched.
        let versions = applicationsRoot == nil && stateRoot == nil ? SkippedVersions.system() : nil
        let (report, skip) = try await SkippedVersions.rollBackThenSkip(
            versions: versions,
            rollBack: { try await CommandLineUpdates.rollback(appAt: app.path, installer: makeInstaller(), quitIfRunning: quitIfRunning,
                                                              notice: installerNotice()) },
            removed: { $0.fromVersion },
            check: { await checkRolledBack(app.path) },
            isHeld: { AppPolicies.load().hold(for: $0) != nil })
        var result = row(app, report)
        if let skip {
            result.note = skip.commandLineNote(after: result.note, removed: report.fromVersion, selector: app.bundleID ?? app.path)
            if case .skipped(let version) = skip { result.skippedVersion = version }
        }
        emit([result])
    } catch let refusal as InstallRefusal {
        emit([refusedRow(app, code: refusal.code, message: refusal.message)])
    } catch {
        emit([refusedRow(app, code: "internal_error", message: "\(error)")])
    }

case "recover":
    guard positional.isEmpty else { fail(usage, code: 2) }
    let result = await makeInstaller().recover(quitIfRunning: quitIfRunning)
    for name in result.unreadable { print("journal \(name): unreadable, left in place for inspection") }
    if result.reports.isEmpty && result.unreadable.isEmpty { print("nothing to recover") }
    var failed = !result.unreadable.isEmpty
    for report in result.reports {
        switch report.result {
        case .success(let outcome):
            let text: String
            switch outcome {
            case .discarded: text = "interrupted before any change; leftovers removed"
            case .completed: text = "finished; new version installed, old version backed up"
            case .reverted: text = "undone; old version is back in place"
            case .cleanedUp: text = "leftover temporary files removed"
            case .removedUnfinishedInstall: text = "interrupted Self Service install undone; the unfinished copy was removed"
            case .finishedFreshInstall: text = "interrupted Self Service install finished; the app passed every check and was kept"
            }
            print("\(report.targetPath): \(text) (journal \(report.journalID))")
            if outcome == .completed { markResolvedInHistory(bundleID: report.bundleID) }
            if !report.leftovers.isEmpty {
                failed = true
                print("  could not remove (run `patched recover` again): " + report.leftovers.joined(separator: ", "))
            }
        case .failure(let refusal):
            failed = true
            print("\(report.targetPath): refused [\(refusal.code)] \(refusal.message) (journal \(report.journalID))")
        }
    }
    exit(failed ? 1 : 0)

case "catalogue":
    guard positional == ["list"] else { fail("usage: patched catalogue list", code: 2) }
    let catalogue = SelfServiceCatalogue.load()
    for line in catalogue.listing { print(line) }
    exit(catalogue.isFullyValid ? 0 : 1)

case "admin-probe":
    guard positional.isEmpty else { fail("admin-probe takes no app", code: 2) }
    if let probePackage {
        guard packageUpdates else { fail("admin-probe --package is off because \(AdminUpdateFlag.packageEnvironmentVariable)=0", code: 2) }
        guard let probeTeam else { fail("admin-probe --package needs --team <Team ID>", code: 2) }
        exit(AdminProbe.checkPackage(probePackage, team: probeTeam))
    }
    guard adminUpdates else { fail("admin-probe needs \(AdminUpdateFlag.commandLineFlag) or \(AdminUpdateFlag.environmentVariable)=1", code: 2) }
    exit(await AdminProbe.replaceFakeApp())

case "uninstall":
    guard positional.isEmpty else { fail(usage, code: 2) }
    let uninstallOptions = Uninstall.Options(deleteBackups: deleteBackups, keepLogs: keepLogs, keepApp: keepApp)
    let uninstallRoots: Uninstall.Roots
    let uninstallServices: Uninstall.Services
    if let libraryRoot {
        uninstallRoots = Uninstall.Roots(library: libraryRoot, appBundle: appBundleOverride,
                                         applicationFolders: applicationsRoot.map { [$0] } ?? [], homebrewPrefixes: [])
        // Isolated: no launchd, no real user defaults, no Bin, and no other-copy check.
        uninstallServices = Uninstall.Services(
            bootOutAgent: { _ in true },
            removeDefaults: { _ in try? FileManager.default.removeItem(atPath: libraryRoot + "/Preferences/" + Uninstall.bundleID + ".plist") },
            runningInstances: { [] }, trash: { _ in throw InstallRefusal.io("no Bin in an isolated run") }, deleteIfTrashFails: true)
    } else {
        do {
            var bundle = appBundleOverride
            if bundle == nil { bundle = ownAppBundle() }
            var roots = try Uninstall.Roots.standard(appBundle: bundle)
            if let applicationsRoot { roots.applicationFolders = [applicationsRoot] }
            uninstallRoots = roots
        } catch { fail("\(error)", code: 1) }
        uninstallServices = .system(excludingPID: nil, deleteIfTrashFails: true)
    }
    let uninstallPlan = Uninstall.plan(roots: uninstallRoots, options: uninstallOptions, services: uninstallServices)
    func planJSON(_ plan: Uninstall.Plan) -> [String: Any] {
        ["blocked": plan.isBlocked, "dryRun": dryRun,
         "items": plan.items.map { ["path": $0.path, "kind": $0.kind.rawValue, "status": $0.status.rawValue, "bytes": $0.bytes, "reason": $0.reason] as [String: Any] },
         "blockers": plan.blockers.map { ["message": $0.message, "paths": $0.paths] as [String: Any] },
         "backups": ["locations": plan.backupLocations, "bytes": plan.backupBytes, "deleted": plan.willDeleteBackups] as [String: Any],
         "homebrewManaged": plan.homebrewManaged, "brewCommands": plan.homebrewManaged ? Uninstall.brewCommands : []]
    }
    func printJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { fail("could not encode JSON", code: 1) }
        FileHandle.standardOutput.write(data); print()
    }
    if dryRun {
        if asJSON { printJSON(planJSON(uninstallPlan)) } else { print(uninstallPlan.report()); print("\nDry run: nothing was removed.") }
        exit(0)
    }
    if uninstallPlan.isBlocked {
        if asJSON { printJSON(planJSON(uninstallPlan)) } else { print(uninstallPlan.report()); print("\nNothing was removed.") }
        exit(1)
    }
    if !assumeYes {
        guard isatty(STDIN_FILENO) != 0 else { fail("patched uninstall asks for confirmation on a terminal; here, add --yes to go ahead. Nothing was removed.", code: 1) }
        print(uninstallPlan.report())
        FileHandle.standardOutput.write(Data("\nType uninstall to continue: ".utf8))
        guard readLine()?.trimmingCharacters(in: .whitespaces) == "uninstall" else { fail("Cancelled. Nothing was removed.", code: 1) }
    }
    let uninstallResult = Uninstall.execute(roots: uninstallRoots, options: uninstallOptions, services: uninstallServices)
    if let refused = uninstallResult.refused {
        print(refused.report()); print("\nNothing was removed."); exit(1)
    }
    if asJSON {
        printJSON(["done": uninstallResult.isSuccess, "removed": uninstallResult.removed, "failures": uninstallResult.failures,
                   "warnings": uninstallResult.warnings, "appRemoved": uninstallResult.appRemoved,
                   "brewCommands": uninstallResult.homebrewAdvice == nil ? [] : Uninstall.brewCommands])
    } else {
        for path in uninstallResult.removed { print("removed \(path)") }
        for warning in uninstallResult.warnings { print("warning: \(warning)") }
        for failure in uninstallResult.failures { print("could not remove \(failure)") }
        if let advice = uninstallResult.homebrewAdvice { print(advice) }
        print(uninstallResult.isSuccess ? "Patched's files were removed." : "Some files could not be removed; run patched uninstall again.")
        print(Uninstall.loginItemAdvice)
    }
    exit(uninstallResult.isSuccess ? 0 : 1)

case "status":
    guard positional.isEmpty else { fail(usage, code: 2) }
    // Where the app writes it; `--state-root` stands in for that folder in the checks.
    let reportFolder = stateRoot ?? (try? InstallerLocations.patchedSupportFolder())
    let report = reportFolder.flatMap(StatusReporter.read(folder:))
    if asJSON {
        guard let report, let data = try? report.json() else { fail("no status report on this Mac for this user", code: 1) }
        FileHandle.standardOutput.write(data); print()
        exit(0)
    }
    let policies = AppPolicies.load()
    for line in policies.listing { print(line) }
    print("Status report: " + (StatusReporter.isOn() ? "on, set by your organisation." : "off."))
    if let report { for line in report.listing { print("  " + line) } }
    exit(policies.unreadable || !policies.problems.isEmpty ? 1 : 0)

case "backups":
    guard positional.isEmpty else { fail(usage, code: 2) }
    let records = makeInstaller().backups()
    if records.isEmpty { print("no backups") }
    for record in records {
        let version = [record.shortVersion, record.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        let note = record.installedByPackage == true ? "  (installer package, no rollback)"
            : record.replacedByHelper == true ? "  (owned by the system: roll back in the Patched app)" : ""
        print("\(record.bundleID)  \(version)  \(record.createdAt)  \(record.bundlePath ?? "?")\(note)")
    }
    exit(0)

default:
    break
}

// MARK: check (Phase 1, read-only)

if explainTarget != nil && asJSON { fail("--explain prints text and cannot be combined with --json\n" + usage, code: 2) }
guard positional.isEmpty else { fail("unknown argument \(positional[0])\n" + usage, code: 2) }
var wantedPath: String?
var roots: [String]? = applicationsRoot.map { [$0] }
if let appPath {
    let url = URL(fileURLWithPath: appPath).resolvingSymlinksInPath()
    guard url.pathExtension == "app" else { fail("--app expects a path ending in .app", code: 2) }
    wantedPath = url.path
    roots = [url.deletingLastPathComponent().path]
}

let checker = makeChecker()
if let explainTarget {
    let installed = await scan(applicationsRoot.map { [$0] })
    let target = await resolveTarget(explainTarget)
    let (_, lines) = await checker.explain(target, installedBundleIDs: Set(installed.compactMap(\.bundleID)))
    print("\(target.name) (\(target.bundleID ?? "no bundle ID")) at \(target.path)")
    for line in lines { print("  " + line) }
    exit(0)
}
var apps = await scan(roots)
if let wantedPath { apps = apps.filter { $0.path == wantedPath } }
if let wantedPath, apps.isEmpty { fail("no app found at \(wantedPath)", code: 1) }

let outcomes = await checker.check(apps).sorted { $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending }

if asJSON {
    do { FileHandle.standardOutput.write(try CheckReportRow.json(outcomes)); print() }
    catch { fail("could not encode JSON: \(error)", code: 1) }
    exit(0)
}

@MainActor func statusText(_ outcome: AppCheckOutcome) -> String {
    switch outcome.result {
    case .upToDate: return "up to date"
    case .updateAvailable:
        if skippedInApp(outcome) { return "UPDATE AVAILABLE (skipped in Patched)" }
        return outcome.isAppStoreUpdate ? "UPDATE AVAILABLE (update in the App Store)" : "UPDATE AVAILABLE"
    case .noSource: return outcome.noSourceReason?.text ?? "no source"
    case .refused(let reason): return "refused: \(reason.message)"
    }
}
/// A system-owned app with a developer package route (VendorPackages): `patched update <app>` installs the
/// developer's own signed package through Apple's Installer. Read-only here: the same preconditions as an update.
let routeInstaller = packageUpdates ? makeInstaller() : nil
func packageRouteNote(_ outcome: AppCheckOutcome) -> String {
    guard let routeInstaller, case .updateAvailable(let offer) = outcome.result, offer.format != .pkg, outcome.installable,
          !outcome.isAppStoreUpdate, routeInstaller.vendorPackageRoute(forBundleID: outcome.app.bundleID, appPath: outcome.app.path,
                                                               teamID: outcome.teamID) != nil else { return "" }
    do { _ = try routeInstaller.checkPreconditions(appPath: outcome.app.path, format: offer.format) }
    catch let refusal as InstallRefusal where refusal.code == "needs_admin" {
        return " (needs admin rights; installer package route available: `patched update \(outcome.app.bundleID ?? outcome.app.path)` opens Apple's Installer)"
    } catch {}
    return ""
}
let rows: [[String]] = outcomes.map { outcome in
    var latest = "-"
    if case .updateAvailable(let offer) = outcome.result { latest = offer.displayVersion }
    return [outcome.app.name, outcome.app.shortVersion ?? outcome.app.build ?? "?", latest,
            outcome.source.map { ($0.isAppStore ? "app store" : $0.kind) + (outcome.lowConfidence ? "?" : "") } ?? "-", outcome.teamID ?? "-", statusText(outcome) + (outcome.lowConfidence ? " (add a catalogue entry to enable updates)" : "") + packageRouteNote(outcome)]
}
let header = ["APP", "INSTALLED", "LATEST", "SOURCE", "TEAM ID", "STATUS"]
var measured = header.map(\.count)
for row in rows { for (i, cell) in row.enumerated() where i < 5 { measured[i] = max(measured[i], min(cell.count, 40)) } }
let widths = measured
func line(_ cells: [String]) -> String {
    cells.enumerated().map { i, cell in
        let text = cell.count > 40 && i < 5 ? String(cell.prefix(39)) + "…" : cell
        return i == cells.count - 1 ? text : text.padding(toLength: widths[i], withPad: " ", startingAt: 0)
    }.joined(separator: "  ")
}
print(line(header))
for row in rows { print(line(row)) }
let updates = outcomes.filter { if case .updateAvailable = $0.result { return true } else { return false } }.count
print("\n\(outcomes.count) apps checked, \(updates) with updates available.")
// macOS is reported only, for a whole-Mac check. `update` never looks at it. Never under the test tripwire.
if wantedPath == nil, applicationsRoot == nil, !RealStateTripwire.isActive {
    let result = await MacOSUpdateChecker.check(host: .current(), fetcher: fetcher, patchedVersion: commandLineVersion())
    print(MacOSUpdateNotice.commandLineLine(result))
}
exit(0)
