import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Major upgrades (a new major version, which may need a new or paid licence): shown, counted on the badge, but
// left out of Update All, and installed from their row only after the user confirms.

@MainActor func registerUpgradeChecks() {
    func updates(_ installer: FakeInstaller) -> [String] { installer.recorder.events.filter { $0.hasPrefix("update ") } }

    check("upgrade: the row says Upgrade, counts on the badge, and is left out of Update All") {
        let minor = app("Alpha"), major = app("Bravo")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(minor, .updateAvailable(offer("2.0"))),
                                                   outcome(major, .updateAvailable(offer("2.0", upgrade: true)))], installer: installer)
        await runCheck(controller)
        let row = controller.rows.first { $0.name == "Bravo" }!
        try expect(row.isMajorUpgrade && row.majorUpgrade == .newMajorVersion(from: "1.0", to: "2.0"), "major: \(String(describing: row.majorUpgrade))")
        try expect(row.updateActionTitle == "Upgrade…" && row.kindNote == "Upgrade", "button and note: \(row.updateActionTitle) \(String(describing: row.kindNote))")
        try expect(row.statusText.hasPrefix("Upgrade available"), "status: \(row.statusText)")
        try expect(controller.canUpdate(row), "the row itself can still be upgraded")
        try expect(!controller.rows.first { $0.name == "Alpha" }!.isMajorUpgrade, "minor flagged")
        try expect(controller.updatableRows.map(\.name) == ["Alpha"], "updatable: \(controller.updatableRows.map(\.name))")
        try expect(controller.updateAllCount == 1 && controller.availableUpdateCount == 2, "counts: \(controller.updateAllCount) \(controller.availableUpdateCount)")
        try expect(controller.updateAllMenu.leftOut != nil, "the menu says one update is left out")
        await runOperation(controller) { controller.updateAll() }
        try expect(updates(installer) == ["update Alpha quit=false"], "Update All installed: \(updates(installer))")
        try expect(controller.rows.first { $0.name == "Bravo" }!.status == .updateAvailable, "upgrade still on offer")
    }

    check("upgrade: a click asks first; Cancel installs nothing, Upgrade installs it") {
        let a = app("Bravo")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0", upgrade: true)))], installer: installer)
        await runCheck(controller)
        controller.update(id: a.path)
        try expect(controller.pendingUpgrade?.path == a.path && !controller.isWorking, "must ask before installing")
        try expect(controller.pendingUpgrade?.title == "Upgrade Bravo to 2.0?", "title: \(String(describing: controller.pendingUpgrade?.title))")
        try expect(controller.pendingUpgrade?.message.contains("1.0 to 2.0") == true, "message: \(String(describing: controller.pendingUpgrade?.message))")
        controller.cancelUpgrade()
        try expect(controller.pendingUpgrade == nil && updates(installer).isEmpty, "cancel installed something")
        controller.update(id: a.path)
        await runOperation(controller) { controller.confirmUpgrade() }
        try expect(updates(installer) == ["update Bravo quit=false"], "confirm must install: \(updates(installer))")
        try expect(controller.rows[0].status == .upToDate, "row after upgrade: \(controller.rows[0])")
    }

    check("upgrade: a new check voids the question") {
        let a = app("Bravo")
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0", upgrade: true)))], installer: installer)
        await runCheck(controller)
        controller.update(id: a.path)
        try expect(controller.pendingUpgrade != nil, "asked")
        await runCheck(controller)
        try expect(controller.pendingUpgrade == nil, "a check must void the question")
        controller.confirmUpgrade()
        await controller.waitUntilIdle()
        try expect(updates(installer).isEmpty, "a voided confirmation installed: \(updates(installer))")
    }

    check("upgrade: an open app asks to quit after the upgrade was confirmed, and the retry still installs it") {
        let a = app("Bravo")
        let installer = FakeInstaller()
        installer.updateHandler = { outcome, quit in
            if !quit { throw InstallRefusal.appRunning("Bravo is running") }
            return AppUpdateReport(status: "installed", fromVersion: "1.0", toVersion: "2.0", backupFolder: "/b")
        }
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0", upgrade: true)))], installer: installer)
        await runCheck(controller)
        controller.update(id: a.path)
        await runOperation(controller) { controller.confirmUpgrade() }
        try expect(controller.pendingQuit?.action == .update, "quit question: \(String(describing: controller.pendingQuit))")
        await runOperation(controller) { controller.confirmQuit() }
        try expect(updates(installer) == ["update Bravo quit=false", "update Bravo quit=true"], "events: \(updates(installer))")
        try expect(controller.rows[0].status == .upToDate, "row after quit and upgrade")
    }

    check("upgrade: Update All leaves an offer that became a major upgrade after the check") {
        let a = app("Bravo")
        let installer = FakeInstaller()
        let world = World([outcome(a, .updateAvailable(offer("1.5")))])
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("1.5")))], installer: installer, world: world)
        await runCheck(controller)
        try expect(controller.updatableRows.count == 1, "1.5 is an ordinary update")
        world[a.path] = outcome(a, .updateAvailable(offer("2.0", upgrade: true)))
        await runOperation(controller) { controller.updateAll() }
        try expect(updates(installer).isEmpty, "Update All installed an upgrade: \(updates(installer))")
        try expect(controller.rows[0].isMajorUpgrade, "the row now shows the upgrade")
    }

    check("upgrade: a developer's minimumAutoupdateVersion decides, whatever the version numbers say") {
        let a = app("Bravo", version: "3.1")
        let marked = UpdateOffer(displayVersion: "3.9", buildVersion: "3.9", downloadURL: URL(string: "https://example.com/3.9.zip")!,
                                 format: .zip, source: .sparkle(feed: URL(string: "https://example.com/feed.xml")!),
                                 minimumAutoupdateVersion: "3.5")
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(marked))])
        await runCheck(controller)
        try expect(controller.rows[0].majorUpgrade == .developerMarked(minimumAutoupdateVersion: "3.5"), "\(String(describing: controller.rows[0].majorUpgrade))")
        try expect(controller.updatableRows.isEmpty, "a developer-marked upgrade is not in Update All")
    }
}
