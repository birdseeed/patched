import Foundation
import Combine
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// "Keep backups": the stored choice, how it becomes a cutoff, and when the controller deletes. Deletion itself is the
// installer's job (Tests/UpdateInstallerChecks/BackupCleanupChecks.swift); here a fake records every request.

private func deleteEvents(_ installer: FakeInstaller) -> [String] { installer.recorder.events.filter { $0.hasPrefix("deleteBackups") } }

@MainActor private func retentionSetup(_ choice: BackupRetention, now: Date = Date(timeIntervalSince1970: 2_000_000_000))
    async throws -> (AppUpdatesController, FakeInstaller, InstalledApp) {
    let alpha = app("Alpha")
    let installer = FakeInstaller()
    installer.backups = [try backup(alpha)]
    let controller = makeController(outcomes: [outcome(alpha, .updateAvailable(offer("2.0")))], installer: installer)
    controller.backupRetention = BackupRetentionSettings(store: MemoryBackupRetentionStore(retention: choice))
    controller.retentionNow = { now }
    return (controller, installer, alpha)
}

@MainActor func registerBackupRetentionChecks() {
    check("backup retention: defaults to the app's next update, and every choice survives a reload") {
        let store = MemoryBackupRetentionStore()
        let settings = BackupRetentionSettings(store: store)
        try expect(settings.retention == .untilNextUpdate && BackupRetention.default == .untilNextUpdate, "default")
        try expect(BackupRetention.allCases.map(\.title) == ["Until the app's next update", "For 30 days", "For 7 days", "Don't keep"],
                   "titles: \(BackupRetention.allCases.map(\.title))")
        for choice in BackupRetention.allCases {
            settings.setRetention(choice)
            try expect(settings.retention == choice && store.retention == choice, "\(choice) not kept")
            try expect(BackupRetentionSettings(store: store).retention == choice, "\(choice) lost on reload")
        }
        // The user-defaults store keeps it in memory under the test tripwire, and starts at the default.
        let defaults = DefaultsBackupRetentionStore()
        try expect(defaults.retention == .untilNextUpdate, "defaults store default")
        defaults.retention = .sevenDays
        try expect(defaults.retention == .sevenDays, "defaults store round trip")
    }

    check("backup retention: each choice maps to its cutoff, and the default has none") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try expect(BackupRetention.untilNextUpdate.cutoff(now: now) == nil, "default has a cutoff")
        try expect(BackupRetention.thirtyDays.cutoff(now: now) == now.addingTimeInterval(-30 * 86_400), "30 days")
        try expect(BackupRetention.sevenDays.cutoff(now: now) == now.addingTimeInterval(-7 * 86_400), "7 days")
        try expect(BackupRetention.dontKeep.cutoff(now: now) == Date.distantFuture, "don't keep")
    }

    check("backup retention: the default never deletes, after a check, an update, an Update All or a scheduled check") {
        let (controller, installer, alpha) = try await retentionSetup(.untilNextUpdate)
        await runCheck(controller)
        await runOperation(controller) { controller.update(id: alpha.path) }
        await runOperation(controller) { controller.updateAll() }
        await controller.applyBackupRetention()
        let rig = Rig([outcome(app("Bravo"), .upToDate)])
        rig.controller.backupRetention = BackupRetentionSettings(store: MemoryBackupRetentionStore())
        rig.scheduler.start(); await rig.settle()
        try expect(deleteEvents(installer).isEmpty && deleteEvents(rig.installer).isEmpty, "deleted: \(deleteEvents(installer)) \(deleteEvents(rig.installer))")
        let none = AppUpdatesController.inert()
        await none.applyBackupRetention()
    }

    check("backup retention: 7 and 30 days delete after a check with the cutoff from the clock, then Roll Back is withdrawn") {
        for (choice, days) in [(BackupRetention.sevenDays, 7), (.thirtyDays, 30)] {
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let (controller, installer, alpha) = try await retentionSetup(choice, now: now)
            await runCheck(controller)
            let expected = "deleteBackups \(Int(now.timeIntervalSince1970) - days * 86_400)"
            try expect(deleteEvents(installer) == [expected], "events: \(deleteEvents(installer))")
            try expect(controller.rows.first { $0.path == alpha.path }?.canRollBack == false, "Roll Back still offered after the backup went")
        }
    }

    check("backup retention: Don't keep deletes everything right after an update finishes, and again after Update All") {
        let (controller, installer, alpha) = try await retentionSetup(.dontKeep)
        let everything = "deleteBackups \(Int(Date.distantFuture.timeIntervalSince1970))"
        await runCheck(controller)
        installer.backups = [try backup(alpha)]
        await controller.refreshInstallerState()
        try expect(controller.rows.first { $0.path == alpha.path }?.canRollBack == true, "no rollback offered with a backup present")
        let before = deleteEvents(installer).count
        await runOperation(controller) { controller.update(id: alpha.path) }
        let events = installer.recorder.events
        let updated = events.lastIndex { $0.hasPrefix("update Alpha") }
        let deleted = events.lastIndex { $0 == everything }
        try expect(deleteEvents(installer).count == before + 1 && updated != nil && deleted != nil && deleted! > updated!,
                   "no delete after the update: \(events)")
        try expect(controller.rows.first { $0.path == alpha.path }?.canRollBack == false, "Roll Back offered for a deleted backup")
        let (second, secondInstaller, _) = try await retentionSetup(.dontKeep)
        await runCheck(second)
        let secondBefore = deleteEvents(secondInstaller).count
        await runOperation(second) { second.updateAll() }
        let secondEvents = secondInstaller.recorder.events
        try expect(deleteEvents(secondInstaller).count == secondBefore + 1
                   && secondEvents.lastIndex { $0 == everything }! > secondEvents.lastIndex { $0.hasPrefix("update Alpha") }!,
                   "Update All did not clean up after the run: \(secondEvents)")
    }

    check("backup retention: cleanup never runs while the controller is working") {
        let (controller, installer, alpha) = try await retentionSetup(.dontKeep)
        await runCheck(controller)
        let baseline = deleteEvents(installer).count
        let gate = Gate()
        installer.updateHandler = { _, _ in await gate.wait(); return AppUpdateReport(status: "installed", fromVersion: "1.0", toVersion: "2.0") }
        controller.update(id: alpha.path)
        while installer.recorder.events.filter({ $0.hasPrefix("update Alpha") }).isEmpty { await Task.yield() }
        try expect(controller.isWorking, "not working")
        await controller.applyBackupRetention()
        try expect(deleteEvents(installer).count == baseline, "deleted during an update")
        gate.open()
        await controller.waitUntilIdle()
        try expect(deleteEvents(installer).count == baseline + 1, "not cleaned up once the update finished: \(deleteEvents(installer))")

        // And not while a check is running.
        let rig = Rig([outcome(app("Bravo"), .upToDate)], gated: true)
        rig.controller.backupRetention = BackupRetentionSettings(store: MemoryBackupRetentionStore(retention: .dontKeep))
        rig.controller.check()
        while rig.checks.count == 0 { await Task.yield() }
        await rig.controller.applyBackupRetention()
        try expect(deleteEvents(rig.installer).isEmpty, "deleted during a check")
        rig.gate?.open()
        await rig.settle()
        try expect(deleteEvents(rig.installer).count == 1, "not cleaned up after the check: \(deleteEvents(rig.installer))")
    }

    check("backup usage: overlapping refreshes share one read, and an unchanged size is not published again") {
        let (controller, _, _) = try await retentionSetup(.untilNextUpdate)
        await runCheck(controller)
        let before = controller.backupUsageReads
        async let a: Void = controller.refreshBackupUsage()
        async let b: Void = controller.refreshBackupUsage()
        async let c: Void = controller.refreshBackupUsage()
        _ = await (a, b, c)
        try expect(controller.backupUsageReads == before + 1, "overlapping refreshes read \(controller.backupUsageReads - before) times")
        var published = 0
        let watch = controller.objectWillChange.sink { _ in published += 1 }
        await controller.refreshBackupUsage()
        withExtendedLifetime(watch) {}
        try expect(controller.backupUsageReads == before + 2 && published == 0, "an unchanged size was published \(published) times")
        // The Settings section must not refresh from a publisher built in body (it re-subscribes and replays on every update).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let settings = try String(contentsOfFile: root + "/Sources/PatchedClient/SettingsView.swift", encoding: .utf8)
        try expect(!settings.contains("controller.$isWorking"), "SettingsView subscribes to controller.$isWorking again")
    }

    check("backup retention: Delete Backups removes everything, refreshes the size and Show in Finder opens the folder") {
        let (controller, installer, alpha) = try await retentionSetup(.untilNextUpdate)
        await runCheck(controller)
        await controller.refreshBackupUsage()
        try expect(controller.backupUsage == BackupUsage(apps: 1, bytes: 1_500_000_000), "usage \(String(describing: controller.backupUsage))")
        try expect(controller.backupUsage?.valueText == "\(ByteCountFormatter.string(fromByteCount: 1_500_000_000, countStyle: .file)) (1 app)", "value text")
        try expect(BackupUsage(apps: 3, bytes: 2_000_000_000).valueText.hasSuffix("(3 apps)"), "plural")
        try expect(BackupUsage(apps: 0, bytes: 0).valueText == "None", "empty text")
        try expect(BackupUsage(apps: 0, bytes: 120_000_000).valueText == BackupUsage(apps: 0, bytes: 120_000_000).sizeText, "size only")
        try expect(controller.rows.first { $0.path == alpha.path }?.canRollBack == true, "backup not offered")
        await runOperation(controller) { controller.deleteAllBackups() }
        try expect(deleteEvents(installer) == ["deleteBackups all"], "events: \(deleteEvents(installer))")
        try expect(controller.rows.first { $0.path == alpha.path }?.canRollBack == false, "Roll Back survived the delete")
        let opener = RecordingOpener()
        controller.urlOpener = opener
        _ = controller.showBackupsInFinder()
        try expect(opener.urls.map(\.path) == ["/fake/backups"], "opened: \(opener.urls)")
    }
}
