import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Skip Version: one version of one app is left alone until the source offers another; it can be undone; a roll back
// skips the version it removed; an organisation can turn skipping off. In-memory store, fake preferences.

private struct SkipManaged: ManagedPreferenceReading {
    var forced: [String: Any] = [:]
    func isForced(_ key: String) -> Bool { forced[key] != nil }
    func forcedValue(forKey key: String) -> Any? { forced[key] }
}

@MainActor private func skips(_ store: MemorySkippedVersionStore = MemorySkippedVersionStore(), managed: [String: Any] = [:]) -> SkippedVersions {
    SkippedVersions(store: store, managed: ManagedPreferences(reader: SkipManaged(forced: managed)))
}

@MainActor private func row(_ controller: AppUpdatesController, _ name: String) -> AppUpdateRow { controller.rows.first { $0.name == name }! }

@MainActor func registerSkipVersionChecks() {
    check("skip: a skipped version leaves Update All, the counts, the menu and notifications, and stays listed") {
        let a = app("Alpha"), b = app("Bravo")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [a, b].map { outcome($0, .updateAvailable(offer("2.0"))) }, installer: installer)
        controller.skippedVersions = skips()
        await runCheck(controller)
        try expect(controller.offersSkip(row(controller, "Alpha")), "Skip is not offered")
        controller.skipVersion(id: a.path)
        let alpha = row(controller, "Alpha")
        try expect(alpha.isSkipped && alpha.latestVersion == "2.0" && !controller.canUpdate(alpha) && !controller.offersSkip(alpha), "row: \(alpha.status)")
        try expect(alpha.statusText == "Skipping 2.0. Patched will offer the next version." && alpha.listStatus == "Skipping 2.0", "text: \(alpha.statusText)")
        try expect(controller.updatesRows.contains { $0.name == "Alpha" }, "a skipped row must stay listed")
        try expect(controller.updateAllCount == 1 && controller.availableUpdateCount == 1, "counts \(controller.updateAllCount) \(controller.availableUpdateCount)")
        try expect(controller.menuUpdates().rows.map(\.name) == ["Bravo"], "menu: \(controller.menuUpdates().rows)")
        try expect(controller.summary == "2 apps checked, 1 with updates available, 1 version skipped.", "summary: \(controller.summary)")
        await runOperation(controller) { controller.updateAll() }
        try expect(updateEvents(installer) == ["update Bravo quit=false"], "Update All: \(updateEvents(installer))")
        let menu = controller.menuUpdates()
        try expect(menu.header == "Up to date" && menu.note == "1 version skipped", "menu: \(menu.header) \(String(describing: menu.note))")
    }

    check("skip: it survives checks and a new controller, and ends when another version is offered") {
        let a = app("Alpha"), store = MemorySkippedVersionStore()
        let world = World([outcome(a, .updateAvailable(offer("2.0")))])
        let first = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))], world: world)
        first.skippedVersions = skips(store)
        await runCheck(first); first.skipVersion(id: a.path); await runCheck(first)
        try expect(first.rows[0].isSkipped, "a check forgot the skip")
        let second = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))], world: world)
        second.skippedVersions = skips(store)
        await runCheck(second)
        try expect(second.rows[0].isSkipped, "a relaunch forgot the skip")
        for next in [offer("2.0", build: "2.0.1"), offer("2.1"), offer("1.9")] {
            world[a.path] = outcome(a, .updateAvailable(next))
            await runCheck(second)
            try expect(second.rows[0].status == .updateAvailable, "\(next.displayVersion) \(next.buildVersion ?? "") is a different release")
        }
    }

    check("skip: Stop Skipping offers the version again, for every copy of the app") {
        let a = app("Alpha"), copy = app("Copy", id: "com.example.alpha")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [a, copy].map { outcome($0, .updateAvailable(offer("2.0"))) }, installer: installer)
        controller.skippedVersions = skips()
        await runCheck(controller)
        controller.skipVersion(id: a.path)
        try expect(controller.rows.allSatisfy(\.isSkipped), "one copy was not skipped")
        controller.stopSkipping(id: copy.path)
        try expect(controller.rows.allSatisfy { $0.status == .updateAvailable } && controller.updateAllCount == 2, "still skipped")
        await runOperation(controller) { controller.update(id: a.path) }
        try expect(updateEvents(installer) == ["update Alpha quit=false"], "Update after Stop Skipping: \(updateEvents(installer))")
    }

    check("skip: major upgrades and App Store updates can be skipped too; a background helper stays listed while skipped") {
        let store = InstalledApp(name: "Store", path: "/Fake/Store.app", bundleID: "com.example.store", shortVersion: "1.0", build: "1.0", isAppStore: true)
        let helper = InstalledApp(name: "Helper", path: "/Fake/Helper.app", bundleID: "com.example.helper", shortVersion: "1.0", build: "1.0", isBackgroundOnly: true)
        let controller = makeController(outcomes: [outcome(app("Major"), .updateAvailable(offer("2.0", upgrade: true))),
                                                   outcome(store, .updateAvailable(offer("2.0", source: .appStore(trackID: 1)))),
                                                   outcome(helper, .updateAvailable(offer("2.0")))])
        controller.skippedVersions = skips()
        await runCheck(controller)
        for name in ["Major", "Store", "Helper"] { controller.skipVersion(id: row(controller, name).id) }
        try expect(controller.rows.allSatisfy(\.isSkipped) && controller.updatesRows.count == 3, "rows: \(controller.rows.map(\.status))")
        try expect(!controller.canUpdateAll && controller.appStoreRows.isEmpty, "Update All still has something to do")
    }

    check("skip: a security fix can be skipped, and the row says what is being skipped") {
        let a = app("Alpha")
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))])
        controller.skippedVersions = skips()
        controller.securityFixes = StaticSecurityFixProvider(SecurityFixList(serial: 1, expires: nil, fixes: [.init(bundleID: "com.example.alpha", fixedIn: "2.0")]))
        await runCheck(controller)
        controller.skipVersion(id: a.path)
        try expect(controller.rows[0].isSkipped && controller.rows[0].skippedSecurityFix, "no warning on a skipped security fix")
        controller.refreshUpdateWaits()
        try expect(controller.rows[0].isSkipped && controller.rows[0].skippedSecurityFix, "refreshing the waits lost it")
    }

    check("skip: rolling an app back skips the version that was removed, and only that one") {
        for (offered, expected) in [("2.0", true), ("2.1", false)] {
            let a = app("Alpha", version: "2.0")
            let installer = FakeInstaller()
            installer.backups = [try backup(a, version: "1.0")]
            let world = World([outcome(a, .upToDate)])
            let controller = makeController(outcomes: [outcome(a, .upToDate)], installer: installer, world: world)
            controller.skippedVersions = skips()
            await runCheck(controller)
            installer.rollbackHandler = { path, _ in
                world[path] = outcome(app("Alpha"), .updateAvailable(offer(offered)))
                return AppUpdateReport(status: "rolled_back", fromVersion: "2.0", toVersion: "1.0", backupFolder: "/b2")
            }
            installer.world = nil     // the handler above says what is on disk afterwards
            await runOperation(controller) { controller.rollBack(id: a.path) }
            try expect(controller.rows[0].isSkipped == expected, "offered \(offered): \(controller.rows[0].status)")
            try expect(controller.rows[0].result?.kind == .success, "the roll back's result was lost")
        }
    }

    check("skip: the shared roll back rule skips only the removed version, when it may") {
        let a = app("Alpha", version: "1.0")
        @MainActor func apply(_ versions: SkippedVersions, _ offered: String, _ removed: String, held: Bool = false) -> RolledBackSkip {
            versions.skipRolledBack(outcome(a, .updateAvailable(offer(offered))), from: removed, isHeld: held)
        }
        for removed in ["2.0", "2.0 (200)"] {
            let store = MemorySkippedVersionStore(), versions = skips(store)
            try expect(apply(versions, "2.0", removed) == .skipped("2.0"), "\(removed) was not skipped")
            try expect(versions.isSkipped(outcome(a, .updateAvailable(offer("2.0")))), "\(removed): not remembered")
        }
        for (offered, removed) in [("2.1", "2.0"), ("2.0.1", "2.0"), ("2.0", "2.0.1"), ("2.0", "2.0.1 (7)")] {
            let store = MemorySkippedVersionStore()
            try expect(apply(skips(store), offered, removed) == .notOffered && store.skipped.isEmpty, "offered \(offered), removed \(removed)")
        }
        let store = MemorySkippedVersionStore()
        try expect(apply(skips(store), "2.0", "2.0", held: true) == .held && store.skipped.isEmpty, "a held update was skipped")
        try expect(apply(skips(store, managed: [SkippedVersions.managedKey: false]), "2.0", "2.0") == .notAllowed && store.skipped.isEmpty, "skipped against policy")
        let results: [(CheckResult, RolledBackSkip)] = [(.refused(.offline("no network")), .unchecked), (.noSource, .unchecked), (.upToDate, .notOffered)]
        for (result, expected) in results {
            let got = skips(store).skipRolledBack(outcome(a, result), from: "2.0", isHeld: false)
            try expect(got == expected && store.skipped.isEmpty, "\(result): \(got)")
        }
    }

    check("skip: the command line rolls back first, then checks and skips; a failed roll back does neither") {
        struct Failed: Error {}
        let a = app("Alpha"), store = MemorySkippedVersionStore()
        var events: [String] = []
        @MainActor func run(_ versions: SkippedVersions?, fails: Bool = false, unreadable: Bool = false) async throws -> RolledBackSkip? {
            events = []
            return try await SkippedVersions.rollBackThenSkip(
                versions: versions,
                rollBack: { () async throws -> String in events.append("roll back"); if fails { throw Failed() }; return "2.0 (200)" },
                removed: { $0 },
                check: { events.append("check"); return unreadable ? nil : outcome(a, .updateAvailable(offer("2.0"))) },
                isHeld: { _ in false }).skip
        }
        do { _ = try await run(skips(store), fails: true); try expect(false, "the error was swallowed") } catch is Failed {}
        try expect(events == ["roll back"] && store.skipped.isEmpty, "after a failure: \(events) \(store.skipped)")
        let testRoot = try await run(nil)
        try expect(testRoot == nil && events == ["roll back"] && store.skipped.isEmpty, "a test root: \(events)")
        let unread = try await run(skips(store), unreadable: true)
        try expect(unread == .unchecked && store.skipped.isEmpty, "unreadable app: \(String(describing: unread))")
        let done = try await run(skips(store))
        try expect(done == .skipped("2.0") && events == ["roll back", "check"] && !store.skipped.isEmpty, "\(events) \(String(describing: done))")
    }

    check("skip: the command line's roll back note says what happened and keeps any earlier note") {
        @MainActor func note(_ skip: RolledBackSkip, _ existing: String? = nil) -> String? {
            skip.commandLineNote(after: existing, removed: "2.0 (200)", selector: "com.example.alpha")
        }
        let skipped = "Patched will leave 2.0 alone until another version is offered; run `patched update com.example.alpha` to install it anyway"
        try expect(note(.skipped("2.0")) == skipped, "skipped: \(note(.skipped("2.0")) ?? "nil")")
        try expect(note(.unchecked) == "could not check for updates, so 2.0 (200) was not marked as skipped and an automatic update may install it again", "unchecked")
        try expect(note(.notAllowed) == "your organisation does not allow skipping versions, so an automatic update may install 2.0 (200) again", "not allowed")
        try expect(note(.held) == nil && note(.notOffered) == nil, "extra text for held or not offered")
        let admin = "installed with admin rights"
        try expect(note(.skipped("2.0"), admin) == admin + "; " + skipped, "the earlier note was lost")
        try expect(note(.held, admin) == admin && note(.notOffered, admin) == admin, "the earlier note was changed")
    }

    check("skip: an organisation can turn it off, which also brings back versions skipped before") {
        let a = app("Alpha"), store = MemorySkippedVersionStore()
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0")))])
        controller.skippedVersions = skips(store)
        await runCheck(controller); controller.skipVersion(id: a.path)
        try expect(controller.rows[0].isSkipped, "not skipped")
        controller.skippedVersions = skips(store, managed: [SkippedVersions.managedKey: false])
        await runCheck(controller)
        try expect(controller.rows[0].status == .updateAvailable && !controller.offersSkip(controller.rows[0]), "still skipped, or Skip still offered")
        for value in [true, "no", 0] as [Any] {
            try expect(skips(managed: [SkippedVersions.managedKey: value]).isAllowed, "\(value) turned skipping off")
        }
    }

    check("skip: nothing is offered or changed while a run is going on, or without a store") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        try expect(!controller.offersSkip(controller.rows[0]), "a fixture offered Skip")
        controller.skippedVersions = skips()
        controller.check()
        controller.skipVersion(id: "/Fake/Alpha.app")
        await controller.waitUntilIdle()
        try expect(!controller.rows[0].isSkipped, "skipped during a check")
    }
}
