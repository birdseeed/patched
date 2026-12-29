import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Organisation controls in the app: held and pinned apps are left alone by everything that installs, and the status
// report an MDM can collect. Fake preferences, fake clock, temporary folders.

private struct OrganisationManaged: ManagedPreferenceReading {
    var forced: [String: Any] = [:]
    func isForced(_ key: String) -> Bool { forced[key] != nil }
    func forcedValue(forKey key: String) -> Any? { forced[key] }
}
private func held(_ apps: InstalledApp..., reason: String? = nil) -> AppPolicies {
    AppPolicies(policies: apps.map { AppPolicy(bundleID: $0.bundleID!, reason: reason) })
}
private func temporaryFolder() -> String { NSTemporaryDirectory() + "patched-organisation-" + UUID().uuidString }
private let reportStart = ISO8601DateFormatter().date(from: "2026-12-25T09:00:00Z")!
private final class ReportClock: @unchecked Sendable { var now = reportStart }

@MainActor private func reporting(_ controller: AppUpdatesController, value: Any = true, folder: String, clock: ReportClock = ReportClock()) -> ReportClock {
    controller.statusReporter = StatusReporter(folder: folder, managed: ManagedPreferences(reader: OrganisationManaged(forced: [StatusReporter.managedKey: value])),
                                               patchedVersion: "9.9", now: { clock.now })
    return clock
}

@MainActor func registerOrganisationChecks() {
    check("organisation: a held app is shown as held and left out of every count, button and run") {
        let a = app("Alpha"), b = app("Bravo")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0"))), outcome(b, .updateAvailable(offer("2.0")))],
                                        installer: installer)
        controller.readAppPolicies = { held(a, reason: "Waiting for the new licence") }
        let history = MemoryHistoryStore()
        controller.history = history
        await runCheck(controller)
        let row = controller.row(id: a.path)!
        try expect(row.isHeld && row.statusText == "Held by your organisation" && row.hold?.reason == "Waiting for the new licence", "row: \(row)")
        try expect(!controller.canUpdate(row) && !row.offersUpdateAction && row.latestVersion == "2.0", "an update is offered")
        try expect(controller.updateAllCount == 1 && controller.availableUpdateCount == 1 && controller.updatableRows.map(\.name) == ["Bravo"], "counts")
        controller.update(id: a.path); await controller.waitUntilIdle()
        await runOperation(controller) { _ = controller.updateAll() }
        try expect(updateEvents(installer) == ["update Bravo quit=false"], "installed: \(updateEvents(installer))")
        try expect(history.runs().first?.note?.contains("1 held by your organisation") == true, "note: \(String(describing: history.runs().first?.note))")
    }
    check("organisation: a held update never reads as up to date in the menu, the lists or the export") {
        let a = app("Alpha")
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))])
        controller.readAppPolicies = { held(a) }
        await runCheck(controller)
        let menu = controller.menuUpdates()
        try expect(menu.header == "1 update Patched can't install" && menu.rows.first?.note == "Held", "menu: \(menu)")
        try expect(controller.rows[0].listStatus == "Held by your organisation", "list: \(controller.rows[0].listStatus)")
        let line = AppsListCSV.text(controller.rows).components(separatedBy: "\r\n")[1]
        try expect(line.contains("2.0") && line.contains("Yes") && line.contains("Held by your organisation"), "export: \(line)")
    }
    check("organisation: a pin offers updates up to its version and names the limit above it") {
        let a = app("Alpha")
        let world = World([outcome(a, .updateAvailable(offer("1.5")))])
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("1.5")))], world: world)
        controller.readAppPolicies = { AppPolicies(policies: [AppPolicy(bundleID: a.bundleID!, maxVersion: [1])]) }
        await runCheck(controller)
        try expect(controller.rows[0].status == .updateAvailable, "1.5 with a pin of 1: \(controller.rows[0].status)")
        world[a.path] = outcome(a, .updateAvailable(offer("2.0")))
        await runCheck(controller)
        try expect(controller.rows[0].isHeld && controller.rows[0].statusText == "Your organisation allows updates up to version 1",
                   "2.0 with a pin of 1: \(controller.rows[0].statusText)")
    }
    check("organisation: a hold that arrives after the check stops the install; lifting it offers the update again") {
        let a = app("Alpha")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))], installer: installer)
        await runCheck(controller)
        controller.readAppPolicies = { held(a) }
        await runOperation(controller) { controller.update(id: a.path) }
        try expect(updateEvents(installer).isEmpty && controller.rows[0].isHeld && controller.rows[0].result?.kind == .info,
                   "installed \(updateEvents(installer)), row \(controller.rows[0])")
        controller.readAppPolicies = { .none }
        await runCheck(controller)
        try expect(controller.rows[0].status == .updateAvailable && controller.rows[0].hold == nil, "still held")
    }
    check("organisation: a hold applies to an offer kept while offline") {
        let a = app("Alpha")
        let world = World([outcome(a, .updateAvailable(offer("2.0")))])
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))], world: world)
        await runCheck(controller)
        world[a.path] = outcome(a, .refused(.offline("offline")))
        controller.readAppPolicies = { held(a) }
        await runCheck(controller)
        try expect(controller.rows[0].isHeld && controller.rows[0].recheckNote != nil, "row: \(controller.rows[0])")
    }
    check("organisation: policies that can't be read make automatic runs wait") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        try expect(!controller.automaticRunMustWait, "waits with no policies")
        controller.readAppPolicies = { AppPolicies(policies: [], problems: [AppPolicies.unreadableText], unreadable: true) }
        try expect(controller.automaticRunMustWait, "an automatic run would start")
    }

    check("status report: names only apps with an update outstanding, why, and since when") {
        let a = app("Alpha"), b = app("Bravo"), c = app("Charlie"), d = app("Delta")
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let world = World([outcome(a, .updateAvailable(offer("2.0"))), outcome(b, .updateAvailable(offer("2.0"))), outcome(c, .upToDate),
                           outcome(d, .noSource, noSource: true)])
        let controller = makeController(outcomes: [a, b, c, d].map { world[$0.path]! }, world: world)
        controller.readAppPolicies = { held(a) }
        controller.securityFixes = StaticSecurityFixProvider(SecurityFixList(serial: 1, expires: nil, fixes: [.init(bundleID: a.bundleID!, fixedIn: "2.0")]))
        let clock = reporting(controller, folder: folder)
        await runCheck(controller)
        guard let first = StatusReporter.read(folder: folder) else { throw CheckFailure(description: "no report was written") }
        try expect(first.apps.map(\.name) == ["Alpha", "Bravo"] && first.apps.map(\.state) == [.held, .available], "apps: \(first.apps)")
        try expect(first.apps[0].securityFix && !first.apps[1].securityFix, "a held security fix is not reported as one")
        try expect(first.counts.checked == 3 && first.counts.outstanding == 2 && first.counts.held == 1 && first.counts.security == 1
                   && first.counts.noSource == 1, "counts: \(first.counts)")
        try expect(first.patchedVersion == "9.9" && first.lastCheckAt != nil && first.oldestOutstandingSince == reportStart, "header: \(first)")
        let text = String(decoding: try first.json(), as: UTF8.self)
        try expect(!text.contains("/Fake/") && !text.contains("Charlie"), "a path or an up to date app is in the report")
        let mode = try FileManager.default.attributesOfItem(atPath: folder + "/" + StatusReporter.fileName)[.posixPermissions] as? Int
        try expect(mode == 0o600, "mode: \(String(describing: mode))")

        // Two days on, a newer version is out: still outstanding since the first sighting. Once updated it leaves the report.
        clock.now = reportStart.addingTimeInterval(2 * 86_400)
        world[a.path] = outcome(a, .updateAvailable(offer("3.0")))
        await runCheck(controller)
        try expect(StatusReporter.read(folder: folder)?.apps.first?.outstandingSince == reportStart, "the first sighting moved")
        await runOperation(controller) { controller.update(id: b.path) }
        let after = StatusReporter.read(folder: folder)
        try expect(after?.apps.map(\.name) == ["Alpha"], "after the update: \(String(describing: after?.apps))")
    }
    check("organisation: a hold comes before a skip, and the report says when a person skipped a security fix") {
        let a = app("Alpha")
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))])
        controller.skippedVersions = SkippedVersions(store: MemorySkippedVersionStore(), managed: ManagedPreferences(reader: NoManagedPreferences()))
        controller.securityFixes = StaticSecurityFixProvider(SecurityFixList(serial: 1, expires: nil, fixes: [.init(bundleID: a.bundleID!, fixedIn: "2.0")]))
        _ = reporting(controller, folder: folder)
        await runCheck(controller)
        controller.skipVersion(id: a.path)
        let report = StatusReporter.read(folder: folder)
        try expect(report?.apps.first?.state == .skipped && report?.counts.skipped == 1 && report?.counts.security == 1, "report: \(String(describing: report))")
        controller.readAppPolicies = { held(a) }
        await runCheck(controller)
        try expect(controller.rows[0].isHeld && !controller.offersSkip(controller.rows[0]), "row: \(controller.rows[0])")
        controller.readAppPolicies = { .none }
        await runCheck(controller)
        try expect(controller.rows[0].isSkipped, "the skip was lost under the hold")
    }
    check("status report: an offline check leaves the last good report as it was") {
        let a = app("Alpha")
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let world = World([outcome(a, .updateAvailable(offer("2.0")))])
        let controller = makeController(outcomes: [world[a.path]!], world: world)
        let clock = reporting(controller, folder: folder)
        await runCheck(controller)
        let good = StatusReporter.read(folder: folder)
        clock.now = reportStart.addingTimeInterval(3600)
        world[a.path] = outcome(a, .refused(.offline("offline")))
        await runCheck(controller)
        try expect(good != nil && StatusReporter.read(folder: folder) == good, "an offline check changed the report")
    }
    check("status report: written only for a managed true, and removed when the organisation turns it off") {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        for value in ["true", 1, false] as [Any] {
            _ = reporting(controller, value: value, folder: folder)
            await runCheck(controller)
            try expect(!FileManager.default.fileExists(atPath: folder), "\(value) wrote a report")
        }
        _ = reporting(controller, folder: folder)
        await runCheck(controller)
        try expect(StatusReporter.read(folder: folder) != nil, "true wrote nothing")
        _ = reporting(controller, value: false, folder: folder)
        await runCheck(controller)
        try expect(StatusReporter.read(folder: folder) == nil, "the report stayed after it was turned off")
        // Turned off while the Mac is offline: the next check still removes it.
        let a = app("Bravo"), world = World([outcome(a, .updateAvailable(offer("2.0")))])
        let offline = makeController(outcomes: [world[a.path]!], world: world)
        _ = reporting(offline, folder: folder)
        await runCheck(offline)
        try expect(StatusReporter.read(folder: folder) != nil, "no report before going offline")
        world[a.path] = outcome(a, .refused(.offline("offline")))
        _ = reporting(offline, value: false, folder: folder)
        await runCheck(offline)
        try expect(StatusReporter.read(folder: folder) == nil, "the report stayed after an offline check")
        try expect(StatusReporter.system(patchedVersion: nil) == nil, "a check could write to the real folder")
    }
}
