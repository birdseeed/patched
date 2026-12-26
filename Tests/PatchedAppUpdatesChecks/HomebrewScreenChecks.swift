import Foundation
import UpdateSources
import UpdateInstaller
import PatchedShell
@_spi(Testing) import PatchedClient

// The Homebrew switches, the list of command-line packages and the "Installed with Homebrew" label.

private struct Forced: ManagedPreferenceReading {
    let values: [String: Any]
    func isForced(_ key: String) -> Bool { values[key] != nil }
    func forcedValue(forKey key: String) -> Any? { values[key] }
}

private final class FakePackages: HomebrewPackageManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [HomebrewPackage]
    private var calls: [String] = []
    private let failure: HomebrewFailure?
    init(_ list: [HomebrewPackage], failure: HomebrewFailure? = nil) { self.list = list; self.failure = failure }
    var log: [String] { lock.withLock { calls } }
    func outdatedPackages(refreshing: Bool) async throws -> [HomebrewPackage] {
        lock.withLock { calls.append(refreshing ? "check" : "reread"); return list }
    }
    func upgradePackages(_ names: [String]) async throws {
        try lock.withLock {
            calls.append("upgrade " + names.joined(separator: " "))
            if let failure { throw failure }
            list.removeAll { names.contains($0.name) }
        }
    }
}

private let git = HomebrewPackage(name: "git", installedVersion: "2.51", latestVersion: "2.52")
private let wget = HomebrewPackage(name: "wget", installedVersion: "1.1", latestVersion: "1.2")
private let held = HomebrewPackage(name: "node", installedVersion: "24", latestVersion: "25", isPinned: true)

@MainActor func registerHomebrewScreenChecks() {
    check("homebrew settings: records on, packages off, choices kept, and an organisation's value locks each") {
        let settings = HomebrewSettings.inMemory()
        try expect(settings.records == .init(isOn: true, locked: false) && settings.packages == .init(isOn: false, locked: false), "defaults")
        settings.set(.packages, true); settings.set(.records, false)
        try expect(settings.packages.isOn && !settings.records.isOn, "choices not kept")
        let managed = HomebrewSettings.inMemory(managed: ManagedPreferences(reader: Forced(values: ["HomebrewRecords": false, "HomebrewPackages": "yes"])),
                                                [.packages: true])
        try expect(managed.records == .init(isOn: false, locked: true), "managed records")
        try expect(managed.packages == .init(isOn: false, locked: true), "an unusable value must be off and locked")
        managed.set(.records, true)
        try expect(!managed.records.isOn, "a locked switch changed")
    }
    check("homebrew packages: Homebrew is in the sidebar only while its setting is on") {
        let settings = HomebrewSettings.inMemory(), packages = FakePackages([git])
        let navigation = ShellNavigation(destination: .updates)
        let session = NativeClientSession(navigation: navigation, homebrew: settings, homebrewPackages: HomebrewPackagesController(manager: packages))
        try expect(navigation.mainDestinations == [.updates, .applications, .history], "\(navigation.mainDestinations)")
        settings.set(.packages, true)
        for _ in 0..<50 where !navigation.packagesShown { try await Task.sleep(nanoseconds: 10_000_000) }
        try expect(navigation.mainDestinations == [.updates, .applications, .packages, .history], "\(navigation.mainDestinations)")
        try expect(navigation.select(.packages), "could not select it")
        settings.set(.packages, false)
        for _ in 0..<50 where navigation.packagesShown { try await Task.sleep(nanoseconds: 10_000_000) }
        try expect(navigation.destination == .updates && !navigation.select(.packages), "still reachable")
        try expect(packages.log.isEmpty && !session.homebrewPackages.hasChecked, "Homebrew was asked without the screen being shown")
    }
    check("homebrew packages: checks once when shown, updates what is clicked, and Update All leaves pinned ones") {
        let fake = FakePackages([wget, held, git]), controller = HomebrewPackagesController(manager: fake)
        try expect(controller.summaryText == "Not checked yet", controller.summaryText)
        await controller.checkIfNeeded(); await controller.checkIfNeeded()
        try expect(controller.packages.map(\.name) == ["git", "node", "wget"] && controller.summaryText == "3 package updates", controller.summaryText)
        await controller.update(git)
        try expect(controller.summaryText == "2 package updates", controller.summaryText)
        await controller.updateAllPackages()
        try expect(controller.packages == [held] && controller.summaryText == "1 package update", controller.summaryText)
        try expect(fake.log == ["check", "upgrade git", "reread", "upgrade wget", "reread"], "\(fake.log)")
        await controller.updateAllPackages()
        try expect(fake.log.count == 5, "a pinned package was updated")
    }
    check("homebrew packages: a failure is shown and the list is read again") {
        let fake = FakePackages([git], failure: .failed("exit 1: Error: no space")), controller = HomebrewPackagesController(manager: fake)
        await controller.check(); await controller.update(git)
        try expect(controller.problem == "Homebrew reported a problem: exit 1: Error: no space" && !controller.isBusy, controller.problem ?? "nil")
        try expect(controller.packages == [git] && fake.log.last == "reread", "\(fake.log)")
        await controller.check()
        try expect(controller.problem == nil, "a good check keeps the old problem")
        let none = HomebrewPackagesController(manager: HomebrewService(prefixes: []))
        await none.check()
        try expect(none.problem == "Homebrew isn't installed on this Mac." && !none.hasChecked, none.problem ?? "nil")
    }
    check("homebrew: the Applications list and its export name the cask, and the note is the installer's") {
        let alpha = app("Alpha")
        let outcome = AppCheckOutcome(app: alpha, teamID: "TEAM123456", source: nil, lowConfidence: false, installable: false, result: .noSource,
                                      homebrewToken: "alpha")
        let row = AppUpdatesController.makeRow(outcome, icon: nil)
        try expect(row.homebrewToken == "alpha", "row")
        let lines = AppsListCSV.text([row]).components(separatedBy: "\r\n")
        try expect(lines[0].hasSuffix("Homebrew cask") && lines[1].hasSuffix(",alpha"), "\(lines)")
        let report = AppUpdateReport(status: "installed", fromVersion: "1.0", toVersion: "2.0", backupFolder: "/b", note: UpdateInstaller.homebrewStaleNote)
        try expect(PlainOutcomeText.update(name: "Alpha", report) == "Alpha: updated 1.0 -> 2.0; backup in /b; Homebrew still lists the old version of this app",
                   PlainOutcomeText.update(name: "Alpha", report))
    }
}
