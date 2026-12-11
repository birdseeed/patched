import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// "Wait before installing new versions": Update All and automatic updates leave a new version alone until this Mac has
// known about it for the chosen number of days; Update Now on the row never waits; critical (Sparkle) and listed
// security fixes skip the wait; the setting can be locked by an organisation. Fake clock, fake preferences.

private struct WaitManaged: ManagedPreferenceReading {
    var forced: [String: Any] = [:]
    func isForced(_ key: String) -> Bool { forced[key] != nil }
    func forcedValue(forKey key: String) -> Any? { forced[key] }
}

private let waitStart = ISO8601DateFormatter().date(from: "2026-12-11T09:00:00Z")!

@MainActor private func waitSettings(days: Int? = nil, managed: [String: Any] = [:]) -> (AppUpdateWaitSettings, MemoryAppUpdateWaitStore) {
    let store = MemoryAppUpdateWaitStore(days: days)
    return (AppUpdateWaitSettings(store: store, managed: ManagedPreferences(reader: WaitManaged(forced: managed))), store)
}

/// A controller that waits, on a clock the check can move.
@MainActor private func waitingController(_ outcomes: [AppCheckOutcome], days: Int? = nil, installer: FakeInstaller = FakeInstaller(),
                                          world: World? = nil, fixes: SecurityFixList = .empty)
    -> (AppUpdatesController, AppUpdateWaitSettings, MemoryAppUpdateWaitStore, WaitClock) {
    let controller = makeController(outcomes: outcomes, installer: installer, world: world)
    let (settings, store) = waitSettings(days: days)
    let clock = WaitClock()
    controller.updateWait = settings
    controller.updateWaitNow = { clock.now }
    controller.securityFixes = StaticSecurityFixProvider(fixes)
    return (controller, settings, store, clock)
}

/// Set by the check on the main actor only; unchecked because the controller's clock closure is not isolated.
private final class WaitClock: @unchecked Sendable { var now = waitStart }

private func criticalOffer(_ version: String) -> UpdateOffer {
    UpdateOffer(displayVersion: version, buildVersion: version, downloadURL: URL(string: "https://example.com/\(version).zip")!,
                format: .zip, source: .sparkle(feed: URL(string: "https://example.com/feed.xml")!),
                minimumAutoupdateVersion: "0", critical: true)
}

@MainActor func registerUpdateWaitChecks() {
    check("wait: defaults to 1 day; choices are off, 1, 3 and 7 days; a stored odd value falls back to the default") {
        let (fresh, _) = waitSettings()
        try expect(fresh.days == 1 && !fresh.locked, "default: \(fresh.days) locked \(fresh.locked)")
        try expect(AppUpdateWaitRule.choices == [0, 1, 3, 7], "choices: \(AppUpdateWaitRule.choices)")
        fresh.setDays(3); try expect(fresh.days == 3, "set 3: \(fresh.days)")
        fresh.setDays(5); try expect(fresh.days == 3, "5 is not a choice: \(fresh.days)")
        fresh.setDays(0); try expect(fresh.days == 0, "off: \(fresh.days)")
        let (odd, _) = waitSettings(days: 12)
        try expect(odd.days == 1, "a stored value outside the choices: \(odd.days)")
        try expect(AppUpdateWaitRule.title(0) == "Don't wait" && AppUpdateWaitRule.title(1) == "1 day" && AppUpdateWaitRule.title(7) == "7 days",
                   "titles")
    }

    check("wait: an organisation's AppUpdateWaitDays wins and locks; an invalid one locks the default") {
        let (managed, store) = waitSettings(days: 0, managed: [AppUpdateWaitSettings.managedKey: 14])
        try expect(managed.days == 14 && managed.locked && !managed.managedValueIgnored, "managed: \(managed.days)")
        managed.setDays(0)
        try expect(managed.days == 14 && store.days == 0, "a locked value changed")
        let (zero, _) = waitSettings(managed: [AppUpdateWaitSettings.managedKey: 0])
        try expect(zero.days == 0 && zero.locked, "managed off")
        for bad in ["3", 3.5, 31, -1, true] as [Any] {
            let (invalid, _) = waitSettings(days: 0, managed: [AppUpdateWaitSettings.managedKey: bad])
            try expect(invalid.days == 1 && invalid.locked && invalid.managedValueIgnored, "invalid \(bad): \(invalid.days)")
        }
    }

    check("wait: a new version is left out of Update All and its count, and says until when; Update Now installs it") {
        let a = app("Alpha"), b = app("Bravo")
        let installer = FakeInstaller()
        let (controller, _, store, _) = waitingController([outcome(a, .updateAvailable(offer("2.0"))), outcome(b, .upToDate)],
                                                          installer: installer)
        await runCheck(controller)
        let row = controller.rows.first { $0.name == "Alpha" }!
        try expect(row.isWaiting && row.waitingUntil == waitStart.addingTimeInterval(86_400), "waiting: \(String(describing: row.waitingUntil))")
        try expect(row.updateActionTitle == "Update Now" && row.kindNote == "Waiting", "title \(row.updateActionTitle) note \(String(describing: row.kindNote))")
        let text = row.waitText(locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "GMT")!) ?? ""
        try expect(text.contains("12 Dec") && text.contains("Update Now"), "wait text: \(text)")
        try expect(store.sightings.count == 1, "sighting recorded: \(store.sightings)")
        try expect(controller.updatableRows.isEmpty && controller.updateAllCount == 0 && controller.availableUpdateCount == 1,
                   "counts: \(controller.updatableRows.count) \(controller.updateAllCount) \(controller.availableUpdateCount)")
        try expect(!controller.canUpdateAll, "Update All offered with only a waiting update")
        await runOperation(controller) { _ = controller.updateAll() }
        try expect(updateEvents(installer).isEmpty, "Update All installed a waiting update: \(updateEvents(installer))")
        try expect(controller.canUpdate(row), "Update Now is not offered")
        await runOperation(controller) { controller.update(id: a.path) }
        try expect(updateEvents(installer) == ["update Alpha quit=false"], "Update Now: \(updateEvents(installer))")
    }

    check("wait: once the wait has passed, Update All installs it; a recheck keeps the first sighting") {
        let a = app("Alpha")
        let installer = FakeInstaller()
        let (controller, _, store, clock) = waitingController([outcome(a, .updateAvailable(offer("2.0")))], installer: installer)
        await runCheck(controller)
        clock.now = waitStart.addingTimeInterval(23 * 3600)
        await runCheck(controller)
        try expect(controller.rows[0].isWaiting, "23 hours: no longer waiting")
        try expect(store.sightings.values.first == waitStart, "the sighting moved: \(store.sightings)")
        clock.now = waitStart.addingTimeInterval(86_400 + 1)
        // No new check: Update All itself counts the time that passed.
        await runOperation(controller) { _ = controller.updateAll() }
        try expect(updateEvents(installer) == ["update Alpha quit=false"], "after the wait: \(updateEvents(installer))")
    }

    check("wait: off, a critical Sparkle release and a listed security fix don't wait") {
        let (off, _, _, _) = waitingController([outcome(app("Alpha"), .updateAvailable(offer("2.0")))], days: 0)
        await runCheck(off)
        try expect(!off.rows[0].isWaiting && off.updatableRows.count == 1, "off still waits")

        let (critical, _, _, _) = waitingController([outcome(app("Bravo"), .updateAvailable(criticalOffer("2.0")))], days: 7)
        await runCheck(critical)
        try expect(!critical.rows[0].isWaiting && critical.rows[0].fastLane == .critical && critical.updatableRows.count == 1,
                   "critical: \(String(describing: critical.rows[0].fastLane))")
        try expect(critical.rows[0].updateActionTitle == "Update", "critical button: \(critical.rows[0].updateActionTitle)")

        let fixes = SecurityFixList(serial: 1, expires: nil, fixes: [.init(bundleID: "com.example.charlie", fixedIn: "2.0")])
        let (secure, _, _, _) = waitingController([outcome(app("Charlie"), .updateAvailable(offer("2.0"))),
                                                   outcome(app("Delta"), .updateAvailable(offer("2.0")))], days: 3, fixes: fixes)
        await runCheck(secure)
        try expect(secure.securityFixList == fixes, "the check did not read the list")
        let charlie = secure.rows.first { $0.name == "Charlie" }!, delta = secure.rows.first { $0.name == "Delta" }!
        try expect(charlie.fastLane == .securityFix && !charlie.isWaiting, "listed fix: \(String(describing: charlie.fastLane))")
        try expect(delta.isWaiting && delta.fastLane == nil, "an unlisted app skipped the wait")
        try expect(secure.updatableRows.map(\.name) == ["Charlie"], "updatable: \(secure.updatableRows.map(\.name))")
    }

    check("wait: changing the setting applies to the rows at once") {
        let (controller, settings, _, _) = waitingController([outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        try expect(controller.rows[0].isWaiting, "1 day: waiting")
        settings.setDays(0); controller.refreshUpdateWaits()
        try expect(!controller.rows[0].isWaiting && controller.updateAllCount == 1, "off: still waiting")
        settings.setDays(7); controller.refreshUpdateWaits()
        try expect(controller.rows[0].waitingUntil == waitStart.addingTimeInterval(7 * 86_400), "7 days: \(String(describing: controller.rows[0].waitingUntil))")
    }

    check("wait: a newer version found by Update All's recheck starts its own wait; a pulled release forgets its sighting") {
        let a = app("Alpha")
        let installer = FakeInstaller()
        let world = World([outcome(a, .updateAvailable(offer("2.0")))])
        let (controller, _, store, clock) = waitingController([outcome(a, .updateAvailable(offer("2.0")))], installer: installer, world: world)
        await runCheck(controller)
        clock.now = waitStart.addingTimeInterval(2 * 86_400)
        world[a.path] = outcome(a, .updateAvailable(offer("2.1")))
        await runOperation(controller) { _ = controller.updateAll() }
        try expect(updateEvents(installer).isEmpty, "installed a version first seen just now: \(updateEvents(installer))")
        try expect(controller.rows[0].isWaiting && controller.rows[0].latestVersion == "2.1", "row: \(controller.rows[0])")
        world[a.path] = outcome(a, .upToDate)
        await runCheck(controller)
        try expect(store.sightings.isEmpty, "sightings kept for updates no longer offered: \(store.sightings)")
    }

    check("wait: a sighting in the future (clock set back) restarts from now rather than waiting out of reach") {
        let later = waitStart.addingTimeInterval(30 * 86_400)
        try expect(AppUpdateWaitRule.observe(later, now: waitStart) == waitStart, "a future sighting was kept")
        try expect(AppUpdateWaitRule.observe(waitStart, now: later) == waitStart, "a past sighting moved")
        try expect(AppUpdateWaitRule.observe(nil, now: waitStart) == waitStart, "a new sighting")
    }

    check("wait: without the setting (fixtures) nothing waits, as before") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        try expect(!controller.rows[0].isWaiting && controller.updatableRows.count == 1, "a fixture waited")
    }
}
